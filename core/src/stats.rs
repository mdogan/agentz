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
use crate::sessions::Agent;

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

#[derive(Clone, Debug, Default, PartialEq, uniffi::Record)]
pub struct StatsSummary {
    pub daily_activity: Vec<DailyActivity>,
    pub kind_totals: Vec<KindTotals>,
    pub features: Vec<FeatureStat>,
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

/// Today's local calendar date as `YYYY-MM-DD`, using `localtime_r`.
pub fn local_today() -> String {
    let secs = SystemTime::now()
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
        CREATE INDEX IF NOT EXISTS idx_activity_daily_project ON activity_daily(project, day);",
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

    // 1. Distinct non-empty projects across both tables (ignoring project filter
    // so the UI dropdown always lets the user switch projects).
    let mut projects_set = BTreeSet::new();
    {
        let mut stmt = conn.prepare(
            "SELECT DISTINCT project FROM activity_daily WHERE project != ''
             UNION
             SELECT DISTINCT project FROM feature_daily WHERE project != ''",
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

    let first_day = active_day_set.iter().next().cloned();
    let last_day = active_day_set.iter().next_back().cloned();

    Ok(StatsSummary {
        daily_activity,
        kind_totals,
        features,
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
}
