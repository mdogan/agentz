//! Discovers Antigravity CLI (`agy`) sessions, which it calls
//! conversations, and reads what happened in them.
//!
//! All in `~/.gemini/antigravity-cli/`, as SQLite files that `agy` writes
//! while we read them, so they are opened read-only:
//!
//! - `conversation_summaries.db`: a row per conversation, with its title,
//!   first prompt and folder, and a protobuf summary that also has its git
//!   branch and when it started.
//! - `conversations/<id>.db`: its steps, each a protobuf: what the user
//!   typed, what the model answered, and each tool it called.
//!
//! A running `agy` keeps its conversation's `.db` open, which tells which
//! conversation a process has (see `procs.rs`). `agy` makes an empty
//! conversation when it starts; it is left out until the user typed in it.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use rusqlite::{Connection, OpenFlags};
use serde_json::Value;

use crate::action::{self, Action};
use crate::sessions::{Agent, Session};

/// `~/.gemini/antigravity-cli`. `agy` has no setting that moves it.
pub fn home() -> Option<PathBuf> {
    smoke_home().or_else(|| Some(dirs::home_dir()?.join(".gemini").join("antigravity-cli")))
}

pub fn smoke_home() -> Option<PathBuf> {
    std::env::var_os("AGENTZ_SMOKE_LOG")?;
    std::env::var_os("AGENTZ_SMOKE_AGY_DIR").map(PathBuf::from)
}

/// Where each conversation's steps are.
pub fn conversations_dir() -> Option<PathBuf> {
    Some(home()?.join("conversations"))
}

pub fn summaries_path() -> Option<PathBuf> {
    Some(home()?.join("conversation_summaries.db"))
}

pub fn is_archive_change(path: &Path) -> bool {
    summaries_path().is_some_and(|db| path == db || path == wal(&db))
        || conversations_dir().is_some_and(|dir| changed_conversation(path, &dir).is_some())
}

fn changed_conversation<'a>(path: &'a Path, dir: &Path) -> Option<&'a str> {
    if path.parent()? != dir {
        return None;
    }
    let name = path.file_name()?.to_str()?;
    name.strip_suffix(".db")
        .or_else(|| name.strip_suffix(".db-wal"))
}

/// Where each running `agy` holds a presence lock for its conversation.
pub fn presence_dir() -> Option<PathBuf> {
    Some(home()?.join("presence"))
}

/// The id of a conversation from its steps file, `<home>/conversations/<id>.db`.
pub fn conversation_id(path: &Path, conversations: &Path) -> Option<String> {
    if path.parent()? != conversations || path.extension()? != "db" {
        return None;
    }
    Some(path.file_stem()?.to_str()?.to_string())
}

/// The id of a conversation from its presence lock, `<home>/presence/<id>.lock`.
pub fn presence_id(path: &Path, presence: &Path) -> Option<String> {
    if path.parent()? != presence || path.extension()? != "lock" {
        return None;
    }
    Some(path.file_stem()?.to_str()?.to_string())
}

/// Step types: what the user typed, and what the model answered.
const USER_INPUT: i64 = 14;
const RESPONSE: i64 = 15;

/// What a conversation's steps file looked like when it was read: the
/// length and modification time of the file and of its write-ahead log.
type Stamp = [Option<(u64, SystemTime)>; 2];

fn stamp(db: &Path) -> Stamp {
    let of = |p: &Path| {
        fs::metadata(p)
            .ok()
            .and_then(|m| Some((m.len(), m.modified().ok()?)))
    };
    // An empty `-wal` carries no frames (SQLite leaves a 0-byte `-wal` after
    // a checkpoint or a read-only open), so its mtime is not a conversation
    // update.
    [of(db), of(&wal(db)).filter(|(len, _)| *len > 0)]
}

fn wal(db: &Path) -> PathBuf {
    let mut name = db.as_os_str().to_owned();
    name.push("-wal");
    PathBuf::from(name)
}

fn shm(db: &Path) -> PathBuf {
    let mut name = db.as_os_str().to_owned();
    name.push("-shm");
    PathBuf::from(name)
}

/// The newest time in a stamp: when the file last changed.
fn changed(stamp: &Stamp) -> Option<SystemTime> {
    stamp.iter().flatten().map(|(_, t)| *t).max()
}

/// One row of `conversation_summaries`.
#[derive(Clone, Debug, PartialEq)]
struct Summary {
    id: String,
    title: String,
    cwd: PathBuf,
    branch: Option<String>,
    created: Option<SystemTime>,
    updated: Option<SystemTime>,
    /// When the user last typed in it, which starts a turn.
    last_input: Option<SystemTime>,
}

/// The turn a conversation is in: when it started and the last tool the
/// model called in it.
#[derive(Clone, Debug, Default, PartialEq)]
struct Turn {
    started: Option<SystemTime>,
    action: Option<Action>,
}

/// Reads conversations again only when their files changed.
#[derive(Default)]
pub struct Reader {
    summaries_stamp: Option<Stamp>,
    summaries: Vec<Summary>,
    cache: HashMap<String, CachedSession>,
}

struct CachedSession {
    summary: Summary,
    turn: Option<(Stamp, Turn)>,
    session: Option<Session>,
}

/// A conversation that last changed longer ago than this is not read for
/// its last turn until it changes again, so a first scan stays quick.
const RECENT: Duration = Duration::from_secs(2 * 86_400);

impl Reader {
    /// All conversations the user typed in, from `agy`'s home.
    pub fn sessions(&mut self) -> Vec<Session> {
        match home() {
            Some(home) => self.read(&home, None),
            None => Vec::new(),
        }
    }

    pub fn changed(&mut self, paths: &[PathBuf]) -> Vec<Session> {
        home().map_or_else(Vec::new, |home| self.read(&home, Some(paths)))
    }

    #[cfg(test)]
    fn sessions_in(&mut self, home: &Path) -> Vec<Session> {
        self.read(home, None)
    }

    fn read(&mut self, home: &Path, paths: Option<&[PathBuf]>) -> Vec<Session> {
        let db = home.join("conversation_summaries.db");
        let now = stamp(&db);
        let mut summaries_changed = false;
        if self.summaries_stamp != Some(now) {
            match summaries(&db) {
                Ok(found) => {
                    self.summaries = found;
                    self.summaries_stamp = Some(now);
                    summaries_changed = true;
                }
                // Busy or half-written: keep the last ones, try next time.
                Err(_) if now[0].is_some() => {}
                Err(_) => {
                    self.summaries.clear();
                    self.summaries_stamp = Some(now);
                    summaries_changed = true;
                }
            }
        }
        if summaries_changed {
            let ids: HashSet<_> = self.summaries.iter().map(|s| s.id.as_str()).collect();
            self.cache.retain(|id, _| ids.contains(id.as_str()));
        }
        let conversations = home.join("conversations");
        let changed_ids = paths.map(|paths| {
            paths
                .iter()
                .filter_map(|path| changed_conversation(path, &conversations))
                .collect::<HashSet<_>>()
        });
        let mut sessions = Vec::with_capacity(self.summaries.len());
        for s in &self.summaries {
            let cached = self
                .cache
                .entry(s.id.clone())
                .or_insert_with(|| CachedSession {
                    summary: s.clone(),
                    turn: None,
                    session: None,
                });
            if cached.summary == *s
                && changed_ids
                    .as_ref()
                    .is_some_and(|ids| !ids.contains(s.id.as_str()))
                && let Some(session) = &cached.session
            {
                sessions.push(session.clone());
                continue;
            }
            cached.summary.clone_from(s);
            let steps = conversations.join(format!("{}.db", s.id));
            let stamp = stamp(&steps);
            let updated = changed(&stamp)
                .or(s.updated)
                .unwrap_or(SystemTime::UNIX_EPOCH);
            let turn = match &cached.turn {
                Some((read, turn)) if *read == stamp => turn.clone(),
                previous => {
                    let recent = !SystemTime::now()
                        .duration_since(updated)
                        .is_ok_and(|age| age >= RECENT);
                    let turn = if (previous.is_some() || recent) && stamp[0].is_some() {
                        last_turn(&steps)
                    } else {
                        Ok(Turn::default())
                    };
                    match turn {
                        Ok(turn) => {
                            cached.turn = Some((stamp, turn.clone()));
                            turn
                        }
                        Err(_) => previous
                            .as_ref()
                            .map(|(_, turn)| turn.clone())
                            .unwrap_or_default(),
                    }
                }
            };
            let created = s
                .created
                .or_else(|| fs::metadata(&steps).ok()?.created().ok())
                .unwrap_or(updated);
            let session = Session {
                agent: Agent::Antigravity,
                id: s.id.clone(),
                title: s.title.clone(),
                title_is_name: false,
                cwd: s.cwd.clone(),
                originator: None,
                created,
                updated,
                in_project: false,
                branch: s.branch.clone(),
                pr: None,
                limit: None,
                turn_started: turn.started.or(s.last_input),
                action: turn.action,
                context: None,
                model: None,
                model_name: None,
                effort: None,
                busy: None,
            };
            cached.session = Some(session.clone());
            sessions.push(session);
        }
        sessions
    }
}

fn immutable_uri(path: &Path) -> Option<String> {
    let path = path.to_str()?;
    let mut uri = String::with_capacity(path.len() + 20);
    uri.push_str("file:");
    for ch in path.chars() {
        match ch {
            '%' => uri.push_str("%25"),
            '?' => uri.push_str("%3F"),
            '#' => uri.push_str("%23"),
            _ => uri.push(ch),
        }
    }
    uri.push_str("?immutable=1");
    Some(uri)
}

fn open(path: &Path) -> rusqlite::Result<Connection> {
    // Opening a closed WAL database read-only still makes SQLite create empty
    // `-wal` and `-shm` files unless `immutable=1` is set. Only use it when
    // neither sidecar exists, so an active `agy` database still reads its WAL.
    let db = if !wal(path).exists()
        && !shm(path).exists()
        && let Some(uri) = immutable_uri(path)
    {
        Connection::open_with_flags(
            uri,
            OpenFlags::SQLITE_OPEN_READ_ONLY
                | OpenFlags::SQLITE_OPEN_NO_MUTEX
                | OpenFlags::SQLITE_OPEN_URI,
        )?
    } else {
        Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?
    };
    db.busy_timeout(Duration::from_millis(200))?;
    Ok(db)
}

/// The conversations in `conversation_summaries.db` that are worth a row:
/// not a sub-agent's, and with something typed in them.
fn summaries(path: &Path) -> rusqlite::Result<Vec<Summary>> {
    let db = open(path)?;
    let mut query = db.prepare(
        "SELECT conversation_id, title, preview, workspace_uris, raw_summary
         FROM conversation_summaries
         WHERE parent_conversation_id = '' AND nesting_depth = 0",
    )?;
    let rows = query.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?,
            row.get::<_, Option<Vec<u8>>>(4)?,
        ))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let (id, title, preview, uris, raw) = row?;
        let raw = raw.unwrap_or_default();
        let title = [title, preview]
            .into_iter()
            .map(|t| one_line(&t))
            .find(|t| !t.is_empty());
        // The folder: the first of its workspaces.
        let uri = serde_json::from_str::<Value>(&uris)
            .ok()
            .and_then(|v| v[0].as_str().map(str::to_string))
            .or_else(|| pb::string(&raw, &[9, 1]).map(str::to_string));
        let (Some(title), Some(cwd)) = (title, uri.as_deref().and_then(file_path)) else {
            continue;
        };
        out.push(Summary {
            id,
            title,
            cwd,
            branch: pb::string(&raw, &[9, 4])
                .filter(|b| !b.is_empty() && *b != "HEAD")
                .map(str::to_string),
            created: pb::time(&raw, &[7]),
            updated: pb::time(&raw, &[3]),
            last_input: pb::time(&raw, &[10]),
        });
    }
    Ok(out)
}

/// The first line of `s`, trimmed, at most 200 characters.
fn one_line(s: &str) -> String {
    let line = s.trim().lines().next().unwrap_or_default().trim();
    line.chars().take(200).collect()
}

/// The path of a `file://` URL.
fn file_path(uri: &str) -> Option<PathBuf> {
    let path = uri.strip_prefix("file://")?;
    let bytes = path.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        let hex = |b: u8| (b as char).to_digit(16);
        if bytes[i] == b'%'
            && let (Some(hi), Some(lo)) = (
                bytes.get(i + 1).copied().and_then(hex),
                bytes.get(i + 2).copied().and_then(hex),
            )
        {
            out.push((hi * 16 + lo) as u8);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    let path = PathBuf::from(String::from_utf8(out).ok()?);
    path.is_absolute().then_some(path)
}

/// When the last turn started, and the last tool called in it.
fn last_turn(path: &Path) -> rusqlite::Result<Turn> {
    let db = open(path)?;
    let mut turn = Turn::default();
    let input: Option<(i64, Vec<u8>)> = db
        .query_row(
            "SELECT idx, metadata FROM steps WHERE step_type = ?1 ORDER BY idx DESC LIMIT 1",
            [USER_INPUT],
            |row| {
                Ok((
                    row.get(0)?,
                    row.get::<_, Option<Vec<u8>>>(1)?.unwrap_or_default(),
                ))
            },
        )
        .map(Some)
        .or_else(|e| match e {
            rusqlite::Error::QueryReturnedNoRows => Ok(None),
            e => Err(e),
        })?;
    let from = match &input {
        Some((idx, metadata)) => {
            turn.started = pb::time(metadata, &[1]);
            *idx
        }
        None => -1,
    };
    // The newest call first; most steps since the prompt are calls.
    let mut query = db.prepare(
        "SELECT metadata FROM steps WHERE idx > ?1 AND step_type NOT IN (?2, ?3)
         ORDER BY idx DESC LIMIT 100",
    )?;
    let mut rows = query.query((from, USER_INPUT, RESPONSE))?;
    while let Some(row) = rows.next()? {
        let metadata: Option<Vec<u8>> = row.get(0)?;
        let Some((name, args)) = metadata.as_deref().and_then(tool_call) else {
            continue;
        };
        if let Some(action) = action::antigravity(name, &args) {
            turn.action = Some(action);
            break;
        }
        // A call that only waits for an earlier one: that one tells more.
    }
    Ok(turn)
}

/// The tool a step called and its arguments: its metadata's field 4,
/// `{1: call id, 2: name, 3: arguments as JSON}`.
fn tool_call(metadata: &[u8]) -> Option<(&str, Value)> {
    let call = pb::bytes(metadata, &[4])?;
    let name = pb::string(call, &[2]).filter(|n| !n.is_empty())?;
    let args = pb::string(call, &[3])
        .and_then(|a| serde_json::from_str(a).ok())
        .unwrap_or(Value::Null);
    Some((name, args))
}

/// One piece of a conversation, in order.
#[derive(Debug, PartialEq)]
pub enum Entry {
    User(String),
    Answer(String),
    Tool(Action),
}

/// The conversation `id`, from its steps. None when there is no such
/// conversation.
pub fn conversation(id: &str) -> Option<Vec<Entry>> {
    if id.is_empty() || id.contains('/') || id.starts_with('.') {
        return None;
    }
    conversation_in(&conversations_dir()?.join(format!("{id}.db")))
}

fn conversation_in(path: &Path) -> Option<Vec<Entry>> {
    if !path.is_file() {
        return None;
    }
    let db = open(path).ok()?;
    let mut query = db
        .prepare("SELECT step_type, metadata, step_payload FROM steps ORDER BY idx")
        .ok()?;
    let mut rows = query.query([]).ok()?;
    let mut out = Vec::new();
    while let Ok(Some(row)) = rows.next() {
        let kind: i64 = row.get(0).unwrap_or_default();
        let metadata: Vec<u8> = row
            .get::<_, Option<_>>(1)
            .ok()
            .flatten()
            .unwrap_or_default();
        let payload: Vec<u8> = row
            .get::<_, Option<_>>(2)
            .ok()
            .flatten()
            .unwrap_or_default();
        match kind {
            // `{19: {2: text}}`
            USER_INPUT => {
                if let Some(text) = pb::string(&payload, &[19, 2]).map(str::trim)
                    && !text.is_empty()
                {
                    out.push(Entry::User(text.to_string()));
                }
            }
            // `{20: {1: text, 3: thinking}}`
            RESPONSE => {
                if let Some(text) = pb::string(&payload, &[20, 1]).map(str::trim)
                    && !text.is_empty()
                {
                    out.push(Entry::Answer(text.to_string()));
                }
            }
            _ => {
                if let Some((name, args)) = tool_call(&metadata)
                    && let Some(action) = action::antigravity(name, &args)
                {
                    out.push(Entry::Tool(action));
                }
            }
        }
    }
    Some(out)
}

/// Just enough protobuf to read fields by number, without its schema.
mod pb {
    use std::time::{Duration, SystemTime};

    enum Field<'a> {
        Varint(u64),
        Bytes(&'a [u8]),
        Fixed,
    }

    fn varint(buf: &[u8], at: &mut usize) -> Option<u64> {
        let mut value = 0u64;
        for shift in (0..64).step_by(7) {
            let byte = *buf.get(*at)?;
            *at += 1;
            value |= u64::from(byte & 0x7f) << shift;
            if byte & 0x80 == 0 {
                return Some(value);
            }
        }
        None
    }

    /// The first field `number` of a message, if it is well formed up to
    /// there.
    fn field(buf: &[u8], number: u64) -> Option<Field<'_>> {
        let mut at = 0;
        while at < buf.len() {
            let key = varint(buf, &mut at)?;
            let value = match key & 7 {
                0 => Field::Varint(varint(buf, &mut at)?),
                1 => {
                    at = at.checked_add(8)?;
                    Field::Fixed
                }
                2 => {
                    let len = usize::try_from(varint(buf, &mut at)?).ok()?;
                    let end = at.checked_add(len)?;
                    let bytes = buf.get(at..end)?;
                    at = end;
                    Field::Bytes(bytes)
                }
                5 => {
                    at = at.checked_add(4)?;
                    Field::Fixed
                }
                _ => return None,
            };
            if key >> 3 == number {
                return Some(value);
            }
        }
        None
    }

    /// The message or bytes at `path`, a field number for each level.
    pub fn bytes<'a>(buf: &'a [u8], path: &[u32]) -> Option<&'a [u8]> {
        let mut buf = buf;
        for &number in path {
            match field(buf, u64::from(number))? {
                Field::Bytes(inner) => buf = inner,
                _ => return None,
            }
        }
        Some(buf)
    }

    pub fn string<'a>(buf: &'a [u8], path: &[u32]) -> Option<&'a str> {
        std::str::from_utf8(bytes(buf, path)?).ok()
    }

    pub fn number(buf: &[u8], path: &[u32]) -> Option<u64> {
        let (last, path) = path.split_last()?;
        match field(bytes(buf, path)?, u64::from(*last))? {
            Field::Varint(v) => Some(v),
            _ => None,
        }
    }

    /// A `google.protobuf.Timestamp`: `{1: seconds, 2: nanoseconds}`.
    pub fn time(buf: &[u8], path: &[u32]) -> Option<SystemTime> {
        let t = bytes(buf, path)?;
        let secs = number(t, &[1])?;
        let nanos = number(t, &[2]).unwrap_or(0);
        (secs > 0).then(|| {
            SystemTime::UNIX_EPOCH + Duration::from_secs(secs) + Duration::from_nanos(nanos)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Protobuf for tests: `field(n, bytes)` and `int(n, value)`.
    fn varint(mut v: u64, out: &mut Vec<u8>) {
        while v >= 0x80 {
            out.push((v as u8) | 0x80);
            v >>= 7;
        }
        out.push(v as u8);
    }

    fn field(n: u64, bytes: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        varint(n << 3 | 2, &mut out);
        varint(bytes.len() as u64, &mut out);
        out.extend_from_slice(bytes);
        out
    }

    fn int(n: u64, v: u64) -> Vec<u8> {
        let mut out = Vec::new();
        varint(n << 3, &mut out);
        varint(v, &mut out);
        out
    }

    fn time(n: u64, secs: u64) -> Vec<u8> {
        field(n, &[int(1, secs), int(2, 500_000_000)].concat())
    }

    fn at(secs: u64) -> SystemTime {
        SystemTime::UNIX_EPOCH + Duration::from_secs(secs) + Duration::from_millis(500)
    }

    fn temp_home() -> PathBuf {
        let home = std::env::temp_dir().join(format!("agentz-agy-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(home.join("conversations")).unwrap();
        home
    }

    /// `conversation_summaries.db` as `agy` makes it, with what we read.
    /// `(id, title, preview, workspace URIs, parent, raw summary)`.
    type Row<'a> = (&'a str, &'a str, &'a str, &'a str, &'a str, Vec<u8>);

    fn write_summaries(home: &Path, rows: &[Row]) {
        let db = Connection::open(home.join("conversation_summaries.db")).unwrap();
        db.execute_batch(
            "CREATE TABLE conversation_summaries (conversation_id text, title text NOT NULL DEFAULT '',
             preview text NOT NULL DEFAULT '', step_count integer NOT NULL DEFAULT 0,
             workspace_uris text NOT NULL, parent_conversation_id text NOT NULL DEFAULT '',
             nesting_depth integer NOT NULL DEFAULT 0, raw_summary blob, PRIMARY KEY (conversation_id));",
        )
        .unwrap();
        for (id, title, preview, uris, parent, raw) in rows {
            db.execute(
                "INSERT INTO conversation_summaries (conversation_id, title, preview, workspace_uris,
                 parent_conversation_id, nesting_depth, raw_summary) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                rusqlite::params![id, title, preview, uris, parent, i64::from(!parent.is_empty()), raw],
            )
            .unwrap();
        }
    }

    fn write_steps(home: &Path, id: &str, steps: &[(i64, Vec<u8>, Vec<u8>)]) {
        let db = Connection::open(home.join("conversations").join(format!("{id}.db"))).unwrap();
        db.execute_batch(
            "CREATE TABLE steps (idx integer, step_type integer NOT NULL DEFAULT 0,
             metadata blob, step_payload blob, PRIMARY KEY (idx));",
        )
        .unwrap();
        for (i, (kind, metadata, payload)) in steps.iter().enumerate() {
            db.execute(
                "INSERT INTO steps (idx, step_type, metadata, step_payload) VALUES (?1, ?2, ?3, ?4)",
                rusqlite::params![i as i64, kind, metadata, payload],
            )
            .unwrap();
        }
    }

    fn user(text: &str, secs: u64) -> (i64, Vec<u8>, Vec<u8>) {
        (
            USER_INPUT,
            time(1, secs),
            field(19, &field(2, text.as_bytes())),
        )
    }

    fn answer(text: &str) -> (i64, Vec<u8>, Vec<u8>) {
        (RESPONSE, Vec::new(), field(20, &field(1, text.as_bytes())))
    }

    fn call(name: &str, args: &str) -> (i64, Vec<u8>, Vec<u8>) {
        let call = [
            field(1, b"call_1"),
            field(2, name.as_bytes()),
            field(3, args.as_bytes()),
        ]
        .concat();
        (132, field(4, &call), Vec::new())
    }

    #[test]
    fn lists_conversations_the_user_typed_in() {
        let home = temp_home();
        let raw = [
            time(3, 1_796_116_860),
            time(7, 1_796_115_459),
            field(
                9,
                &[field(1, b"file:///work/my%20app"), field(4, b"fix/x")].concat(),
            ),
            time(10, 1_796_116_771),
        ]
        .concat();
        write_summaries(
            &home,
            &[
                (
                    "a",
                    "Review Branch Commits",
                    "review it",
                    r#"["file:///work/my%20app"]"#,
                    "",
                    raw,
                ),
                // Only a first prompt yet.
                (
                    "b",
                    "",
                    "\n  fix the bug\nplease",
                    r#"["file:///work"]"#,
                    "",
                    vec![],
                ),
                // Empty, as `agy` makes one when it starts.
                ("c", "", "", r#"["file:///work"]"#, "", vec![]),
                // A sub-agent's.
                ("d", "Sub", "sub", r#"["file:///work"]"#, "a", vec![]),
            ],
        );
        write_steps(
            &home,
            "a",
            &[
                user("review it", 1_796_115_460),
                call("read_file", r#"{"Path":"/work/my app/main.go"}"#),
                answer("Looks fine."),
                user("run the tests", 1_796_116_771),
                call(
                    "run_command",
                    r#"{"CommandLine":"go test ./...","toolSummary":"Run the tests"}"#,
                ),
                call("command_status", r#"{"CommandId":"1"}"#),
            ],
        );

        let mut reader = Reader::default();
        let sessions = reader.sessions_in(&home);
        assert_eq!(
            sessions.iter().map(|s| s.id.as_str()).collect::<Vec<_>>(),
            ["a", "b"]
        );
        let a = &sessions[0];
        assert_eq!(a.agent, Agent::Antigravity);
        assert_eq!(a.title, "Review Branch Commits");
        assert_eq!(a.cwd, Path::new("/work/my app"));
        assert_eq!(a.branch.as_deref(), Some("fix/x"));
        assert_eq!(a.created, at(1_796_115_459));
        // From the steps, which are newer than the summary.
        assert_eq!(a.turn_started, Some(at(1_796_116_771)));
        assert_eq!(
            a.action.as_ref().map(|a| (a.kind, a.detail.as_str())),
            Some((action::ActionKind::Command, "Run the tests"))
        );
        assert_eq!(sessions[1].title, "fix the bug");
        assert_eq!(sessions[1].turn_started, None);

        // Its conversation, without the call that only waits.
        assert_eq!(
            conversation_in(&home.join("conversations/a.db")).unwrap(),
            [
                Entry::User("review it".into()),
                Entry::Tool(Action {
                    kind: action::ActionKind::Read,
                    detail: "main.go".into()
                }),
                Entry::Answer("Looks fine.".into()),
                Entry::User("run the tests".into()),
                Entry::Tool(Action {
                    kind: action::ActionKind::Command,
                    detail: "Run the tests".into()
                }),
            ]
        );
        assert_eq!(conversation_in(&home.join("conversations/b.db")), None);
        fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn steps_files_name_their_conversation() {
        let dir = Path::new("/h/conversations");
        assert_eq!(
            conversation_id(&dir.join("8b0d93c9.db"), dir).as_deref(),
            Some("8b0d93c9")
        );
        assert_eq!(conversation_id(&dir.join("8b0d93c9.db-wal"), dir), None);
        assert_eq!(conversation_id(Path::new("/h/other/x.db"), dir), None);

        let presence = Path::new("/h/presence");
        assert_eq!(
            presence_id(&presence.join("8b0d93c9.lock"), presence).as_deref(),
            Some("8b0d93c9")
        );
        assert_eq!(presence_id(&presence.join("8b0d93c9.db"), presence), None);
        assert_eq!(presence_id(Path::new("/h/other/x.lock"), presence), None);
    }

    #[test]
    fn reads_file_urls() {
        assert_eq!(
            file_path("file:///a/b%20c/%C3%A7"),
            Some(PathBuf::from("/a/b c/ç"))
        );
        assert_eq!(file_path("file://relative"), None);
        assert_eq!(file_path("https://x/y"), None);
    }

    #[test]
    fn incremental_scan_reads_only_changed_steps_and_refreshes_summary_metadata() {
        let home = temp_home();
        write_summaries(
            &home,
            &[
                ("a", "First", "hi", r#"["file:///work"]"#, "", vec![]),
                ("b", "Second", "hi", r#"["file:///work"]"#, "", vec![]),
            ],
        );
        write_steps(&home, "a", &[user("hi", 1_796_115_460)]);
        write_steps(&home, "b", &[user("hi", 1_796_115_460)]);
        let mut reader = Reader::default();
        assert_eq!(reader.sessions_in(&home).len(), 2);

        let a = home.join("conversations/a.db");
        let b = home.join("conversations/b.db");
        for path in [&a, &b] {
            fs::remove_file(path).unwrap();
        }
        let sessions = reader.read(&home, Some(&[wal(&a)]));
        assert_eq!(sessions[0].turn_started, None);
        assert_eq!(sessions[1].turn_started, Some(at(1_796_115_460)));

        let summary = home.join("conversation_summaries.db");
        let db = Connection::open(&summary).unwrap();
        db.execute(
            "UPDATE conversation_summaries SET title = 'Renamed' WHERE conversation_id = 'b'",
            [],
        )
        .unwrap();
        let sessions = reader.read(&home, Some(&[summary]));
        assert_eq!(sessions[1].title, "Renamed");
        assert_eq!(sessions[1].turn_started, None);
        fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn reading_closed_wal_db_does_not_create_sidecars_or_bump_updated() {
        let home = temp_home();
        write_summaries(
            &home,
            &[("a", "Title", "hi", r#"["file:///work"]"#, "", vec![])],
        );
        let steps_path = home.join("conversations/a.db");
        {
            let db = Connection::open(&steps_path).unwrap();
            db.execute_batch(
                "PRAGMA journal_mode = WAL;
                 CREATE TABLE steps (idx integer, step_type integer NOT NULL DEFAULT 0,
                  metadata blob, step_payload blob, PRIMARY KEY (idx));",
            )
            .unwrap();
            let (kind, metadata, payload) = user("hi", 1_796_115_460);
            db.execute(
                "INSERT INTO steps (idx, step_type, metadata, step_payload) VALUES (0, ?1, ?2, ?3)",
                rusqlite::params![kind, metadata, payload],
            )
            .unwrap();
        }
        // Cleanly closed WAL DB has no sidecar files.
        assert!(!wal(&steps_path).exists());
        assert!(!shm(&steps_path).exists());

        let db_mtime = SystemTime::now() - Duration::from_secs(3600);
        fs::File::options()
            .write(true)
            .open(&steps_path)
            .unwrap()
            .set_modified(db_mtime)
            .unwrap();
        let expected_mtime = fs::metadata(&steps_path).unwrap().modified().unwrap();

        let mut reader = Reader::default();
        let sessions = reader.sessions_in(&home);
        assert_eq!(sessions.len(), 1);
        assert_eq!(sessions[0].updated, expected_mtime);
        assert_eq!(sessions[0].turn_started, Some(at(1_796_115_460)));
        assert!(!wal(&steps_path).exists());
        assert!(!shm(&steps_path).exists());

        // A leftover 0-byte `-wal` with a newer mtime must not bump `updated`.
        let wal_path = wal(&steps_path);
        fs::write(&wal_path, b"").unwrap();
        let sessions = reader.sessions_in(&home);
        assert_eq!(sessions[0].updated, expected_mtime);

        // A non-empty `-wal` (active writes) must advance `updated`.
        fs::write(&wal_path, b"wal-data").unwrap();
        let wal_mtime = fs::metadata(&wal_path).unwrap().modified().unwrap();
        let sessions = reader.sessions_in(&home);
        assert_eq!(sessions[0].updated, wal_mtime);

        fs::remove_dir_all(home).unwrap();
    }
}
