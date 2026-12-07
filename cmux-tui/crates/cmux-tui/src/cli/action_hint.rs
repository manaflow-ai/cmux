//! A cataloged CLI name that is not a CLI verb (plans/cmux-next/actions.md):
//! every catalog action has a `cli_name`, but only the actions the CLI offers
//! run as `cmux <noun> <verb>`. For the others (`cli` is an exemption, such as
//! guiOnly) the CLI tells the user to run them with `cmux action run <id>`,
//! instead of a bare usage error.

use std::collections::HashMap;
use std::sync::OnceLock;

use cmux_tui_core::packed_catalogs::ACTION_SURFACES;
use serde_json::Value;

use super::OutputMode;

/// EX_USAGE: the words named an action, but not as a verb.
pub(super) const EXIT_CODE: i32 = 64;

fn non_verbs() -> &'static HashMap<String, String> {
    static NON_VERBS: OnceLock<HashMap<String, String>> = OnceLock::new();
    NON_VERBS.get_or_init(|| {
        let doc: Value = serde_json::from_str(&ACTION_SURFACES.inflate()).unwrap_or(Value::Null);
        doc["actions"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|action| action["cli"] != "offered")
            .filter_map(|action| {
                Some((action["cli_name"].as_str()?.to_owned(), action["id"].as_str()?.to_owned()))
            })
            .collect()
    })
}

/// Whether the app action named `action` (its id or its CLI name) takes an argument called `argument`
/// (plans/cmux-next/action-surfaces.json `args`).
pub(super) fn action_takes_argument(action: &str, argument: &str) -> bool {
    action_arguments(action).is_some_and(|names| names.iter().any(|name| name == argument))
}

/// Argument names the app takes for another (ControlRouter+Validation.swift `renamedArguments`).
const RENAMED_ARGUMENTS: &[(&str, &str)] = &[("room", "space"), ("machine", "host")];

/// `prompt-id`, `prompt_id` and `promptId` as one name, as the app folds them.
fn folded(name: &str) -> String {
    name.chars().filter(|c| !matches!(c, '-' | '_')).flat_map(char::to_lowercase).collect()
}

/// Whether the CLI refuses argument `key` for `action` before it reaches the app: the catalog
/// knows the action and no argument of it is `key`, in the spellings and old names the app's own
/// check takes (ControlRouter+Validation.swift, which refuses the rest as `invalid_params` once
/// connected). An action the catalog does not know (an extension's, or one newer than this CLI)
/// goes as typed, for the app to judge.
pub(super) fn refuses_argument(action: &str, key: &str) -> bool {
    action_arguments(action).is_some_and(|names| {
        let renamed = RENAMED_ARGUMENTS.iter().find(|(old, _)| *old == key).map(|(_, new)| *new);
        !names.iter().any(|name| {
            name == key || Some(name.as_str()) == renamed || folded(name) == folded(key)
        })
    })
}

/// `keepFocus` as the flag a person types, `keep-focus`.
pub(super) fn flag_name(key: &str) -> String {
    let mut flag = String::with_capacity(key.len() + 2);
    for character in key.chars() {
        if character.is_ascii_uppercase() {
            flag.push('-');
            flag.push(character.to_ascii_lowercase());
        } else {
            flag.push(character);
        }
    }
    flag
}

/// The argument names of the catalog action `action` (its id or CLI name); `None` when the
/// catalog has no such action.
pub(super) fn action_arguments(action: &str) -> Option<&'static Vec<String>> {
    catalog_arguments().names.get(action)
}

/// The most milliseconds `action`'s `timeoutMs` argument takes (`cloud exec`: 300000), or None
/// when the catalog gives it no such argument: how long a waiting run of it may last
/// (app.rs `timed_run_timeout`, the app's `ActionRunLimit.timed`).
pub(super) fn timeout_ms_max(action: &str) -> Option<u64> {
    catalog_arguments().timeout_ms_max.get(action).copied()
}

/// Every action's argument names, and the bound of each `timeoutMs`, by id and CLI name: one
/// parse of the catalog.
struct CatalogArguments {
    names: HashMap<String, Vec<String>>,
    timeout_ms_max: HashMap<String, u64>,
}

fn catalog_arguments() -> &'static CatalogArguments {
    static ARGS: OnceLock<CatalogArguments> = OnceLock::new();
    ARGS.get_or_init(|| {
        let doc: Value = serde_json::from_str(&ACTION_SURFACES.inflate()).unwrap_or(Value::Null);
        let mut names = HashMap::new();
        let mut timeout_ms_max = HashMap::new();
        for action in doc.get("actions").and_then(Value::as_array).into_iter().flatten() {
            let args = action.get("args").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
            let listed: Vec<String> = args
                .iter()
                .filter_map(|arg| arg.get("name").and_then(Value::as_str).map(str::to_owned))
                .collect();
            let timed = args
                .iter()
                .find(|arg| arg.get("name").and_then(Value::as_str) == Some("timeoutMs"))
                .and_then(|arg| arg.get("max").and_then(Value::as_u64));
            for key in ["id", "cli_name"].into_iter().filter_map(|key| action.get(key)?.as_str()) {
                names.insert(key.to_owned(), listed.clone());
                if let Some(max) = timed {
                    timeout_ms_max.insert(key.to_owned(), max);
                }
            }
        }
        CatalogArguments { names, timeout_ms_max }
    })
}

/// `timeoutMs` in `args` in any spelling the app takes (`timeout_ms`, `timeout-ms`,
/// ControlRouter+Validation `foldedArgumentName`).
pub(super) fn folded_arg<'a>(
    args: &'a serde_json::Map<String, Value>,
    name: &str,
) -> Option<&'a Value> {
    args.iter().find(|(key, _)| folded(key) == folded(name)).map(|(_, value)| value)
}

/// `cmux <noun> <verb> VALUE…` for an offered app action: the action's CLI name
/// and its flags, each VALUE given as `--<argument> VALUE` for the action's
/// required arguments in order (`apps install REF` is `apps install --app REF`).
/// The app resolves CLI names exactly and takes arguments only by name, so a
/// positional REF read as part of the name ("No CLI command 'apps install
/// REF'"); `cmux setup install`'s extension step, `ext dev` and `ext share`
/// all ran it that way (ask-b6bc62ad66). `None` when no leading run of
/// `words` is an offered CLI name, or more values follow than it requires.
pub(super) fn positional_action(words: &[String]) -> Option<(String, Vec<String>)> {
    if offered_app_action(&words.join(" ")) {
        return None;
    }
    (1..words.len()).rev().find_map(|n| {
        let name = words.get(..n)?.join(" ");
        if !offered_app_action(&name) {
            return None;
        }
        let required = required_arguments(&name);
        let values = &words[n..];
        if values.len() > required.len() {
            return None;
        }
        let flags = required
            .iter()
            .zip(values)
            .flat_map(|(argument, value)| [format!("--{argument}"), value.clone()])
            .collect();
        Some((name, flags))
    })
}

/// `<verb words> VALUE…` with more VALUEs than the offered action takes without a flag
/// (`apps install REF extra`): the refusal, which names the action and its usage. `None` when no
/// leading run of `words` is an offered CLI name, or [`positional_action`] takes the words.
pub(super) fn extra_values(words: &[String]) -> Option<String> {
    if offered_app_action(&words.join(" ")) {
        return None;
    }
    (1..words.len()).rev().find_map(|n| {
        let name = words.get(..n)?.join(" ");
        if !offered_app_action(&name) {
            return None;
        }
        let required = required_arguments(&name);
        let extra = words.get(n + required.len())?;
        Some(
            crate::localization::catalog()
                .app_control
                .extra_values
                .replace("{action}", &name)
                .replace("{count}", &required.len().to_string())
                .replace("{value}", extra)
                .replace("{usage}", &super::app_action_help::usage_hint(&name)),
        )
    })
}

/// The required argument names of the offered action with CLI name `name`, in schema order.
fn required_arguments(name: &str) -> Vec<String> {
    let doc: Value = serde_json::from_str(&ACTION_SURFACES.inflate()).unwrap_or(Value::Null);
    doc.get("actions")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .find(|action| action.get("cli_name").and_then(Value::as_str) == Some(name))
        .and_then(|action| action.get("args").and_then(Value::as_array))
        .into_iter()
        .flatten()
        .filter(|arg| arg.get("required").and_then(Value::as_bool) == Some(true))
        .filter_map(|arg| arg.get("name").and_then(Value::as_str).map(str::to_owned))
        .collect()
}

/// Whether the catalog has an app action that the CLI offers as `cmux <name>`.
pub(super) fn offered_app_action(name: &str) -> bool {
    static OFFERED: OnceLock<std::collections::HashSet<String>> = OnceLock::new();
    OFFERED
        .get_or_init(|| {
            let doc: Value =
                serde_json::from_str(&ACTION_SURFACES.inflate()).unwrap_or(Value::Null);
            doc.get("actions")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter(|action| action.get("cli").and_then(Value::as_str) == Some("offered"))
                .filter_map(|action| action.get("cli_name").and_then(Value::as_str))
                .map(str::to_owned)
                .collect()
        })
        .contains(name)
}

/// The action id of `name` when the catalog has an action with that CLI
/// name that the CLI does not offer as a verb.
pub(super) fn non_verb_action(name: &str) -> Option<&'static str> {
    non_verbs().get(name).map(String::as_str)
}

pub(super) fn message(name: &str, id: &str) -> String {
    crate::localization::catalog()
        .app_control
        .not_a_verb
        .replace("{name}", name)
        .replace("{id}", id)
}

/// Prints the hint and returns its exit code, when `name` is such an action.
pub(super) fn report(name: &str, output: OutputMode) -> Option<i32> {
    let id = non_verb_action(name)?;
    Some(super::app::failure("usage.not_a_verb", &message(name, id), output, EXIT_CODE))
}

/// Whether `word` starts a built-in command the CLI routes after the mux grammar:
/// the first word of any catalog action's CLI name (`share` of `share revoke`),
/// and `agent view`. An installed app's `cli.name` never shadows one of these.
pub(super) fn builtin_first_word(word: &str) -> bool {
    static FIRST: OnceLock<std::collections::HashSet<String>> = OnceLock::new();
    FIRST
        .get_or_init(|| {
            let doc: Value =
                serde_json::from_str(&ACTION_SURFACES.inflate()).unwrap_or(Value::Null);
            let mut words: std::collections::HashSet<String> = doc
                .get("actions")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|action| action["cli_name"].as_str()?.split(' ').next())
                .map(str::to_owned)
                .collect();
            words.extend(["share", "agent"].map(str::to_owned));
            words
        })
        .contains(word)
}

#[cfg(test)]
#[path = "action_hint_positional_tests.rs"]
mod positional_tests;
