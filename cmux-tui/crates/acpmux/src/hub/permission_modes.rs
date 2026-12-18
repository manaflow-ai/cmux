//! Part of `Hub`; see `hub/mod.rs`. What a harness's ACP `modes` are worth to a client as
//! permission modes (the Mac's and the phone's Mode picker, a new chat's start mode).
//!
//! ACP's Session Config Options supersede Session Modes; an agent that has config options may
//! still send `modes` for older clients, as a copy of one of its options. Claude Code's and
//! Codex's copy is their `mode` option: their permission modes. Pi's (pi-acp 0.0.33) is its
//! `thought_level` option: "Thinking: off" … "Thinking: xhigh", which the effort picker already
//! draws. Those are no Mode (Lawrence 2026-11-19: "pi should not have a "mode""), so no client is
//! given them: not a chat's `session/new`, `session/load` or fork answer, not `_acpmux/info`
//! (the phone's chat), not the harness list's `reported` (the phone's New Task), not the start
//! mode. The session keeps them as the harness sent them: the remote guard (`web_modes::mode_of`,
//! `remote_floor.rs`) reads the mode the harness runs in, and a chat with no modes would count as
//! one that asks. The webview applies the same rule (`webviews/.../permissionModes.ts`).

use crate::store::SessionMeta;
use serde_json::Value;

/// A session's `modes` as clients get them: [`permission_modes`] of its modes and config options,
/// with any synthetic full-access stand-in row (`start_mode::augment_standin_modes`) included so
/// restored or persisted sessions expose the same menu as freshly started ones.
pub(crate) fn of_session(meta: &SessionMeta) -> Option<Value> {
    let mut modes = permission_modes(meta.modes.as_ref(), meta.config_options.as_deref())?;
    let family = crate::web_modes::family_of(meta);
    super::start_mode::augment_standin_modes(&family, &mut modes);
    order_trust_ladder(&family, &mut modes);
    Some(modes)
}

/// Probed `modes` augmented with any synthetic full-access stand-in row for `family`.
pub(crate) fn of_probed(
    family: &str,
    modes: Option<&Value>,
    config_options: Option<&Value>,
) -> Option<Value> {
    let mut modes = permission_modes(modes, config_options)?;
    super::start_mode::augment_standin_modes(family, &mut modes);
    order_trust_ladder(family, &mut modes);
    Some(modes)
}

/// Orders known permission modes for Claude and Codex from most restrictive to most permissive,
/// preserving any unrecognized mode ids at the end in their original order.
fn order_trust_ladder(family: &str, modes: &mut Value) {
    let ladder: &[&str] =
        if family == "claude" || family.starts_with("claude-") || family.starts_with("claude_") {
            &["plan", "default", "acceptEdits", "auto", "bypassPermissions"]
        } else if family == "codex" || family.starts_with("codex-") || family.starts_with("codex_")
        {
            &["read-only", "ask", "agent", "auto-review", "agent-full-access"]
        } else {
            return;
        };
    let Some(list) = modes.get_mut("availableModes").and_then(Value::as_array_mut) else {
        return;
    };
    list.sort_by_key(|m| {
        m.get("id")
            .and_then(Value::as_str)
            .and_then(|id| ladder.iter().position(|known| *known == id))
            .unwrap_or(usize::MAX)
    });
}

/// The `(id, name)` rows in a `SessionModeState` JSON value.
pub(crate) fn offered_from(modes: &Value) -> Vec<(String, Option<String>)> {
    modes
        .get("availableModes")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|m| {
            let id = m.get("id").and_then(Value::as_str)?;
            Some((id.to_owned(), m.get("name").and_then(Value::as_str).map(str::to_owned)))
        })
        .collect()
}

/// `modes` (an ACP `SessionModeState`), unless its modes only copy one of `config_options` that
/// is not a mode option (`id` or `category` `mode`): then None, the agent has no permission modes.
/// Modes with no config options beside them (OpenCode, Gemini) are its real ones.
pub(crate) fn permission_modes(
    modes: Option<&Value>,
    config_options: Option<&Value>,
) -> Option<Value> {
    let Some(modes) = modes.filter(|m| !m.is_null()) else {
        return config_modes(config_options);
    };
    let ids: Vec<&str> = modes
        .get("availableModes")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|m| m.get("id").and_then(Value::as_str))
        .collect();
    let copied = !ids.is_empty()
        && config_options.and_then(Value::as_array).into_iter().flatten().any(|option| {
            !is_mode_option(option) && same_values(&choice_values(option.get("options")), &ids)
        });
    (!copied).then(|| modes.clone())
}

pub(super) fn start_id(modes: Option<&Value>, options: Option<&Value>) -> Option<String> {
    permission_modes(modes, options)?.get("currentModeId")?.as_str().map(str::to_owned)
}

/// Newer ACP agents (OpenCode 1.19) may send only the mode select.
/// Only the literal mode id goes through the guarded config write path.
/// Never infer a default or expose an unrelated select as permissions.
pub(crate) fn config_modes(options: Option<&Value>) -> Option<Value> {
    let option = options?.as_array()?.iter().find(|o| {
        o["id"] == "mode"
            && o["type"] == "select"
            && (o["category"].is_null() || o["category"] == "mode")
    })?;
    let current = option["currentValue"].as_str().filter(|id| !id.is_empty())?;
    let rows: Vec<_> = crate::model_catalog::choices(option)
        .into_iter()
        .filter(|(id, _)| !id.is_empty())
        .map(|(id, name)| serde_json::json!({"id":id,"name":name}))
        .collect();
    rows.iter()
        .any(|row| row["id"] == current)
        .then(|| serde_json::json!({"currentModeId":current,"availableModes":rows}))
}

fn is_mode_option(option: &Value) -> bool {
    option.get("category").and_then(Value::as_str) == Some("mode")
        || option.get("id").and_then(Value::as_str) == Some("mode")
}

/// An option's choice values, its groups' included (ACP `SessionConfigSelectGroup`).
fn choice_values(raw: Option<&Value>) -> Vec<&str> {
    raw.and_then(Value::as_array)
        .into_iter()
        .flatten()
        .flat_map(|choice| match choice.get("options") {
            Some(group) if group.is_array() => choice_values(Some(group)),
            _ => choice.get("value").and_then(Value::as_str).into_iter().collect(),
        })
        .collect()
}

/// The same non-empty set of values.
fn same_values(values: &[&str], ids: &[&str]) -> bool {
    use std::collections::BTreeSet;
    let values: BTreeSet<&str> = values.iter().copied().collect();
    !values.is_empty() && values == ids.iter().copied().collect()
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "permission_modes_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "permission_modes_standin_tests.rs"]
mod standin_tests;
