//! Open tabs saved on normal quit and claimed by the next interactive launch,
//! and the open tabs of each running agentz, kept as they change so they
//! come back after a crash.

use std::fs::{self, OpenOptions};
use std::io::{ErrorKind, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};

use crate::sessions::Agent;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct SavedTab {
    pub agent: Agent,
    /// None for a shell or an agent that has no transcript to resume yet.
    #[uniffi(default)]
    pub id: Option<String>,
    pub cwd: PathBuf,
    pub title: String,
    /// Stable mailbox peer UUID preserved across restarts.
    #[uniffi(default)]
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tab_id: Option<String>,
}

/// Where the second pane goes when the pane area is split.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "lowercase")]
pub enum SplitDirection {
    /// Side by side.
    Right,
    /// One above the other.
    Down,
}

/// One node of a split's tree, in `SavedSplit::layout`.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "lowercase", tag = "kind")]
pub enum SavedPaneNode {
    /// Two parts side by side or one above the other. Its first part
    /// follows it in the list, then its second. `ratio` is the first
    /// part's share.
    Split {
        direction: SplitDirection,
        ratio: f64,
    },
    /// A pane: the next entry of `SavedSplit::panes`.
    Pane,
}

/// Panes that were shown at once.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize, uniffi::Record)]
pub struct SavedSplit {
    /// How the whole pane area was split: the direction of the first split
    /// in `layout`.
    pub direction: SplitDirection,
    /// The tab in each pane, left or top first, as indexes into
    /// `SavedState::tabs`. None for a pane with no terminal.
    pub panes: Vec<Option<u32>>,
    /// The pane the user worked in, as an index into `panes`.
    pub focused: u32,
    /// The splits and panes, parent before its parts. Empty in files from
    /// before there could be more than two panes: then the two `panes`
    /// share the space evenly, split by `direction`.
    #[uniffi(default)]
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub layout: Vec<SavedPaneNode>,
}

#[derive(Clone, Default, Debug, PartialEq, Serialize, Deserialize, uniffi::Record)]
pub struct SavedState {
    #[uniffi(default)]
    pub tabs: Vec<SavedTab>,
    /// The index of the tab that was shown, in the focused pane of a split.
    #[uniffi(default)]
    pub active: Option<u32>,
    /// The folder the window showed.
    #[uniffi(default)]
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project: Option<PathBuf>,
    /// The split, if the window showed more than one pane.
    #[uniffi(default)]
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub split: Option<SavedSplit>,
    /// Splits the window kept off screen while it showed other sessions.
    #[uniffi(default)]
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub hidden_splits: Vec<SavedSplit>,
}

/// The name of the state file, and of its lock.
const STEM: &str = "open-tabs";
/// The open tabs of the running agentz with this process id, rewritten
/// each time they change. A normal quit removes it.
fn live_name(pid: u32) -> String {
    format!("live-tabs-{pid}.json")
}

fn state_dir() -> Result<PathBuf> {
    Ok(dirs::data_local_dir()
        .context("could not find a data directory for session restore")?
        .join("agentz"))
}

pub fn save(state: SavedState) -> Result<()> {
    save_in(&state_dir()?, std::process::id(), state)
}

pub fn take() -> Result<Option<SavedState>> {
    take_in(&state_dir()?, std::process::id(), process_runs)
}

pub fn keep_live(state: SavedState) -> Result<()> {
    keep_live_in(&state_dir()?, std::process::id(), state)
}

/// True if a process with this id runs, ours or not.
fn process_runs(pid: u32) -> bool {
    let Ok(pid) = i32::try_from(pid) else {
        return false;
    };
    let sent = unsafe { libc::kill(pid, 0) } == 0;
    sent || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

/// Adds `state`, the last window's tabs, to the tabs saved on quit, and
/// removes the live copy of process `pid`, which quits.
fn save_in(dir: &Path, pid: u32, state: SavedState) -> Result<()> {
    with_lock(dir, || {
        remove_if_there(&dir.join(live_name(pid)))?;
        if state.tabs.is_empty() {
            return Ok(());
        }
        let path = dir.join(format!("{STEM}.json"));
        let saved = read(&path)?.unwrap_or_default();
        write_atomic(&path, &merge(saved, state))
    })
}

/// Replaces the live copy of the tabs of process `pid`. Empty removes it.
fn keep_live_in(dir: &Path, pid: u32, state: SavedState) -> Result<()> {
    with_lock(dir, || {
        let path = dir.join(live_name(pid));
        if state.tabs.is_empty() {
            return remove_if_there(&path);
        }
        write_atomic(&path, &state)
    })
}

/// `saved` with the tabs of the window `state` after its own. Two agentz
/// windows can show the same agent. That session is resumed once, using
/// the last window's tab, selection and split.
fn merge(mut saved: SavedState, state: SavedState) -> SavedState {
    let base = saved.tabs.len();
    saved.tabs.extend(state.tabs);
    saved.project = state.project.or(saved.project);
    let mut unique = Vec::new();
    // Where each tab in `unique` was in `saved.tabs`.
    let mut origin = Vec::new();
    for (i, tab) in saved.tabs.into_iter().enumerate() {
        if let Some(id) = &tab.id
            && let Some(previous) = unique.iter().position(|other: &SavedTab| {
                other.agent == tab.agent && other.id.as_ref() == Some(id)
            })
        {
            unique.remove(previous);
            origin.remove(previous);
        }
        unique.push(tab);
        origin.push(i);
    }
    // An index into the last window's tabs, as an index into `unique`.
    let kept = |i: u32| {
        let i = origin.iter().position(|&o| o == base + i as usize)?;
        Some(i as u32)
    };
    let kept_split = |split: SavedSplit| SavedSplit {
        panes: split.panes.iter().map(|p| p.and_then(kept)).collect(),
        ..split
    };
    saved.tabs = unique;
    saved.active = state.active.and_then(kept);
    saved.split = state.split.map(kept_split);
    saved.hidden_splits = state.hidden_splits.into_iter().map(kept_split).collect();
    saved
}

fn remove_if_there(path: &Path) -> Result<()> {
    match fs::remove_file(path) {
        Err(e) if e.kind() != ErrorKind::NotFound => {
            Err(e).with_context(|| format!("removing {}", path.display()))
        }
        _ => Ok(()),
    }
}

/// Takes the tabs saved on quit, and the live tabs of agentz processes
/// that ended without quitting, e.g. in a crash. Process `pid` is the one
/// that asks; `runs` tells if a process still runs, so the tabs of
/// another running agentz are left to it.
fn take_in(dir: &Path, pid: u32, runs: impl Fn(u32) -> bool) -> Result<Option<SavedState>> {
    with_lock(dir, || {
        let path = dir.join(format!("{STEM}.json"));
        let mut state = read(&path)?;
        let mut taken = vec![path];
        let mut live: Vec<(std::time::SystemTime, PathBuf)> = Vec::new();
        let entries = match fs::read_dir(dir) {
            Ok(entries) => entries,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e).with_context(|| format!("reading {}", dir.display())),
        };
        for entry in entries {
            let entry = entry?;
            let name = entry.file_name();
            let Some(other) = name
                .to_str()
                .and_then(|n| n.strip_prefix("live-tabs-")?.strip_suffix(".json"))
                .and_then(|n| n.parse::<u32>().ok())
            else {
                continue;
            };
            if other != pid && runs(other) {
                continue;
            }
            let modified = entry.metadata()?.modified()?;
            live.push((modified, entry.path()));
        }
        // The window that changed last goes last, so its selection wins.
        live.sort();
        for (_, path) in live {
            if let Some(more) = read(&path)? {
                state = Some(match state {
                    Some(saved) => merge(saved, more),
                    None => more,
                });
            }
            taken.push(path);
        }
        for path in taken {
            remove_if_there(&path)?;
        }
        Ok(state)
    })
}

fn read(path: &Path) -> Result<Option<SavedState>> {
    let bytes = match fs::read(path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e).with_context(|| format!("reading {}", path.display())),
    };
    serde_json::from_slice(&bytes)
        .with_context(|| format!("parsing {}", path.display()))
        .map(Some)
}

fn write_atomic(path: &Path, state: &impl Serialize) -> Result<()> {
    let dir = path.parent().context("state path has no parent")?;
    let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or("state");
    let tmp = dir.join(format!(".{stem}-{}.tmp", uuid::Uuid::new_v4()));
    let result = (|| -> Result<()> {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)?;
        serde_json::to_writer(&mut file, state)?;
        file.write_all(b"\n")?;
        file.sync_all()?;
        fs::rename(&tmp, path)?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

fn with_lock<T>(dir: &Path, action: impl FnOnce() -> Result<T>) -> Result<T> {
    fs::create_dir_all(dir)?;
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(dir.join(format!("{STEM}.lock")))?;
    loop {
        if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX) } == 0 {
            break;
        }
        let err = std::io::Error::last_os_error();
        if err.kind() != ErrorKind::Interrupted {
            return Err(err).context("locking saved tabs");
        }
    }
    let result = action();
    drop(lock); // flock is released when the file closes.
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saves_multiple_quits_and_restores_only_once() {
        let dir = std::env::temp_dir().join(format!("agentz-state-{}", uuid::Uuid::new_v4()));
        let tab = |agent, id: Option<&str>| SavedTab {
            agent,
            id: id.map(str::to_string),
            cwd: PathBuf::from("/tmp"),
            title: "tab".into(),
            tab_id: None,
        };
        save_in(
            &dir,
            1,
            SavedState {
                tabs: vec![
                    tab(Agent::Shell, None),
                    tab(Agent::Git, None),
                    tab(Agent::Claude, Some("one")),
                ],
                active: Some(1),
                ..SavedState::default()
            },
        )
        .unwrap();
        save_in(
            &dir,
            1,
            SavedState {
                tabs: vec![
                    tab(Agent::Claude, Some("one")),
                    tab(Agent::Codex, Some("two")),
                ],
                active: Some(1),
                ..SavedState::default()
            },
        )
        .unwrap();
        let saved = take_in(&dir, 1, |_| false).unwrap().unwrap();
        assert_eq!(saved.tabs.len(), 4);
        assert_eq!(saved.tabs[0].agent, Agent::Shell);
        assert_eq!(saved.tabs[1].agent, Agent::Git);
        assert_eq!(saved.tabs[2].id.as_deref(), Some("one"));
        assert_eq!(saved.tabs[3].id.as_deref(), Some("two"));
        assert_eq!(saved.active, Some(3));
        assert_eq!(take_in(&dir, 1, |_| false).unwrap(), None);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn keeps_the_last_project_and_reads_older_files() {
        let dir = std::env::temp_dir().join(format!("agentz-state-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        // Written by an older build: sidebar fields, no null ids.
        fs::write(
            dir.join("open-tabs.json"),
            br#"{"tabs":[{"agent":"shell","cwd":"/tmp","title":"fish"}],"active":0,"sidebar_focused":false,"sidebar_width":0,"project":"/repo"}"#,
        )
        .unwrap();
        let tab = SavedTab {
            agent: Agent::Claude,
            id: Some("one".into()),
            cwd: PathBuf::from("/repo"),
            title: "tab".into(),
            tab_id: None,
        };
        let state = SavedState {
            tabs: vec![tab.clone()],
            ..SavedState::default()
        };
        save_in(&dir, 1, state).unwrap();
        let saved = take_in(&dir, 1, |_| false).unwrap().unwrap();
        assert_eq!(saved.tabs.len(), 2);
        assert_eq!(saved.tabs[0].id, None);
        assert_eq!(saved.tabs[1], tab);
        assert_eq!(saved.project, Some(PathBuf::from("/repo")));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn keeps_the_last_split_with_its_tabs() {
        let dir = std::env::temp_dir().join(format!("agentz-state-{}", uuid::Uuid::new_v4()));
        let tab = |id: &str| SavedTab {
            agent: Agent::Claude,
            id: Some(id.into()),
            cwd: PathBuf::from("/tmp"),
            title: "tab".into(),
            tab_id: None,
        };
        save_in(
            &dir,
            1,
            SavedState {
                tabs: vec![tab("one"), tab("two")],
                split: Some(SavedSplit {
                    direction: SplitDirection::Down,
                    panes: vec![Some(0), Some(1)],
                    focused: 0,
                    layout: vec![],
                }),
                ..SavedState::default()
            },
        )
        .unwrap();
        // The second window shows "one" too, so the first window's copy
        // goes, and the second window's tabs move down by one.
        save_in(
            &dir,
            1,
            SavedState {
                tabs: vec![tab("three"), tab("one"), tab("four"), tab("five")],
                active: Some(1),
                // Three panes: one on the left, two above each other on
                // the right.
                split: Some(SavedSplit {
                    direction: SplitDirection::Right,
                    panes: vec![Some(0), Some(1), None],
                    focused: 1,
                    layout: vec![
                        SavedPaneNode::Split {
                            direction: SplitDirection::Right,
                            ratio: 0.3,
                        },
                        SavedPaneNode::Pane,
                        SavedPaneNode::Split {
                            direction: SplitDirection::Down,
                            ratio: 0.5,
                        },
                        SavedPaneNode::Pane,
                        SavedPaneNode::Pane,
                    ],
                }),
                hidden_splits: vec![SavedSplit {
                    direction: SplitDirection::Down,
                    panes: vec![Some(2), Some(3)],
                    focused: 0,
                    layout: vec![],
                }],
                ..SavedState::default()
            },
        )
        .unwrap();
        let text = fs::read_to_string(dir.join("open-tabs.json")).unwrap();
        assert!(text.contains(r#""direction":"right""#), "{text}");
        assert!(text.contains(r#"{"kind":"pane"}"#), "{text}");
        // The hidden split, as an older version wrote it, has no layout.
        assert_eq!(text.matches(r#""layout""#).count(), 1, "{text}");
        let saved = take_in(&dir, 1, |_| false).unwrap().unwrap();
        let ids: Vec<_> = saved.tabs.iter().filter_map(|t| t.id.as_deref()).collect();
        assert_eq!(ids, ["two", "three", "one", "four", "five"]);
        assert_eq!(saved.active, Some(2));
        assert_eq!(
            saved.split,
            Some(SavedSplit {
                direction: SplitDirection::Right,
                panes: vec![Some(1), Some(2), None],
                focused: 1,
                layout: vec![
                    SavedPaneNode::Split {
                        direction: SplitDirection::Right,
                        ratio: 0.3,
                    },
                    SavedPaneNode::Pane,
                    SavedPaneNode::Split {
                        direction: SplitDirection::Down,
                        ratio: 0.5,
                    },
                    SavedPaneNode::Pane,
                    SavedPaneNode::Pane,
                ],
            })
        );
        assert_eq!(
            saved.hidden_splits,
            [SavedSplit {
                direction: SplitDirection::Down,
                panes: vec![Some(3), Some(4)],
                focused: 0,
                layout: vec![],
            }]
        );
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn malformed_state_is_not_consumed() {
        let dir = std::env::temp_dir().join(format!("agentz-state-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("open-tabs.json"), b"broken").unwrap();
        assert!(take_in(&dir, 1, |_| false).is_err());
        assert!(dir.join("open-tabs.json").exists());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn live_tabs_come_back_only_when_their_process_is_gone() {
        let dir = std::env::temp_dir().join(format!("agentz-state-{}", uuid::Uuid::new_v4()));
        let tab = |id: &str| SavedTab {
            agent: Agent::Claude,
            id: Some(id.into()),
            cwd: PathBuf::from("/tmp"),
            title: "tab".into(),
            tab_id: None,
        };
        let state = |ids: &[&str]| SavedState {
            tabs: ids.iter().map(|id| tab(id)).collect(),
            active: Some(0),
            ..SavedState::default()
        };
        // Each change replaces the copy; it does not add to it.
        keep_live_in(&dir, 10, state(&["one"])).unwrap();
        keep_live_in(&dir, 10, state(&["one", "two"])).unwrap();
        keep_live_in(&dir, 20, state(&["three"])).unwrap();
        // Process 20 still runs, so its tabs stay where they are.
        let saved = take_in(&dir, 30, |pid| pid == 20).unwrap().unwrap();
        let ids: Vec<_> = saved.tabs.iter().filter_map(|t| t.id.as_deref()).collect();
        assert_eq!(ids, ["one", "two"]);
        assert!(!dir.join(live_name(10)).exists());
        assert!(dir.join(live_name(20)).exists());
        // Quitting saves the tabs and removes the live copy.
        save_in(&dir, 20, state(&["three"])).unwrap();
        assert!(!dir.join(live_name(20)).exists());
        // Closing every tab removes the copy too.
        keep_live_in(&dir, 40, state(&["four"])).unwrap();
        keep_live_in(&dir, 40, SavedState::default()).unwrap();
        assert!(!dir.join(live_name(40)).exists());
        // Tabs saved on quit and live tabs of a crash come back together.
        keep_live_in(&dir, 50, state(&["five"])).unwrap();
        let saved = take_in(&dir, 60, |_| false).unwrap().unwrap();
        let ids: Vec<_> = saved.tabs.iter().filter_map(|t| t.id.as_deref()).collect();
        assert_eq!(ids, ["three", "five"]);
        assert_eq!(saved.active, Some(1));
        assert_eq!(take_in(&dir, 60, |_| false).unwrap(), None);
        fs::remove_dir_all(dir).unwrap();
    }
}
