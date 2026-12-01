//! What the daemon's own Computer Use worker's agent sessions do (its
//! `activity` lines, cmux-computer-use `activity.rs`), kept per session as
//! cmux Remote keeps its worker's (`ComputerUseActivity.swift`), and sent to
//! the app as `computer-use-activity`: the menu bar's dot and its Computer
//! Use row, with Stop, Resume, Show Cursor and Show Window per agent, in a
//! Release or NIGHTLY build as in a DEV one.

use std::collections::HashMap;

use serde_json::{Value, json};

/// A session that has not acted for this long is dropped (its agent went
/// quiet without ending).
pub(crate) const FORGET_AFTER_MS: i64 = 15 * 60 * 1000;
/// The most sessions kept; the oldest action goes first.
pub(crate) const LIMIT: usize = 32;

#[derive(Clone, Debug, PartialEq)]
struct Row {
    label: String,
    app: Option<Value>,
    last_action_ms: i64,
    stopped: bool,
}

/// The sessions by key.
#[derive(Default)]
pub(crate) struct ActivityTable {
    rows: HashMap<String, Row>,
}

/// One line of at most 80 characters, no control characters: these reach the person.
fn bounded(text: Option<&str>) -> String {
    text.unwrap_or_default().chars().filter(|c| !c.is_control()).take(80).collect()
}

fn app(value: Option<&Value>) -> Option<Value> {
    let app = value?.as_object()?;
    let mut fields = serde_json::Map::new();
    fields.insert("id".into(), json!(bounded(app.get("id").and_then(Value::as_str))));
    fields.insert("name".into(), json!(bounded(app.get("name").and_then(Value::as_str))));
    if let Some(pid) = app.get("pid").and_then(Value::as_u64).filter(|pid| *pid > 0) {
        fields.insert("pid".into(), json!(pid));
    }
    Some(Value::Object(fields))
}

impl ActivityTable {
    /// Takes one `activity` line at `now_ms`; whether what the status shows changed.
    pub(crate) fn take(&mut self, line: &Value, now_ms: i64) -> bool {
        let Some(session) =
            line.get("session").and_then(Value::as_str).filter(|s| !s.is_empty() && s.len() <= 256)
        else {
            return false;
        };
        let before = self.rows.len();
        self.rows.retain(|_, row| row.last_action_ms >= now_ms - FORGET_AFTER_MS);
        let mut changed = self.rows.len() != before;
        if line.get("ended").and_then(Value::as_bool) == Some(true) {
            return self.rows.remove(session).is_some() || changed;
        }
        let next = Row {
            label: bounded(line.get("label").and_then(Value::as_str)),
            app: app(line.get("app")),
            last_action_ms: line.get("at_ms").and_then(Value::as_i64).unwrap_or(now_ms),
            stopped: line.get("stopped").and_then(Value::as_bool).unwrap_or(false),
        };
        if self.rows.get(session) == Some(&next) {
            return changed;
        }
        self.rows.insert(session.to_string(), next);
        if self.rows.len() > LIMIT
            && let Some(oldest) =
                self.rows.iter().min_by_key(|(_, row)| row.last_action_ms).map(|(k, _)| k.clone())
        {
            self.rows.remove(&oldest);
        }
        changed = true;
        changed
    }

    /// Every session goes (the worker stopped); whether any was listed.
    pub(crate) fn clear(&mut self) -> bool {
        let any = !self.rows.is_empty();
        self.rows.clear();
        any
    }

    /// The status list, newest action first:
    /// `[{session, label, app?, last_action_ms, stopped?}]`.
    pub(crate) fn rows(&self) -> Value {
        let mut rows: Vec<(&String, &Row)> = self.rows.iter().collect();
        rows.sort_by(|a, b| b.1.last_action_ms.cmp(&a.1.last_action_ms).then(a.0.cmp(b.0)));
        Value::Array(
            rows.into_iter()
                .map(|(session, row)| {
                    let mut fields = serde_json::Map::new();
                    fields.insert("session".into(), json!(session));
                    fields.insert("label".into(), json!(row.label));
                    fields.insert("last_action_ms".into(), json!(row.last_action_ms));
                    if let Some(app) = &row.app {
                        fields.insert("app".into(), app.clone());
                    }
                    if row.stopped {
                        fields.insert("stopped".into(), json!(true));
                    }
                    Value::Object(fields)
                })
                .collect(),
        )
    }
}

#[cfg(test)]
#[path = "activity_tests.rs"]
mod tests;
