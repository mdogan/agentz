//! Local SQLite store for usage statistics: active agent/shell/git time,
//! working spans, and feature/menu/git action counts, rolled up by local day.
//!
//! Default database location: `~/Library/Application Support/Agentz/stats.db`
//! (override with `AGENTZ_STATS_DB`). Opened in WAL mode with a busy timeout
//! so multiple windows and CLI helpers (`agentz msg`, `agentz statusline`) can
//! share it safely.
//!
//! Token usage is kept per event for the last [`SEAL_AFTER_DAYS`] days, so
//! recent transcripts can still be corrected (streamed updates, forks,
//! rewrites). Older days are sealed: only their daily totals
//! (`token_daily`) and a hash of each event key (`token_sealed`, so a later
//! copy of the event is never counted again) are kept.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs::{self, DirBuilder};
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use rusqlite::{Connection, OpenFlags, OptionalExtension, TransactionBehavior, params};

use crate::project;
use crate::sessions::{self, Agent};
use crate::tokens::{self, FileStamp, ParseState, ParsedTokenFile};

/// Env var overriding the usage stats SQLite file path.
pub const STATS_DB_ENV: &str = "AGENTZ_STATS_DB";

const SCHEMA_VERSION: i64 = 1;

/// Days of token usage kept per event before being sealed into daily totals.
pub const SEAL_AFTER_DAYS: u64 = 30;

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ActivityDelta {
    /// Local calendar date `YYYY-MM-DD`.
    pub day: String,
    pub kind: Agent,
    /// Working directory or canonical repo key (empty when global/unknown).
    #[uniffi(default)]
    pub project: String,
    /// Active working time in seconds (agent busy time or shell foreground job time).
    pub busy_secs: f64,
    /// Focused viewing time in seconds (single active pane while user is present).
    pub focused_secs: f64,
    /// Number of idle -> busy transitions.
    pub busy_spans: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct FeatureDelta {
    /// Local calendar date `YYYY-MM-DD`.
    pub day: String,
    /// Logical group: `menu`, `session`, `git`, `popup`, `mailbox`, `quick_terminal`.
    pub category: String,
    /// Trigger source: `menu`, `shortcut`, `palette`, `ui`, `hotkey`, `cli`, `app`.
    pub source: String,
    /// Stable action identifier containing no user data.
    pub name: String,
    /// Working directory or canonical repo key (empty when global/unknown).
    #[uniffi(default)]
    pub project: String,
    pub count: u64,
}

#[derive(Clone, Debug, Default, PartialEq, uniffi::Record)]
pub struct StatsBatch {
    #[uniffi(default)]
    pub activity: Vec<ActivityDelta>,
    #[uniffi(default)]
    pub features: Vec<FeatureDelta>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct DailyActivity {
    pub day: String,
    pub kind: Agent,
    pub busy_secs: f64,
    pub focused_secs: f64,
    pub busy_spans: u64,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct KindTotals {
    pub kind: Agent,
    pub busy_secs: f64,
    pub focused_secs: f64,
    pub busy_spans: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct FeatureSourceCount {
    pub source: String,
    pub count: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct FeatureStat {
    pub category: String,
    pub name: String,
    pub count: u64,
    pub sources: Vec<FeatureSourceCount>,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct DailyTokens {
    pub day: String,
    pub agent: Agent,
    /// Uncached (fresh) input tokens.
    pub input_tokens: u64,
    /// Cache-read / cached input tokens.
    pub cached_input_tokens: u64,
    /// Cache-creation input tokens (Claude; 0 for Codex).
    pub cache_write_tokens: u64,
    pub output_tokens: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct AgentTokenTotals {
    pub agent: Agent,
    pub input_tokens: u64,
    pub cached_input_tokens: u64,
    pub cache_write_tokens: u64,
    pub output_tokens: u64,
    pub event_count: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct ModelTokenTotals {
    pub agent: Agent,
    pub model: String,
    pub input_tokens: u64,
    pub cached_input_tokens: u64,
    pub cache_write_tokens: u64,
    pub output_tokens: u64,
    pub event_count: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, uniffi::Record)]
pub struct TokenSyncReport {
    pub files_scanned: u64,
    pub files_updated: u64,
    pub events_written: u64,
}

#[derive(Clone, Debug, Default, PartialEq, uniffi::Record)]
pub struct StatsSummary {
    pub daily_activity: Vec<DailyActivity>,
    pub kind_totals: Vec<KindTotals>,
    pub features: Vec<FeatureStat>,
    #[uniffi(default)]
    pub daily_tokens: Vec<DailyTokens>,
    #[uniffi(default)]
    pub agent_token_totals: Vec<AgentTokenTotals>,
    #[uniffi(default)]
    pub model_token_totals: Vec<ModelTokenTotals>,
    pub projects: Vec<String>,
    pub active_days: u64,
    pub first_day: Option<String>,
    pub last_day: Option<String>,
}

/// Default path: `$AGENTZ_STATS_DB` if set, otherwise
/// `~/Library/Application Support/Agentz/stats.db` on macOS.
pub fn default_db_path() -> Option<PathBuf> {
    if let Ok(path) = std::env::var(STATS_DB_ENV) {
        let trimmed = path.trim();
        if !trimmed.is_empty() {
            return Some(PathBuf::from(trimmed));
        }
    }
    Some(dirs::data_local_dir()?.join("Agentz").join("stats.db"))
}

fn kind_as_str(kind: Agent) -> &'static str {
    match kind {
        Agent::Claude => "claude",
        Agent::Codex => "codex",
        Agent::Antigravity => "antigravity",
        Agent::Shell => "shell",
        Agent::Git => "git",
    }
}

fn parse_kind(s: &str) -> Option<Agent> {
    match s {
        "claude" => Some(Agent::Claude),
        "codex" => Some(Agent::Codex),
        "antigravity" => Some(Agent::Antigravity),
        "shell" => Some(Agent::Shell),
        "git" => Some(Agent::Git),
        _ => None,
    }
}

fn kind_order(kind: Agent) -> u8 {
    match kind {
        Agent::Claude => 0,
        Agent::Codex => 1,
        Agent::Antigravity => 2,
        Agent::Shell => 3,
        Agent::Git => 4,
    }
}

fn sanitize_secs(secs: f64) -> f64 {
    if secs.is_finite() && secs > 0.0 {
        secs
    } else {
        0.0
    }
}

/// Canonicalizes a working directory into its repository key, cached in memory
/// so repeated flushes never re-spawn `git rev-parse`.
fn resolve_project(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    static CACHE: OnceLock<Mutex<HashMap<String, String>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Ok(map) = cache.lock()
        && let Some(hit) = map.get(trimmed)
    {
        return hit.clone();
    }
    let resolved = project::repo_key(Path::new(trimmed))
        .to_string_lossy()
        .into_owned();
    if let Ok(mut map) = cache.lock() {
        if map.len() > 2048 {
            map.clear();
        }
        map.insert(trimmed.to_string(), resolved.clone());
    }
    resolved
}

/// Converts a `SystemTime` to a local calendar date `YYYY-MM-DD` using `localtime_r`.
pub fn local_day(time: SystemTime) -> String {
    let secs = time
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as libc::time_t;
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    let ptr = unsafe { libc::localtime_r(&secs, &mut tm) };
    if ptr.is_null() {
        return "1970-01-01".to_string();
    }
    format!(
        "{:04}-{:02}-{:02}",
        tm.tm_year + 1900,
        tm.tm_mon + 1,
        tm.tm_mday
    )
}

/// Today's local calendar date as `YYYY-MM-DD`, using `localtime_r`.
pub fn local_today() -> String {
    local_day(SystemTime::now())
}

/// Converts a `SystemTime` to `YYYY-MM-DD` in a fixed UTC offset (for deterministic tests).
#[cfg(test)]
fn day_with_offset(time: SystemTime, offset_secs: i64) -> String {
    let secs = time
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
        + offset_secs;
    let days = secs.div_euclid(86_400);
    // Howard Hinnant's civil_from_days.
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + i64::from(m <= 2);
    format!("{year:04}-{m:02}-{d:02}")
}

fn open_rw(path: &Path) -> Result<Connection> {
    if let Some(parent) = path.parent()
        && !parent.exists()
    {
        DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(parent)
            .with_context(|| format!("creating stats directory {}", parent.display()))?;
    }
    let existed = path.exists();
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE
            | OpenFlags::SQLITE_OPEN_CREATE
            | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .with_context(|| format!("opening stats database {}", path.display()))?;
    if !existed {
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
        // Sealing frees many pages at once; incremental auto-vacuum lets it
        // give them back to the file system. It can be turned on only in a
        // new file, before WAL mode and the first table.
        conn.pragma_update(None, "auto_vacuum", "INCREMENTAL")?;
    }
    conn.busy_timeout(Duration::from_millis(2000))?;
    conn.pragma_update(None, "journal_mode", "WAL")?;
    conn.pragma_update(None, "synchronous", "NORMAL")?;
    init_schema(&conn)?;
    Ok(conn)
}

fn open_ro(path: &Path) -> Result<Connection> {
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .with_context(|| format!("opening stats database {}", path.display()))?;
    conn.busy_timeout(Duration::from_millis(2000))?;
    Ok(conn)
}

fn init_schema(conn: &Connection) -> Result<()> {
    let version: i64 = conn.pragma_query_value(None, "user_version", |row| row.get(0))?;
    if version >= SCHEMA_VERSION {
        return Ok(());
    }
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS feature_daily (
            day      TEXT NOT NULL,
            category TEXT NOT NULL,
            source   TEXT NOT NULL,
            name     TEXT NOT NULL,
            project  TEXT NOT NULL,
            count    INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (day, category, source, name, project)
        );
        CREATE INDEX IF NOT EXISTS idx_feature_daily_day ON feature_daily(day);
        CREATE INDEX IF NOT EXISTS idx_feature_daily_project ON feature_daily(project, day);

        CREATE TABLE IF NOT EXISTS activity_daily (
            day          TEXT NOT NULL,
            kind         TEXT NOT NULL,
            project      TEXT NOT NULL,
            busy_secs    REAL NOT NULL DEFAULT 0,
            focused_secs REAL NOT NULL DEFAULT 0,
            busy_spans   INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (day, kind, project)
        );
        CREATE INDEX IF NOT EXISTS idx_activity_daily_day ON activity_daily(day);
        CREATE INDEX IF NOT EXISTS idx_activity_daily_project ON activity_daily(project, day);

        -- One row per (token_files.id, event). A forked session copies its
        -- parent's events, so the same event_key can appear in several files.
        -- WITHOUT ROWID stores rows in key order, so the key needs no
        -- separate index, and file_id keeps the long path out of every row.
        CREATE TABLE IF NOT EXISTS token_events (
            file_id             INTEGER NOT NULL,
            event_key           TEXT NOT NULL,
            day                 TEXT NOT NULL,
            agent               TEXT NOT NULL,
            model               TEXT NOT NULL,
            project             TEXT NOT NULL,
            input_tokens        INTEGER NOT NULL DEFAULT 0,
            cached_input_tokens INTEGER NOT NULL DEFAULT 0,
            cache_write_tokens  INTEGER NOT NULL DEFAULT 0,
            output_tokens       INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (file_id, event_key)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS idx_token_events_key ON token_events(event_key);

        -- One row per event_key: its largest copy in token_events, kept up to
        -- date on every write so summaries read it without deduplicating.
        CREATE TABLE IF NOT EXISTS token_usage (
            event_key           TEXT PRIMARY KEY,
            day                 TEXT NOT NULL,
            agent               TEXT NOT NULL,
            model               TEXT NOT NULL,
            project             TEXT NOT NULL,
            input_tokens        INTEGER NOT NULL DEFAULT 0,
            cached_input_tokens INTEGER NOT NULL DEFAULT 0,
            cache_write_tokens  INTEGER NOT NULL DEFAULT 0,
            output_tokens       INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_token_usage_day ON token_usage(day);
        CREATE INDEX IF NOT EXISTS idx_token_usage_project ON token_usage(project, day);

        -- Token totals per day, agent, model and project: what summaries read.
        -- Kept in step with token_usage on every write, and after sealing the
        -- only record of days older than SEAL_AFTER_DAYS.
        CREATE TABLE IF NOT EXISTS token_daily (
            day                 TEXT NOT NULL,
            agent               TEXT NOT NULL,
            model               TEXT NOT NULL,
            project             TEXT NOT NULL,
            input_tokens        INTEGER NOT NULL DEFAULT 0,
            cached_input_tokens INTEGER NOT NULL DEFAULT 0,
            cache_write_tokens  INTEGER NOT NULL DEFAULT 0,
            output_tokens       INTEGER NOT NULL DEFAULT 0,
            event_count         INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (day, agent, model, project)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS idx_token_daily_project ON token_daily(project, day);

        -- 64-bit FNV-1a hashes of sealed event keys. Their tokens stay in
        -- token_daily; a later copy of the event (in a fork, or a file read
        -- again) is skipped. The hash is the rowid, so no extra index.
        CREATE TABLE IF NOT EXISTS token_sealed (
            key_hash INTEGER PRIMARY KEY
        );

        CREATE TABLE IF NOT EXISTS stats_meta (
            key   TEXT PRIMARY KEY,
            value TEXT NOT NULL
        ) WITHOUT ROWID;

        -- One row per transcript file, and per Antigravity conversation (as
        -- `agy:<conversation id>`, with no stamp or parse state), giving
        -- token_events a small id instead of the path. For files: the stamp
        -- seen at the last sync and where its parse stopped
        -- (tokens::ParseState), so the next sync reads only new lines.
        CREATE TABLE IF NOT EXISTS token_files (
            id            INTEGER PRIMARY KEY,
            source_path   TEXT NOT NULL UNIQUE,
            len           INTEGER NOT NULL,
            mtime_secs    INTEGER NOT NULL,
            mtime_nanos   INTEGER NOT NULL,
            parsed_offset INTEGER NOT NULL DEFAULT 0,
            parsed_lines  INTEGER NOT NULL DEFAULT 0,
            cwd           TEXT NOT NULL DEFAULT '',
            model         TEXT NOT NULL DEFAULT '',
            prev_input    INTEGER,
            prev_cached   INTEGER,
            prev_output   INTEGER,
            first_input   INTEGER,
            first_cached  INTEGER,
            first_output  INTEGER,
            first_limits  INTEGER,
            inode         INTEGER NOT NULL DEFAULT 0,
            head          BLOB NOT NULL DEFAULT x'',
            tail          BLOB NOT NULL DEFAULT x''
        );

        CREATE TABLE IF NOT EXISTS token_antigravity_seen (
            conversation_id TEXT PRIMARY KEY,
            last_input      INTEGER NOT NULL DEFAULT 0,
            last_output     INTEGER NOT NULL DEFAULT 0
        );",
    )?;
    conn.pragma_update(None, "user_version", SCHEMA_VERSION)?;
    Ok(())
}

/// Records a batch of activity and feature deltas in a single transaction.
pub fn record_batch(db_path: Option<&Path>, batch: &StatsBatch) -> Result<()> {
    // Filter and resolve repository keys BEFORE opening the transaction so
    // `git rev-parse` never runs while holding the SQLite write lock.
    let mut activity = Vec::with_capacity(batch.activity.len());
    for item in &batch.activity {
        let day = item.day.trim();
        if day.is_empty() {
            continue;
        }
        let busy = sanitize_secs(item.busy_secs);
        let focused = sanitize_secs(item.focused_secs);
        if busy == 0.0 && focused == 0.0 && item.busy_spans == 0 {
            continue;
        }
        let project = resolve_project(&item.project);
        activity.push((
            day,
            kind_as_str(item.kind),
            project,
            busy,
            focused,
            i64::try_from(item.busy_spans).unwrap_or(i64::MAX),
        ));
    }

    let mut features = Vec::with_capacity(batch.features.len());
    for item in &batch.features {
        let day = item.day.trim();
        let name = item.name.trim();
        if day.is_empty() || name.is_empty() || item.count == 0 {
            continue;
        }
        let project = resolve_project(&item.project);
        features.push((
            day,
            item.category.trim(),
            item.source.trim(),
            name,
            project,
            i64::try_from(item.count).unwrap_or(i64::MAX),
        ));
    }

    if activity.is_empty() && features.is_empty() {
        return Ok(());
    }
    let path = match db_path {
        Some(p) => p.to_path_buf(),
        None => default_db_path().context("could not find data directory for stats")?,
    };
    let mut conn = open_rw(&path)?;
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;

    {
        let mut stmt = tx.prepare_cached(
            "INSERT INTO activity_daily (day, kind, project, busy_secs, focused_secs, busy_spans)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(day, kind, project) DO UPDATE SET
                busy_secs = busy_secs + excluded.busy_secs,
                focused_secs = focused_secs + excluded.focused_secs,
                busy_spans = busy_spans + excluded.busy_spans",
        )?;
        for (day, kind, project, busy, focused, spans) in &activity {
            stmt.execute(params![day, kind, project, busy, focused, spans])?;
        }
    }

    {
        let mut stmt = tx.prepare_cached(
            "INSERT INTO feature_daily (day, category, source, name, project, count)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(day, category, source, name, project) DO UPDATE SET
                count = count + excluded.count",
        )?;
        for (day, category, source, name, project, count) in &features {
            stmt.execute(params![day, category, source, name, project, count])?;
        }
    }

    tx.commit()?;
    Ok(())
}

/// Best-effort helper for CLI subcommands (like `agentz msg`) to record a single
/// feature event without affecting callers on error.
pub fn record_cli_feature(category: &str, name: &str, project: Option<&Path>) {
    if std::env::var_os("AGENTZ_SMOKE_LOG").is_some() {
        return;
    }
    let batch = StatsBatch {
        activity: Vec::new(),
        features: vec![FeatureDelta {
            day: local_today(),
            category: category.to_string(),
            source: "cli".to_string(),
            name: name.to_string(),
            project: project
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default(),
            count: 1,
        }],
    };
    let _ = record_batch(None, &batch);
}

/// Scans all local Claude Code (`~/.claude/projects`) and Codex
/// (`~/.codex/sessions` and `~/.codex/archived_sessions`) transcripts and
/// updates token usage in SQLite. Unchanged files (matching size + mtime) are
/// skipped. Archiving moves a Codex file; its events keep their keys, so the
/// moved copy is not counted twice.
pub fn sync_tokens(db_path: Option<&Path>) -> Result<TokenSyncReport> {
    let claude_dir = sessions::claude_dir().map(|d| d.join("projects"));
    let codex_dirs: Vec<PathBuf> = sessions::codex_home()
        .map(|home| vec![home.join("sessions"), home.join("archived_sessions")])
        .unwrap_or_default();
    let codex_refs: Vec<&Path> = codex_dirs.iter().map(PathBuf::as_path).collect();
    sync_tokens_in(
        db_path,
        claude_dir.as_deref(),
        &codex_refs,
        &local_day,
        SystemTime::now(),
    )
}

fn sync_tokens_in(
    db_path: Option<&Path>,
    claude_projects: Option<&Path>,
    codex_dirs: &[&Path],
    day_fn: &impl Fn(SystemTime) -> String,
    now: SystemTime,
) -> Result<TokenSyncReport> {
    let path = match db_path {
        Some(p) => p.to_path_buf(),
        None => default_db_path().context("could not find data directory for stats")?,
    };

    // Read what earlier syncs saved before scanning, without any write lock:
    // unchanged files are skipped, changed ones continue where they stopped.
    let stored = read_token_files(&path);

    let mut candidates: Vec<(Agent, PathBuf)> = Vec::new();
    if let Some(dir) = claude_projects {
        for p in tokens::walk_jsonl(dir) {
            candidates.push((Agent::Claude, p));
        }
    }
    for dir in codex_dirs {
        for p in tokens::walk_jsonl(dir) {
            candidates.push((Agent::Codex, p));
        }
    }

    let on_disk: HashSet<String> = candidates
        .iter()
        .map(|(_, p)| p.to_string_lossy().into_owned())
        .collect();
    let mut report = TokenSyncReport {
        files_scanned: candidates.len() as u64,
        ..TokenSyncReport::default()
    };
    let mut conn: Option<Connection> = None;
    let mut chunk: Vec<ParsedForWrite> = Vec::new();

    for (agent, file_path) in candidates {
        let Some((stamp, mtime)) = tokens::file_stamp(&file_path) else {
            continue;
        };
        let prior = stored.get(file_path.to_string_lossy().as_ref());
        if prior.is_some_and(|p| p.stamp == stamp) {
            continue;
        }
        // Continue only after a pure append: same file (inode) and longer.
        // Any other change (a rewrite in place, a replaced file, a touch)
        // parses the file again from byte 0.
        let resume = prior
            .filter(|p| p.stamp.inode == stamp.inode && stamp.len > p.stamp.len)
            .map(|p| tokens::Resume {
                state: &p.state,
                head: &p.head,
                tail: &p.tail,
            });
        let fallback_day = day_fn(mtime);
        let parsed = match agent {
            Agent::Claude => {
                tokens::parse_claude_file(&file_path, stamp, resume, &fallback_day, day_fn)
            }
            Agent::Codex => {
                tokens::parse_codex_file(&file_path, stamp, resume, &fallback_day, day_fn)
            }
            _ => None,
        };
        let Some(parsed) = parsed else {
            continue;
        };
        let cwd_found = !parsed.reset
            && prior.is_some_and(|p| p.state.cwd.is_empty())
            && !parsed.state.cwd.is_empty();
        // Resolve the project key BEFORE opening any SQLite write transaction.
        let project = resolve_project(&parsed.state.cwd);
        chunk.push(ParsedForWrite {
            parsed,
            project,
            cwd_found,
        });
        if chunk.len() >= SYNC_CHUNK_FILES {
            write_token_chunk(&path, &mut conn, &chunk, &mut report)?;
            chunk.clear();
        }
    }
    if !chunk.is_empty() {
        write_token_chunk(&path, &mut conn, &chunk, &mut report)?;
    }

    // Seal days older than the window, at most once per day.
    let cutoff = day_fn(now - Duration::from_secs(SEAL_AFTER_DAYS * 86_400));
    if path.is_file() && read_meta(&path, SEALED_BEFORE_KEY).as_deref() < Some(cutoff.as_str()) {
        if conn.is_none() {
            conn = Some(open_rw(&path)?);
        }
        if let Some(conn) = conn.as_mut() {
            let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            seal_tokens_before(&tx, &cutoff)?;
            prune_token_files(&tx, &stored, &on_disk)?;
            tx.execute(
                "INSERT OR REPLACE INTO stats_meta (key, value) VALUES (?1, ?2)",
                params![SEALED_BEFORE_KEY, cutoff],
            )?;
            tx.commit()?;
            // Return the pages sealing freed (a no-op without auto-vacuum).
            // Each step frees one page, so step until it is done.
            let mut vacuum = conn.prepare("PRAGMA incremental_vacuum")?;
            let mut steps = vacuum.query([])?;
            while steps.next()?.is_some() {}
        }
    }
    Ok(report)
}

/// `stats_meta` key: days before this one are sealed.
const SEALED_BEFORE_KEY: &str = "token_sealed_before";

/// Moves days before `cutoff` out of the per-event tables: their totals stay
/// in `token_daily`, and their keys go to `token_sealed`.
fn seal_tokens_before(conn: &Connection, cutoff: &str) -> Result<()> {
    let keys: Vec<String> = {
        let mut stmt = conn.prepare("SELECT event_key FROM token_usage WHERE day < ?1")?;
        stmt.query_map(params![cutoff], |row| row.get(0))?
            .collect::<rusqlite::Result<_>>()?
    };
    let mut seal =
        conn.prepare_cached("INSERT OR IGNORE INTO token_sealed (key_hash) VALUES (?1)")?;
    let mut drop_events = conn.prepare_cached("DELETE FROM token_events WHERE event_key = ?1")?;
    for key in &keys {
        seal.execute(params![key_hash(key)])?;
        // Every copy goes, including a fork's copy with a later day.
        drop_events.execute(params![key])?;
    }
    conn.execute("DELETE FROM token_usage WHERE day < ?1", params![cutoff])?;
    Ok(())
}

/// Drops `token_files` rows that have no events left and whose file is gone
/// (deleted, or moved and read again under its new path), and Antigravity
/// conversation rows with no events left.
fn prune_token_files(
    conn: &Connection,
    stored: &HashMap<String, StoredTokenFile>,
    on_disk: &HashSet<String>,
) -> Result<()> {
    let mut prune = conn.prepare_cached(
        "DELETE FROM token_files WHERE source_path = ?1
           AND NOT EXISTS (SELECT 1 FROM token_events WHERE file_id = token_files.id)",
    )?;
    for path in stored.keys().filter(|p| !on_disk.contains(*p)) {
        prune.execute(params![path])?;
    }
    Ok(())
}

/// Hash of an event key stored in `token_sealed` (FNV-1a, fixed forever).
fn key_hash(key: &str) -> i64 {
    i64::from_ne_bytes(tokens::fnv1a64(key.as_bytes()).to_ne_bytes())
}

fn read_meta(path: &Path, key: &str) -> Option<String> {
    let conn = open_ro(path).ok()?;
    conn.query_row(
        "SELECT value FROM stats_meta WHERE key = ?1",
        params![key],
        |row| row.get(0),
    )
    .ok()
}

/// Files parsed and written per transaction, so the first backfill neither
/// holds the write lock for long nor keeps every parsed event in memory.
const SYNC_CHUNK_FILES: usize = 50;

struct ParsedForWrite {
    parsed: ParsedTokenFile,
    project: String,
    /// The file's working directory was found only in this parse, so rows
    /// written by earlier parses still have no project.
    cwd_found: bool,
}

/// Writes one chunk of parsed files in a single transaction, opening the
/// database on first use.
fn write_token_chunk(
    path: &Path,
    conn: &mut Option<Connection>,
    chunk: &[ParsedForWrite],
    report: &mut TokenSyncReport,
) -> Result<()> {
    if conn.is_none() {
        *conn = Some(open_rw(path)?);
    }
    let Some(conn) = conn.as_mut() else {
        return Ok(());
    };
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let mut touched = BTreeSet::new();
    {
        let mut file_keys =
            tx.prepare_cached("SELECT event_key FROM token_events WHERE file_id = ?1")?;
        let mut delete_events = tx.prepare_cached("DELETE FROM token_events WHERE file_id = ?1")?;
        let mut sealed = tx.prepare_cached("SELECT 1 FROM token_sealed WHERE key_hash = ?1")?;
        let mut set_project =
            tx.prepare_cached("UPDATE token_events SET project = ?2 WHERE file_id = ?1")?;
        // A message already stored from this file is replaced only by a
        // larger copy (a later streamed chunk of the same message).
        let mut upsert_event = tx.prepare_cached(
            "INSERT INTO token_events (
                file_id, event_key, day, agent, model, project,
                input_tokens, cached_input_tokens, cache_write_tokens, output_tokens
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
             ON CONFLICT(file_id, event_key) DO UPDATE SET
                day = excluded.day,
                agent = excluded.agent,
                model = excluded.model,
                project = excluded.project,
                input_tokens = excluded.input_tokens,
                cached_input_tokens = excluded.cached_input_tokens,
                cache_write_tokens = excluded.cache_write_tokens,
                output_tokens = excluded.output_tokens
             WHERE excluded.input_tokens + excluded.cached_input_tokens
                     + excluded.cache_write_tokens + excluded.output_tokens
                >= token_events.input_tokens + token_events.cached_input_tokens
                     + token_events.cache_write_tokens + token_events.output_tokens",
        )?;
        // Updates in place (never INSERT OR REPLACE), so the file keeps its id.
        let mut upsert_file = tx.prepare_cached(
            "INSERT INTO token_files (
                source_path, len, mtime_secs, mtime_nanos, parsed_offset, parsed_lines,
                cwd, model, prev_input, prev_cached, prev_output,
                first_input, first_cached, first_output, first_limits, inode, head, tail
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18)
             ON CONFLICT(source_path) DO UPDATE SET
                len = excluded.len,
                mtime_secs = excluded.mtime_secs,
                mtime_nanos = excluded.mtime_nanos,
                parsed_offset = excluded.parsed_offset,
                parsed_lines = excluded.parsed_lines,
                cwd = excluded.cwd,
                model = excluded.model,
                prev_input = excluded.prev_input,
                prev_cached = excluded.prev_cached,
                prev_output = excluded.prev_output,
                first_input = excluded.first_input,
                first_cached = excluded.first_cached,
                first_output = excluded.first_output,
                first_limits = excluded.first_limits,
                inode = excluded.inode,
                head = excluded.head,
                tail = excluded.tail
             RETURNING id",
        )?;

        for item in chunk {
            let parsed = &item.parsed;
            let state = &parsed.state;
            let prev = state.prev_total;
            let first = state.first_total;
            let file_id: i64 = upsert_file.query_row(
                params![
                    parsed.source_path,
                    to_i64(parsed.stamp.len),
                    parsed.stamp.mtime_secs,
                    i64::from(parsed.stamp.mtime_nanos),
                    to_i64(state.offset),
                    to_i64(state.lines),
                    state.cwd,
                    state.model,
                    prev.map(|p| to_i64(p.0)),
                    prev.map(|p| to_i64(p.1)),
                    prev.map(|p| to_i64(p.2)),
                    first.map(|p| to_i64(p.0)),
                    first.map(|p| to_i64(p.1)),
                    first.map(|p| to_i64(p.2)),
                    state
                        .first_limits
                        .map(|h| i64::from_ne_bytes(h.to_ne_bytes())),
                    i64::from_ne_bytes(parsed.stamp.inode.to_ne_bytes()),
                    parsed.head,
                    parsed.tail,
                ],
                |row| row.get(0),
            )?;
            if parsed.reset || item.cwd_found {
                let keys = file_keys.query_map(params![file_id], |row| row.get(0))?;
                for key in keys {
                    touched.insert(key?);
                }
            }
            if parsed.reset {
                delete_events.execute(params![file_id])?;
            } else if item.cwd_found {
                set_project.execute(params![file_id, item.project])?;
            }
            for ev in &parsed.events {
                // Already counted in a sealed day.
                if sealed.exists(params![key_hash(&ev.event_key)])? {
                    continue;
                }
                upsert_event.execute(params![
                    file_id,
                    ev.event_key,
                    ev.day,
                    kind_as_str(ev.agent),
                    ev.model,
                    item.project,
                    to_i64(ev.input_tokens),
                    to_i64(ev.cached_input_tokens),
                    to_i64(ev.cache_write_tokens),
                    to_i64(ev.output_tokens),
                ])?;
                touched.insert(ev.event_key.clone());
                report.events_written += 1;
            }
            report.files_updated += 1;
        }
    }
    refresh_token_usage(&tx, &touched)?;
    tx.commit()?;
    Ok(())
}

/// Recomputes `token_usage` for each event key: the largest copy of the event
/// across files, so a fork neither counts its
/// parent's messages twice nor loses them when the parent file is cut down.
/// Ties go to the earliest day (a copy with rewritten timestamps never moves
/// an event later), then to the file synced first. `token_daily` moves with
/// it: the old copy is taken out, the new one added.
fn refresh_token_usage(conn: &Connection, keys: &BTreeSet<String>) -> Result<()> {
    let mut current = conn.prepare_cached(
        "SELECT day, agent, model, project,
                input_tokens, cached_input_tokens, cache_write_tokens, output_tokens
         FROM token_usage WHERE event_key = ?1",
    )?;
    let mut delete = conn.prepare_cached("DELETE FROM token_usage WHERE event_key = ?1")?;
    let mut pick = conn.prepare_cached(
        "INSERT INTO token_usage (
            event_key, day, agent, model, project,
            input_tokens, cached_input_tokens, cache_write_tokens, output_tokens
         )
         SELECT event_key, day, agent, model, project,
                input_tokens, cached_input_tokens, cache_write_tokens, output_tokens
         FROM token_events
         WHERE event_key = ?1
         ORDER BY input_tokens + cached_input_tokens + cache_write_tokens + output_tokens DESC,
                  day ASC,
                  file_id ASC
         LIMIT 1",
    )?;
    let mut add_daily = conn.prepare_cached(
        "INSERT INTO token_daily (
            day, agent, model, project,
            input_tokens, cached_input_tokens, cache_write_tokens, output_tokens, event_count
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
         ON CONFLICT(day, agent, model, project) DO UPDATE SET
            input_tokens = input_tokens + excluded.input_tokens,
            cached_input_tokens = cached_input_tokens + excluded.cached_input_tokens,
            cache_write_tokens = cache_write_tokens + excluded.cache_write_tokens,
            output_tokens = output_tokens + excluded.output_tokens,
            event_count = event_count + excluded.event_count",
    )?;
    let mut drop_empty_daily = conn.prepare_cached(
        "DELETE FROM token_daily
         WHERE day = ?1 AND agent = ?2 AND model = ?3 AND project = ?4 AND event_count <= 0",
    )?;
    type Row = (String, String, String, String, i64, i64, i64, i64);
    let read = |row: &rusqlite::Row<'_>| -> rusqlite::Result<Row> {
        Ok((
            row.get(0)?,
            row.get(1)?,
            row.get(2)?,
            row.get(3)?,
            row.get(4)?,
            row.get(5)?,
            row.get(6)?,
            row.get(7)?,
        ))
    };
    for key in keys {
        if let Some((day, agent, model, project, i, c, w, o)) =
            current.query_row(params![key], read).optional()?
        {
            add_daily.execute(params![day, agent, model, project, -i, -c, -w, -o, -1])?;
            drop_empty_daily.execute(params![day, agent, model, project])?;
        }
        delete.execute(params![key])?;
        pick.execute(params![key])?;
        if let Some((day, agent, model, project, i, c, w, o)) =
            current.query_row(params![key], read).optional()?
        {
            add_daily.execute(params![day, agent, model, project, i, c, w, o, 1])?;
        }
    }
    Ok(())
}

/// What the last sync saved for one transcript.
struct StoredTokenFile {
    stamp: FileStamp,
    state: ParseState,
    head: Vec<u8>,
    tail: Vec<u8>,
}

fn read_token_files(path: &Path) -> HashMap<String, StoredTokenFile> {
    let mut map = HashMap::new();
    if !path.is_file() {
        return map;
    }
    let Ok(conn) = open_ro(path) else {
        return map;
    };
    let version: i64 = conn
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .unwrap_or(0);
    if version < SCHEMA_VERSION {
        return map;
    }
    let Ok(mut stmt) = conn.prepare(
        "SELECT source_path, len, mtime_secs, mtime_nanos, parsed_offset, parsed_lines,
                cwd, model, prev_input, prev_cached, prev_output,
                first_input, first_cached, first_output, first_limits, inode, head, tail
         FROM token_files",
    ) else {
        return map;
    };
    let Ok(rows) = stmt.query_map([], |row| {
        let triple = |i: usize| -> rusqlite::Result<Option<(u64, u64, u64)>> {
            let parts: (Option<i64>, Option<i64>, Option<i64>) =
                (row.get(i)?, row.get(i + 1)?, row.get(i + 2)?);
            Ok(match parts {
                (Some(a), Some(b), Some(c)) => Some((to_u64(a), to_u64(b), to_u64(c))),
                _ => None,
            })
        };
        let prev_total = triple(8)?;
        let first_total = triple(11)?;
        Ok((
            row.get::<_, String>(0)?,
            StoredTokenFile {
                stamp: FileStamp {
                    len: to_u64(row.get(1)?),
                    mtime_secs: row.get(2)?,
                    mtime_nanos: u32::try_from(row.get::<_, i64>(3)?).unwrap_or(0),
                    inode: u64::from_ne_bytes(row.get::<_, i64>(15)?.to_ne_bytes()),
                },
                state: ParseState {
                    offset: to_u64(row.get(4)?),
                    lines: to_u64(row.get(5)?),
                    cwd: row.get(6)?,
                    model: row.get(7)?,
                    prev_total,
                    first_total,
                    first_limits: row
                        .get::<_, Option<i64>>(14)?
                        .map(|h| u64::from_ne_bytes(h.to_ne_bytes())),
                },
                head: row.get(16)?,
                tail: row.get(17)?,
            },
        ))
    }) else {
        return map;
    };
    for (path, stored) in rows.flatten() {
        map.insert(path, stored);
    }
    map
}

fn to_i64(v: u64) -> i64 {
    i64::try_from(v).unwrap_or(i64::MAX)
}

fn to_u64(v: i64) -> u64 {
    u64::try_from(v).unwrap_or(0)
}

/// Records cumulative Antigravity token deltas from `agentz statusline` when
/// `agy` reports non-zero `total_input_tokens` or `total_output_tokens`.
pub fn record_antigravity_tokens(
    db_path: Option<&Path>,
    conversation_id: &str,
    model: Option<&str>,
    cwd: Option<&str>,
    total_input: u64,
    total_output: u64,
) {
    if std::env::var_os("AGENTZ_SMOKE_LOG").is_some() && db_path.is_none() {
        return;
    }
    let _ = record_antigravity_tokens_on_day(
        db_path,
        conversation_id,
        model,
        cwd,
        total_input,
        total_output,
        &local_today(),
    );
}

fn record_antigravity_tokens_on_day(
    db_path: Option<&Path>,
    conversation_id: &str,
    model: Option<&str>,
    cwd: Option<&str>,
    total_input: u64,
    total_output: u64,
    day: &str,
) -> Result<()> {
    if conversation_id.trim().is_empty() || (total_input == 0 && total_output == 0) {
        return Ok(());
    }
    let path = match db_path {
        Some(p) => p.to_path_buf(),
        None => default_db_path().context("could not find data directory for stats")?,
    };
    // Most statusline runs repeat the totals already recorded. Check that
    // read-only first, so those runs neither start `git rev-parse` (to find
    // the project) nor take the write lock.
    if let Some((seen_in, seen_out)) = read_antigravity_seen(&path, conversation_id)
        && total_input <= seen_in
        && total_output <= seen_out
    {
        return Ok(());
    }
    let project = cwd.map(resolve_project).unwrap_or_default();
    let model_name = model
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("unknown");

    let mut conn = open_rw(&path)?;
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let prev: Option<(u64, u64)> = tx
        .query_row(
            "SELECT last_input, last_output FROM token_antigravity_seen WHERE conversation_id = ?1",
            params![conversation_id],
            |row| {
                Ok((
                    u64::try_from(row.get::<_, i64>(0)?).unwrap_or(0),
                    u64::try_from(row.get::<_, i64>(1)?).unwrap_or(0),
                ))
            },
        )
        .optional()?;

    let (prev_in, prev_out) = prev.unwrap_or((0, 0));
    // Independent monotonic high-water marks so out-of-order lower snapshots
    // (e.g. 100 -> 80 -> 110) never reset the baseline or over-count.
    let new_in = total_input.max(prev_in);
    let new_out = total_output.max(prev_out);
    let delta_in = new_in - prev_in;
    let delta_out = new_out - prev_out;

    if delta_in == 0 && delta_out == 0 {
        return Ok(());
    }

    tx.execute(
        "INSERT OR REPLACE INTO token_antigravity_seen (conversation_id, last_input, last_output)
         VALUES (?1, ?2, ?3)",
        params![
            conversation_id,
            i64::try_from(new_in).unwrap_or(i64::MAX),
            i64::try_from(new_out).unwrap_or(i64::MAX),
        ],
    )?;

    let event_key = format!("agy:{conversation_id}:{day}:{model_name}");
    let file_id: i64 = tx.query_row(
        "INSERT INTO token_files (source_path, len, mtime_secs, mtime_nanos)
         VALUES (?1, 0, 0, 0)
         ON CONFLICT(source_path) DO UPDATE SET len = 0
         RETURNING id",
        params![format!("agy:{conversation_id}")],
        |row| row.get(0),
    )?;
    tx.execute(
        "INSERT INTO token_events (
            file_id, event_key, day, agent, model, project,
            input_tokens, cached_input_tokens, cache_write_tokens, output_tokens
         ) VALUES (?1, ?2, ?3, 'antigravity', ?4, ?5, ?6, 0, 0, ?7)
         ON CONFLICT(file_id, event_key) DO UPDATE SET
            input_tokens = input_tokens + excluded.input_tokens,
            output_tokens = output_tokens + excluded.output_tokens,
            project = CASE WHEN excluded.project != '' THEN excluded.project ELSE token_events.project END",
        params![
            file_id,
            event_key,
            day,
            model_name,
            project,
            i64::try_from(delta_in).unwrap_or(i64::MAX),
            i64::try_from(delta_out).unwrap_or(i64::MAX),
        ],
    )?;
    refresh_token_usage(&tx, &BTreeSet::from([event_key]))?;

    tx.commit()?;
    Ok(())
}

/// The totals last recorded for an Antigravity conversation, or `None` when
/// there are none or they can't be read (the caller then takes the write path).
fn read_antigravity_seen(path: &Path, conversation_id: &str) -> Option<(u64, u64)> {
    if !path.is_file() {
        return None;
    }
    let conn = open_ro(path).ok()?;
    conn.query_row(
        "SELECT last_input, last_output FROM token_antigravity_seen WHERE conversation_id = ?1",
        params![conversation_id],
        |row| Ok((to_u64(row.get(0)?), to_u64(row.get(1)?))),
    )
    .ok()
}

/// Aggregates recorded usage stats for an optional local date window and
/// optional project filter.
pub fn summary(
    db_path: Option<&Path>,
    from_day: Option<&str>,
    to_day: Option<&str>,
    project: Option<&str>,
) -> Result<StatsSummary> {
    let path = match db_path {
        Some(p) => p.to_path_buf(),
        None => match default_db_path() {
            Some(p) => p,
            None => return Ok(StatsSummary::default()),
        },
    };
    if !path.is_file() {
        return Ok(StatsSummary::default());
    }
    let conn = open_ro(&path)?;
    // Database might exist from an external touch without tables yet.
    let version: i64 = conn
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .unwrap_or(0);
    if version < SCHEMA_VERSION {
        return Ok(StatsSummary::default());
    }

    let from = from_day.map(str::trim).filter(|s| !s.is_empty());
    let to = to_day.map(str::trim).filter(|s| !s.is_empty());
    let proj = project.map(resolve_project).filter(|s| !s.is_empty());

    // 1. Distinct non-empty projects across all tables (ignoring project filter
    // so the UI dropdown always lets the user switch projects).
    let mut projects_set = BTreeSet::new();
    {
        let mut stmt = conn.prepare(
            "SELECT DISTINCT project FROM activity_daily WHERE project != ''
             UNION
             SELECT DISTINCT project FROM feature_daily WHERE project != ''
             UNION
             SELECT DISTINCT project FROM token_daily WHERE project != ''",
        )?;
        let rows = stmt.query_map([], |row| row.get::<_, String>(0))?;
        for r in rows {
            projects_set.insert(r?);
        }
    }

    // 2. Daily activity grouped by (day, kind).
    let mut daily_activity = Vec::new();
    let mut kind_map: HashMap<Agent, (f64, f64, u64)> = HashMap::new();
    let mut active_day_set = BTreeSet::new();
    {
        let mut stmt = conn.prepare(
            "SELECT day, kind, SUM(busy_secs), SUM(focused_secs), SUM(busy_spans)
             FROM activity_daily
             WHERE (?1 IS NULL OR day >= ?1)
               AND (?2 IS NULL OR day <= ?2)
               AND (?3 IS NULL OR project = ?3)
             GROUP BY day, kind
             ORDER BY day ASC, kind ASC",
        )?;
        let rows = stmt.query_map(params![from, to, proj.as_deref()], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, f64>(2)?,
                row.get::<_, f64>(3)?,
                row.get::<_, i64>(4)?,
            ))
        })?;
        for r in rows {
            let (day, kind_str, busy_secs, focused_secs, busy_spans_raw) = r?;
            let Some(kind) = parse_kind(&kind_str) else {
                continue;
            };
            let busy_spans = u64::try_from(busy_spans_raw).unwrap_or(0);
            if busy_secs > 0.0 || focused_secs > 0.0 || busy_spans > 0 {
                active_day_set.insert(day.clone());
            }
            let entry = kind_map.entry(kind).or_insert((0.0, 0.0, 0));
            entry.0 += busy_secs;
            entry.1 += focused_secs;
            entry.2 = entry.2.saturating_add(busy_spans);
            daily_activity.push(DailyActivity {
                day,
                kind,
                busy_secs,
                focused_secs,
                busy_spans,
            });
        }
    }

    let mut kind_totals: Vec<KindTotals> = kind_map
        .into_iter()
        .map(|(kind, (busy_secs, focused_secs, busy_spans))| KindTotals {
            kind,
            busy_secs,
            focused_secs,
            busy_spans,
        })
        .collect();
    kind_totals.sort_by_key(|t| kind_order(t.kind));

    // 3. Features grouped by (category, name, source).
    let mut feature_map: BTreeMap<(String, String), BTreeMap<String, u64>> = BTreeMap::new();
    {
        let mut stmt = conn.prepare(
            "SELECT day, category, name, source, SUM(count)
             FROM feature_daily
             WHERE (?1 IS NULL OR day >= ?1)
               AND (?2 IS NULL OR day <= ?2)
               AND (?3 IS NULL OR project = ?3)
             GROUP BY day, category, name, source",
        )?;
        let rows = stmt.query_map(params![from, to, proj.as_deref()], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, String>(3)?,
                row.get::<_, i64>(4)?,
            ))
        })?;
        for r in rows {
            let (day, category, name, source, count_raw) = r?;
            let count = u64::try_from(count_raw).unwrap_or(0);
            if count == 0 {
                continue;
            }
            active_day_set.insert(day);
            let sources = feature_map.entry((category, name)).or_default();
            *sources.entry(source).or_insert(0) += count;
        }
    }

    let mut features: Vec<FeatureStat> = feature_map
        .into_iter()
        .map(|((category, name), sources_map)| {
            let mut sources: Vec<FeatureSourceCount> = sources_map
                .into_iter()
                .map(|(source, count)| FeatureSourceCount { source, count })
                .collect();
            sources.sort_by(|a, b| b.count.cmp(&a.count).then_with(|| a.source.cmp(&b.source)));
            let count = sources.iter().map(|s| s.count).sum();
            FeatureStat {
                category,
                name,
                count,
                sources,
            }
        })
        .collect();
    features.sort_by(|a, b| {
        b.count
            .cmp(&a.count)
            .then_with(|| a.category.cmp(&b.category))
            .then_with(|| a.name.cmp(&b.name))
    });

    // 4. Token usage, read in one pass from `token_usage` (already
    // deduplicated across forked files at write time) and folded per day,
    // agent, and model.
    type Sums = [u64; 4];
    fn add(into: &mut Sums, t: Sums) {
        for (a, b) in into.iter_mut().zip(t) {
            *a = a.saturating_add(b);
        }
    }
    let mut daily_map: BTreeMap<(String, String), (Agent, Sums)> = BTreeMap::new();
    let mut agent_map: HashMap<Agent, (Sums, u64)> = HashMap::new();
    let mut model_map: HashMap<(Agent, String), (Sums, u64)> = HashMap::new();
    {
        let mut stmt = conn.prepare(
            "SELECT day, agent, model, SUM(input_tokens), SUM(cached_input_tokens),
                    SUM(cache_write_tokens), SUM(output_tokens), SUM(event_count)
             FROM token_daily
             WHERE (?1 IS NULL OR day >= ?1)
               AND (?2 IS NULL OR day <= ?2)
               AND (?3 IS NULL OR project = ?3)
             GROUP BY day, agent, model",
        )?;
        let rows = stmt.query_map(params![from, to, proj.as_deref()], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                [
                    to_u64(row.get(3)?),
                    to_u64(row.get(4)?),
                    to_u64(row.get(5)?),
                    to_u64(row.get(6)?),
                ],
                to_u64(row.get(7)?),
            ))
        })?;
        for r in rows {
            let (day, agent_str, model, sums, count) = r?;
            let Some(agent) = parse_kind(&agent_str) else {
                continue;
            };
            add(
                &mut daily_map
                    .entry((day, agent_str))
                    .or_insert((agent, [0; 4]))
                    .1,
                sums,
            );
            let a = agent_map.entry(agent).or_default();
            add(&mut a.0, sums);
            a.1 = a.1.saturating_add(count);
            let m = model_map.entry((agent, model)).or_default();
            add(&mut m.0, sums);
            m.1 = m.1.saturating_add(count);
        }
    }

    // Ordered by day, then agent name.
    let daily_tokens: Vec<DailyTokens> = daily_map
        .into_iter()
        .map(|((day, _), (agent, [inp, cached, cw, out]))| DailyTokens {
            day,
            agent,
            input_tokens: inp,
            cached_input_tokens: cached,
            cache_write_tokens: cw,
            output_tokens: out,
        })
        .collect();

    let mut agent_token_totals: Vec<AgentTokenTotals> = agent_map
        .into_iter()
        .map(
            |(agent, ([inp, cached, cw, out], count))| AgentTokenTotals {
                agent,
                input_tokens: inp,
                cached_input_tokens: cached,
                cache_write_tokens: cw,
                output_tokens: out,
                event_count: count,
            },
        )
        .collect();
    agent_token_totals.sort_by_key(|t| kind_order(t.agent));

    let mut model_token_totals: Vec<ModelTokenTotals> = model_map
        .into_iter()
        .map(
            |((agent, model), ([inp, cached, cw, out], count))| ModelTokenTotals {
                agent,
                model,
                input_tokens: inp,
                cached_input_tokens: cached,
                cache_write_tokens: cw,
                output_tokens: out,
                event_count: count,
            },
        )
        .collect();
    model_token_totals.sort_by(|a, b| {
        let total_a =
            a.input_tokens + a.cached_input_tokens + a.cache_write_tokens + a.output_tokens;
        let total_b =
            b.input_tokens + b.cached_input_tokens + b.cache_write_tokens + b.output_tokens;
        total_b
            .cmp(&total_a)
            .then_with(|| kind_order(a.agent).cmp(&kind_order(b.agent)))
            .then_with(|| a.model.cmp(&b.model))
    });

    let first_day = active_day_set.iter().next().cloned();
    let last_day = active_day_set.iter().next_back().cloned();

    Ok(StatsSummary {
        daily_activity,
        kind_totals,
        features,
        daily_tokens,
        agent_token_totals,
        model_token_totals,
        projects: projects_set.into_iter().collect(),
        active_days: active_day_set.len() as u64,
        first_day,
        last_day,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_db() -> PathBuf {
        std::env::temp_dir()
            .join(format!("agentz-stats-{}", uuid::Uuid::new_v4()))
            .join("stats.db")
    }

    #[test]
    fn missing_database_returns_empty_summary_without_creating_file() {
        let db = temp_db();
        let res = summary(Some(&db), None, None, None).unwrap();
        assert_eq!(res, StatsSummary::default());
        assert!(!db.exists());
    }

    #[test]
    fn accumulates_activity_and_features_across_batches_and_filters() {
        let db = temp_db();
        let batch1 = StatsBatch {
            activity: vec![
                ActivityDelta {
                    day: "2026-12-14".into(),
                    kind: Agent::Claude,
                    project: "/work/repo-a".into(),
                    busy_secs: 120.5,
                    focused_secs: 60.0,
                    busy_spans: 2,
                },
                ActivityDelta {
                    day: "2026-12-15".into(),
                    kind: Agent::Codex,
                    project: "/work/repo-b".into(),
                    busy_secs: 300.0,
                    focused_secs: 90.0,
                    busy_spans: 4,
                },
            ],
            features: vec![
                FeatureDelta {
                    day: "2026-12-14".into(),
                    category: "menu".into(),
                    source: "shortcut".into(),
                    name: "split_right".into(),
                    project: "/work/repo-a".into(),
                    count: 3,
                },
                FeatureDelta {
                    day: "2026-12-15".into(),
                    category: "menu".into(),
                    source: "palette".into(),
                    name: "split_right".into(),
                    project: "/work/repo-b".into(),
                    count: 2,
                },
                FeatureDelta {
                    day: "2026-12-15".into(),
                    category: "git".into(),
                    source: "ui".into(),
                    name: "commit".into(),
                    project: "/work/repo-b".into(),
                    count: 1,
                },
            ],
        };
        record_batch(Some(&db), &batch1).unwrap();

        // Second batch adds onto the same (day, kind, project) and feature rows.
        let batch2 = StatsBatch {
            activity: vec![ActivityDelta {
                day: "2026-12-14".into(),
                kind: Agent::Claude,
                project: "/work/repo-a".into(),
                busy_secs: 29.5,
                focused_secs: 15.0,
                busy_spans: 1,
            }],
            features: vec![FeatureDelta {
                day: "2026-12-14".into(),
                category: "menu".into(),
                source: "shortcut".into(),
                name: "split_right".into(),
                project: "/work/repo-a".into(),
                count: 1,
            }],
        };
        record_batch(Some(&db), &batch2).unwrap();

        let all = summary(Some(&db), None, None, None).unwrap();
        assert_eq!(all.active_days, 2);
        assert_eq!(all.first_day.as_deref(), Some("2026-12-14"));
        assert_eq!(all.last_day.as_deref(), Some("2026-12-15"));
        assert_eq!(all.projects, ["/work/repo-a", "/work/repo-b"]);
        assert_eq!(all.kind_totals.len(), 2);
        assert_eq!(all.kind_totals[0].kind, Agent::Claude);
        assert!((all.kind_totals[0].busy_secs - 150.0).abs() < 1e-6);
        assert!((all.kind_totals[0].focused_secs - 75.0).abs() < 1e-6);
        assert_eq!(all.kind_totals[0].busy_spans, 3);
        assert_eq!(all.kind_totals[1].kind, Agent::Codex);
        assert!((all.kind_totals[1].busy_secs - 300.0).abs() < 1e-6);

        assert_eq!(all.features.len(), 2);
        assert_eq!(all.features[0].name, "split_right");
        assert_eq!(all.features[0].count, 6);
        assert_eq!(
            all.features[0].sources,
            vec![
                FeatureSourceCount {
                    source: "shortcut".into(),
                    count: 4,
                },
                FeatureSourceCount {
                    source: "palette".into(),
                    count: 2,
                },
            ]
        );

        // Date window filter
        let day2 = summary(Some(&db), Some("2026-12-15"), Some("2026-12-15"), None).unwrap();
        assert_eq!(day2.active_days, 1);
        assert_eq!(day2.kind_totals.len(), 1);
        assert_eq!(day2.kind_totals[0].kind, Agent::Codex);
        assert_eq!(day2.features[0].count, 2);

        // Project filter keeps projects list populated for UI switcher
        let repo_a = summary(Some(&db), None, None, Some("/work/repo-a")).unwrap();
        assert_eq!(repo_a.projects, ["/work/repo-a", "/work/repo-b"]);
        assert_eq!(repo_a.kind_totals.len(), 1);
        assert_eq!(repo_a.kind_totals[0].kind, Agent::Claude);
        assert_eq!(repo_a.features.len(), 1);
        assert_eq!(repo_a.features[0].count, 4);

        fs::remove_dir_all(db.parent().unwrap()).unwrap();
    }

    #[test]
    fn ignores_invalid_or_empty_deltas() {
        let db = temp_db();
        let batch = StatsBatch {
            activity: vec![
                ActivityDelta {
                    day: "".into(),
                    kind: Agent::Claude,
                    project: "".into(),
                    busy_secs: 10.0,
                    focused_secs: 0.0,
                    busy_spans: 1,
                },
                ActivityDelta {
                    day: "2026-12-15".into(),
                    kind: Agent::Shell,
                    project: "".into(),
                    busy_secs: f64::NAN,
                    focused_secs: -5.0,
                    busy_spans: 0,
                },
            ],
            features: vec![
                FeatureDelta {
                    day: "2026-12-15".into(),
                    category: "menu".into(),
                    source: "menu".into(),
                    name: "".into(),
                    project: "".into(),
                    count: 1,
                },
                FeatureDelta {
                    day: "2026-12-15".into(),
                    category: "menu".into(),
                    source: "menu".into(),
                    name: "split_right".into(),
                    project: "".into(),
                    count: 0,
                },
            ],
        };
        record_batch(Some(&db), &batch).unwrap();
        assert!(!db.exists());
        let res = summary(Some(&db), None, None, None).unwrap();
        assert_eq!(res, StatsSummary::default());
    }

    #[test]
    fn local_today_formats_as_iso_date() {
        let today = local_today();
        assert_eq!(today.len(), 10);
        assert_eq!(&today[4..5], "-");
        assert_eq!(&today[7..8], "-");
    }

    /// A fixed "now" for token syncs, so sealing never depends on the real date.
    fn test_now() -> SystemTime {
        sessions::parse_time("2026-12-16T12:00:00Z").unwrap()
    }

    fn temp_dir(prefix: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("{prefix}-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn claude_token_sync_handles_streaming_replay_truncation_and_forks() {
        let root = temp_dir("agentz-tokens-claude");
        let db = root.join("stats.db");
        let proj = root.join("claude-projects").join("proj-a");
        fs::create_dir_all(&proj).unwrap();

        let parent = proj.join("parent.jsonl");
        // Includes streamed chunk update for msg_1, synthetic error (ignored),
        // and an incomplete trailing line without newline (skipped).
        fs::write(
            &parent,
            concat!(
                r#"{"type":"user","cwd":"/work/repo-a","timestamp":"2026-12-15T10:00:00Z","message":{"content":"hi"}}"#, "\n",
                r#"{"type":"assistant","timestamp":"2026-12-15T10:00:05Z","message":{"id":"msg_1","model":"claude-opus-4-6","usage":{"input_tokens":10,"cache_creation_input_tokens":100,"cache_read_input_tokens":500,"output_tokens":20}}}"#, "\n",
                r#"{"type":"assistant","timestamp":"2026-12-15T10:00:06Z","message":{"id":"msg_1","model":"claude-opus-4-6","usage":{"input_tokens":10,"cache_creation_input_tokens":100,"cache_read_input_tokens":500,"output_tokens":80}}}"#, "\n",
                r#"{"type":"assistant","isApiErrorMessage":true,"timestamp":"2026-12-15T10:01:00Z","message":{"id":"msg_err","model":"<synthetic>","usage":{"input_tokens":999,"output_tokens":999}}}"#, "\n",
                r#"{"type":"assistant","timestamp":"2026-12-15T10:02:00Z","message":{"id":"msg_half","model":"claude-opus-4-6","usage":{"input_tokens":50,"output_tokens":50"#,
            ),
        )
        .unwrap();

        let utc = |t: SystemTime| day_with_offset(t, 0);
        let r1 = sync_tokens_in(
            Some(&db),
            Some(&root.join("claude-projects")),
            &[],
            &utc,
            test_now(),
        )
        .unwrap();
        assert_eq!(r1.files_scanned, 1);
        assert_eq!(r1.files_updated, 1);

        let s1 = summary(Some(&db), None, None, None).unwrap();
        assert_eq!(s1.agent_token_totals.len(), 1);
        let c = &s1.agent_token_totals[0];
        assert_eq!(c.agent, Agent::Claude);
        assert_eq!(c.input_tokens, 10);
        assert_eq!(c.cache_write_tokens, 100);
        assert_eq!(c.cached_input_tokens, 500);
        assert_eq!(c.output_tokens, 80);
        assert_eq!(c.event_count, 1);
        assert_eq!(s1.projects, ["/work/repo-a"]);

        // Replay with unchanged file skips work and keeps totals identical.
        let r2 = sync_tokens_in(
            Some(&db),
            Some(&root.join("claude-projects")),
            &[],
            &utc,
            test_now(),
        )
        .unwrap();
        assert_eq!(r2.files_updated, 0);
        assert_eq!(summary(Some(&db), None, None, None).unwrap(), s1);

        // Fork copies msg_1 and adds msg_2: msg_1 must NOT be double-counted.
        let fork = proj.join("fork.jsonl");
        fs::write(
            &fork,
            concat!(
                r#"{"type":"user","cwd":"/work/repo-a","timestamp":"2026-12-15T10:00:00Z","message":{"content":"hi"}}"#, "\n",
                r#"{"type":"assistant","timestamp":"2026-12-15T10:00:06Z","message":{"id":"msg_1","model":"claude-opus-4-6","usage":{"input_tokens":10,"cache_creation_input_tokens":100,"cache_read_input_tokens":500,"output_tokens":80}}}"#, "\n",
                r#"{"type":"assistant","timestamp":"2026-12-15T11:00:00Z","message":{"id":"msg_2","model":"claude-sonnet-4-6","usage":{"input_tokens":5,"cache_creation_input_tokens":0,"cache_read_input_tokens":200,"output_tokens":40}}}"#, "\n",
            ),
        )
        .unwrap();
        let r3 = sync_tokens_in(
            Some(&db),
            Some(&root.join("claude-projects")),
            &[],
            &utc,
            test_now(),
        )
        .unwrap();
        assert_eq!(r3.files_updated, 1);

        let s3 = summary(Some(&db), None, None, None).unwrap();
        let c3 = &s3.agent_token_totals[0];
        assert_eq!(c3.input_tokens, 15);
        assert_eq!(c3.cache_write_tokens, 100);
        assert_eq!(c3.cached_input_tokens, 700);
        assert_eq!(c3.output_tokens, 120);
        assert_eq!(c3.event_count, 2);
        assert_eq!(s3.model_token_totals.len(), 2);

        // Truncating parent.jsonl FIRST must keep msg_1 because fork.jsonl still holds it.
        fs::write(
            &parent,
            concat!(
                r#"{"type":"user","cwd":"/work/repo-a","timestamp":"2026-12-15T10:00:00Z","message":{"content":"hi"}}"#, "\n",
            ),
        )
        .unwrap();
        let r_parent_trunc = sync_tokens_in(
            Some(&db),
            Some(&root.join("claude-projects")),
            &[],
            &utc,
            test_now(),
        )
        .unwrap();
        assert_eq!(r_parent_trunc.files_updated, 1);
        let s_after_parent_trunc = summary(Some(&db), None, None, None).unwrap();
        assert_eq!(s_after_parent_trunc.agent_token_totals[0].input_tokens, 15);
        assert_eq!(
            s_after_parent_trunc.agent_token_totals[0].output_tokens,
            120
        );
        assert_eq!(s_after_parent_trunc.agent_token_totals[0].event_count, 2);

        // Now truncating fork.jsonl removes both msg_1 and msg_2 cleanly.
        fs::write(
            &fork,
            concat!(
                r#"{"type":"user","cwd":"/work/repo-a","timestamp":"2026-12-15T10:00:00Z","message":{"content":"hi"}}"#, "\n",
            ),
        )
        .unwrap();
        let r4 = sync_tokens_in(
            Some(&db),
            Some(&root.join("claude-projects")),
            &[],
            &utc,
            test_now(),
        )
        .unwrap();
        assert_eq!(r4.files_updated, 1);
        let s4 = summary(Some(&db), None, None, None).unwrap();
        assert!(s4.agent_token_totals.is_empty());

        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn token_parsers_skip_invalid_utf8_lines_without_truncating() {
        let root = temp_dir("agentz-tokens-utf8");
        let db = root.join("stats.db");
        let claude_proj = root.join("claude").join("p");
        let codex_dir = root.join("codex");
        fs::create_dir_all(&claude_proj).unwrap();
        fs::create_dir_all(&codex_dir).unwrap();

        let mut claude_bytes = Vec::new();
        claude_bytes.extend_from_slice(
            br#"{"type":"user","cwd":"/work/u","timestamp":"2026-12-15T10:00:00Z","message":{"content":"hi"}}
{"type":"assistant","timestamp":"2026-12-15T10:00:01Z","message":{"id":"u1","model":"claude-opus-4-6","usage":{"input_tokens":10,"output_tokens":20}}}
"#,
        );
        claude_bytes.extend_from_slice(b"corrupt \xff\xfe utf8 line\n");
        claude_bytes.extend_from_slice(
            br#"{"type":"assistant","timestamp":"2026-12-15T10:00:02Z","message":{"id":"u2","model":"claude-opus-4-6","usage":{"input_tokens":30,"output_tokens":40}}}
"#,
        );
        fs::write(claude_proj.join("u.jsonl"), &claude_bytes).unwrap();

        let mut codex_bytes = Vec::new();
        codex_bytes.extend_from_slice(
            br#"{"type":"session_meta","payload":{"id":"cx","cwd":"/work/u"}}
{"type":"turn_context","payload":{"model":"gpt-5.4"}}
{"timestamp":"2026-12-15T10:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":0,"output_tokens":10},"last_token_usage":{"input_tokens":100,"cached_input_tokens":0,"output_tokens":10}}}}
"#,
        );
        codex_bytes.extend_from_slice(b"bad \xff\xfe utf8\n");
        codex_bytes.extend_from_slice(
            br#"{"timestamp":"2026-12-15T10:00:02Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":250,"cached_input_tokens":0,"output_tokens":35},"last_token_usage":{"input_tokens":150,"cached_input_tokens":0,"output_tokens":25}}}}
"#,
        );
        fs::write(codex_dir.join("rollout-u.jsonl"), &codex_bytes).unwrap();

        let utc = |t: SystemTime| day_with_offset(t, 0);
        sync_tokens_in(
            Some(&db),
            Some(&root.join("claude")),
            &[&codex_dir],
            &utc,
            test_now(),
        )
        .unwrap();
        let s = summary(Some(&db), None, None, None).unwrap();
        let by_agent: HashMap<_, _> = s.agent_token_totals.iter().map(|a| (a.agent, a)).collect();
        assert_eq!(by_agent[&Agent::Claude].input_tokens, 40);
        assert_eq!(by_agent[&Agent::Claude].output_tokens, 60);
        assert_eq!(by_agent[&Agent::Claude].event_count, 2);
        assert_eq!(by_agent[&Agent::Codex].input_tokens, 250);
        assert_eq!(by_agent[&Agent::Codex].output_tokens, 35);
        assert_eq!(by_agent[&Agent::Codex].event_count, 2);

        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn codex_token_sync_handles_cumulative_diffs_duplicates_models_forks_and_midnight() {
        let root = temp_dir("agentz-tokens-codex");
        let db = root.join("stats.db");
        let sessions = root
            .join("codex-sessions")
            .join("2026")
            .join("12")
            .join("15");
        fs::create_dir_all(&sessions).unwrap();

        // Using +03:00 offset: 20:59:59Z is 23:59:59 on Dec 15; 21:00:01Z is 00:00:01 on Dec 16.
        let tz_plus3 = |t: SystemTime| day_with_offset(t, 3 * 3600);

        let rollout = sessions.join("rollout-parent.jsonl");
        fs::write(
            &rollout,
            concat!(
                r#"{"type":"session_meta","payload":{"id":"c1","cwd":"/work/repo-b"}}"#, "\n",
                r#"{"type":"turn_context","payload":{"model":"gpt-5.4","effort":"high"}}"#, "\n",
                // Call 1 (Dec 15 local): raw_in=1000, cached=800 -> uncached=200, cached=800, out=50
                r#"{"timestamp":"2026-12-15T20:59:59Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50}}}}"#, "\n",
                // Duplicate cumulative event -> must be skipped
                r#"{"timestamp":"2026-12-15T20:59:59Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50}}}}"#, "\n",
                // Model switch mid-turn via thread_settings_applied
                r#"{"timestamp":"2026-12-15T21:00:00Z","type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"gpt-5.4-mini","reasoning_effort":"medium"}}}"#, "\n",
                // Call 2 (Dec 16 local): delta raw_in=600, cached=500 -> uncached=100, cached=500, out=30
                r#"{"timestamp":"2026-12-15T21:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1600,"cached_input_tokens":1300,"output_tokens":80},"last_token_usage":{"input_tokens":600,"cached_input_tokens":500,"output_tokens":30}}}}"#, "\n",
                // Null info (rate limits only) -> ignored
                r#"{"timestamp":"2026-12-15T21:00:02Z","type":"event_msg","payload":{"type":"token_count","info":null}}"#, "\n",
            ),
        )
        .unwrap();

        sync_tokens_in(
            Some(&db),
            None,
            &[&root.join("codex-sessions")],
            &tz_plus3,
            test_now(),
        )
        .unwrap();
        let s = summary(Some(&db), None, None, None).unwrap();

        assert_eq!(s.daily_tokens.len(), 2);
        assert_eq!(s.daily_tokens[0].day, "2026-12-15");
        assert_eq!(s.daily_tokens[0].input_tokens, 200);
        assert_eq!(s.daily_tokens[0].cached_input_tokens, 800);
        assert_eq!(s.daily_tokens[0].output_tokens, 50);

        assert_eq!(s.daily_tokens[1].day, "2026-12-16");
        assert_eq!(s.daily_tokens[1].input_tokens, 100);
        assert_eq!(s.daily_tokens[1].cached_input_tokens, 500);
        assert_eq!(s.daily_tokens[1].output_tokens, 30);

        // Both models tracked accurately.
        let by_model: HashMap<_, _> = s
            .model_token_totals
            .iter()
            .map(|m| (m.model.as_str(), m))
            .collect();
        assert_eq!(by_model["gpt-5.4"].input_tokens, 200);
        assert_eq!(by_model["gpt-5.4"].cached_input_tokens, 800);
        assert_eq!(by_model["gpt-5.4"].output_tokens, 50);
        assert_eq!(by_model["gpt-5.4-mini"].input_tokens, 100);
        assert_eq!(by_model["gpt-5.4-mini"].cached_input_tokens, 500);
        assert_eq!(by_model["gpt-5.4-mini"].output_tokens, 30);

        // Forked Codex rollout copying Call 1 and adding Call 3: Call 1 must not double-count.
        let fork = sessions.join("rollout-fork.jsonl");
        fs::write(
            &fork,
            concat!(
                r#"{"type":"session_meta","payload":{"id":"c2","cwd":"/work/repo-b"}}"#, "\n",
                r#"{"type":"turn_context","payload":{"model":"gpt-5.4"}}"#, "\n",
                r#"{"timestamp":"2026-12-15T20:59:59Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50}}}}"#, "\n",
                r#"{"timestamp":"2026-12-15T21:05:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1400,"cached_input_tokens":1100,"output_tokens":90},"last_token_usage":{"input_tokens":400,"cached_input_tokens":300,"output_tokens":40}}}}"#, "\n",
            ),
        )
        .unwrap();

        sync_tokens_in(
            Some(&db),
            None,
            &[&root.join("codex-sessions")],
            &tz_plus3,
            test_now(),
        )
        .unwrap();
        let s2 = summary(Some(&db), None, None, None).unwrap();
        let tot = &s2.agent_token_totals[0];
        // Call 1 (200/800/50) + Call 2 (100/500/30) + Call 3 (100/300/40)
        assert_eq!(tot.input_tokens, 400);
        assert_eq!(tot.cached_input_tokens, 1600);
        assert_eq!(tot.output_tokens, 120);
        assert_eq!(tot.event_count, 3);

        // Date filter works on token_events too.
        let dec16 = summary(Some(&db), Some("2026-12-16"), Some("2026-12-16"), None).unwrap();
        assert_eq!(dec16.agent_token_totals[0].output_tokens, 70);

        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn claude_token_sync_reads_only_new_lines_and_restarts_after_rewrite() {
        use std::io::Write;
        let root = temp_dir("agentz-tokens-incremental");
        let db = root.join("stats.db");
        let dir = root.join("claude").join("p");
        fs::create_dir_all(&dir).unwrap();
        let file = dir.join("s.jsonl");
        let utc = |t: SystemTime| day_with_offset(t, 0);
        let sync = || {
            sync_tokens_in(Some(&db), Some(&root.join("claude")), &[], &utc, test_now()).unwrap()
        };
        let append = |text: &str| {
            fs::OpenOptions::new()
                .append(true)
                .open(&file)
                .unwrap()
                .write_all(text.as_bytes())
                .unwrap();
        };
        let totals = || {
            let s = summary(Some(&db), None, None, None).unwrap();
            s.agent_token_totals
                .first()
                .map(|t| (t.input_tokens, t.output_tokens, t.event_count))
        };

        // No cwd yet; the first streamed chunk of m1.
        fs::write(
            &file,
            concat!(
                r#"{"type":"assistant","timestamp":"2026-12-15T10:00:01Z","message":{"id":"m1","model":"claude-opus-4-6","usage":{"input_tokens":10,"output_tokens":5}}}"#, "\n",
            ),
        )
        .unwrap();
        assert_eq!(sync().events_written, 1);
        assert_eq!(totals(), Some((10, 5, 1)));

        // Unchanged file: skipped.
        assert_eq!(sync().files_updated, 0);

        // Appended: a larger chunk of m1, the cwd, m2, and a half-written line.
        append(concat!(
            r#"{"type":"assistant","timestamp":"2026-12-15T10:00:02Z","message":{"id":"m1","model":"claude-opus-4-6","usage":{"input_tokens":10,"output_tokens":40}}}"#,
            "\n",
            r#"{"type":"user","cwd":"/work/incremental","timestamp":"2026-12-15T10:00:03Z","message":{"content":"next"}}"#,
            "\n",
            r#"{"type":"assistant","timestamp":"2026-12-15T10:00:04Z","message":{"id":"m2","model":"claude-opus-4-6","usage":{"input_tokens":20,"output_tokens":30}}}"#,
            "\n",
            r#"{"type":"assistant","timestamp":"2026-12-15T10:00:05Z","message":{"id":"m3","model":"claude-opus-4-6","usage":{"input_tokens":1"#,
        ));
        // Only the new lines are parsed: m1's larger chunk and m2.
        assert_eq!(sync().events_written, 2);
        assert_eq!(totals(), Some((30, 70, 2)));
        // The cwd found later also applies to the row written before it.
        let in_project = summary(Some(&db), None, None, Some("/work/incremental")).unwrap();
        assert_eq!(in_project.agent_token_totals[0].output_tokens, 70);

        // m3 completes; a smaller later chunk of m1 never replaces the larger one.
        append(concat!(
            r#","output_tokens":1}}}"#,
            "\n",
            r#"{"type":"assistant","timestamp":"2026-12-15T10:00:06Z","message":{"id":"m1","model":"claude-opus-4-6","usage":{"input_tokens":10,"output_tokens":7}}}"#,
            "\n",
        ));
        assert_eq!(sync().events_written, 2);
        assert_eq!(totals(), Some((31, 71, 3)));

        // Rewritten (longer, but different bytes at the old offset): starts over.
        let mut rewritten = String::from(concat!(
            r#"{"type":"assistant","timestamp":"2026-12-15T11:00:00Z","message":{"id":"m9","model":"claude-opus-4-6","usage":{"input_tokens":100,"output_tokens":200}}}"#,
            "\n",
        ));
        for _ in 0..20 {
            rewritten.push_str(r#"{"type":"user","message":{"content":"filler"}}"#);
            rewritten.push('\n');
        }
        fs::write(&file, rewritten).unwrap();
        sync();
        assert_eq!(totals(), Some((100, 200, 1)));

        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn codex_token_sync_keeps_running_totals_and_model_across_syncs() {
        use std::io::Write;
        let root = temp_dir("agentz-tokens-codex-incremental");
        let db = root.join("stats.db");
        let dir = root.join("codex");
        fs::create_dir_all(&dir).unwrap();
        let file = dir.join("rollout-x.jsonl");
        let utc = |t: SystemTime| day_with_offset(t, 0);
        let sync = || sync_tokens_in(Some(&db), None, &[&dir], &utc, test_now()).unwrap();
        let append = |text: &str| {
            fs::OpenOptions::new()
                .append(true)
                .open(&file)
                .unwrap()
                .write_all(text.as_bytes())
                .unwrap();
        };

        fs::write(
            &file,
            concat!(
                r#"{"type":"session_meta","payload":{"id":"cx","cwd":"/work/cx"}}"#, "\n",
                r#"{"type":"turn_context","payload":{"model":"gpt-5.4"}}"#, "\n",
                r#"{"timestamp":"2026-12-15T10:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50}}}}"#, "\n",
            ),
        )
        .unwrap();
        assert_eq!(sync().events_written, 1);

        // No last_token_usage here, so the delta must come from the running
        // total saved by the previous sync (1600-1000, 1300-800, 80-50).
        append(concat!(
            r#"{"timestamp":"2026-12-15T10:00:02Z","type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"gpt-5.4-mini"}}}"#,
            "\n",
            r#"{"timestamp":"2026-12-15T10:00:03Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1600,"cached_input_tokens":1300,"output_tokens":80}}}}"#,
            "\n",
        ));
        assert_eq!(sync().events_written, 1);

        // A repeated cumulative count in a later sync is still a duplicate.
        append(concat!(
            r#"{"timestamp":"2026-12-15T10:00:04Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1600,"cached_input_tokens":1300,"output_tokens":80}}}}"#,
            "\n",
        ));
        let r3 = sync();
        assert_eq!(r3.files_updated, 1);
        assert_eq!(r3.events_written, 0);

        let s = summary(Some(&db), None, None, None).unwrap();
        let by_model: HashMap<_, _> = s
            .model_token_totals
            .iter()
            .map(|m| (m.model.as_str(), m))
            .collect();
        assert_eq!(by_model["gpt-5.4"].input_tokens, 200);
        assert_eq!(by_model["gpt-5.4"].cached_input_tokens, 800);
        assert_eq!(by_model["gpt-5.4"].output_tokens, 50);
        assert_eq!(by_model["gpt-5.4-mini"].input_tokens, 100);
        assert_eq!(by_model["gpt-5.4-mini"].cached_input_tokens, 500);
        assert_eq!(by_model["gpt-5.4-mini"].output_tokens, 30);

        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn codex_forks_with_new_timestamps_and_archived_moves_count_once() {
        let root = temp_dir("agentz-tokens-codex-forks");
        let db = root.join("stats.db");
        let sessions = root.join("sessions").join("2026").join("12").join("15");
        let archived = root.join("archived_sessions");
        fs::create_dir_all(&sessions).unwrap();
        fs::create_dir_all(&archived).unwrap();
        let utc = |t: SystemTime| day_with_offset(t, 0);
        let sync = || {
            sync_tokens_in(
                Some(&db),
                None,
                &[&root.join("sessions"), &archived],
                &utc,
                test_now(),
            )
            .unwrap()
        };
        let output = || {
            let s = summary(Some(&db), None, None, None).unwrap();
            s.agent_token_totals.first().map(|t| {
                (
                    t.input_tokens,
                    t.cached_input_tokens,
                    t.output_tokens,
                    t.event_count,
                )
            })
        };

        // Parent: two calls. Totals 1000/800/50, then 1600/1300/80.
        let parent = sessions.join("rollout-parent.jsonl");
        fs::write(
            &parent,
            concat!(
                r#"{"type":"session_meta","payload":{"id":"p1","cwd":"/work/forks"}}"#, "\n",
                r#"{"type":"turn_context","payload":{"model":"gpt-5.4"}}"#, "\n",
                r#"{"timestamp":"2026-12-15T10:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50}}}}"#, "\n",
                r#"{"timestamp":"2026-12-15T10:00:02Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1600,"cached_input_tokens":1300,"output_tokens":80},"last_token_usage":{"input_tokens":600,"cached_input_tokens":500,"output_tokens":30}}}}"#, "\n",
            ),
        )
        .unwrap();
        sync();
        assert_eq!(output(), Some((300, 1300, 80, 2)));

        // Fork: copies both calls with NEW timestamps, then adds a third.
        fs::write(
            sessions.join("rollout-fork.jsonl"),
            concat!(
                r#"{"type":"session_meta","payload":{"id":"f1","forked_from_id":"p1","cwd":"/work/forks"}}"#, "\n",
                r#"{"type":"turn_context","payload":{"model":"gpt-5.4"}}"#, "\n",
                r#"{"timestamp":"2026-12-15T12:30:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50}}}}"#, "\n",
                r#"{"timestamp":"2026-12-15T12:30:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1600,"cached_input_tokens":1300,"output_tokens":80},"last_token_usage":{"input_tokens":600,"cached_input_tokens":500,"output_tokens":30}}}}"#, "\n",
                r#"{"timestamp":"2026-12-15T12:31:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2000,"cached_input_tokens":1500,"output_tokens":100},"last_token_usage":{"input_tokens":400,"cached_input_tokens":200,"output_tokens":20}}}}"#, "\n",
            ),
        )
        .unwrap();
        sync();
        // Only the third call is new: +200 fresh, +200 cached, +20 output.
        assert_eq!(output(), Some((500, 1500, 100, 3)));

        // Archiving moves the parent; its events are not counted again.
        fs::rename(&parent, archived.join("rollout-parent.jsonl")).unwrap();
        let r = sync();
        assert_eq!(r.files_updated, 1);
        assert_eq!(output(), Some((500, 1500, 100, 3)));

        // A fresh index that sees the parent only in archived_sessions still counts it.
        fs::remove_file(&db).unwrap();
        let _ = fs::remove_file(root.join("stats.db-wal"));
        let _ = fs::remove_file(root.join("stats.db-shm"));
        sync();
        assert_eq!(output(), Some((500, 1500, 100, 3)));

        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn sealing_keeps_old_totals_and_never_counts_sealed_events_again() {
        let root = temp_dir("agentz-tokens-seal");
        let db = root.join("stats.db");
        let dir = root.join("claude").join("p");
        fs::create_dir_all(&dir).unwrap();
        let a = dir.join("a.jsonl");
        let b = dir.join("b.jsonl");
        let utc = |t: SystemTime| day_with_offset(t, 0);
        let sync = |now: SystemTime| {
            sync_tokens_in(Some(&db), Some(&root.join("claude")), &[], &utc, now).unwrap()
        };
        let rows = |table: &str| -> i64 {
            Connection::open(&db)
                .unwrap()
                .query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))
                .unwrap()
        };
        let totals = || {
            let s = summary(Some(&db), None, None, None).unwrap();
            s.agent_token_totals
                .first()
                .map(|t| (t.input_tokens, t.output_tokens, t.event_count))
        };
        let early = sessions::parse_time("2026-10-02T12:00:00Z").unwrap();
        let day = Duration::from_secs(86_400);

        fs::write(
            &a,
            concat!(
                r#"{"type":"user","cwd":"/work/seal","timestamp":"2026-10-01T09:00:00Z","message":{"content":"hi"}}"#, "\n",
                r#"{"type":"assistant","timestamp":"2026-10-01T09:00:01Z","message":{"id":"m_old","model":"claude-opus-4-6","usage":{"input_tokens":10,"output_tokens":20}}}"#, "\n",
                r#"{"type":"assistant","timestamp":"2026-12-15T09:00:00Z","message":{"id":"m_new","model":"claude-opus-4-6","usage":{"input_tokens":1,"output_tokens":2}}}"#, "\n",
            ),
        )
        .unwrap();

        // Nothing is old yet on Oct 2.
        sync(early);
        assert_eq!(rows("token_sealed"), 0);
        let before = summary(Some(&db), None, None, None).unwrap();

        // On Dec 16, Oct 1 is sealed: same summary, fewer per-event rows.
        sync(test_now());
        assert_eq!(summary(Some(&db), None, None, None).unwrap(), before);
        assert_eq!(totals(), Some((11, 22, 2)));
        assert_eq!(rows("token_events"), 1);
        assert_eq!(rows("token_usage"), 1);
        assert_eq!(rows("token_sealed"), 1);
        let oct1 = summary(
            Some(&db),
            Some("2026-10-01"),
            Some("2026-10-01"),
            Some("/work/seal"),
        )
        .unwrap();
        assert_eq!(oct1.agent_token_totals[0].output_tokens, 20);

        // A fork copying the sealed message counts only its new one.
        fs::write(
            &b,
            concat!(
                r#"{"type":"user","cwd":"/work/seal","timestamp":"2026-12-15T10:00:00Z","message":{"content":"fork"}}"#, "\n",
                r#"{"type":"assistant","timestamp":"2026-10-01T09:00:01Z","message":{"id":"m_old","model":"claude-opus-4-6","usage":{"input_tokens":10,"output_tokens":20}}}"#, "\n",
                r#"{"type":"assistant","timestamp":"2026-12-15T10:00:01Z","message":{"id":"m_fork","model":"claude-opus-4-6","usage":{"input_tokens":100,"output_tokens":200}}}"#, "\n",
            ),
        )
        .unwrap();
        sync(test_now());
        assert_eq!(totals(), Some((111, 222, 3)));

        // Cutting a.jsonl down removes its recent message; the sealed day stays.
        fs::write(
            &a,
            concat!(
                r#"{"type":"user","cwd":"/work/seal","timestamp":"2026-10-01T09:00:00Z","message":{"content":"hi"}}"#, "\n",
            ),
        )
        .unwrap();
        sync(test_now());
        assert_eq!(totals(), Some((110, 220, 2)));

        // Once a.jsonl is gone and has no events left, the next seal drops its row.
        fs::remove_file(&a).unwrap();
        sync(test_now() + day);
        assert_eq!(rows("token_files"), 1);
        assert_eq!(totals(), Some((110, 220, 2)));

        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn codex_keys_keep_unrelated_sessions_apart_and_merge_unlinked_copies() {
        let root = temp_dir("agentz-tokens-codex-limits");
        let db = root.join("stats.db");
        let dir = root.join("codex");
        fs::create_dir_all(&dir).unwrap();
        let utc = |t: SystemTime| day_with_offset(t, 0);
        let line = |ts: &str, total: (u64, u64, u64), used: &str| {
            format!(
                r#"{{"timestamp":"{ts}","type":"event_msg","payload":{{"type":"token_count","info":{{"total_token_usage":{{"input_tokens":{},"cached_input_tokens":{},"output_tokens":{}}}}},"rate_limits":{{"primary":{{"used_percent":{used}}}}}}}}}"#,
                total.0, total.1, total.2
            ) + "\n"
        };
        let meta = |id: &str, source: &str| {
            format!(
                r#"{{"type":"session_meta","payload":{{"id":"{id}","source":{source},"cwd":"/work/limits"}}}}"#
            ) + "\n"
        };

        // Two unrelated sessions start with the same totals, at different
        // rate-limit readings: both calls count.
        fs::write(
            dir.join("rollout-a.jsonl"),
            meta("a", r#""cli""#) + &line("2026-12-15T10:00:00Z", (1000, 0, 50), "10.0"),
        )
        .unwrap();
        fs::write(
            dir.join("rollout-b.jsonl"),
            meta("b", r#""cli""#) + &line("2026-12-15T11:00:00Z", (1000, 0, 50), "12.0"),
        )
        .unwrap();
        // A review subagent copies session a's history (new timestamp, no
        // link field) and adds one call: only that call is new.
        fs::write(
            dir.join("rollout-review.jsonl"),
            meta("r", r#"{"subagent":"review"}"#)
                + &line("2026-12-15T10:05:00Z", (1000, 0, 50), "10.0")
                + &line("2026-12-15T10:06:00Z", (1500, 0, 80), "11.0"),
        )
        .unwrap();
        sync_tokens_in(Some(&db), None, &[&dir], &utc, test_now()).unwrap();

        let s = summary(Some(&db), None, None, None).unwrap();
        let t = &s.agent_token_totals[0];
        assert_eq!(
            (t.input_tokens, t.output_tokens, t.event_count),
            (2500, 130, 3)
        );

        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn equal_copies_count_on_the_earliest_day() {
        let root = temp_dir("agentz-tokens-earliest");
        let db = root.join("stats.db");
        let sessions = root.join("sessions");
        let archived = root.join("archived_sessions");
        fs::create_dir_all(&sessions).unwrap();
        fs::create_dir_all(&archived).unwrap();
        let utc = |t: SystemTime| day_with_offset(t, 0);
        // The parent (Dec 1) is archived; its fork (Dec 15) copies its call
        // with a new timestamp. sessions/ is read first, so the fork's copy
        // is written first, but the event belongs to Dec 1.
        fs::write(
            archived.join("rollout-parent.jsonl"),
            concat!(
                r#"{"type":"session_meta","payload":{"id":"p","cwd":"/work/e"}}"#, "\n",
                r#"{"timestamp":"2026-12-01T10:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":50}}}}"#, "\n",
            ),
        )
        .unwrap();
        fs::write(
            sessions.join("rollout-fork.jsonl"),
            concat!(
                r#"{"type":"session_meta","payload":{"id":"f","forked_from_id":"p","cwd":"/work/e"}}"#, "\n",
                r#"{"timestamp":"2026-12-15T09:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":50}}}}"#, "\n",
                r#"{"timestamp":"2026-12-15T09:01:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1200,"cached_input_tokens":0,"output_tokens":60}}}}"#, "\n",
            ),
        )
        .unwrap();
        sync_tokens_in(Some(&db), None, &[&sessions, &archived], &utc, test_now()).unwrap();

        let s = summary(Some(&db), None, None, None).unwrap();
        let days: Vec<_> = s
            .daily_tokens
            .iter()
            .map(|d| (d.day.as_str(), d.input_tokens, d.output_tokens))
            .collect();
        assert_eq!(
            days,
            vec![("2026-12-01", 1000, 50), ("2026-12-15", 200, 10)]
        );

        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn rewrites_that_keep_the_tail_are_parsed_again_from_the_start() {
        let root = temp_dir("agentz-tokens-rewrite");
        let db = root.join("stats.db");
        let dir = root.join("claude").join("p");
        fs::create_dir_all(&dir).unwrap();
        let file = dir.join("s.jsonl");
        let utc = |t: SystemTime| day_with_offset(t, 0);
        let sync = || {
            sync_tokens_in(Some(&db), Some(&root.join("claude")), &[], &utc, test_now()).unwrap()
        };
        let input = || {
            summary(Some(&db), None, None, None)
                .unwrap()
                .agent_token_totals[0]
                .input_tokens
        };
        let assistant = |id: &str, pad: char, input: u64| {
            // The usage sits after a 150-byte pad: outside the first 128
            // bytes of the file.
            format!(
                r#"{{"type":"assistant","pad":"{}","timestamp":"2026-12-15T09:00:00Z","message":{{"id":"{id}","model":"claude-opus-4-6","usage":{{"input_tokens":{input},"output_tokens":5}}}}}}"#,
                pad.to_string().repeat(150)
            ) + "\n"
        };
        // A last line longer than 128 bytes, so the saved tail is all its own.
        let last = format!(
            r#"{{"type":"user","cwd":"/work/rw","message":{{"content":"{}"}}}}"#,
            "z".repeat(200)
        ) + "\n";

        fs::write(&file, assistant("h1", 'a', 100) + &last).unwrap();
        sync();
        assert_eq!(input(), 100);

        // 1. Rewritten in place with the same length (same inode, same head
        //    and tail): the length did not grow, so it starts over.
        fs::write(&file, assistant("h1", 'a', 900) + &last).unwrap();
        fs::File::options()
            .write(true)
            .open(&file)
            .unwrap()
            .set_modified(test_now())
            .unwrap();
        assert_eq!(sync().events_written, 1);
        assert_eq!(input(), 900);

        // 2. Replaced by a new file that is longer and keeps head and tail:
        //    the inode changed, so it starts over.
        let replacement = dir.join("s.jsonl.tmp");
        fs::write(
            &replacement,
            assistant("h1", 'a', 300) + &last + &assistant("h2", 'a', 1),
        )
        .unwrap();
        fs::rename(&replacement, &file).unwrap();
        assert_eq!(sync().events_written, 2);
        assert_eq!(input(), 301);

        // 3. Rewritten in place, longer, same tail at the old end, but the
        //    first bytes changed: starts over.
        fs::write(
            &file,
            assistant("h1", 'b', 300) + &last + &assistant("h2", 'a', 1) + &assistant("h3", 'a', 2),
        )
        .unwrap();
        assert_eq!(sync().events_written, 3);
        assert_eq!(input(), 303);

        // A pure append still continues where the last parse stopped.
        use std::io::Write;
        fs::OpenOptions::new()
            .append(true)
            .open(&file)
            .unwrap()
            .write_all(assistant("h4", 'a', 4).as_bytes())
            .unwrap();
        assert_eq!(sync().events_written, 1);
        assert_eq!(input(), 307);

        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn antigravity_repeated_totals_do_not_open_the_database_for_writing() {
        use std::os::unix::fs::PermissionsExt;
        let root = temp_dir("agentz-tokens-agy-readonly");
        let db = root.join("stats.db");
        let record = |input, output| {
            record_antigravity_tokens_on_day(
                Some(&db),
                "conv-ro",
                Some("Gemini 4"),
                Some("/repo/ro"),
                input,
                output,
                "2026-12-15",
            )
        };
        record(1000, 200).unwrap();

        // With the database file read-only, any write attempt fails, so
        // these succeed only by returning after the read-only check.
        fs::set_permissions(&db, fs::Permissions::from_mode(0o400)).unwrap();
        record(1000, 200).unwrap();
        record(900, 150).unwrap();
        assert!(record(1100, 200).is_err());
        fs::set_permissions(&db, fs::Permissions::from_mode(0o600)).unwrap();

        let s = summary(Some(&db), None, None, None).unwrap();
        assert_eq!(s.agent_token_totals[0].input_tokens, 1000);
        assert_eq!(s.agent_token_totals[0].output_tokens, 200);

        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn antigravity_statusline_tokens_record_positive_deltas_across_days() {
        let root = temp_dir("agentz-tokens-agy");
        let db = root.join("stats.db");

        // Zero counts do nothing and don't create DB.
        record_antigravity_tokens_on_day(
            Some(&db),
            "conv-1",
            Some("Gemini 4"),
            Some("/repo/c"),
            0,
            0,
            "2026-12-15",
        )
        .unwrap();
        assert!(!db.exists());

        // First non-zero cumulative report.
        record_antigravity_tokens_on_day(
            Some(&db),
            "conv-1",
            Some("Gemini 4"),
            Some("/repo/c"),
            1000,
            200,
            "2026-12-15",
        )
        .unwrap();
        // Repeated identical statusline report -> no double count.
        record_antigravity_tokens_on_day(
            Some(&db),
            "conv-1",
            Some("Gemini 4"),
            Some("/repo/c"),
            1000,
            200,
            "2026-12-15",
        )
        .unwrap();
        // Out-of-order lower snapshot (1000 -> 800 -> 1100) must NOT reset baseline or over-count.
        record_antigravity_tokens_on_day(
            Some(&db),
            "conv-1",
            Some("Gemini 4"),
            Some("/repo/c"),
            800,
            150,
            "2026-12-15",
        )
        .unwrap();
        record_antigravity_tokens_on_day(
            Some(&db),
            "conv-1",
            Some("Gemini 4"),
            Some("/repo/c"),
            1100,
            220,
            "2026-12-15",
        )
        .unwrap();
        // Next day cumulative increase -> only delta goes to Dec 16.
        record_antigravity_tokens_on_day(
            Some(&db),
            "conv-1",
            Some("Gemini 4"),
            Some("/repo/c"),
            1500,
            350,
            "2026-12-16",
        )
        .unwrap();

        let s = summary(Some(&db), None, None, Some("/repo/c")).unwrap();
        assert_eq!(s.daily_tokens.len(), 2);
        assert_eq!(
            (
                s.daily_tokens[0].day.as_str(),
                s.daily_tokens[0].input_tokens,
                s.daily_tokens[0].output_tokens
            ),
            ("2026-12-15", 1100, 220)
        );
        assert_eq!(
            (
                s.daily_tokens[1].day.as_str(),
                s.daily_tokens[1].input_tokens,
                s.daily_tokens[1].output_tokens
            ),
            ("2026-12-16", 400, 130)
        );

        fs::remove_dir_all(root).unwrap();
    }
}
