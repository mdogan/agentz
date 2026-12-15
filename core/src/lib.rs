//! Everything agentz knows about Claude Code, Codex and Antigravity, without
//! any UI:
//! session transcripts, projects, saved tabs, rate limits and the status
//! line, the processes running inside our shells, and what was left running.
//!
//! The app reaches it through UniFFI. `make` in `macos/` builds this as a
//! static library and generates its Swift side, which becomes the app's
//! `AgentzCore` module. Most types cross as they are; paths are strings in
//! Swift, and times are `Date`. This file holds the rest of the bridge:
//! functions, objects that keep state between calls (behind a `Mutex`,
//! since Swift may call them from any thread), and `ShellProcess`, whose
//! pids Swift wants as `pid_t`.

use std::collections::HashMap;
use std::fmt;
use std::path::PathBuf;
use std::sync::{Mutex, MutexGuard};
use std::time::SystemTime;

mod action;
mod antigravity;
mod export;
mod mailbox;
mod models;
mod procs;
mod project;
mod sessions;
mod state;
mod stats;
mod tokens;
mod turns;
mod usage;
mod worktree;

use mailbox::{MailboxMessage, Peer, SendResult, TabMessageCounts};
use models::ModelChoice;
use procs::{Leftover, RunningElsewhere};
use sessions::{Agent, Session, SessionKey};
use state::SavedState;
use stats::{StatsBatch, StatsSummary, TokenSyncReport};
use turns::{TerminalSignal, TurnUpdate};
use usage::Limits;
use worktree::{Branch, Cleanup, NewWorktree, Worktree};

uniffi::setup_scaffolding!();

// A path is a string in Swift, where UniFFI names it `typealias PathBuf =
// String`.
uniffi::custom_type!(PathBuf, String, {
    remote,
    lower: |path| path.to_string_lossy().into_owned(),
    try_lift: |s| Ok(PathBuf::from(s)),
});

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    // A panic can't leave these half-updated in a way that matters more
    // than losing the app, so keep going.
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn pids(pids: &[i32]) -> Vec<u32> {
    pids.iter().filter_map(|&p| u32::try_from(p).ok()).collect()
}

#[derive(Debug, uniffi::Error)]
#[uniffi(flat_error)]
pub enum CoreError {
    Failed(String),
}

impl fmt::Display for CoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            CoreError::Failed(message) => f.write_str(message),
        }
    }
}

impl From<anyhow::Error> for CoreError {
    fn from(e: anyhow::Error) -> Self {
        CoreError::Failed(format!("{e:#}"))
    }
}

// ---------- projects ----------

/// The folder new sessions start in: the top of the git worktree `dir` is
/// in, or `dir` itself outside a repo.
#[uniffi::export]
pub fn project_root(dir: PathBuf) -> PathBuf {
    project::root_of(&dir)
}

/// Canonical repository key shared across all worktrees of a git repo, or
/// the canonical folder path outside a repo.
#[uniffi::export]
pub fn repo_key(dir: PathBuf) -> PathBuf {
    project::repo_key(&dir)
}

// ---------- worktrees ----------

/// The worktrees of the repo `dir` is in, main first. Empty outside a repo.
#[uniffi::export]
pub fn list_worktrees(dir: PathBuf) -> Vec<Worktree> {
    worktree::list(&dir).unwrap_or_default()
}

/// Local branches, then remote branches with no local copy yet.
#[uniffi::export]
pub fn git_branches(dir: PathBuf) -> Result<Vec<Branch>, CoreError> {
    Ok(worktree::branches(&dir)?)
}

/// Where a new worktree for `branch` would go, next to the main checkout.
#[uniffi::export]
pub fn new_worktree_path(main: PathBuf, branch: String) -> PathBuf {
    worktree::new_path(&main, &branch)
}

/// Checks out an existing branch (`x`, or `origin/x` for a remote one) in a
/// new worktree of the repo `dir` is in. Copies ignored files like `.env`
/// from the main checkout.
#[uniffi::export]
pub fn add_worktree(dir: PathBuf, branch: String) -> Result<NewWorktree, CoreError> {
    Ok(worktree::add(&dir, &branch)?)
}

/// Makes a new branch from what the worktree `from` has checked out, in a
/// new worktree. Copies ignored files from `from`, and with `changes` its
/// uncommitted changes too.
#[uniffi::export]
pub fn fork_worktree(
    from: PathBuf,
    new_branch: String,
    changes: bool,
) -> Result<NewWorktree, CoreError> {
    Ok(worktree::fork(&from, &new_branch, changes)?)
}

/// A short name for where `dir` is: `repo` in the main checkout,
/// `repo/worktree` in a linked worktree, else the folder's name.
#[uniffi::export]
pub fn place_name(dir: PathBuf) -> String {
    worktree::place(&dir)
}

/// True if the worktree has uncommitted changes or untracked files.
#[uniffi::export]
pub fn worktree_has_changes(dir: PathBuf) -> bool {
    worktree::has_changes(&dir)
}

/// The linked worktrees of the repo `dir` is in, and whether each can be
/// removed without losing anything. Takes a few git commands per worktree.
#[uniffi::export]
pub fn worktree_cleanup(dir: PathBuf) -> Result<Cleanup, CoreError> {
    Ok(worktree::statuses(&dir)?)
}

/// Removes the linked worktree at `path`, with its ignored files, if that
/// loses nothing; its branch stays. Fails, and keeps it, otherwise.
#[uniffi::export]
pub fn remove_worktree(dir: PathBuf, path: PathBuf) -> Result<(), CoreError> {
    Ok(worktree::remove(&dir, &path)?)
}

// ---------- scanning ----------

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct Foreground {
    /// The process group that owns the terminal.
    pub group: i32,
    /// The name of its first process under the shell, e.g. `vim`.
    pub name: String,
}

/// What is running under one of our interactive shells.
#[derive(Clone, Debug, uniffi::Record)]
pub struct ShellProcess {
    pub pid: i32,
    /// The session of an agent the user started in the shell.
    pub agent: Option<SessionKey>,
    pub foreground: Option<Foreground>,
}

impl From<procs::ShellProcess> for ShellProcess {
    fn from(p: procs::ShellProcess) -> Self {
        ShellProcess {
            pid: p.pid as i32,
            agent: p.agent,
            foreground: p.foreground.map(|(group, name)| Foreground {
                group: group as i32,
                name,
            }),
        }
    }
}

#[derive(uniffi::Record)]
pub struct Scan {
    /// All sessions, newest first. None when they are the same as in the
    /// last scan of the same folder.
    pub sessions: Option<Vec<Session>>,
    /// False when old sessions were left out, to show the others sooner.
    /// Then scan again right away for the rest.
    pub complete: bool,
    pub shells: Vec<ShellProcess>,
    /// The session each new Codex or running Antigravity has open, by pid.
    pub new_sessions: HashMap<i32, String>,
    pub limits: Limits,
    /// The worktrees of the scanned folder's repo, main first. Empty
    /// outside a repo.
    pub worktrees: Vec<Worktree>,
    /// Claude sessions running outside this app.
    pub elsewhere: Vec<RunningElsewhere>,
    /// Live Claude display names by session ID, including our own tabs.
    #[uniffi(default)]
    pub claude_names: HashMap<String, String>,
    /// Programs left running in the background, biggest first.
    pub leftovers: Vec<Leftover>,
}

#[derive(uniffi::Record)]
pub struct ScanPids {
    pub shells: Vec<i32>,
    pub new_codex: Vec<i32>,
    pub antigravity: Vec<i32>,
    pub quick_shell: Option<i32>,
}

/// Reads transcripts, processes and rate limits. It keeps caches between
/// scans, so keep one and reuse it.
#[derive(Default, uniffi::Object)]
pub struct SessionScanner(Mutex<ScanState>);

#[derive(Default)]
struct ScanState {
    sessions: sessions::Scanner,
    codex_usage: usage::CodexReader,
    codex_links: procs::CodexLinks,
    leftover_args: procs::ArgsCache,
    /// The project of the folder the last scan was for. Asking git takes
    /// a process, so it is detected again only when it changed.
    project: Option<(PathBuf, project::Project)>,
    /// The sessions the last scan returned, and the folder it was for.
    returned: Option<(PathBuf, Vec<Session>)>,
    /// File events can update the archive after a full discovery pass.
    archive_complete: bool,
}

/// Directories and metadata files that affect the session archive.
#[uniffi::export]
pub fn archive_watch_paths() -> Vec<PathBuf> {
    let mut paths = Vec::new();
    if let Some(dir) = sessions::claude_dir() {
        paths.push(dir.join("projects"));
    }
    if let Some(dir) = sessions::codex_home() {
        paths.push(dir.join("sessions"));
        paths.push(dir.join("session_index.jsonl"));
    }
    paths.extend(antigravity::conversations_dir());
    paths.extend(antigravity::summaries_path());
    paths.extend(usage::context_windows_dir());
    paths
}

#[uniffi::export]
pub fn antigravity_status_path() -> Option<PathBuf> {
    usage::antigravity_status_dir()
}

#[uniffi::export]
impl SessionScanner {
    #[uniffi::constructor]
    pub fn new() -> Self {
        SessionScanner::default()
    }

    /// Only the sessions, with `in_project` set for the project of `dir`.
    pub fn sessions(&self, dir: PathBuf) -> Vec<Session> {
        let mut state = lock(&self.0);
        let project = project::Project::detect(&dir);
        let mut sessions = state.sessions.scan(None);
        let statuses = antigravity_statuses(None);
        for session in &mut sessions {
            session.in_project = project.contains(&session.cwd);
            if session.agent == Agent::Antigravity
                && let Some(status) = statuses.get(&session.id)
            {
                session.context = status.used.map(|used| sessions::ContextWindow {
                    used,
                    size: status.size,
                });
                session.model.clone_from(&status.model);
                session.model_name.clone_from(&status.model_name);
                session.effort.clone_from(&status.effort);
                session.busy = status.busy;
            }
        }
        sessions
    }

    /// Everything the app shows. `dir` is the folder whose project the
    /// window shows. The list
    /// shows sessions changed `since` then: the first scan reads only
    /// those, so they show sooner, and is not `complete`.
    pub fn scan(
        &self,
        dir: PathBuf,
        process_ids: ScanPids,
        since: Option<SystemTime>,
        changed_paths: Option<Vec<PathBuf>>,
    ) -> Scan {
        let mut s = lock(&self.0);
        let since = since.filter(|_| s.returned.is_none());
        let project_changed = !matches!(&s.project, Some((d, p)) if d == &dir && !p.is_stale());
        if project_changed {
            s.project = Some((dir.clone(), project::Project::detect(&dir)));
        }
        let fresh = match changed_paths {
            Some(paths) if s.archive_complete && !project_changed => {
                if paths.is_empty() {
                    None
                } else {
                    Some(s.sessions.changed(&paths))
                }
            }
            _ => Some(s.sessions.scan(since)),
        };
        s.archive_complete = since.is_none();
        let mut changed = false;
        if let Some(mut sessions) = fresh {
            let project = &s.project.as_ref().unwrap().1;
            for session in &mut sessions {
                session.in_project = project.contains(&session.cwd);
            }
            changed = s
                .returned
                .as_ref()
                .is_none_or(|(d, previous)| d != &dir || previous != &sessions);
            if changed {
                s.returned = Some((dir, sessions));
            }
        }
        let worktrees = s
            .project
            .as_ref()
            .map(|(_, p)| p.worktrees().to_vec())
            .unwrap_or_default();
        let ScanState {
            sessions: scanner,
            codex_usage,
            codex_links,
            leftover_args,
            returned,
            ..
        } = &mut *s;
        let sessions = &returned.as_ref().unwrap().1;
        let procs = procs::Snapshot::default();
        let shells =
            procs::shell_processes(&pids(&process_ids.shells), &procs, sessions, codex_links);
        let mut new_sessions =
            procs::new_sessions(&pids(&process_ids.new_codex), &procs, sessions, codex_links);
        new_sessions.extend(procs::antigravity_sessions(
            &pids(&process_ids.antigravity),
            sessions,
        ));
        let quick = process_ids.quick_shell.and_then(|p| u32::try_from(p).ok());
        let claude = procs::claude_processes(&procs, std::process::id(), quick, None);
        let leftovers = procs::leftovers(&procs, leftover_args);
        let limits = Limits {
            claude: usage::claude(),
            codex: codex_usage.read(scanner.codex_files()),
            antigravity: usage::antigravity(),
        };
        Scan {
            sessions: changed.then(|| sessions.clone()),
            complete: since.is_none(),
            shells: shells.into_iter().map(Into::into).collect(),
            new_sessions: new_sessions
                .into_iter()
                .map(|(pid, id)| (pid as i32, id))
                .collect(),
            limits,
            worktrees,
            elsewhere: claude.elsewhere,
            claude_names: claude.names,
            leftovers,
        }
    }
}

/// Where the Claude session `id` runs, if a process outside this app's
/// tabs has it open: another app, or `quick_shell`, the quick terminal's
/// shell. Resuming it here too would make two processes write to it.
#[uniffi::export]
pub fn claude_running_elsewhere(id: String, quick_shell: Option<i32>) -> Option<RunningElsewhere> {
    let procs = procs::Snapshot::default();
    let quick = quick_shell.and_then(|p| u32::try_from(p).ok());
    procs::claude_processes(&procs, std::process::id(), quick, Some(&id))
        .elsewhere
        .into_iter()
        .max_by_key(|s| s.busy)
}

/// Stops these programs that were left running, and what they started:
/// SIGTERM, then SIGKILL for what still runs 3 seconds later. Takes up to 4
/// seconds. Returns how many processes still run.
#[uniffi::export]
pub fn stop_leftovers(leftovers: Vec<Leftover>) -> u32 {
    u32::try_from(procs::stop(&leftovers)).unwrap_or(u32::MAX)
}

/// The conversation of the Claude, Codex or Antigravity session `id` as
/// Markdown, from its transcript. None for shells and git tabs, and before
/// the agent wrote its transcript.
#[uniffi::export]
pub fn transcript_markdown(agent: Agent, id: String) -> Option<String> {
    export::markdown(agent, &id)
}

/// The newest conversation turns, in reading order, without starting an agent.
#[uniffi::export]
pub fn transcript_preview(
    agent: Agent,
    id: String,
    count: u32,
) -> Option<export::TranscriptPreview> {
    export::preview(agent, &id, count)
}

/// The process's current directory, even when its shell does not report
/// it (OSC 7).
#[uniffi::export]
pub fn working_directory(pid: i32) -> Option<PathBuf> {
    procs::working_dir(u32::try_from(pid).ok()?)
}

// ---------- Claude's and Antigravity's status line ----------

#[derive(uniffi::Record)]
pub struct StatusLineSettings {
    /// The `--settings` value that makes the agent run `<exe> statusline`.
    pub settings: String,
    /// The user's own status line command, for `user_status_line_var()`.
    pub user_command: Option<String>,
}

#[uniffi::export]
pub fn claude_settings(cwd: PathBuf, exe: PathBuf) -> Option<StatusLineSettings> {
    let (settings, user_command) = usage::claude_settings(&cwd, &exe)?;
    Some(StatusLineSettings {
        settings,
        user_command,
    })
}

#[uniffi::export]
pub fn antigravity_settings(exe: PathBuf) -> Option<StatusLineSettings> {
    let (settings, user_command) = usage::antigravity_settings(&exe)?;
    Some(StatusLineSettings {
        settings,
        user_command,
    })
}

/// The environment variable that passes the user's status line command to
/// `agentz statusline`.
#[uniffi::export]
pub fn user_status_line_var() -> String {
    usage::USER_STATUS_LINE_VAR.to_string()
}

/// `agentz statusline install|uninstall [claude|agy]`, for Claude or
/// Antigravity. Returns what was done.
#[uniffi::export]
pub fn configure_status_line(
    agent: Agent,
    action: String,
    exe: PathBuf,
) -> Result<String, CoreError> {
    Ok(usage::configure_status_line(agent, &action, &exe)?)
}

/// `agentz statusline`: reads Claude's or Antigravity's status from stdin,
/// saves the rate limits, runs the user's own status line and returns its
/// exit code.
#[uniffi::export]
pub fn run_status_line() -> i32 {
    usage::status_line().unwrap_or_else(|e| {
        eprintln!("agentz: {e:#}");
        1
    })
}

/// Quotes `s` for `sh`.
#[uniffi::export]
pub fn shell_quote(s: String) -> String {
    usage::shell_quote(&s)
}

// ---------- models ----------

/// The models a session of `agent` can switch to, with their effort
/// levels.
#[uniffi::export]
pub fn model_choices(agent: Agent) -> Vec<ModelChoice> {
    models::choices(agent)
}

/// Runs `agy models` to refresh Antigravity's cached models list and returns
/// them.
#[uniffi::export]
pub fn refresh_antigravity_models() -> Option<Vec<ModelChoice>> {
    models::refresh_antigravity_choices()
}

/// A Claude session's model and effort level as its status
/// line last said, for a session with no transcript yet.
#[derive(uniffi::Record)]
pub struct LiveModel {
    pub model: Option<String>,
    pub model_name: Option<String>,
    pub effort: Option<String>,
}

#[uniffi::export]
pub fn claude_live_model(id: String) -> Option<LiveModel> {
    let status = usage::claude_status(&id)?;
    status.model.as_ref()?;
    Some(LiveModel {
        model: status.model,
        model_name: status.model_name,
        effort: status.effort,
    })
}

#[uniffi::export]
pub fn antigravity_statuses(ids: Option<Vec<String>>) -> HashMap<String, usage::LiveStatus> {
    match ids {
        Some(ids) => ids
            .into_iter()
            .filter_map(|id| Some((id.clone(), usage::antigravity_status(&id)?)))
            .collect(),
        None => usage::LiveStatuses::read_all(usage::antigravity_status_dir().as_deref()),
    }
}

/// Codex's default model and effort level, for a session whose rollout
/// does not say yet. Nil if its config sets no model.
#[uniffi::export]
pub fn codex_default_model() -> Option<LiveModel> {
    let (model, effort) = models::codex_defaults();
    model.as_ref()?;
    Some(LiveModel {
        model,
        model_name: None,
        effort,
    })
}

/// Antigravity's default model and effort level from its settings, for a
/// new session before its first prompt. Nil if its settings set no model.
#[uniffi::export]
pub fn antigravity_default_model() -> Option<LiveModel> {
    let (model, model_name, effort) = models::antigravity_default_model();
    model.as_ref()?;
    Some(LiveModel {
        model,
        model_name,
        effort,
    })
}

/// Claude's default model and effort levels as they are now, for
/// `restore_claude_defaults`. Nil if its settings can't be read.
#[uniffi::export]
pub fn claude_defaults() -> Option<String> {
    models::claude_defaults()
}

/// Puts back the defaults `claude_defaults` returned, which Claude's
/// `/model` and `/effort` change. True if it wrote the settings.
#[uniffi::export]
pub fn restore_claude_defaults(saved: String) -> Result<bool, CoreError> {
    Ok(models::restore_claude_defaults(&saved)?)
}

/// Antigravity's default model as it is now, for
/// `restore_antigravity_defaults`. Nil if its settings can't be read.
#[uniffi::export]
pub fn antigravity_defaults() -> Option<String> {
    models::antigravity_defaults()
}

/// Puts back the default `antigravity_defaults` returned, which
/// Antigravity's `/model` and `/effort` change. True if it wrote the
/// settings.
#[uniffi::export]
pub fn restore_antigravity_defaults(saved: String) -> Result<bool, CoreError> {
    Ok(models::restore_antigravity_defaults(&saved)?)
}

// ---------- saved tabs ----------

/// Saves the open tabs on quit. Tabs saved by other windows are kept, and
/// the copy `keep_open_tabs` kept is removed.
#[uniffi::export]
pub fn save_tabs(state: SavedState) -> Result<(), CoreError> {
    Ok(state::save(state)?)
}

/// Takes the saved tabs, so only one launch restores them: those saved on
/// quit, and those of an agentz that crashed.
#[uniffi::export]
pub fn take_tabs() -> Result<Option<SavedState>, CoreError> {
    Ok(state::take()?)
}

/// Keeps the open tabs as they are now, so they come back after a crash.
/// Empty removes them.
#[uniffi::export]
pub fn keep_open_tabs(state: SavedState) -> Result<(), CoreError> {
    Ok(state::keep_live(state)?)
}

// ---------- turns ----------

/// Tells when an agent is working and when the user should hear that it is
/// done, from what it signals to its terminal. One per terminal.
#[derive(Default, uniffi::Object)]
pub struct TurnTracker(Mutex<turns::Turns>);

#[uniffi::export]
impl TurnTracker {
    #[uniffi::constructor]
    pub fn new() -> Self {
        TurnTracker::default()
    }

    pub fn receive(&self, signal: TerminalSignal) {
        lock(&self.0).receive(signal);
    }

    /// The user typed. It starts a new turn: the agent may notify again
    /// when it is done.
    pub fn user_input(&self) {
        lock(&self.0).user_input();
    }

    /// Forgets what the program said about being busy, e.g. when the agent
    /// in a shell exits and the shell is left.
    pub fn forget_reported_busy(&self) {
        lock(&self.0).forget_reported_busy();
    }

    pub fn is_busy(&self) -> bool {
        lock(&self.0).is_busy()
    }

    /// Reads the signals received since the last call and tells whether
    /// the user should hear about it. `running` is false once the process
    /// exited.
    pub fn update(&self, running: bool) -> TurnUpdate {
        lock(&self.0).update(running)
    }
}

// ---------- inter-agent mailbox ----------

/// Default mailbox SQLite path (`/tmp/agentz-$UID/mailbox.db`, or `$AGENTZ_MAILBOX_DB`).
#[uniffi::export]
pub fn mailbox_default_path() -> PathBuf {
    mailbox::default_db_path()
}

#[uniffi::export]
pub fn mailbox_tab_id_env() -> String {
    mailbox::TAB_ID_ENV.to_string()
}

#[uniffi::export]
pub fn mailbox_db_env() -> String {
    mailbox::MAILBOX_DB_ENV.to_string()
}

#[uniffi::export]
pub fn mailbox_max_hops() -> u32 {
    mailbox::MAX_HOPS
}

#[uniffi::export]
pub fn mailbox_sync_peers(app_pid: u32, peers: Vec<Peer>) -> Result<(), CoreError> {
    Ok(mailbox::sync_peers(None, app_pid, &peers)?)
}

#[uniffi::export]
pub fn mailbox_list_peers(
    repo_root: Option<PathBuf>,
    include_all: bool,
) -> Result<Vec<Peer>, CoreError> {
    Ok(mailbox::list_peers(
        None,
        repo_root.as_deref(),
        include_all,
    )?)
}

#[uniffi::export]
pub fn mailbox_resolve_peer(
    target: String,
    caller_tab_id: Option<String>,
    repo_root: Option<PathBuf>,
) -> Result<Peer, CoreError> {
    Ok(mailbox::resolve_peer(
        None,
        &target,
        caller_tab_id.as_deref(),
        repo_root.as_deref(),
    )?)
}

#[allow(clippy::too_many_arguments)]
#[uniffi::export]
pub fn mailbox_send(
    target: String,
    body: String,
    from_tab_id: Option<String>,
    from_label: Option<String>,
    repo_root: Option<PathBuf>,
    reply_to: Option<i64>,
    max_hops: u32,
) -> Result<SendResult, CoreError> {
    Ok(mailbox::send_message(
        None,
        &target,
        &body,
        from_tab_id.as_deref(),
        from_label.as_deref(),
        repo_root.as_deref(),
        reply_to,
        max_hops,
    )?)
}

#[uniffi::export]
pub fn mailbox_read_inbox(
    tab_id: String,
    unread_only: bool,
    thread_id: Option<String>,
    mark_read: bool,
) -> Result<Vec<MailboxMessage>, CoreError> {
    Ok(mailbox::read_inbox(
        None,
        &tab_id,
        unread_only,
        thread_id.as_deref(),
        mark_read,
    )?)
}

#[uniffi::export]
pub fn mailbox_wait_reply(
    message_id: i64,
    thread_id: String,
    target_tab_id: String,
    caller_tab_id: Option<String>,
    timeout_secs: u64,
) -> Result<Option<MailboxMessage>, CoreError> {
    Ok(mailbox::wait_for_reply(
        None,
        message_id,
        &thread_id,
        &target_tab_id,
        caller_tab_id.as_deref(),
        timeout_secs,
    )?)
}

#[uniffi::export]
pub fn mailbox_post_board(
    channel: String,
    from_tab_id: Option<String>,
    from_label: Option<String>,
    body: String,
) -> Result<MailboxMessage, CoreError> {
    Ok(mailbox::post_board(
        None,
        &channel,
        from_tab_id.as_deref(),
        from_label.as_deref(),
        &body,
    )?)
}

#[uniffi::export]
pub fn mailbox_read_board(channel: String, limit: u32) -> Result<Vec<MailboxMessage>, CoreError> {
    Ok(mailbox::read_board(None, &channel, limit)?)
}

/// The newest `limit` messages in the mailbox, newest first.
#[uniffi::export]
pub fn mailbox_list_messages(limit: u32) -> Result<Vec<MailboxMessage>, CoreError> {
    Ok(mailbox::list_messages(None, limit)?)
}

#[uniffi::export]
pub fn mailbox_pending_wakes(app_pid: u32) -> Result<Vec<MailboxMessage>, CoreError> {
    Ok(mailbox::pending_wakes(None, app_pid)?)
}

#[uniffi::export]
pub fn mailbox_claim_wakes(ids: Vec<i64>) -> Result<bool, CoreError> {
    Ok(mailbox::claim_wakes(None, &ids)?)
}

#[uniffi::export]
pub fn mailbox_release_wakes(ids: Vec<i64>) -> Result<(), CoreError> {
    Ok(mailbox::release_wakes(None, &ids)?)
}

#[uniffi::export]
pub fn mailbox_mark_injected(ids: Vec<i64>, mark_read: bool) -> Result<(), CoreError> {
    Ok(mailbox::mark_injected(None, &ids, mark_read)?)
}

#[uniffi::export]
pub fn mailbox_mark_paused(ids: Vec<i64>) -> Result<(), CoreError> {
    Ok(mailbox::mark_paused(None, &ids)?)
}

#[uniffi::export]
pub fn mailbox_reset_thread_hops(tab_id: String) -> Result<(), CoreError> {
    Ok(mailbox::reset_thread_hops(None, &tab_id)?)
}

#[uniffi::export]
pub fn mailbox_tab_counts(app_pid: u32) -> Result<HashMap<String, TabMessageCounts>, CoreError> {
    Ok(mailbox::tab_message_counts(None, app_pid)?)
}

#[uniffi::export]
pub fn mailbox_set_thread_paused(thread_id: String, paused: bool) -> Result<(), CoreError> {
    Ok(mailbox::set_thread_paused(None, &thread_id, paused)?)
}

#[uniffi::export]
pub fn mailbox_paused_threads() -> Result<Vec<String>, CoreError> {
    Ok(mailbox::paused_threads(None)?)
}

#[uniffi::export]
pub fn mailbox_tab_threads(app_pid: u32) -> Result<Vec<mailbox::MailboxThread>, CoreError> {
    Ok(mailbox::tab_threads(None, app_pid)?)
}

#[uniffi::export]
pub fn mailbox_resume_paused(tab_id: String) -> Result<u32, CoreError> {
    Ok(mailbox::resume_paused(None, &tab_id)?)
}

#[uniffi::export]
pub fn mailbox_tab_id_in_use(tab_id: String, app_pid: u32) -> bool {
    mailbox::tab_id_in_use(None, &tab_id, app_pid)
}

#[uniffi::export]
pub fn configure_messaging_skill(action: String) -> Result<String, CoreError> {
    Ok(mailbox::configure_messaging_skill(&action)?)
}

// ---------- usage stats ----------

/// Default usage stats SQLite path (`~/Library/Application Support/Agentz/stats.db`,
/// or `$AGENTZ_STATS_DB`).
#[uniffi::export]
pub fn stats_default_path() -> Option<PathBuf> {
    stats::default_db_path()
}

/// Persists a batch of daily activity and feature deltas in one transaction.
#[uniffi::export]
pub fn stats_record_batch(db_path: Option<PathBuf>, batch: StatsBatch) -> Result<(), CoreError> {
    Ok(stats::record_batch(db_path.as_deref(), &batch)?)
}

/// Best-effort single feature event for CLI subcommands (`agentz msg`).
#[uniffi::export]
pub fn stats_record_cli_feature(category: String, name: String, project: Option<PathBuf>) {
    stats::record_cli_feature(&category, &name, project.as_deref());
}

/// Scans all local Claude Code and Codex transcripts and updates token stats
/// in SQLite. Unchanged files are skipped.
#[uniffi::export]
pub fn stats_sync_tokens(db_path: Option<PathBuf>) -> Result<TokenSyncReport, CoreError> {
    Ok(stats::sync_tokens(db_path.as_deref())?)
}

/// Reads aggregated usage stats for an optional local date range (`YYYY-MM-DD`)
/// and optional project path.
#[uniffi::export]
pub fn stats_summary(
    db_path: Option<PathBuf>,
    from_day: Option<String>,
    to_day: Option<String>,
    project: Option<String>,
) -> Result<StatsSummary, CoreError> {
    Ok(stats::summary(
        db_path.as_deref(),
        from_day.as_deref(),
        to_day.as_deref(),
        project.as_deref(),
    )?)
}
