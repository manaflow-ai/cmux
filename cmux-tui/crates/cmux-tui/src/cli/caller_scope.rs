//! `current` in an agent's tool call means the agent's own place: the
//! workspace, screen, pane and tab of its chat, not the one the person looks
//! at. The daemon reads `current` as its active object, which is neither the
//! chat's place nor always the workspace the app shows, so a script that
//! split `current` split some other workspace (Lawrence 2026-10-25). The
//! server asks the app where its caller is (`system.identify`, which
//! resolves the agent session on every call, so a chat that moved is
//! followed) and puts those ids in place of `current` before the request
//! leaves. `focused` is the object the person looks at, from the app's
//! focus (`snapshot.get`). The CLI's `focused` uses the same rule
//! (resolve.rs `focused_scopes`).

#![cfg_attr(not(unix), allow(dead_code))]

use serde_json::{Map, Value, json};

/// The selector levels, outermost first, with their public id prefix. The
/// app's `caller` and `focus` objects name each level with the same key.
const LEVELS: [(&str, &str); 4] =
    [("workspace", "ws_"), ("screen", "screen_"), ("pane", "pane_"), ("tab", "tab_")];

/// The selector word for the object the person looks at.
const FOCUSED: &str = "focused";
/// The selector word for the caller's own object, and the daemon's word
/// for its active one.
const CURRENT: &str = "current";

/// Whether `params` has a selector `word`, so its place must be found.
fn has(params: &Map<String, Value>, word: &str) -> bool {
    LEVELS.iter().any(|(field, _)| params.get(*field).and_then(Value::as_str) == Some(word))
}

/// Whether `params` has a `current` selector.
pub(in crate::cli) fn wants_caller(params: &Map<String, Value>) -> bool {
    has(params, CURRENT)
}

/// Whether `params` has a `focused` selector.
pub(in crate::cli) fn wants_focus(params: &Map<String, Value>) -> bool {
    has(params, FOCUSED)
}

/// Whether the app's `caller` names a workspace the caller is in.
pub(in crate::cli) fn is_placed(caller: &Value) -> bool {
    caller.get("found").and_then(Value::as_bool) != Some(false)
        && caller.get("workspace").and_then(Value::as_str).is_some()
}

/// Rewrites the selectors of `params`, top down. `current` starts in the
/// caller's place and `focused` switches to the person's (while the
/// selectors above it are the person's objects too); each takes that
/// place's id at its level while every selector above it is in the same
/// place (or absent). Below an object of another place, or where the place
/// names no object at that level, the daemon's `current` is sent: the
/// active child of the object above. `caller` and `focus` are the app's
/// answers, `None` when unknown.
/// Which `"current"` selectors [`apply_tracked`] substituted from the caller's
/// place, and the caller's workspace id: used by MCP self-healing when the
/// daemon rejects a stale substituted id with `not_found`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(in crate::cli) struct Applied {
    pub caller_workspace: Option<String>,
    pub current_substitutions: Vec<(&'static str, String)>,
}

pub(in crate::cli) fn apply(
    params: &mut Map<String, Value>,
    caller: Option<&Value>,
    focus: Option<&Value>,
) {
    let _ = apply_tracked(params, caller, focus);
}

/// Like [`apply`], returning the `"current"` fields substituted from `caller`.
pub(in crate::cli) fn apply_tracked(
    params: &mut Map<String, Value>,
    caller: Option<&Value>,
    focus: Option<&Value>,
) -> Applied {
    let mut applied = Applied {
        caller_workspace: caller
            .and_then(|caller| caller.get("workspace"))
            .and_then(Value::as_str)
            .map(str::to_owned),
        current_substitutions: Vec::new(),
    };
    let mut place = caller;
    let mut using_caller = caller.is_some();
    // The levels this call filled from the focus.
    let mut from_focus = [false; LEVELS.len()];
    for (index, (field, prefix)) in LEVELS.into_iter().enumerate() {
        let Some(value) = params.get(field).and_then(Value::as_str).map(str::to_owned) else {
            continue;
        };
        if value == FOCUSED {
            // The person's place only below parents that are in it: a
            // focused pane is never sent under another workspace or screen.
            // A level the focus does not name (the app reports no screen)
            // passes only as a `focused` this call sent as `current`, under
            // the focused workspace.
            let parents_focused = |focus: &&Value| {
                let named = |level: usize| {
                    let (above, prefix) = *LEVELS.get(level)?;
                    let parent = params.get(above).and_then(Value::as_str)?;
                    let own = focus.get(above).and_then(Value::as_str)?;
                    Some(names_object(parent, prefix, own))
                };
                (0..index).all(|level| {
                    let Some(parent) = LEVELS
                        .get(level)
                        .and_then(|(above, _)| params.get(*above))
                        .and_then(Value::as_str)
                    else {
                        return true;
                    };
                    named(level).unwrap_or_else(|| {
                        from_focus.get(level).copied().unwrap_or(false)
                            && parent == CURRENT
                            && named(0) == Some(true)
                    })
                })
            };
            place = focus.filter(parents_focused);
            using_caller = false;
            if let Some(filled) = from_focus.get_mut(index) {
                *filled = true;
            }
        } else if value != CURRENT {
            let names = |own: &str| names_object(&value, prefix, own);
            place =
                place.filter(|place| place.get(field).and_then(Value::as_str).is_some_and(names));
            if place.is_none() {
                using_caller = false;
            }
            continue;
        }
        match place.and_then(|place| place.get(field)).and_then(Value::as_str) {
            Some(own) => {
                params.insert(field.into(), Value::String(own.to_owned()));
                if value == CURRENT && using_caller {
                    applied.current_substitutions.push((field, own.to_owned()));
                }
            }
            None => {
                params.insert(field.into(), Value::String(CURRENT.into()));
                place = None;
                using_caller = false;
            }
        }
    }
    applied
}

/// If `error` is a `not_found` / `selector.not_found` rejection naming one of
/// the `"current"`-substituted ids in `applied`, returns `(field, stale_id)`.
pub(in crate::cli) fn matched_stale_current<'a>(
    applied: &'a Applied,
    error: &Value,
) -> Option<(&'static str, &'a str)> {
    let code = error.get("code").and_then(Value::as_str)?;
    if !matches!(code, "selector.not_found" | "not_found") {
        return None;
    }
    let scope = error
        .pointer("/details/scope")
        .or_else(|| error.pointer("/details/kind"))
        .and_then(Value::as_str);
    let selector = error
        .pointer("/details/selector")
        .or_else(|| error.pointer("/details/id"))
        .and_then(Value::as_str);
    let message = error.get("message").and_then(Value::as_str).unwrap_or_default();
    applied.current_substitutions.iter().find_map(|(field, id)| {
        let scope_ok = scope.is_none_or(|scope| scope == *field);
        let id_ok = selector.map_or_else(|| message.contains(id.as_str()), |sel| sel == id);
        (scope_ok && id_ok).then_some((*field, id.as_str()))
    })
}

/// Rewrites an opaque `not_found` error for a `"current"`-substituted id so
/// the caller knows `current` (not an id it passed) was stale and what to do.
pub(in crate::cli) fn stale_current_error(field: &str, stale_id: &str, original: &Value) -> Value {
    let code = original.get("code").and_then(Value::as_str).unwrap_or("selector.not_found");
    let mut details =
        original.get("details").and_then(Value::as_object).cloned().unwrap_or_default();
    details.insert("resolved_from".into(), json!(CURRENT));
    details.insert("stale_id".into(), json!(stale_id));
    details.insert("scope".into(), json!(field));
    let hint = match field {
        "pane" => r#"pass an explicit `pane` from `pane_list({ workspace: "current" })`, or retry"#,
        "screen" => {
            r#"pass an explicit `screen` from `screen_list({ workspace: "current" })`, or retry"#
        }
        "tab" => r#"pass an explicit `tab` from `tab_list({ workspace: "current" })`, or retry"#,
        _ => "pass an explicit id from the corresponding `*_list` tool, or retry",
    };
    json!({
        "code": code,
        "message": format!(
            "current {field} (resolved to stale {stale_id}) no longer exists — \
             the chat's layout or daemon session may have restarted; {hint}"
        ),
        "details": Value::Object(details),
        "retryable": true,
    })
}

/// Whether `selector` names the place's object `own`: its id or a unique
/// prefix of it.
fn names_object(selector: &str, prefix: &str, own: &str) -> bool {
    own == selector || (selector.starts_with(prefix) && own.starts_with(selector))
}

/// The error for a caller identity the app cannot place: the server will
/// not guess the focused workspace in its stead.
pub(in crate::cli) fn unresolved(detail: &str) -> Value {
    json!({
        "code": "caller.unresolved",
        "message": format!(
            "cmux cannot find where this chat is ({detail}), so `current` has no meaning; \
             name the object by id, or pass `focused` for the one the person looks at"
        ),
        "details": {},
        "retryable": true,
    })
}

#[cfg(test)]
#[path = "caller_scope_tests.rs"]
mod tests;
