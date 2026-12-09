//! `--until` and `--match`: how `cmux events` and `cmux agents events` end
//! at the first event an agent waits for, instead of streaming until killed
//! (or long-polling a batch the agent then greps).
//!
//! `--until NAME` names the event with a dotted class pattern
//! (`workspace.created`, `workspace.*`, or `workspace.**`). Legacy aliases
//! remain accepted. `--match PATH=VALUE`, repeatable,
//! compares the event's JSON field at a dotted PATH (`workspace_id`,
//! `payload.notification_id`; a number steps into an array) with VALUE: a
//! string field by its text, any other by its JSON text (`true`, `3`,
//! `null`). An event matches when every condition holds; either flag alone
//! is enough to wait.

use cmux_automations::events::{EventClass, EventPattern};
use serde_json::Value;

use super::UsageError;

/// The event an `--until` / `--match` wait ends on.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(in crate::cli) struct EventMatch {
    /// The original `--until` spelling, retained for timeout descriptions.
    name: Option<String>,
    /// The typed dotted class pattern used for matching.
    pattern: Option<EventPattern>,
    /// `--match`: the path's steps and the value it must have.
    fields: Vec<(Vec<String>, String)>,
}

impl EventMatch {
    /// `None` when neither `--until` nor `--match` was given. `command`
    /// prefixes the usage errors (`events`, `agents events`).
    pub(in crate::cli) fn new(
        command: &str,
        until: Option<&str>,
        matches: &[&str],
    ) -> Result<Option<Self>, UsageError> {
        if until.is_none() && matches.is_empty() {
            return Ok(None);
        }
        let usage = |message: &str| UsageError::new(format!("{command}: {message}"));
        let name = until.map(str::to_owned);
        let pattern = until
            .map(legacy_class)
            .map(EventPattern::parse)
            .transpose()
            .map_err(|error| usage(&format!("--until takes a dotted event class: {error}")))?;
        let mut fields = Vec::with_capacity(matches.len());
        for text in matches {
            let parsed = text.split_once('=').and_then(|(path, value)| {
                let steps = path.split('.').map(str::to_owned).collect::<Vec<_>>();
                (!steps.iter().any(String::is_empty)).then(|| (steps, value.to_owned()))
            });
            match parsed {
                Some(field) => fields.push(field),
                None => {
                    return Err(usage(&format!(
                        "--match takes PATH=VALUE (workspace_id=ws_1, payload.state=idle), not {text:?}"
                    )));
                }
            }
        }
        Ok(Some(Self { name, pattern, fields }))
    }

    /// Whether `event`, named `name`, is the one waited for.
    pub(in crate::cli) fn matches(&self, name: Option<&str>, event: &Value) -> bool {
        if let Some(pattern) = &self.pattern {
            let Some(name) = name else { return false };
            let class_name = event
                .get("class")
                .and_then(Value::as_str)
                .map(str::to_owned)
                .unwrap_or_else(|| event_class_name(name, event));
            let Ok(class) = EventClass::parse(&class_name) else {
                return false;
            };
            if !pattern.matches(&class) {
                return false;
            }
        }
        self.fields
            .iter()
            .all(|(path, want)| lookup(event, path).is_some_and(|value| same(value, want)))
    }

    /// What the wait waits for, for a timeout record:
    /// `{"name": "workspace.*", "match": {"payload.state": "idle"}}`.
    pub(in crate::cli) fn describe(&self) -> Value {
        let mut out = serde_json::Map::new();
        if let Some(name) = &self.name {
            out.insert("name".into(), Value::String(name.clone()));
        }
        if !self.fields.is_empty() {
            let fields = self
                .fields
                .iter()
                .map(|(path, value)| (path.join("."), Value::String(value.clone())))
                .collect();
            out.insert("match".into(), Value::Object(fields));
        }
        Value::Object(out)
    }
}

fn legacy_class(name: &str) -> &str {
    match name {
        "agent-idle" => "agent.idle",
        "agent-needs-input" => "agent.needs_input",
        "pr-opened" => "pull_request.opened",
        _ => name,
    }
}

fn event_class_name(name: &str, event: &Value) -> String {
    match name {
        "agent.state" => match event.get("state").and_then(Value::as_str) {
            Some("idle" | "done") => "agent.idle".to_owned(),
            Some("blocked" | "input") => "agent.needs_input".to_owned(),
            _ => name.to_owned(),
        },
        "dialog.opened" => "agent.needs_input".to_owned(),
        _ => legacy_class(name).to_owned(),
    }
}

fn lookup<'a>(event: &'a Value, path: &[String]) -> Option<&'a Value> {
    path.iter().try_fold(event, |value, step| match value {
        Value::Object(map) => map.get(step),
        Value::Array(items) => step.parse::<usize>().ok().and_then(|index| items.get(index)),
        _ => None,
    })
}

fn same(value: &Value, want: &str) -> bool {
    match value {
        Value::String(text) => text == want,
        // Not a string: `want` read as JSON (`3`, `true`, `null`).
        other => serde_json::from_str::<Value>(want).is_ok_and(|parsed| &parsed == other),
    }
}

#[cfg(test)]
#[path = "event_match_tests.rs"]
mod tests;
