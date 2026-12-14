//! A phone's copy of one Mac's sidebar document, kept current by the rows the Mac's daemon sends
//! (`sidebar-doc-changed`, capability `sidebar-doc-deltas-v1`) instead of a whole `sidebar.get`
//! after every change. The engine is the Mac's own mirror
//! (`cmux_layout_reducer::sidebar_doc::mirror`); this module decides when the phone may trust it.
//!
//! The rule is that the phone never draws from a document that could differ from the Mac's:
//!
//! - [`DocFollow::load`] takes a `sidebar.get` reply only when this build reads it whole: the
//!   document it parsed writes back as the reply's document, row for row. A Mac that writes a row
//!   kind or a field this build does not know is not followed (`None`), and the phone reads the
//!   document whole after each change, as it did before.
//! - [`DocFollow::apply`] takes an event only when it follows the revision held, each of its
//!   rows is an item's or a section's, and each reads back as it was sent. An event that skips a revision, cannot be read, or carries a
//!   row this build would change is [`Step::Reread`]: the phone reads `sidebar.get` again.

use cmux_layout_reducer::sidebar_doc::mirror::Mirror;
use serde_json::{Value, json};

/// What an event did to the document held.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// The rows are in: the document now, as a `sidebar.get` reply (`{"ok":true,"result":doc}`).
    Applied(Vec<u8>),
    /// Nothing to do: the event is at or below the revision held, or is not the document's.
    Held,
    /// The document held may not be the Mac's: read `sidebar.get` and [`DocFollow::load`] it.
    Reread,
}

/// One Mac's sidebar document, followed by its changed rows.
#[derive(Debug)]
pub struct DocFollow {
    mirror: Mirror,
}

/// A `sidebar.get` reply's document: `{"result": doc}` or the bare document.
fn document_of(reply: &Value) -> &Value {
    match reply.get("result") {
        Some(result) if result.get("revision").is_some() => result,
        _ => reply,
    }
}

/// `rows` (a document's `sections` or `items`) by id; `None` when one has no id or two share one.
fn by_id(rows: Option<&Value>) -> Option<std::collections::HashMap<&str, &Value>> {
    let rows = rows.and_then(Value::as_array)?;
    let mut out = std::collections::HashMap::with_capacity(rows.len());
    for row in rows {
        if out.insert(row.get("id").and_then(Value::as_str)?, row).is_some() {
            return None;
        }
    }
    Some(out)
}

/// Whether `written` (what this build writes for the document it parsed) has every row of
/// `read` as it was read, and no other. Row order is not compared: the document orders its rows.
fn same_rows(read: &Value, written: &Value) -> bool {
    ["sections", "items"].iter().all(|key| match (by_id(read.get(key)), by_id(written.get(key))) {
        (Some(read), Some(written)) => read == written,
        _ => false,
    })
}

impl DocFollow {
    /// The follower of the document in `reply` (a `sidebar.get` reply), or `None` when this build
    /// does not read that document whole.
    pub fn load(reply: &[u8]) -> Option<Self> {
        let reply: Value = serde_json::from_slice(reply).ok()?;
        let document = document_of(&reply);
        let mut mirror = Mirror::new();
        let loaded = mirror.load(&serde_json::to_vec(document).ok()?);
        if loaded.get("ok") != Some(&Value::Bool(true)) {
            return None;
        }
        let written = serde_json::to_value(mirror.confirmed()).ok()?;
        (written.get("revision") == document.get("revision") && same_rows(document, &written))
            .then_some(Self { mirror })
    }

    /// The revision of the document held.
    pub fn revision(&self) -> u64 {
        self.mirror.confirmed().revision
    }

    /// The document held, as a `sidebar.get` reply.
    pub fn document(&self) -> Vec<u8> {
        serde_json::to_vec(&json!({"ok": true, "result": self.mirror.confirmed()}))
            .unwrap_or_default()
    }

    /// Takes one `sidebar-doc-changed` event.
    pub fn apply(&mut self, event: &[u8]) -> Step {
        let Ok(batch) = serde_json::from_slice::<Value>(event) else { return Step::Reread };
        // A row of a kind this build does not know (a newer Mac's) is not skipped: the document
        // without it would not be the Mac's.
        let known = |change: &Value| {
            matches!(
                (change["kind"].as_str(), change["resource"].as_str()),
                (Some("state_upsert" | "state_delete"), Some("sidebar_item" | "sidebar_section"))
            )
        };
        match batch.get("changes") {
            Some(Value::Array(changes)) if changes.iter().all(known) => {}
            _ => return Step::Reread,
        }
        let before = self.revision();
        let reply = self.mirror.apply_batch(event);
        if reply.get("error").is_some() || reply.get("refetch") == Some(&Value::Bool(true)) {
            return Step::Reread;
        }
        if self.revision() == before {
            // Stale, or no batch of the document's.
            return Step::Held;
        }
        // Each row as this build holds it now is the row the Mac sent.
        let document = self.mirror.confirmed();
        for change in batch.get("changes").and_then(Value::as_array).into_iter().flatten() {
            if change.get("kind").and_then(Value::as_str) != Some("state_upsert") {
                continue;
            }
            let id = change.get("id").and_then(Value::as_str).unwrap_or_default();
            let held = match change.get("resource").and_then(Value::as_str) {
                Some("sidebar_item") => document.item(id).map(|item| json!(item)),
                Some("sidebar_section") => document.section(id).map(|section| json!(section)),
                _ => continue,
            };
            if held.as_ref() != change.get("value") {
                return Step::Reread;
            }
        }
        Step::Applied(self.document())
    }
}
