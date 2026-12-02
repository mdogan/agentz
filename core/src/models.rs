//! The models and effort levels a session's header offers, and keeping
//! Claude's and Antigravity's defaults when the header changes a session's
//! model.
//!
//! Claude's and Antigravity's `/model` and `/effort` change the session,
//! and also save the choice in the user's settings as the default for new
//! sessions. The header changes only the session: agentz saves the defaults
//! before it types the command and puts them back after the agent wrote its
//! own. Both read the defaults only when a session starts or resumes, so
//! putting them back changes no running session.
//!
//! Codex's `/model` changes only the session, and its models are in its
//! `models_cache.json`. Antigravity's models come from `agy models` and are
//! cached in agentz's cache folder.

use std::collections::BTreeMap;
use std::fs;
use std::io::{self, Read};
use std::os::fd::OwnedFd;
use std::os::unix::{net::UnixStream, process::CommandExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::antigravity;
use crate::sessions::{Agent, claude_dir, codex_home};
use crate::usage::{read_settings, write_json_atomic};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct ModelChoice {
    /// What `/model` takes: an alias like `opus` for Claude, a model's
    /// slug like `gpt-6.2-sol` for Codex, or a base/full slug like
    /// `gemini-4-neon` or `gemini-pro-orchestrator-neon` for Antigravity.
    pub id: String,
    pub name: String,
    pub description: Option<String>,
    /// Its effort levels, lowest first.
    pub efforts: Vec<String>,
    pub default_effort: Option<String>,
}

const CLAUDE_EFFORTS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];
const AGY_EFFORTS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];

/// Claude's aliases name the latest model of each family.
const CLAUDE_MODELS: [(&str, &str, &str); 4] = [
    ("opus", "Opus", "For complex work and everyday tasks"),
    ("fable", "Fable", "For the toughest challenges"),
    ("sonnet", "Sonnet", "Most efficient for simpler tasks"),
    ("haiku", "Haiku", "Fastest for quick answers"),
];

pub fn choices(agent: Agent) -> Vec<ModelChoice> {
    match agent {
        Agent::Claude => CLAUDE_MODELS
            .iter()
            .map(|(id, name, description)| ModelChoice {
                id: id.to_string(),
                name: name.to_string(),
                description: Some(description.to_string()),
                efforts: CLAUDE_EFFORTS.iter().map(|e| e.to_string()).collect(),
                default_effort: None,
            })
            .collect(),
        Agent::Codex => codex_home()
            .and_then(|home| fs::read_to_string(home.join("models_cache.json")).ok())
            .and_then(|text| serde_json::from_str::<Value>(&text).ok())
            .map(|v| codex_choices(&v))
            .unwrap_or_default(),
        Agent::Antigravity => cached_antigravity_choices(),
        Agent::Shell | Agent::Git => Vec::new(),
    }
}

/// `{"models": [{"slug", "display_name", "description", "visibility",
/// "priority", "default_reasoning_level", "supported_reasoning_levels":
/// [{"effort"}]}]}`. The ones Codex's own picker lists, in its order.
fn codex_choices(v: &Value) -> Vec<ModelChoice> {
    let text = |v: &Value| v.as_str().filter(|s| !s.is_empty()).map(str::to_string);
    let mut models: Vec<(i64, ModelChoice)> = v["models"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|m| m["visibility"] == "list")
        .filter_map(|m| {
            let id = text(&m["slug"])?;
            Some((
                m["priority"].as_i64().unwrap_or(i64::MAX),
                ModelChoice {
                    name: text(&m["display_name"]).unwrap_or_else(|| id.clone()),
                    id,
                    description: text(&m["description"]),
                    efforts: m["supported_reasoning_levels"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|l| text(&l["effort"]))
                        .collect(),
                    default_effort: text(&m["default_reasoning_level"]),
                },
            ))
        })
        .collect();
    models.sort_by_key(|(priority, _)| *priority);
    models.into_iter().map(|(_, m)| m).collect()
}

/// Codex's default model and effort level, from the top of its
/// `config.toml`: what a new session runs until its rollout says.
pub fn codex_defaults() -> (Option<String>, Option<String>) {
    let text = codex_home()
        .and_then(|home| fs::read_to_string(home.join("config.toml")).ok())
        .unwrap_or_default();
    codex_defaults_in(&text)
}

/// `model = "..."` and `model_reasoning_effort = "..."`, before the first
/// table. Enough TOML for what Codex writes there.
fn codex_defaults_in(text: &str) -> (Option<String>, Option<String>) {
    let (mut model, mut effort) = (None, None);
    for line in text.lines() {
        let line = line.trim();
        if line.starts_with('[') {
            break;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        let Some((value, _)) = value
            .trim()
            .strip_prefix('"')
            .and_then(|v| v.split_once('"'))
        else {
            continue;
        };
        match key.trim() {
            "model" => model = Some(value.to_string()),
            "model_reasoning_effort" => effort = Some(value.to_string()),
            _ => {}
        }
    }
    (model, effort)
}

// ---------- Claude's defaults ----------

/// The settings `/model` and `/effort` save: `model`, `effortLevel`, and
/// `modelSettings.<model>.effortLevel`.
#[derive(Debug, PartialEq, Serialize, Deserialize)]
struct Defaults {
    model: Option<Value>,
    effort: Option<Value>,
    /// Each entry of `modelSettings`, with its effort level if it has one.
    /// None when there is no `modelSettings`.
    efforts: Option<BTreeMap<String, Option<Value>>>,
}

impl Defaults {
    fn of(settings: &Value) -> Self {
        Self {
            model: settings.get("model").cloned(),
            effort: settings.get("effortLevel").cloned(),
            efforts: settings["modelSettings"].as_object().map(|models| {
                models
                    .iter()
                    .map(|(k, v)| (k.clone(), v.get("effortLevel").cloned()))
                    .collect()
            }),
        }
    }

    /// Puts these defaults in `settings`, and keeps the rest.
    fn apply(&self, settings: &mut Value) {
        let Some(top) = settings.as_object_mut() else {
            return;
        };
        set(top, "model", self.model.clone());
        set(top, "effortLevel", self.effort.clone());
        let Some(saved) = &self.efforts else {
            // Claude made `modelSettings`: drop the effort levels it put
            // there, and the entries left empty.
            if let Some(models) = top.get_mut("modelSettings").and_then(Value::as_object_mut) {
                for entry in models.values_mut() {
                    if let Some(entry) = entry.as_object_mut() {
                        entry.remove("effortLevel");
                    }
                }
                models.retain(|_, v| v.as_object().is_none_or(|o| !o.is_empty()));
                if models.is_empty() {
                    top.remove("modelSettings");
                }
            }
            return;
        };
        let Some(models) = top
            .entry("modelSettings")
            .or_insert_with(|| Value::Object(Default::default()))
            .as_object_mut()
        else {
            return;
        };
        // Entries Claude added: keep what else it put there.
        let added: Vec<String> = models
            .keys()
            .filter(|k| !saved.contains_key(*k))
            .cloned()
            .collect();
        for key in added {
            if let Some(entry) = models.get_mut(&key).and_then(Value::as_object_mut) {
                entry.remove("effortLevel");
                if entry.is_empty() {
                    models.remove(&key);
                }
            }
        }
        for (key, effort) in saved {
            match models.get_mut(key).and_then(Value::as_object_mut) {
                Some(entry) => set(entry, "effortLevel", effort.clone()),
                None => {
                    if let Some(effort) = effort {
                        models.insert(key.clone(), serde_json::json!({ "effortLevel": effort }));
                    }
                }
            }
        }
    }
}

fn set(map: &mut serde_json::Map<String, Value>, key: &str, value: Option<Value>) {
    match value {
        Some(value) => {
            map.insert(key.to_string(), value);
        }
        None => {
            map.remove(key);
        }
    }
}

/// Claude's defaults as they are now, to give to `restore_claude_defaults`.
pub fn claude_defaults() -> Option<String> {
    claude_defaults_in(&claude_dir()?)
}

fn claude_defaults_in(config_dir: &Path) -> Option<String> {
    let settings = read_settings(&config_dir.join("settings.json")).ok()?;
    serde_json::to_string(&Defaults::of(&settings)).ok()
}

/// Puts back the defaults `claude_defaults` returned, if Claude changed
/// them since. Only those settings: the others stay as they are now. True
/// if it wrote the file.
pub fn restore_claude_defaults(saved: &str) -> anyhow::Result<bool> {
    let dir = claude_dir().ok_or_else(|| anyhow::anyhow!("no Claude folder"))?;
    restore_claude_defaults_in(&dir, saved)
}

fn restore_claude_defaults_in(config_dir: &Path, saved: &str) -> anyhow::Result<bool> {
    let saved: Defaults = serde_json::from_str(saved)?;
    let path = config_dir.join("settings.json");
    let mut settings = read_settings(&path)?;
    if Defaults::of(&settings) == saved {
        return Ok(false);
    }
    saved.apply(&mut settings);
    write_json_atomic(&path, &settings)?;
    Ok(true)
}

// ---------- Antigravity's models and defaults ----------

fn antigravity_models_cache() -> Option<PathBuf> {
    Some(
        dirs::cache_dir()?
            .join("agentz")
            .join("antigravity-models.json"),
    )
}

fn cached_antigravity_choices() -> Vec<ModelChoice> {
    antigravity_models_cache()
        .and_then(|path| fs::read_to_string(path).ok())
        .and_then(|text| serde_json::from_str::<Vec<ModelChoice>>(&text).ok())
        .unwrap_or_default()
}

/// Runs `agy models`, updates the cache if it succeeded, and returns the
/// available models. On failure the caller can keep showing the last list.
pub fn refresh_antigravity_choices() -> Option<Vec<ModelChoice>> {
    let timeout = Duration::from_secs(8);
    let output = model_command(Command::new("agy").arg("models"), timeout)
        .or_else(|e| {
            if e.kind() == std::io::ErrorKind::NotFound
                && let Some(bin) = antigravity::home().map(|h| h.join("bin").join("agy"))
            {
                model_command(Command::new(bin).arg("models"), timeout)
            } else {
                Err(e)
            }
        })
        .ok()?;
    let parsed = parse_antigravity_models(std::str::from_utf8(&output).ok()?);
    if parsed.is_empty() {
        return None;
    }
    if let Some(path) = antigravity_models_cache() {
        let _ = write_json_atomic(&path, &parsed);
    }
    Some(parsed)
}

fn model_command(command: &mut Command, timeout: Duration) -> io::Result<Vec<u8>> {
    let (mut reader, writer) = UnixStream::pair()?;
    reader.set_nonblocking(true)?;
    let mut child = command
        .stdin(Stdio::null())
        .stdout(OwnedFd::from(writer))
        .stderr(Stdio::null())
        .process_group(0)
        .spawn()?;
    // Command retains its stdout handle. Release it so the reader sees EOF.
    command.stdout(Stdio::null());
    let deadline = Instant::now() + timeout;
    let mut output = Vec::new();
    let mut buffer = [0; 8192];
    let error = loop {
        match reader.read(&mut buffer) {
            Ok(0) => match child.try_wait() {
                Ok(Some(status)) if status.success() => return Ok(output),
                Ok(Some(status)) => return Err(io::Error::other(status.to_string())),
                Ok(None) => {}
                Err(error) => break error,
            },
            Ok(n) => {
                output.extend_from_slice(&buffer[..n]);
                if output.len() > 1024 * 1024 {
                    break io::Error::other("model list exceeded 1 MiB");
                }
                if Instant::now() < deadline {
                    continue;
                }
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {}
            Err(error) => break error,
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            break io::Error::new(io::ErrorKind::TimedOut, "agy models timed out");
        }
        std::thread::sleep(remaining.min(Duration::from_millis(20)));
    };
    // `agy models` can launch a language server that inherits stdout.
    // SAFETY: the child was spawned as the leader of its own process group.
    unsafe { libc::kill(-(child.id() as i32), libc::SIGKILL) };
    let _ = child.wait();
    Err(error)
}

/// Parses `agy models` output (`<slug>  <Label>`) into grouped choices.
/// Variants whose label ends with `(<Effort>)` and slug ends with `-<effort>`
/// are combined into one choice with its supported effort levels in order.
fn parse_antigravity_models(text: &str) -> Vec<ModelChoice> {
    let mut choices: Vec<ModelChoice> = Vec::new();
    for raw_line in text.lines() {
        let line = raw_line.rsplit('\r').next().unwrap_or(raw_line).trim();
        let Some((slug, rest)) = line.split_once(char::is_whitespace) else {
            continue;
        };
        let label = rest.trim();
        if slug.is_empty() || label.is_empty() {
            continue;
        }
        if let Some((base_slug, base_name, effort)) = parse_antigravity_effort_variant(slug, label)
        {
            if let Some(existing) = choices.iter_mut().find(|c| c.id == base_slug) {
                if !existing.efforts.iter().any(|e| e == effort) {
                    existing.efforts.push(effort.to_string());
                }
            } else {
                choices.push(ModelChoice {
                    id: base_slug.to_string(),
                    name: base_name.to_string(),
                    description: None,
                    efforts: vec![effort.to_string()],
                    default_effort: None,
                });
            }
        } else if !choices.iter().any(|c| c.id == slug) {
            choices.push(ModelChoice {
                id: slug.to_string(),
                name: label.to_string(),
                description: None,
                efforts: Vec::new(),
                default_effort: None,
            });
        }
    }
    for choice in &mut choices {
        if !choice.efforts.is_empty() {
            choice.efforts.sort_by_key(|e| {
                AGY_EFFORTS
                    .iter()
                    .position(|k| k == e)
                    .unwrap_or(AGY_EFFORTS.len())
            });
            choice.default_effort = if choice.efforts.iter().any(|e| e == "medium") {
                Some("medium".to_string())
            } else {
                choice.efforts.first().cloned()
            };
        }
    }
    choices
}

fn parse_antigravity_effort_variant<'a>(
    slug: &'a str,
    label: &'a str,
) -> Option<(&'a str, &'a str, &'static str)> {
    let (base_name, suffix) = label.strip_suffix(')')?.rsplit_once(" (")?;
    let effort = *AGY_EFFORTS
        .iter()
        .find(|&&e| suffix.eq_ignore_ascii_case(e))?;
    let base_slug = slug.strip_suffix(effort)?.strip_suffix('-')?;
    (!base_slug.is_empty() && !base_name.is_empty()).then_some((base_slug, base_name, effort))
}

/// Splits an Antigravity model label like `"Gemini 4 Neon (Medium)"` into
/// `(name, effort)`. Labels without a known effort suffix, like
/// `"Orchestrator (Neon)"`, keep their full name and `None` effort.
fn split_antigravity_label(label: &str) -> (String, Option<String>) {
    if let Some((base, suffix)) = label.strip_suffix(')').and_then(|n| n.rsplit_once(" ("))
        && let Some(&effort) = AGY_EFFORTS
            .iter()
            .find(|&&e| suffix.eq_ignore_ascii_case(e))
        && !base.is_empty()
    {
        return (base.to_string(), Some(effort.to_string()));
    }
    (label.to_string(), None)
}

/// Antigravity's default model from `~/.gemini/antigravity-cli/settings.json`:
/// `(model_label, model_name, effort)`, for a brand new session before its
/// first prompt.
pub fn antigravity_default_model() -> (Option<String>, Option<String>, Option<String>) {
    antigravity::home()
        .map(|home| antigravity_default_model_in(&home))
        .unwrap_or((None, None, None))
}

fn antigravity_default_model_in(home: &Path) -> (Option<String>, Option<String>, Option<String>) {
    let Ok(settings) = read_settings(&home.join("settings.json")) else {
        return (None, None, None);
    };
    let Some(label) = settings["model"].as_str().filter(|s| !s.is_empty()) else {
        return (None, None, None);
    };
    let (name, effort) = split_antigravity_label(label);
    (Some(label.to_string()), Some(name), effort)
}

/// The setting `agy`'s `/model` and `/effort` save: `model`.
#[derive(Debug, PartialEq, Serialize, Deserialize)]
struct AntigravityDefaults {
    model: Option<Value>,
}

impl AntigravityDefaults {
    fn of(settings: &Value) -> Self {
        Self {
            model: settings.get("model").cloned(),
        }
    }

    fn apply(&self, settings: &mut Value) {
        let Some(top) = settings.as_object_mut() else {
            return;
        };
        set(top, "model", self.model.clone());
    }
}

/// Antigravity's default model as it is now, to give to
/// `restore_antigravity_defaults`.
pub fn antigravity_defaults() -> Option<String> {
    antigravity_defaults_in(&antigravity::home()?)
}

fn antigravity_defaults_in(home: &Path) -> Option<String> {
    let settings = read_settings(&home.join("settings.json")).ok()?;
    serde_json::to_string(&AntigravityDefaults::of(&settings)).ok()
}

/// Puts back the default `antigravity_defaults` returned, if `agy` changed
/// it since. Only `model`: the rest stays as it is now. True if it wrote the
/// file.
pub fn restore_antigravity_defaults(saved: &str) -> anyhow::Result<bool> {
    let dir = antigravity::home().ok_or_else(|| anyhow::anyhow!("no Antigravity folder"))?;
    restore_antigravity_defaults_in(&dir, saved)
}

fn restore_antigravity_defaults_in(home: &Path, saved: &str) -> anyhow::Result<bool> {
    let saved: AntigravityDefaults = serde_json::from_str(saved)?;
    let path = home.join("settings.json");
    let mut settings = read_settings(&path)?;
    if AntigravityDefaults::of(&settings) == saved {
        return Ok(false);
    }
    saved.apply(&mut settings);
    write_json_atomic(&path, &settings)?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn model_discovery_drains_stdout_and_bounds_inherited_handles() {
        let mut complete = Command::new("/bin/sh");
        complete.args(["-c", "printf 'model\tModel Name\n'"]);
        assert_eq!(
            model_command(&mut complete, Duration::from_secs(3)).unwrap(),
            b"model\tModel Name\n"
        );

        let mut hangs = Command::new("/bin/sh");
        // The shell exits, but the child still holds stdout open.
        hangs.args(["-c", "/bin/sleep 30 &"]);
        assert_eq!(
            model_command(&mut hangs, Duration::from_millis(150))
                .unwrap_err()
                .kind(),
            io::ErrorKind::TimedOut
        );
    }

    fn temp_dir() -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("agentz-models-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn claude_defaults_come_back_and_the_rest_stays() {
        let dir = temp_dir();
        let path = dir.join("settings.json");
        let before = r#"{
  "theme": "dark",
  "model": "opus",
  "modelSettings": {
    "claude-opus-5-5": {
      "effortLevel": "high",
      "autoCompactWindow": 400000
    },
    "claude-fable-5-2": {
      "autoCompactWindow": 400000
    }
  },
  "effortLevel": "xhigh"
}
"#;
        fs::write(&path, before).unwrap();
        let saved = claude_defaults_in(&dir).unwrap();
        assert!(!restore_claude_defaults_in(&dir, &saved).unwrap());

        // What `/model sonnet` and `/effort low` write, and a setting the
        // user changed meanwhile.
        let mut v: Value = serde_json::from_str(before).unwrap();
        v["model"] = "sonnet".into();
        v["theme"] = "light".into();
        v["modelSettings"]["claude-sonnet-5-5"] = serde_json::json!({ "effortLevel": "low" });
        v["modelSettings"]["claude-fable-5-2"]["effortLevel"] = "max".into();
        v["modelSettings"]["claude-opus-5-5"]["effortLevel"] = "low".into();
        fs::write(&path, serde_json::to_string_pretty(&v).unwrap()).unwrap();

        assert!(restore_claude_defaults_in(&dir, &saved).unwrap());
        let after = fs::read_to_string(&path).unwrap();
        // In the same order as before, with the user's change.
        assert_eq!(after, before.replace("\"dark\"", "\"light\""));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn claude_defaults_that_were_not_set_are_removed() {
        let dir = temp_dir();
        let path = dir.join("settings.json");
        fs::write(&path, "{\"theme\": \"dark\"}").unwrap();
        let saved = claude_defaults_in(&dir).unwrap();
        fs::write(
            &path,
            r#"{"theme": "dark", "model": "sonnet", "modelSettings": {"claude-sonnet-5-5": {"effortLevel": "low"}}}"#,
        )
        .unwrap();
        assert!(restore_claude_defaults_in(&dir, &saved).unwrap());
        let v: Value = serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(v, serde_json::json!({ "theme": "dark" }));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn codex_defaults_are_at_the_top_of_its_config() {
        let config = "model = \"gpt-6.2-astra\"\n# model = \"other\"\nmodel_reasoning_effort = \"xhigh\" # comment\n\n[profiles.fast]\nmodel = \"gpt-6.2-sol\"\n";
        assert_eq!(
            codex_defaults_in(config),
            (Some("gpt-6.2-astra".into()), Some("xhigh".into()))
        );
        assert_eq!(codex_defaults_in(""), (None, None));
    }

    #[test]
    fn codex_models_in_its_pickers_order() {
        let v = serde_json::json!({ "models": [
            { "slug": "b", "display_name": "B", "visibility": "list", "priority": 2,
              "supported_reasoning_levels": [{ "effort": "low" }, { "effort": "high" }] },
            { "slug": "hidden", "visibility": "hide", "priority": 0 },
            { "slug": "a", "display_name": "A", "description": "Fast", "visibility": "list", "priority": 1,
              "default_reasoning_level": "low", "supported_reasoning_levels": [{ "effort": "low" }] },
        ]});
        let models = codex_choices(&v);
        assert_eq!(
            models.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(),
            ["a", "b"]
        );
        assert_eq!(models[0].description.as_deref(), Some("Fast"));
        assert_eq!(models[0].default_effort.as_deref(), Some("low"));
        assert_eq!(models[1].efforts, ["low", "high"]);
    }

    #[test]
    fn antigravity_models_group_effort_variants_and_keep_fixed_models() {
        let output = "\r⠋ Fetching available models...\rgemini-4-neon-high             Gemini 4 Neon (High)\n\
gemini-4-neon-xhigh            Gemini 4 Neon (XHigh)\n\
gemini-4-neon-medium           Gemini 4 Neon (Medium)\n\
gemini-4-neon-low              Gemini 4 Neon (Low)\n\
gemini-4-carbon-medium         Gemini 4 Carbon (Medium)\n\
gemini-4-carbon-high           Gemini 4 Carbon (High)\n\
gemini-4-carbon-low            Gemini 4 Carbon (Low)\n\
gemini-pro-orchestrator-neon   Orchestrator (Neon)\n\
gemini-pro-orchestrator        Orchestrator (Carbon)\n\
claude-opus-5-5-low            Claude Opus 5.5 (Low)\n\
claude-opus-5-5-high           Claude Opus 5.5 (High)\n";
        let models = parse_antigravity_models(output);
        assert_eq!(
            models.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(),
            [
                "gemini-4-neon",
                "gemini-4-carbon",
                "gemini-pro-orchestrator-neon",
                "gemini-pro-orchestrator",
                "claude-opus-5-5",
            ]
        );
        assert_eq!(models[0].name, "Gemini 4 Neon");
        assert_eq!(models[0].efforts, ["low", "medium", "high", "xhigh"]);
        assert_eq!(models[0].default_effort.as_deref(), Some("medium"));

        assert_eq!(models[1].name, "Gemini 4 Carbon");
        assert_eq!(models[1].efforts, ["low", "medium", "high"]);
        assert_eq!(models[1].default_effort.as_deref(), Some("medium"));

        assert_eq!(models[2].name, "Orchestrator (Neon)");
        assert!(models[2].efforts.is_empty());
        assert_eq!(models[2].default_effort, None);

        assert_eq!(models[4].name, "Claude Opus 5.5");
        assert_eq!(models[4].efforts, ["low", "high"]);
        assert_eq!(models[4].default_effort.as_deref(), Some("low"));
    }

    #[test]
    fn antigravity_default_model_splits_label_and_effort() {
        let dir = temp_dir();
        let path = dir.join("settings.json");

        fs::write(&path, r#"{"model": "Gemini 4 Neon (Medium)"}"#).unwrap();
        assert_eq!(
            antigravity_default_model_in(&dir),
            (
                Some("Gemini 4 Neon (Medium)".into()),
                Some("Gemini 4 Neon".into()),
                Some("medium".into()),
            )
        );

        fs::write(&path, r#"{"model": "Orchestrator (Neon)"}"#).unwrap();
        assert_eq!(
            antigravity_default_model_in(&dir),
            (
                Some("Orchestrator (Neon)".into()),
                Some("Orchestrator (Neon)".into()),
                None,
            )
        );

        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn antigravity_defaults_come_back_and_the_rest_stays() {
        let dir = temp_dir();
        let path = dir.join("settings.json");
        let before =
            "{\n  \"colorScheme\": \"dark\",\n  \"model\": \"Gemini 4 Neon (Medium)\"\n}\n";
        fs::write(&path, before).unwrap();
        let saved = antigravity_defaults_in(&dir).unwrap();
        assert!(!restore_antigravity_defaults_in(&dir, &saved).unwrap());

        fs::write(
            &path,
            "{\n  \"colorScheme\": \"light\",\n  \"model\": \"Gemini 4 Carbon (High)\"\n}\n",
        )
        .unwrap();
        assert!(restore_antigravity_defaults_in(&dir, &saved).unwrap());
        let after = fs::read_to_string(&path).unwrap();
        assert_eq!(after, before.replace("\"dark\"", "\"light\""));

        // When model was not set before, it is removed again.
        fs::write(&path, "{\"colorScheme\": \"dark\"}").unwrap();
        let unset = antigravity_defaults_in(&dir).unwrap();
        fs::write(
            &path,
            "{\"colorScheme\": \"dark\", \"model\": \"Gemini 4 Carbon (High)\"}",
        )
        .unwrap();
        assert!(restore_antigravity_defaults_in(&dir, &unset).unwrap());
        let v: Value = serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(v, serde_json::json!({ "colorScheme": "dark" }));
        fs::remove_dir_all(dir).unwrap();
    }
}
