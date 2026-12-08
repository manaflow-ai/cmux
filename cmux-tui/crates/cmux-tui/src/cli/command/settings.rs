//! Daemon-owned `cmux settings` (and `cmux config`) verbs.
//!
//! These commands use the protocol-v2 settings owner directly. The app
//! control socket has a legacy settings parser too, but routing CRUD here is
//! what keeps CLI writes behind the daemon's schema, managed-key and policy
//! checks.

use cmux_config::Schema;
use serde_json::{Map, Value, json};

use super::values::validate_decimal;
use super::{CommandPlan, Flags, ResourceOperation, Selectors, UsageError, request};

pub(super) fn parse(
    words: &[String],
    flags: &mut Flags,
    argv: Option<&[String]>,
) -> Result<CommandPlan, UsageError> {
    let selectors = Selectors::default();
    let (verb, args) = words.split_first().ok_or_else(|| {
        UsageError::new(
            "unknown or incomplete settings action; run `cmux settings --help` for its actions",
        )
    })?;
    let mut operands = args.to_vec();
    if let Some(argv) = argv {
        operands.extend_from_slice(argv);
    }
    // `--project DIR`: the project layer of DIR (`<project>/.cmux/cmux-next.json`,
    // cmux_config::project) instead of the user's file.
    let project = match flags.take("project") {
        Some(_) if !matches!(verb.as_str(), "get" | "explain" | "set" | "reset" | "unset") => {
            return Err(UsageError::new("--project goes with get, explain, set, reset and unset"));
        }
        Some(folder) => Some(project_folder(&folder)?),
        None => None,
    };
    let key_params = |key: &str| {
        let mut params = key_params(key);
        if let Some(folder) = &project {
            params.insert("project".into(), Value::String(folder.clone()));
        }
        params
    };
    // `reset --group G`: every setting of a section or group (`settings.reset_group`).
    if let Some(group) = flags.take("group") {
        if verb != "reset" || !operands.is_empty() || group.is_empty() {
            return Err(UsageError::new(
                "cmux settings reset --group GROUP takes a section (appearance) or section.group (appearance.sidebar) and no key",
            ));
        }
        let params = recovery_params(flags, [("group", group)])?;
        return request(ResourceOperation::SettingsResetGroup, &selectors, flags, params);
    }
    match (verb.as_str(), operands.as_slice()) {
        // Recovery for every writer (page, palette, CLI, agents, hand edits).
        ("history", []) => {
            request(ResourceOperation::SettingsHistory, &selectors, flags, Map::new())
        }
        ("undo", []) => {
            let params = recovery_params(flags, [])?;
            request(ResourceOperation::SettingsUndo, &selectors, flags, params)
        }
        ("restore", [revision]) => {
            validate_decimal("restore REVISION (from `cmux settings history`)", revision)?;
            let params = recovery_params(flags, [("revision", revision.clone())])?;
            request(ResourceOperation::SettingsRestore, &selectors, flags, params)
        }
        ("get", [key]) => {
            request(ResourceOperation::SettingsGet, &selectors, flags, key_params(key))
        }
        // `explain KEY`: each layer's value, which won, and the last write that touched it.
        ("explain", [key]) => {
            let mut params = key_params(key);
            params.insert("explain".into(), Value::Bool(true));
            request(ResourceOperation::SettingsGet, &selectors, flags, params)
        }
        ("set", [key, value]) => {
            let value =
                serde_json::from_str(value).unwrap_or_else(|_| Value::String(value.clone()));
            let value = clamp_value(resolve_alias(key), value)?;
            let mut params = key_params(key);
            params.insert("value".into(), value);
            request(ResourceOperation::SettingsSet, &selectors, flags, params)
        }
        ("reset" | "unset", [key]) => {
            request(ResourceOperation::SettingsReset, &selectors, flags, key_params(key))
        }
        // `edit EDITS`: several keys in one atomic write (`settings.edit`). EDITS is a JSON
        // array of `{"op": "set"|"set_unset"|"reset"|"reset_unchanged", "key", "value"?}`;
        // `cmux wallpaper` switches modes through it.
        ("edit", [edits]) => {
            let edits: Value = serde_json::from_str(edits).ok().filter(Value::is_array).ok_or_else(
                || {
                    UsageError::new(
                        "cmux settings edit takes a JSON array of edits: [{\"op\":\"set\",\"key\":KEY,\"value\":VALUE}, {\"op\":\"reset\",\"key\":KEY}]",
                    )
                },
            )?;
            let params = Map::from_iter([(String::from("edits"), edits)]);
            request(ResourceOperation::SettingsEdit, &selectors, flags, params)
        }
        _ => Err(UsageError::new(
            "unknown or incomplete settings action; run `cmux settings --help` for its actions",
        )),
    }
}

/// `--project DIR` as the absolute folder the daemon reads (relative to this shell's folder).
fn project_folder(folder: &str) -> Result<String, UsageError> {
    let absolute = std::path::absolute(folder)
        .map_err(|error| UsageError::new(format!("--project {folder}: {error}")))?;
    Ok(absolute.to_string_lossy().into_owned())
}

/// `fields` and `--if-revision N` (the settings revision the caller saw;
/// the owner refuses with revision.conflict when it moved on). The CLI
/// declares no origin: it is `cli`, so a change to a user-only row is
/// refused, as for `cmux settings set` without `--yes`.
fn recovery_params<const N: usize>(
    flags: &mut Flags,
    fields: [(&str, String); N],
) -> Result<Map<String, Value>, UsageError> {
    let mut params: Map<String, Value> =
        fields.into_iter().map(|(name, value)| (name.to_owned(), Value::String(value))).collect();
    if let Some(revision) = flags.take("if-revision") {
        validate_decimal("--if-revision", &revision)?;
        params.insert("if_revision".into(), Value::String(revision));
    }
    Ok(params)
}

/// Short CLI names of settings keys: (alias, key). An alias is never a schema key itself. Both
/// settings parsers read them (this one and the app's, cli/app/settings.rs); they live here
/// because the app's parser is Unix-only and this one builds everywhere.
pub(in crate::cli) const KEY_ALIASES: &[(&str, &str)] = &[("on", "chat.on")];

/// The key `path` names: its key when it is an alias, else `path` itself.
pub(in crate::cli) fn resolve_alias(path: &str) -> &str {
    KEY_ALIASES.iter().find(|(alias, _)| *alias == path).map_or(path, |(_, key)| *key)
}

/// A value the CLI fits into its key's range before sending, saying so on stderr: only
/// `autocloud.localShare` (1 to 99 percent, `acpmux::placement::local_share::clamp`), which the
/// settings owner would refuse out of range. Not a number is a usage error naming the range.
pub(in crate::cli) fn clamp_value(key: &str, value: Value) -> Result<Value, UsageError> {
    use acpmux::placement::local_share;
    if key != local_share::KEY {
        return Ok(value);
    }
    let clamped = local_share::clamp(&value).map_err(UsageError::new)?;
    if let Some(note) = &clamped.note {
        eprintln!("{note}");
    }
    Ok(Value::from(clamped.percent))
}

/// The request's `key`: a CLI alias (`on`) is its schema key, as the app's parser reads it.
fn key_params(key: &str) -> Map<String, Value> {
    let key = resolve_alias(key);
    Map::from_iter([(String::from("key"), Value::String(key.to_owned()))])
}

pub(in crate::cli) struct SettingsList {
    pub section: Option<String>,
    pub keys: bool,
}

impl SettingsList {
    pub(in crate::cli) fn parse(args: &[String]) -> Result<Self, UsageError> {
        let messages = &crate::localization::catalog().app_control;
        let mut options = Self { section: None, keys: false };
        let mut words = args.iter();
        while let Some(word) = words.next() {
            match word.as_str() {
                "--keys" => options.keys = true,
                "--section" if options.section.is_none() => {
                    options.section = Some(
                        words
                            .next()
                            .ok_or_else(|| UsageError::new(messages.settings_usage))?
                            .clone(),
                    );
                }
                _ => return Err(UsageError::new(messages.settings_usage)),
            }
        }
        let schema = Schema::embedded();
        if let Some(name) = &options.section
            && schema.rows_in(Some(name)).next().is_none()
        {
            let mut sections: Vec<&str> =
                schema.rows.iter().map(|row| row.section.as_str()).collect();
            sections.sort_unstable();
            sections.dedup();
            return Err(UsageError::new(
                messages
                    .settings_unknown_section
                    .replace("{section}", name)
                    .replace("{sections}", &sections.join(", ")),
            ));
        }
        Ok(options)
    }
}

pub(super) fn request_list(args: &[String]) -> Result<CommandPlan, UsageError> {
    let options = SettingsList::parse(args)?;
    // Key completion stays local in app/settings.rs. It must never silently
    // turn into a value read if reached through a different parser.
    if options.keys {
        return Err(UsageError::new(crate::localization::catalog().app_control.settings_usage));
    }
    let mut params = Map::new();
    if let Some(section) = options.section {
        params.insert("section".into(), Value::String(section));
    }
    request(ResourceOperation::SettingsList, &Selectors::default(), &mut Flags::default(), params)
}

/// Keep the existing human table concise; JSON retains all owner metadata.
pub(in crate::cli) fn human_rows(rows: &Value) -> Value {
    json!(rows.as_array().map(|rows| {
        rows.iter()
            .map(|row| {
                json!({
                    "key": row.get("key"), "value": row.get("value"), "default": row.get("default"),
                })
            })
            .collect::<Vec<_>>()
    }))
}

#[cfg(test)]
#[path = "settings_tests.rs"]
mod tests;
