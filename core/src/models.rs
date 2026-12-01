//! The models and effort levels a session's header offers, and keeping
//! Claude's defaults when the header changes a session's model.
//!
//! Claude's `/model` and `/effort` change the session, and also save the
//! choice in the user's settings as the default for new sessions. The
//! header changes only the session: agentz saves the defaults before it
//! types the command and puts them back after Claude wrote its own. Claude
//! reads the defaults only when a session starts or resumes, so putting
//! them back changes no running session.
//!
//! Codex's `/model` changes only the session, and its models are in its
//! `models_cache.json`.

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::sessions::{Agent, claude_dir, codex_home};
use crate::usage::{read_settings, write_json_atomic};

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct ModelChoice {
    /// What `/model` takes: an alias like `opus` for Claude, a model's
    /// slug like `gpt-6.2-sol` for Codex.
    pub id: String,
    pub name: String,
    pub description: Option<String>,
    /// Its effort levels, lowest first.
    pub efforts: Vec<String>,
    pub default_effort: Option<String>,
}

const CLAUDE_EFFORTS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];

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
        Agent::Antigravity | Agent::Shell | Agent::Git => Vec::new(),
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

#[cfg(test)]
mod tests {
    use super::*;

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
}
