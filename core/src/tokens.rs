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

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::Value;

use crate::sessions::{self, Agent};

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

#[derive(Clone, Debug)]
pub struct ParsedTokenFile {
    pub source_path: String,
    pub len: u64,
    pub mtime_secs: i64,
    pub mtime_nanos: u32,
    pub cwd: String,
    pub events: Vec<ParsedTokenEvent>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FileStamp {
    pub len: u64,
    pub mtime_secs: i64,
    pub mtime_nanos: u32,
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

/// Parses a Claude Code JSONL transcript, deduplicating streamed updates by
/// `message.id` (keeping the latest/largest usage per message).
pub fn parse_claude_file(
    path: &Path,
    stamp: FileStamp,
    fallback_day: &str,
    day_fn: &impl Fn(SystemTime) -> String,
) -> Option<ParsedTokenFile> {
    let file = File::open(path).ok()?;
    let mut reader = BufReader::new(file);
    let source_path = path.to_string_lossy().into_owned();
    let mut cwd = String::new();
    let mut by_key: HashMap<String, ParsedTokenEvent> = HashMap::new();
    let mut buf = Vec::new();
    let mut line_idx: usize = 0;

    loop {
        buf.clear();
        let n = match reader.read_until(b'\n', &mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            // Abort on real I/O errors so the file is not stamped complete.
            Err(_) => return None,
        };
        // Skip incomplete trailing line still being written.
        if n == 0 || !buf.ends_with(b"\n") {
            break;
        }
        line_idx += 1;
        // Skip a single malformed non-UTF-8 record instead of truncating the rest of the file.
        let Ok(line) = std::str::from_utf8(&buf) else {
            continue;
        };

        let needs_cwd = cwd.is_empty() && line.contains("\"cwd\"");
        let has_usage = line.contains("\"type\":\"assistant\"")
            && line.contains("\"usage\":{")
            && !line.contains("\"model\":\"<synthetic>\"");
        if !needs_cwd && !has_usage {
            continue;
        }

        let Ok(v) = serde_json::from_str::<Value>(line) else {
            continue;
        };

        if cwd.is_empty()
            && let Some(c) = v["cwd"].as_str().filter(|s| !s.is_empty())
        {
            cwd = c.to_string();
        }

        if !has_usage {
            continue;
        }
        if v["type"] != "assistant" || v["isApiErrorMessage"] == true {
            continue;
        }
        let msg = &v["message"];
        if msg["model"].as_str() == Some("<synthetic>") {
            continue;
        }
        let usage = &msg["usage"];
        if !usage.is_object() {
            continue;
        }

        let input_tokens = usage["input_tokens"].as_u64().unwrap_or(0);
        let cache_write_tokens = usage["cache_creation_input_tokens"].as_u64().unwrap_or(0);
        let cached_input_tokens = usage["cache_read_input_tokens"].as_u64().unwrap_or(0);
        let output_tokens = usage["output_tokens"].as_u64().unwrap_or(0);

        let total = input_tokens
            .saturating_add(cache_write_tokens)
            .saturating_add(cached_input_tokens)
            .saturating_add(output_tokens);
        if total == 0 {
            continue;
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
            format!("claude:file:{source_path}:{line_idx}")
        };

        let event = ParsedTokenEvent {
            event_key: event_key.clone(),
            day,
            agent: Agent::Claude,
            model,
            input_tokens,
            cached_input_tokens,
            cache_write_tokens,
            output_tokens,
        };

        match by_key.get_mut(&event_key) {
            Some(existing) => {
                // Keep the final/larger streamed chunk for the same message ID.
                let old_total = existing
                    .input_tokens
                    .saturating_add(existing.cache_write_tokens)
                    .saturating_add(existing.cached_input_tokens)
                    .saturating_add(existing.output_tokens);
                if total >= old_total {
                    *existing = event;
                }
            }
            None => {
                by_key.insert(event_key, event);
            }
        }
    }

    Some(ParsedTokenFile {
        source_path,
        len: stamp.len,
        mtime_secs: stamp.mtime_secs,
        mtime_nanos: stamp.mtime_nanos,
        cwd,
        events: by_key.into_values().collect(),
    })
}

/// Parses a Codex rollout JSONL file, tracking model switches from both
/// `turn_context` and `thread_settings_applied`, and deduplicating consecutive
/// identical `total_token_usage` events.
pub fn parse_codex_file(
    path: &Path,
    stamp: FileStamp,
    fallback_day: &str,
    day_fn: &impl Fn(SystemTime) -> String,
) -> Option<ParsedTokenFile> {
    let file = File::open(path).ok()?;
    let mut reader = BufReader::new(file);
    let source_path = path.to_string_lossy().into_owned();
    let mut cwd = String::new();
    let mut current_model = "unknown".to_string();
    let mut prev_total: Option<(u64, u64, u64)> = None;
    let mut events = Vec::new();
    let mut buf = Vec::new();
    let mut line_idx: usize = 0;

    loop {
        buf.clear();
        let n = match reader.read_until(b'\n', &mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            // Abort on real I/O errors so the file is not stamped complete.
            Err(_) => return None,
        };
        // Skip incomplete trailing line still being written.
        if n == 0 || !buf.ends_with(b"\n") {
            break;
        }
        line_idx += 1;
        // Skip a single malformed non-UTF-8 record instead of truncating the rest of the file.
        let Ok(line) = std::str::from_utf8(&buf) else {
            continue;
        };

        let is_meta = line.contains("\"session_meta\"");
        let is_turn_ctx = line.contains("\"turn_context\"");
        let is_settings = line.contains("\"thread_settings_applied\"");
        let is_tokens = line.contains("\"token_count\"");
        if !is_meta && !is_turn_ctx && !is_settings && !is_tokens {
            continue;
        }

        let Ok(v) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let payload = &v["payload"];

        if v["type"] == "session_meta" {
            if cwd.is_empty()
                && let Some(c) = payload["cwd"].as_str().filter(|s| !s.is_empty())
            {
                cwd = c.to_string();
            }
            continue;
        }

        if v["type"] == "turn_context" {
            if cwd.is_empty()
                && let Some(c) = payload["cwd"].as_str().filter(|s| !s.is_empty())
            {
                cwd = c.to_string();
            }
            if let Some(m) = payload["model"].as_str().filter(|s| !s.is_empty()) {
                current_model = m.to_string();
            }
            continue;
        }

        if v["type"] != "event_msg" {
            continue;
        }

        if payload["type"] == "thread_settings_applied" {
            if let Some(m) = payload["thread_settings"]["model"]
                .as_str()
                .filter(|s| !s.is_empty())
            {
                current_model = m.to_string();
            }
            continue;
        }

        if payload["type"] != "token_count" {
            continue;
        }
        let info = &payload["info"];
        if !info.is_object() {
            continue;
        }

        let ts_str = v["timestamp"].as_str().filter(|s| !s.is_empty());
        let day = ts_str
            .and_then(sessions::parse_time)
            .map(day_fn)
            .unwrap_or_else(|| fallback_day.to_string());

        let total_obj = info.get("total_token_usage").filter(|u| u.is_object());
        let last_obj = info.get("last_token_usage").filter(|u| u.is_object());

        let (raw_in, cached, out, event_key) = if let Some(tot) = total_obj {
            let tot_in = tot["input_tokens"].as_u64().unwrap_or(0);
            let tot_cached = tot["cached_input_tokens"].as_u64().unwrap_or(0);
            let tot_out = tot["output_tokens"].as_u64().unwrap_or(0);
            let cur = (tot_in, tot_cached, tot_out);

            // Skip consecutive duplicate cumulative counts.
            if prev_total == Some(cur) {
                continue;
            }

            let (d_in, d_cached, d_out) = match prev_total {
                Some((p_in, p_cached, p_out))
                    if tot_in >= p_in && tot_cached >= p_cached && tot_out >= p_out =>
                {
                    (tot_in - p_in, tot_cached - p_cached, tot_out - p_out)
                }
                None => {
                    // On the first token_count of a session: for normal sessions
                    // total == last; for forked sessions that didn't copy earlier
                    // lines, last_token_usage holds only this call's delta.
                    if let Some(last) = last_obj {
                        (
                            last["input_tokens"].as_u64().unwrap_or(0),
                            last["cached_input_tokens"].as_u64().unwrap_or(0),
                            last["output_tokens"].as_u64().unwrap_or(0),
                        )
                    } else {
                        cur
                    }
                }
                Some(_) => {
                    // Counter reset mid-file: fall back to last_token_usage if present.
                    if let Some(last) = last_obj {
                        (
                            last["input_tokens"].as_u64().unwrap_or(0),
                            last["cached_input_tokens"].as_u64().unwrap_or(0),
                            last["output_tokens"].as_u64().unwrap_or(0),
                        )
                    } else {
                        cur
                    }
                }
            };
            prev_total = Some(cur);

            let key = if let Some(ts) = ts_str {
                format!("codex:{ts}:{tot_in}:{tot_cached}:{tot_out}")
            } else {
                format!("codex:file:{source_path}:{line_idx}")
            };
            (d_in, d_cached, d_out, key)
        } else if let Some(last) = last_obj {
            let l_in = last["input_tokens"].as_u64().unwrap_or(0);
            let l_cached = last["cached_input_tokens"].as_u64().unwrap_or(0);
            let l_out = last["output_tokens"].as_u64().unwrap_or(0);
            let key = if let Some(ts) = ts_str {
                format!("codex:last:{ts}:{l_in}:{l_cached}:{l_out}:{line_idx}")
            } else {
                format!("codex:file:{source_path}:{line_idx}")
            };
            (l_in, l_cached, l_out, key)
        } else {
            continue;
        };

        // Codex's `input_tokens` already includes `cached_input_tokens`.
        let uncached_in = raw_in.saturating_sub(cached);
        if uncached_in == 0 && cached == 0 && out == 0 {
            continue;
        }

        events.push(ParsedTokenEvent {
            event_key,
            day,
            agent: Agent::Codex,
            model: current_model.clone(),
            input_tokens: uncached_in,
            cached_input_tokens: cached,
            cache_write_tokens: 0,
            output_tokens: out,
        });
    }

    Some(ParsedTokenFile {
        source_path,
        len: stamp.len,
        mtime_secs: stamp.mtime_secs,
        mtime_nanos: stamp.mtime_nanos,
        cwd,
        events,
    })
}
