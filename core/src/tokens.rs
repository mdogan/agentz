//! Token usage parser for Claude Code and Codex transcript files.
//!
//! Normalizes token counts across agents so totals are always additive:
//! - `input_tokens`: uncached (fresh) input tokens
//! - `cached_input_tokens`: cache-read / cached input tokens
//! - `cache_write_tokens`: cache-creation input tokens (Claude; 0 for Codex)
//! - `output_tokens`: model output tokens
//!
//! Note: Codex's `input_tokens` already includes `cached_input_tokens`, so
//! Codex uncached input is `input_tokens.saturating_sub(cached_input_tokens)`.
//! Claude reports `input_tokens`, `cache_read_input_tokens`, and
//! `cache_creation_input_tokens` separately.
//!
//! Transcripts only grow, so parsing is incremental: each parse continues at
//! the byte offset where the last one stopped, with the parser state saved
//! then ([`ParseState`]). If the file no longer ends the same way at that
//! offset (it was cut down or rewritten), parsing starts again from byte 0.

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::Value;

use crate::sessions::{self, Agent};

/// Bytes kept from just before the parsed offset. A later parse compares them
/// with the file to tell an append (continue) from a rewrite (start over).
pub const TAIL_LEN: usize = 128;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedTokenEvent {
    pub event_key: String,
    pub day: String,
    pub agent: Agent,
    pub model: String,
    pub input_tokens: u64,
    pub cached_input_tokens: u64,
    pub cache_write_tokens: u64,
    pub output_tokens: u64,
}

impl ParsedTokenEvent {
    fn total(&self) -> u64 {
        self.input_tokens
            .saturating_add(self.cached_input_tokens)
            .saturating_add(self.cache_write_tokens)
            .saturating_add(self.output_tokens)
    }
}

/// Where a parse stopped, saved so the next one can continue from there.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ParseState {
    /// Bytes parsed so far; always the end of a complete line.
    pub offset: u64,
    /// Complete lines parsed so far (for line-based fallback event keys).
    pub lines: u64,
    /// First working directory found in the file (empty until found).
    pub cwd: String,
    /// Codex: model in effect at `offset` (empty = unknown).
    pub model: String,
    /// Codex: last cumulative `total_token_usage` before `offset`.
    pub prev_total: Option<(u64, u64, u64)>,
    /// Codex: the file's first cumulative `total_token_usage`, shared by a
    /// session and every fork copied from it (part of the event key).
    pub first_total: Option<(u64, u64, u64)>,
    /// Codex: fingerprint of the first token_count's `rate_limits` (part of
    /// the event key). Copies keep it byte for byte; unrelated sessions that
    /// happen to start with the same totals differ here.
    pub first_limits: Option<u64>,
}

#[derive(Clone, Debug)]
pub struct ParsedTokenFile {
    pub source_path: String,
    pub stamp: FileStamp,
    /// State after this parse.
    pub state: ParseState,
    /// The first [`TAIL_LEN`] bytes of the file (at most `state.offset`).
    pub head: Vec<u8>,
    /// The last [`TAIL_LEN`] bytes before `state.offset`.
    pub tail: Vec<u8>,
    /// True when parsing started at byte 0, so rows from earlier parses of
    /// this file are stale and must be dropped.
    pub reset: bool,
    /// Events found in the newly parsed lines only.
    pub events: Vec<ParsedTokenEvent>,
}

/// What an earlier parse saved: its state, the file's first bytes, and the
/// bytes just before its offset.
#[derive(Clone, Copy, Debug)]
pub struct Resume<'a> {
    pub state: &'a ParseState,
    pub head: &'a [u8],
    pub tail: &'a [u8],
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FileStamp {
    pub len: u64,
    pub mtime_secs: i64,
    pub mtime_nanos: u32,
    /// Changes when the file is replaced, as most tools do when rewriting.
    pub inode: u64,
}

pub fn file_stamp(path: &Path) -> Option<(FileStamp, SystemTime)> {
    let meta = fs::metadata(path).ok()?;
    if !meta.is_file() {
        return None;
    }
    let mtime = meta.modified().ok()?;
    let dur = mtime.duration_since(UNIX_EPOCH).unwrap_or_default();
    let stamp = FileStamp {
        len: meta.len(),
        mtime_secs: i64::try_from(dur.as_secs()).unwrap_or(0),
        mtime_nanos: dur.subsec_nanos(),
        inode: meta.ino(),
    };
    Some((stamp, mtime))
}

/// Discovers all `*.jsonl` transcript files under `dir` recursively.
pub fn walk_jsonl(dir: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    walk_into(dir, &mut out);
    out.sort();
    out
}

fn walk_into(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_dir() {
            walk_into(&path, out);
        } else if ft.is_file() && path.extension().is_some_and(|e| e == "jsonl") {
            out.push(path);
        }
    }
}

/// 64-bit FNV-1a. Fixed, so stored hashes stay valid in every later version.
pub fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in bytes {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash
}

fn read_at(file: &mut File, at: u64, len: usize) -> Option<Vec<u8>> {
    let mut buf = vec![0; len];
    file.seek(SeekFrom::Start(at)).ok()?;
    file.read_exact(&mut buf).ok()?;
    Some(buf)
}

/// True when `file` still starts with `resume.head` and holds `resume.tail`
/// just before the saved offset, so it was only appended to since.
fn still_appended(file: &mut File, len: u64, resume: &Resume<'_>) -> bool {
    let offset = resume.state.offset;
    if offset == 0 {
        return true;
    }
    let (head, tail) = (resume.head, resume.tail);
    if offset > len || head.is_empty() || tail.is_empty() || tail.len() as u64 > offset {
        return false;
    }
    read_at(file, 0, head.len()).is_some_and(|b| b == head)
        && read_at(file, offset - tail.len() as u64, tail.len()).is_some_and(|b| b == tail)
}

/// Reads the complete lines of `path` after `resume` (or from byte 0 when
/// the file was rewritten or there is nothing to resume) and hands each valid
/// UTF-8 line to `on_line` with its 1-based line number.
/// Returns the new state, head and tail, and whether it started at byte 0.
fn scan_lines(
    path: &Path,
    resume: Option<Resume<'_>>,
    mut on_line: impl FnMut(&mut ParseState, u64, &str),
) -> Option<(ParseState, Vec<u8>, Vec<u8>, bool)> {
    let mut file = File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let resume = resume.filter(|r| still_appended(&mut file, len, r));
    let (mut state, mut tail, reset) = match resume {
        Some(r) => (r.state.clone(), r.tail.to_vec(), false),
        None => (ParseState::default(), Vec::new(), true),
    };
    file.seek(SeekFrom::Start(state.offset)).ok()?;
    let mut reader = BufReader::new(file);
    let mut buf = Vec::new();

    loop {
        buf.clear();
        let n = match reader.read_until(b'\n', &mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            // Abort on real I/O errors so the file is not stamped complete.
            Err(_) => return None,
        };
        // Stop at an incomplete trailing line still being written; the next
        // parse picks it up once it is complete.
        if !buf.ends_with(b"\n") {
            break;
        }
        state.offset += n as u64;
        state.lines += 1;
        if n >= TAIL_LEN {
            tail.clear();
            tail.extend_from_slice(&buf[n - TAIL_LEN..]);
        } else {
            tail.extend_from_slice(&buf);
            let excess = tail.len().saturating_sub(TAIL_LEN);
            tail.drain(..excess);
        }
        // Skip a single malformed non-UTF-8 record instead of truncating the rest of the file.
        let Ok(line) = std::str::from_utf8(&buf) else {
            continue;
        };
        let line_no = state.lines;
        on_line(&mut state, line_no, line);
    }
    let head_len = usize::try_from(state.offset)
        .unwrap_or(usize::MAX)
        .min(TAIL_LEN);
    let head = read_at(reader.get_mut(), 0, head_len)?;
    Some((state, head, tail, reset))
}

/// Parses a Claude Code JSONL transcript, deduplicating streamed updates by
/// `message.id` (keeping the latest/largest usage per message).
pub fn parse_claude_file(
    path: &Path,
    stamp: FileStamp,
    resume: Option<Resume<'_>>,
    fallback_day: &str,
    day_fn: &impl Fn(SystemTime) -> String,
) -> Option<ParsedTokenFile> {
    let source_path = path.to_string_lossy().into_owned();
    let mut by_key: HashMap<String, ParsedTokenEvent> = HashMap::new();

    let (state, head, tail, reset) = scan_lines(path, resume, |state, line_no, line| {
        let needs_cwd = state.cwd.is_empty() && line.contains("\"cwd\"");
        let has_usage = line.contains("\"type\":\"assistant\"")
            && line.contains("\"usage\":{")
            && !line.contains("\"model\":\"<synthetic>\"");
        if !needs_cwd && !has_usage {
            return;
        }

        let Ok(v) = serde_json::from_str::<Value>(line) else {
            return;
        };

        if state.cwd.is_empty()
            && let Some(c) = v["cwd"].as_str().filter(|s| !s.is_empty())
        {
            state.cwd = c.to_string();
        }

        if !has_usage {
            return;
        }
        if v["type"] != "assistant" || v["isApiErrorMessage"] == true {
            return;
        }
        let msg = &v["message"];
        if msg["model"].as_str() == Some("<synthetic>") {
            return;
        }
        let usage = &msg["usage"];
        if !usage.is_object() {
            return;
        }

        let model = msg["model"]
            .as_str()
            .filter(|s| !s.is_empty())
            .unwrap_or("unknown")
            .to_string();
        let day = v["timestamp"]
            .as_str()
            .and_then(sessions::parse_time)
            .map(day_fn)
            .unwrap_or_else(|| fallback_day.to_string());

        let event_key = if let Some(msg_id) = msg["id"].as_str().filter(|s| !s.is_empty()) {
            format!("claude:{msg_id}")
        } else if let Some(req_id) = v["requestId"].as_str().filter(|s| !s.is_empty()) {
            format!("claude:req:{req_id}")
        } else {
            format!("claude:file:{source_path}:{line_no}")
        };

        let event = ParsedTokenEvent {
            event_key,
            day,
            agent: Agent::Claude,
            model,
            input_tokens: usage["input_tokens"].as_u64().unwrap_or(0),
            cached_input_tokens: usage["cache_read_input_tokens"].as_u64().unwrap_or(0),
            cache_write_tokens: usage["cache_creation_input_tokens"].as_u64().unwrap_or(0),
            output_tokens: usage["output_tokens"].as_u64().unwrap_or(0),
        };
        if event.total() == 0 {
            return;
        }

        // Keep the final/larger streamed chunk for the same message ID.
        match by_key.get_mut(&event.event_key) {
            Some(existing) => {
                if event.total() >= existing.total() {
                    *existing = event;
                }
            }
            None => {
                by_key.insert(event.event_key.clone(), event);
            }
        }
    })?;

    Some(ParsedTokenFile {
        source_path,
        stamp,
        state,
        head,
        tail,
        reset,
        events: by_key.into_values().collect(),
    })
}

/// Parses a Codex rollout JSONL file, tracking model switches from both
/// `turn_context` and `thread_settings_applied`, and deduplicating consecutive
/// identical `total_token_usage` events.
pub fn parse_codex_file(
    path: &Path,
    stamp: FileStamp,
    resume: Option<Resume<'_>>,
    fallback_day: &str,
    day_fn: &impl Fn(SystemTime) -> String,
) -> Option<ParsedTokenFile> {
    let source_path = path.to_string_lossy().into_owned();
    let mut events = Vec::new();

    let (state, head, tail, reset) = scan_lines(path, resume, |state, line_no, line| {
        let is_meta = line.contains("\"session_meta\"");
        let is_turn_ctx = line.contains("\"turn_context\"");
        let is_settings = line.contains("\"thread_settings_applied\"");
        let is_tokens = line.contains("\"token_count\"");
        if !is_meta && !is_turn_ctx && !is_settings && !is_tokens {
            return;
        }

        let Ok(v) = serde_json::from_str::<Value>(line) else {
            return;
        };
        let payload = &v["payload"];

        if v["type"] == "session_meta" {
            if state.cwd.is_empty()
                && let Some(c) = payload["cwd"].as_str().filter(|s| !s.is_empty())
            {
                state.cwd = c.to_string();
            }
            return;
        }

        if v["type"] == "turn_context" {
            if state.cwd.is_empty()
                && let Some(c) = payload["cwd"].as_str().filter(|s| !s.is_empty())
            {
                state.cwd = c.to_string();
            }
            if let Some(m) = payload["model"].as_str().filter(|s| !s.is_empty()) {
                state.model = m.to_string();
            }
            return;
        }

        if v["type"] != "event_msg" {
            return;
        }

        if payload["type"] == "thread_settings_applied" {
            if let Some(m) = payload["thread_settings"]["model"]
                .as_str()
                .filter(|s| !s.is_empty())
            {
                state.model = m.to_string();
            }
            return;
        }

        if payload["type"] != "token_count" {
            return;
        }
        let info = &payload["info"];
        if !info.is_object() {
            return;
        }

        let ts_str = v["timestamp"].as_str().filter(|s| !s.is_empty());
        let day = ts_str
            .and_then(sessions::parse_time)
            .map(day_fn)
            .unwrap_or_else(|| fallback_day.to_string());

        let total_obj = info.get("total_token_usage").filter(|u| u.is_object());
        let last_obj = info.get("last_token_usage").filter(|u| u.is_object());
        let last_usage = || {
            last_obj.map(|last| {
                (
                    last["input_tokens"].as_u64().unwrap_or(0),
                    last["cached_input_tokens"].as_u64().unwrap_or(0),
                    last["output_tokens"].as_u64().unwrap_or(0),
                )
            })
        };

        let (raw_in, cached, out, event_key) = if let Some(tot) = total_obj {
            let tot_in = tot["input_tokens"].as_u64().unwrap_or(0);
            let tot_cached = tot["cached_input_tokens"].as_u64().unwrap_or(0);
            let tot_out = tot["output_tokens"].as_u64().unwrap_or(0);
            let cur = (tot_in, tot_cached, tot_out);

            // Skip consecutive duplicate cumulative counts.
            if state.prev_total == Some(cur) {
                return;
            }

            let (d_in, d_cached, d_out) = match state.prev_total {
                Some((p_in, p_cached, p_out))
                    if tot_in >= p_in && tot_cached >= p_cached && tot_out >= p_out =>
                {
                    (tot_in - p_in, tot_cached - p_cached, tot_out - p_out)
                }
                // First token_count of a session: for normal sessions
                // total == last; for forked sessions that didn't copy earlier
                // lines, last_token_usage holds only this call's delta.
                // Or a counter reset mid-file. Either way, prefer
                // last_token_usage when present.
                _ => last_usage().unwrap_or(cur),
            };
            state.prev_total = Some(cur);

            // Keyed by running totals, not the timestamp: a fork or a review
            // subagent copies its parent's token_count lines, sometimes with
            // new timestamps, but always with the same totals from the same
            // first total. The first rate_limits snapshot, also copied as is,
            // keeps unrelated sessions with equal first totals apart.
            let (f_in, f_cached, f_out) = *state.first_total.get_or_insert(cur);
            let limits = *state
                .first_limits
                .get_or_insert_with(|| fnv1a64(payload["rate_limits"].to_string().as_bytes()));
            let key = format!(
                "codex:{f_in}:{f_cached}:{f_out}:{limits:016x}:{tot_in}:{tot_cached}:{tot_out}"
            );
            (d_in, d_cached, d_out, key)
        } else if let Some((l_in, l_cached, l_out)) = last_usage() {
            let key = if let Some(ts) = ts_str {
                format!("codex:last:{ts}:{l_in}:{l_cached}:{l_out}:{line_no}")
            } else {
                format!("codex:file:{source_path}:{line_no}")
            };
            (l_in, l_cached, l_out, key)
        } else {
            return;
        };

        // Codex's `input_tokens` already includes `cached_input_tokens`.
        let uncached_in = raw_in.saturating_sub(cached);
        if uncached_in == 0 && cached == 0 && out == 0 {
            return;
        }

        let model = if state.model.is_empty() {
            "unknown".to_string()
        } else {
            state.model.clone()
        };
        events.push(ParsedTokenEvent {
            event_key,
            day,
            agent: Agent::Codex,
            model,
            input_tokens: uncached_in,
            cached_input_tokens: cached,
            cache_write_tokens: 0,
            output_tokens: out,
        });
    })?;

    Some(ParsedTokenFile {
        source_path,
        stamp,
        state,
        head,
        tail,
        reset,
        events,
    })
}
