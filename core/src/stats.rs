//! Local SQLite store for usage statistics: active agent/shell/git time,
//! working spans, and feature/menu/git action counts, rolled up by local day.
//!
//! Default database location: `~/Library/Application Support/Agentz/stats.db`
//! (override with `AGENTZ_STATS_DB`). Opened in WAL mode with a busy timeout
//! so multiple windows and CLI helpers (`agentz msg`, `agentz statusline`) can
//! share it safely.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs::{self, DirBuilder};
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use rusqlite::{Connection, OpenFlags, TransactionBehavior, params};

use crate::project;
use crate::sessions::{self, Agent};
use crate::tokens::{self, FileStamp, ParsedTokenFile};

/// Env var overriding the usage stats SQLite file path.
pub const STATS_DB_ENV: &str = "AGENTZ_STATS_DB";

const SCHEMA_VERSION: i64 = 1;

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

        CREATE TABLE IF NOT EXISTS token_events (
            source_path         TEXT NOT NULL,
            event_key           TEXT NOT NULL,
            day                 TEXT NOT NULL,
            agent               TEXT NOT NULL,
            model               TEXT NOT NULL,
            project             TEXT NOT NULL,
            input_tokens        INTEGER NOT NULL DEFAULT 0,
            cached_input_tokens INTEGER NOT NULL DEFAULT 0,
            cache_write_tokens  INTEGER NOT NULL DEFAULT 0,
            output_tokens       INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (source_path, event_key)
        );
        CREATE INDEX IF NOT EXISTS idx_token_events_key ON token_events(event_key);
        CREATE INDEX IF NOT EXISTS idx_token_events_day ON token_events(day);
        CREATE INDEX IF NOT EXISTS idx_token_events_project ON token_events(project, day);

        CREATE TABLE IF NOT EXISTS token_files (
            source_path TEXT PRIMARY KEY,
            len         INTEGER NOT NULL,
            mtime_secs  INTEGER NOT NULL,
            mtime_nanos INTEGER NOT NULL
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
/// (`~/.codex/sessions`) transcripts and updates token usage in SQLite.
/// Unchanged files (matching size + mtime) are skipped.
pub fn sync_tokens(db_path: Option<&Path>) -> Result<TokenSyncReport> {
    let claude_dir = sessions::claude_dir().map(|d| d.join("projects"));
    let codex_dir = sessions::codex_home().map(|d| d.join("sessions"));
    sync_tokens_in(
        db_path,
        claude_dir.as_deref(),
        codex_dir.as_deref(),
        &local_day,
    )
}

fn sync_tokens_in(
    db_path: Option<&Path>,
    claude_projects: Option<&Path>,
    codex_sessions: Option<&Path>,
    day_fn: &impl Fn(SystemTime) -> String,
) -> Result<TokenSyncReport> {
    let path = match db_path {
        Some(p) => p.to_path_buf(),
        None => default_db_path().context("could not find data directory for stats")?,
    };

    // Read existing file stamps before scanning so unchanged files are skipped
    // without holding any write lock.
    let existing_stamps = read_token_file_stamps(&path);

    let mut candidates: Vec<(Agent, PathBuf)> = Vec::new();
    if let Some(dir) = claude_projects {
        for p in tokens::walk_jsonl(dir) {
            candidates.push((Agent::Claude, p));
        }
    }
    if let Some(dir) = codex_sessions {
        for p in tokens::walk_jsonl(dir) {
            candidates.push((Agent::Codex, p));
        }
    }

    let files_scanned = candidates.len() as u64;
    let mut parsed_files: Vec<(ParsedTokenFile, String)> = Vec::new();

    for (agent, file_path) in candidates {
        let Some((stamp, mtime)) = tokens::file_stamp(&file_path) else {
            continue;
        };
        let key = file_path.to_string_lossy();
        if existing_stamps.get(key.as_ref()) == Some(&stamp) {
            continue;
        }
        let fallback_day = day_fn(mtime);
        let parsed = match agent {
            Agent::Claude => tokens::parse_claude_file(&file_path, stamp, &fallback_day, day_fn),
            Agent::Codex => tokens::parse_codex_file(&file_path, stamp, &fallback_day, day_fn),
            _ => None,
        };
        if let Some(parsed) = parsed {
            // Resolve project key BEFORE opening any SQLite write transaction.
            let project = resolve_project(&parsed.cwd);
            parsed_files.push((parsed, project));
        }
    }

    if parsed_files.is_empty() {
        return Ok(TokenSyncReport {
            files_scanned,
            files_updated: 0,
            events_written: 0,
        });
    }

    let mut conn = open_rw(&path)?;
    let mut files_updated: u64 = 0;
    let mut events_written: u64 = 0;

    // Commit in small chunks so initial backfill doesn't hold the write lock for long.
    for chunk in parsed_files.chunks(50) {
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        {
            let mut delete_events =
                tx.prepare_cached("DELETE FROM token_events WHERE source_path = ?1")?;
            let mut upsert_event = tx.prepare_cached(
                "INSERT OR REPLACE INTO token_events (
                    source_path, event_key, day, agent, model, project,
                    input_tokens, cached_input_tokens, cache_write_tokens, output_tokens
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            )?;
            let mut upsert_file = tx.prepare_cached(
                "INSERT OR REPLACE INTO token_files (source_path, len, mtime_secs, mtime_nanos)
                 VALUES (?1, ?2, ?3, ?4)",
            )?;

            for (parsed, project) in chunk {
                delete_events.execute(params![parsed.source_path])?;
                for ev in &parsed.events {
                    upsert_event.execute(params![
                        parsed.source_path,
                        ev.event_key,
                        ev.day,
                        kind_as_str(ev.agent),
                        ev.model,
                        project,
                        i64::try_from(ev.input_tokens).unwrap_or(i64::MAX),
                        i64::try_from(ev.cached_input_tokens).unwrap_or(i64::MAX),
                        i64::try_from(ev.cache_write_tokens).unwrap_or(i64::MAX),
                        i64::try_from(ev.output_tokens).unwrap_or(i64::MAX),
                    ])?;
                    events_written += 1;
                }
                upsert_file.execute(params![
                    parsed.source_path,
                    i64::try_from(parsed.len).unwrap_or(i64::MAX),
                    parsed.mtime_secs,
                    i64::from(parsed.mtime_nanos),
                ])?;
                files_updated += 1;
            }
        }
        tx.commit()?;
    }

    Ok(TokenSyncReport {
        files_scanned,
        files_updated,
        events_written,
    })
}

fn read_token_file_stamps(path: &Path) -> HashMap<String, FileStamp> {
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
    let Ok(mut stmt) =
        conn.prepare("SELECT source_path, len, mtime_secs, mtime_nanos FROM token_files")
    else {
        return map;
    };
    let Ok(rows) = stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, i64>(1)?,
            row.get::<_, i64>(2)?,
            row.get::<_, i64>(3)?,
        ))
    }) else {
        return map;
    };
    for row in rows.flatten() {
        let (path, len, mtime_secs, mtime_nanos) = row;
        map.insert(
            path,
            FileStamp {
                len: u64::try_from(len).unwrap_or(0),
                mtime_secs,
                mtime_nanos: u32::try_from(mtime_nanos).unwrap_or(0),
            },
        );
    }
    map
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
        .ok();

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
    let source_path = format!("agy:{conversation_id}");
    tx.execute(
        "INSERT INTO token_events (
            source_path, event_key, day, agent, model, project,
            input_tokens, cached_input_tokens, cache_write_tokens, output_tokens
         ) VALUES (?1, ?2, ?3, 'antigravity', ?4, ?5, ?6, 0, 0, ?7)
         ON CONFLICT(source_path, event_key) DO UPDATE SET
            input_tokens = input_tokens + excluded.input_tokens,
            output_tokens = output_tokens + excluded.output_tokens,
            project = CASE WHEN excluded.project != '' THEN excluded.project ELSE token_events.project END",
        params![
            source_path,
            event_key,
            day,
            model_name,
            project,
            i64::try_from(delta_in).unwrap_or(i64::MAX),
            i64::try_from(delta_out).unwrap_or(i64::MAX),
        ],
    )?;

    tx.commit()?;
    Ok(())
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
             SELECT DISTINCT project FROM token_events WHERE project != ''",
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

    // 4. Token usage (deduplicated across files by `event_key`, picking the
    // largest contribution per event so forked files neither double-count nor
    // lose shared messages when a parent file is truncated).
    const DEDUP_CTE: &str = "WITH dedup AS (
        SELECT day, agent, model, project,
               input_tokens, cached_input_tokens, cache_write_tokens, output_tokens,
               ROW_NUMBER() OVER (
                   PARTITION BY event_key
                   ORDER BY (input_tokens + cached_input_tokens + cache_write_tokens + output_tokens) DESC,
                            source_path ASC
               ) AS rn
        FROM token_events
    )";

    let mut daily_tokens = Vec::new();
    let mut agent_token_totals = Vec::new();
    let mut model_token_totals = Vec::new();
    {
        let sql = format!(
            "{DEDUP_CTE}
             SELECT day, agent, SUM(input_tokens), SUM(cached_input_tokens),
                    SUM(cache_write_tokens), SUM(output_tokens)
             FROM dedup
             WHERE rn = 1
               AND (?1 IS NULL OR day >= ?1)
               AND (?2 IS NULL OR day <= ?2)
               AND (?3 IS NULL OR project = ?3)
             GROUP BY day, agent
             ORDER BY day ASC, agent ASC"
        );
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map(params![from, to, proj.as_deref()], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, i64>(2)?,
                row.get::<_, i64>(3)?,
                row.get::<_, i64>(4)?,
                row.get::<_, i64>(5)?,
            ))
        })?;
        for r in rows {
            let (day, agent_str, inp, cached, cw, out) = r?;
            let Some(agent) = parse_kind(&agent_str) else {
                continue;
            };
            daily_tokens.push(DailyTokens {
                day,
                agent,
                input_tokens: u64::try_from(inp).unwrap_or(0),
                cached_input_tokens: u64::try_from(cached).unwrap_or(0),
                cache_write_tokens: u64::try_from(cw).unwrap_or(0),
                output_tokens: u64::try_from(out).unwrap_or(0),
            });
        }
    }
    {
        let sql = format!(
            "{DEDUP_CTE}
             SELECT agent, SUM(input_tokens), SUM(cached_input_tokens),
                    SUM(cache_write_tokens), SUM(output_tokens), COUNT(*)
             FROM dedup
             WHERE rn = 1
               AND (?1 IS NULL OR day >= ?1)
               AND (?2 IS NULL OR day <= ?2)
               AND (?3 IS NULL OR project = ?3)
             GROUP BY agent"
        );
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map(params![from, to, proj.as_deref()], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, i64>(2)?,
                row.get::<_, i64>(3)?,
                row.get::<_, i64>(4)?,
                row.get::<_, i64>(5)?,
            ))
        })?;
        for r in rows {
            let (agent_str, inp, cached, cw, out, cnt) = r?;
            let Some(agent) = parse_kind(&agent_str) else {
                continue;
            };
            agent_token_totals.push(AgentTokenTotals {
                agent,
                input_tokens: u64::try_from(inp).unwrap_or(0),
                cached_input_tokens: u64::try_from(cached).unwrap_or(0),
                cache_write_tokens: u64::try_from(cw).unwrap_or(0),
                output_tokens: u64::try_from(out).unwrap_or(0),
                event_count: u64::try_from(cnt).unwrap_or(0),
            });
        }
        agent_token_totals.sort_by_key(|t| kind_order(t.agent));
    }
    {
        let sql = format!(
            "{DEDUP_CTE}
             SELECT agent, model, SUM(input_tokens), SUM(cached_input_tokens),
                    SUM(cache_write_tokens), SUM(output_tokens), COUNT(*)
             FROM dedup
             WHERE rn = 1
               AND (?1 IS NULL OR day >= ?1)
               AND (?2 IS NULL OR day <= ?2)
               AND (?3 IS NULL OR project = ?3)
             GROUP BY agent, model"
        );
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map(params![from, to, proj.as_deref()], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, i64>(2)?,
                row.get::<_, i64>(3)?,
                row.get::<_, i64>(4)?,
                row.get::<_, i64>(5)?,
                row.get::<_, i64>(6)?,
            ))
        })?;
        for r in rows {
            let (agent_str, model, inp, cached, cw, out, cnt) = r?;
            let Some(agent) = parse_kind(&agent_str) else {
                continue;
            };
            model_token_totals.push(ModelTokenTotals {
                agent,
                model,
                input_tokens: u64::try_from(inp).unwrap_or(0),
                cached_input_tokens: u64::try_from(cached).unwrap_or(0),
                cache_write_tokens: u64::try_from(cw).unwrap_or(0),
                output_tokens: u64::try_from(out).unwrap_or(0),
                event_count: u64::try_from(cnt).unwrap_or(0),
            });
        }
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
    }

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
        let r1 =
            sync_tokens_in(Some(&db), Some(&root.join("claude-projects")), None, &utc).unwrap();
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
        let r2 =
            sync_tokens_in(Some(&db), Some(&root.join("claude-projects")), None, &utc).unwrap();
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
        let r3 =
            sync_tokens_in(Some(&db), Some(&root.join("claude-projects")), None, &utc).unwrap();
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
        let r_parent_trunc =
            sync_tokens_in(Some(&db), Some(&root.join("claude-projects")), None, &utc).unwrap();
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
        let r4 =
            sync_tokens_in(Some(&db), Some(&root.join("claude-projects")), None, &utc).unwrap();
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
            Some(&codex_dir),
            &utc,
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
            Some(&root.join("codex-sessions")),
            &tz_plus3,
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
            Some(&root.join("codex-sessions")),
            &tz_plus3,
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
