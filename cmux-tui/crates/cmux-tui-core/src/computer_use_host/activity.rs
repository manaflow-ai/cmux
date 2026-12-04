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
    #[cfg(test)]
    pub(crate) fn take(&mut self, line: &Value, now_ms: i64) -> bool {
        self.take_with(line, now_ms, FORGET_AFTER_MS)
    }

    /// Takes one `activity` line at `now_ms`, dropping rows older than `forget_after_ms`.
    pub(crate) fn take_with(&mut self, line: &Value, now_ms: i64, forget_after_ms: i64) -> bool {
        let Some(session) =
            line.get("session").and_then(Value::as_str).filter(|s| !s.is_empty() && s.len() <= 256)
        else {
            return false;
        };
        let mut changed = self.prune_with(now_ms, forget_after_ms);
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

    /// Drops rows that have not acted for `forget_after_ms` at `now_ms`; whether any went.
    pub(crate) fn prune_with(&mut self, now_ms: i64, forget_after_ms: i64) -> bool {
        let before = self.rows.len();
        let horizon = now_ms.saturating_sub(forget_after_ms);
        self.rows.retain(|_, row| row.last_action_ms >= horizon);
        self.rows.len() != before
    }

    /// Milliseconds until the oldest row expires at `now_ms`, or `None` when empty.
    pub(crate) fn next_expiry_ms(&self, now_ms: i64, forget_after_ms: i64) -> Option<u64> {
        let oldest = self.rows.values().map(|row| row.last_action_ms).min()?;
        let expires_at = oldest.saturating_add(forget_after_ms);
        let remaining = expires_at.saturating_sub(now_ms).max(0);
        Some(u64::try_from(remaining).unwrap_or(0))
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.rows.is_empty()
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

impl super::Inner {
    pub(super) fn forget_after_ms(&self) -> i64 {
        let configured = self.activity_forget_after_ms.load(std::sync::atomic::Ordering::Relaxed);
        if configured > 0 { configured } else { FORGET_AFTER_MS }
    }

    /// One `activity` line of the running worker.
    pub(super) fn activity_line(this: &std::sync::Arc<Self>, message: &Value) {
        let forget_after_ms = this.forget_after_ms();
        let (rows, non_empty) = {
            let mut table = super::lock(&this.activity);
            if !table.take_with(message, super::now_ms(), forget_after_ms) {
                return;
            }
            this.activity_expiry.notify_all();
            (table.rows(), !table.is_empty())
        };
        if non_empty {
            Self::ensure_activity_expiry(this);
        }
        Self::send_activity(this, rows);
    }

    /// Clears all tracked activity rows and notifies the app and expiry waiter.
    pub(super) fn clear_activity(this: &std::sync::Arc<Self>) {
        let cleared = {
            let mut table = super::lock(&this.activity);
            let cleared = table.clear();
            this.activity_expiry.notify_all();
            cleared
        };
        if cleared {
            Self::send_activity(this, json!([]));
        }
    }

    /// Runs a single demand-driven waiter while `activity` is non-empty so sessions whose
    /// `ended: true` never arrived still expire after [`FORGET_AFTER_MS`] without polling.
    fn ensure_activity_expiry(this: &std::sync::Arc<Self>) {
        use std::sync::atomic::Ordering;
        if this.activity_expiry_started.swap(true, Ordering::SeqCst) {
            return;
        }
        let weak = std::sync::Arc::downgrade(this);
        let spawned =
            std::thread::Builder::new().name("cmux-cu-activity-expiry".into()).spawn(move || {
                loop {
                    let Some(inner) = weak.upgrade() else { return };
                    let forget_after_ms = inner.forget_after_ms();
                    let mut table = super::lock(&inner.activity);
                    let now = super::now_ms();
                    if table.prune_with(now, forget_after_ms) {
                        let rows = table.rows();
                        let empty = table.is_empty();
                        if empty {
                            inner.activity_expiry_started.store(false, Ordering::SeqCst);
                        }
                        drop(table);
                        Self::send_activity(&inner, rows);
                        if empty {
                            return;
                        }
                        continue;
                    }
                    let Some(wait_ms) = table.next_expiry_ms(now, forget_after_ms) else {
                        inner.activity_expiry_started.store(false, Ordering::SeqCst);
                        return;
                    };
                    let (table, _) = inner
                        .activity_expiry
                        .wait_timeout(table, std::time::Duration::from_millis(wait_ms.max(1)))
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    if table.is_empty() {
                        inner.activity_expiry_started.store(false, Ordering::SeqCst);
                        return;
                    }
                    drop(table);
                }
            });
        if spawned.is_err() {
            this.activity_expiry_started.store(false, Ordering::SeqCst);
        }
    }
}
