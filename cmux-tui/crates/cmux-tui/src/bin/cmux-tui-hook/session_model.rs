//! The model, effort and permission mode an agent session runs with, kept
//! in its ledger line and put back on its resume command
//! (docs/program-resume.md, "Model and effort").
//!
//! Lawrence, 2026-12-02: agy sessions resumed with `agy --conversation <id>`
//! ran Claude Opus 5.5 instead of Gemini 4 Neon (High). A CLI resumed with
//! no `--model` takes its current default, and agy keeps one default for
//! every session (`~/.gemini/antigravity-cli/settings.json` "model", the
//! last model any session picked). The resume names the session's own model
//! instead.
//!
//! Where each value comes from, first found wins:
//! - the hook payload (`model`, a string or an object with `id`; `effort`,
//!   `reasoning_effort`, `effort_level`);
//! - the CLI process's own flags (`--model X`, `--model=X`, `-m X`; the
//!   CLI's effort flag; codex `-c model=X` and `-c model_reasoning_effort=X`);
//! - for agy only, its settings file's model at session start, as a model
//!   id (`Gemini 4 Neon (High)` is `gemini-4-neon-high`).
//!
//! The permission flag a CLI was started with (`--dangerously-skip-
//! permissions`, `--yolo`) is kept too, from a fixed list per CLI: a resume
//! that asks again for every tool is not the session the person had. No
//! other flag is kept: a flag may carry a prompt, a path or a secret.

use serde_json::Value;

/// How a CLI takes its reasoning effort.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum EffortFlag {
    /// It has no effort setting of its own.
    None,
    /// A flag that takes the level (`--effort high`, `--thinking high`).
    Flag(&'static str),
    /// codex: `-c model_reasoning_effort=high`.
    CodexConfig,
}

/// The flags of one CLI.
struct Flags {
    /// The model flag, and its short form.
    model: Option<(&'static str, Option<&'static str>)>,
    effort: EffortFlag,
    /// Permission flags kept as they were given.
    permission: &'static [&'static str],
}

fn flags(cli: &str) -> Flags {
    match cli {
        "claude" => Flags {
            model: Some(("--model", None)),
            effort: EffortFlag::Flag("--effort"),
            permission: &["--dangerously-skip-permissions"],
        },
        "codex" => Flags {
            model: Some(("--model", Some("-m"))),
            effort: EffortFlag::CodexConfig,
            permission: &["--yolo", "--dangerously-bypass-approvals-and-sandbox", "--full-auto"],
        },
        "gemini" => Flags {
            model: Some(("--model", Some("-m"))),
            effort: EffortFlag::None,
            permission: &["--yolo", "-y"],
        },
        "antigravity" => Flags {
            model: Some(("--model", None)),
            effort: EffortFlag::Flag("--effort"),
            permission: &["--dangerously-skip-permissions"],
        },
        "cursor" => Flags {
            model: Some(("--model", None)),
            effort: EffortFlag::None,
            permission: &["--force", "-f", "--yolo"],
        },
        "pi" => Flags {
            model: Some(("--model", None)),
            effort: EffortFlag::Flag("--thinking"),
            permission: &[],
        },
        "opencode" => Flags {
            model: Some(("--model", Some("-m"))),
            effort: EffortFlag::None,
            permission: &["--auto"],
        },
        _ => Flags { model: None, effort: EffortFlag::None, permission: &[] },
    }
}

/// What a session runs with.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct SessionModel {
    pub(crate) model: Option<String>,
    pub(crate) effort: Option<String>,
    /// Permission flags, as given.
    pub(crate) permission: Vec<String>,
}

/// A model a resume may name: 1-128 of `[A-Za-z0-9._:/@+,=[]-]`, not
/// starting with `-` (so it is never read as a flag).
pub(crate) fn usable_model(model: &str) -> bool {
    (1..=128).contains(&model.len())
        && !model.starts_with('-')
        && model.bytes().all(|b| b.is_ascii_alphanumeric() || b"._:/@+,=[]-".contains(&b))
}

/// An effort level: 2-10 lowercase letters (`low`, `xhigh`, `minimal`).
pub(crate) fn usable_effort(effort: &str) -> bool {
    (2..=10).contains(&effort.len()) && effort.bytes().all(|b| b.is_ascii_lowercase())
}

impl SessionModel {
    /// The session of CLI `cli` from its hook payload `native`, its process
    /// `argv` (the program word first) and, for agy, its settings file
    /// `agy_settings`.
    pub(crate) fn read(
        cli: &str,
        native: &Value,
        argv: &[String],
        agy_settings: Option<&Value>,
    ) -> Self {
        let flags = flags(cli);
        let from_argv = from_argv(&flags, argv);
        let model = payload_model(native)
            .or(from_argv.model)
            .or_else(|| (cli == "antigravity").then(|| agy_settings.and_then(agy_model)).flatten())
            .filter(|model| usable_model(model));
        let effort = payload_effort(native)
            .or(from_argv.effort)
            .map(|effort| effort.to_ascii_lowercase())
            .filter(|effort| usable_effort(effort));
        Self { model, effort, permission: from_argv.permission }
    }

    /// The flags that start CLI `cli` on this model, effort and permission
    /// mode, after its resume words.
    pub(crate) fn resume_flags(&self, cli: &str) -> Vec<String> {
        let flags = flags(cli);
        let mut words = Vec::new();
        if let (Some((flag, _)), Some(model)) = (flags.model, self.model.as_deref())
            && usable_model(model)
        {
            words.extend([flag.to_string(), model.to_string()]);
        }
        if let Some(effort) = self.effort.as_deref().filter(|effort| usable_effort(effort)) {
            match flags.effort {
                EffortFlag::None => {}
                EffortFlag::Flag(flag) => words.extend([flag.to_string(), effort.to_string()]),
                EffortFlag::CodexConfig => {
                    words.extend(["-c".to_string(), format!("model_reasoning_effort={effort}")]);
                }
            }
        }
        for flag in &self.permission {
            if flags.permission.contains(&flag.as_str()) && !words.contains(flag) {
                words.push(flag.clone());
            }
        }
        words
    }

    /// The fields of the ledger line.
    pub(crate) fn ledger_fields(&self) -> (Option<&str>, Option<&str>, &[String]) {
        (self.model.as_deref(), self.effort.as_deref(), &self.permission)
    }

    /// Read back from a ledger line: each value checked again, since any
    /// file in the folder can hold a line.
    pub(crate) fn from_ledger_line(cli: &str, line: &Value) -> Self {
        let allowed = flags(cli).permission;
        Self {
            model: line["model"].as_str().filter(|model| usable_model(model)).map(str::to_string),
            effort: line["effort"]
                .as_str()
                .filter(|effort| usable_effort(effort))
                .map(str::to_string),
            permission: line["permission"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .filter(|flag| allowed.contains(flag))
                .map(str::to_string)
                .collect(),
        }
    }
}

fn payload_model(native: &Value) -> Option<String> {
    let model = native.get("model")?;
    model
        .as_str()
        .or_else(|| model.get("id").and_then(Value::as_str))
        .filter(|model| !model.is_empty())
        .map(str::to_string)
}

fn payload_effort(native: &Value) -> Option<String> {
    ["effort", "reasoning_effort", "effort_level"].iter().find_map(|key| {
        let value = native.get(*key)?;
        value
            .as_str()
            .or_else(|| value.get("level").and_then(Value::as_str))
            .filter(|effort| !effort.is_empty())
            .map(str::to_string)
    })
}

/// The model, effort and permission flags in a CLI's own argv. A value
/// flag's value is the next word, or follows `=` in the same word. Words
/// after `--` are not flags.
fn from_argv(flags: &Flags, argv: &[String]) -> SessionModel {
    let mut found = SessionModel::default();
    let mut words = argv.iter().skip(1);
    while let Some(word) = words.next() {
        if word == "--" {
            break;
        }
        let (name, inline) = match word.split_once('=') {
            Some((name, value)) if name.starts_with("--") => (name, Some(value.to_string())),
            _ => (word.as_str(), None),
        };
        let value = || inline.clone().or_else(|| words.clone().next().cloned());
        let is_model = flags.model.is_some_and(|(long, short)| name == long || Some(name) == short);
        if is_model {
            found.model = value();
        } else if matches!(flags.effort, EffortFlag::Flag(flag) if flag == name) {
            found.effort = value();
        } else if matches!(flags.effort, EffortFlag::CodexConfig)
            && (name == "-c" || name == "--config")
        {
            let setting = value().unwrap_or_default();
            if let Some(effort) = setting.strip_prefix("model_reasoning_effort=") {
                found.effort = Some(effort.trim_matches('"').to_string());
            } else if let Some(model) = setting.strip_prefix("model=") {
                found.model = Some(model.trim_matches('"').to_string());
            }
        } else if flags.permission.contains(&name) && inline.is_none() {
            if !found.permission.iter().any(|kept| kept == name) {
                found.permission.push(name.to_string());
            }
            continue;
        } else {
            continue;
        }
        // The value was the next word: step over it.
        if inline.is_none() {
            words.next();
        }
    }
    found
}

/// agy's settings model as a model id: `Gemini 4 Neon (High)` is
/// `gemini-4-neon-high`, `Claude Opus 5.5 (Medium)` is
/// `claude-opus-5-5-medium` (the ids `agy models` lists). `None` for a
/// label that does not end in a level in parentheses.
pub(crate) fn agy_model(settings: &Value) -> Option<String> {
    let label = settings.get("model")?.as_str()?.trim();
    let (name, level) = label.strip_suffix(')')?.rsplit_once(" (")?;
    let id = format!("{name} {level}")
        .to_ascii_lowercase()
        .replace('.', "-")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join("-");
    (id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')).then_some(id)
}

/// agy's settings file, read when the session starts.
pub(crate) fn agy_settings() -> Option<Value> {
    let home = std::env::var_os("HOME")?;
    let path = std::path::Path::new(&home).join(".gemini/antigravity-cli/settings.json");
    let text = std::fs::read_to_string(path).ok()?;
    serde_json::from_str(&text).ok()
}

#[cfg(test)]
#[path = "session_model_tests.rs"]
mod tests;
