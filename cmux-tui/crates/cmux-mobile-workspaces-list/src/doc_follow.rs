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

use crate::json_scan::{extract_document_slice, u64_eq_str};
use crate::plan::FxHashSet;
use crate::value_eq::value_eq;
use cmux_layout_reducer::sidebar_doc::Doc;
use cmux_layout_reducer::sidebar_doc::mirror::Mirror;
use serde::de::{self, Deserializer, IgnoredAny, Visitor};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::borrow::Cow;
use std::fmt;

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

/// Zero-DOM `{"ok":true,"result":doc}` reply envelope (field order matches `serde_json::Map`).
#[derive(Serialize)]
struct DocEnvelope<'a> {
    ok: bool,
    result: &'a Doc,
}

/// A `sidebar.get` reply's document: `{"result": doc}` or the bare document.
fn document_of(reply: &Value) -> &Value {
    match reply.get("result") {
        Some(result) if result.get("revision").is_some() => result,
        _ => reply,
    }
}

/// Whether every section and item in `read` matches `confirmed` row-for-row without allocating
/// a `serde_json::Value` copy of `confirmed`.
fn matches_confirmed(read: &Value, confirmed: &Doc) -> bool {
    let Some(rev_str) = read.get("revision").and_then(Value::as_str) else {
        return false;
    };
    if !u64_eq_str(confirmed.revision, rev_str) {
        return false;
    }

    let Some(read_sections) = read.get("sections").and_then(Value::as_array) else {
        return false;
    };
    if read_sections.len() != confirmed.sections().len() {
        return false;
    }
    let mut seen_sections: FxHashSet<&str> =
        FxHashSet::with_capacity_and_hasher(read_sections.len(), Default::default());
    for row in read_sections {
        let Some(id) = row.get("id").and_then(Value::as_str) else {
            return false;
        };
        if !seen_sections.insert(id) {
            return false;
        }
        let Some(held) = confirmed.section(id) else {
            return false;
        };
        if !value_eq(held, row) {
            return false;
        }
    }

    let Some(read_items) = read.get("items").and_then(Value::as_array) else {
        return false;
    };
    if read_items.len() != confirmed.item_count() {
        return false;
    }
    let mut seen_items: FxHashSet<&str> =
        FxHashSet::with_capacity_and_hasher(read_items.len(), Default::default());
    for row in read_items {
        let Some(id) = row.get("id").and_then(Value::as_str) else {
            return false;
        };
        if !seen_items.insert(id) {
            return false;
        }
        let Some(held) = confirmed.item(id) else {
            return false;
        };
        if !value_eq(held, row) {
            return false;
        }
    }

    true
}

/// Lenient string deserializer matching `Value::as_str`: returns `None` for any non-string JSON.
fn opt_str<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<Cow<'de, str>>, D::Error> {
    struct OptStrVisitor;

    impl<'de> Visitor<'de> for OptStrVisitor {
        type Value = Option<Cow<'de, str>>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("any JSON value")
        }

        fn visit_borrowed_str<E: de::Error>(self, v: &'de str) -> Result<Self::Value, E> {
            Ok(Some(Cow::Borrowed(v)))
        }

        fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
            Ok(Some(Cow::Owned(v.to_owned())))
        }

        fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
            Ok(Some(Cow::Owned(v)))
        }

        fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok(None)
        }
        fn visit_map<A: de::MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
            Ok(None)
        }
    }

    deserializer.deserialize_any(OptStrVisitor)
}

#[derive(Deserialize)]
struct EventBatch<'a> {
    #[serde(borrow)]
    changes: Vec<EventChange<'a>>,
}

#[derive(Deserialize)]
struct EventChange<'a> {
    #[serde(default, borrow, deserialize_with = "opt_str")]
    kind: Option<Cow<'a, str>>,
    #[serde(default, borrow, deserialize_with = "opt_str")]
    resource: Option<Cow<'a, str>>,
    #[serde(default, borrow, deserialize_with = "opt_str")]
    id: Option<Cow<'a, str>>,
    #[serde(default)]
    value: Option<Value>,
}

impl DocFollow {
    /// The follower of the document in `reply` (a `sidebar.get` reply), or `None` when this build
    /// does not read that document whole.
    pub fn load(reply: &[u8]) -> Option<Self> {
        let mut mirror = Mirror::new();
        if let Some(doc_slice) = extract_document_slice(reply) {
            let loaded = mirror.load(doc_slice);
            if loaded.get("ok") != Some(&Value::Bool(true)) {
                return None;
            }
            let document: Value = serde_json::from_slice(doc_slice).ok()?;
            return matches_confirmed(&document, mirror.confirmed()).then_some(Self { mirror });
        }
        let reply: Value = serde_json::from_slice(reply).ok()?;
        let document = document_of(&reply);
        let loaded = mirror.load(&serde_json::to_vec(document).ok()?);
        if loaded.get("ok") != Some(&Value::Bool(true)) {
            return None;
        }
        matches_confirmed(document, mirror.confirmed()).then_some(Self { mirror })
    }

    /// The revision of the document held.
    pub fn revision(&self) -> u64 {
        self.mirror.confirmed().revision
    }

    /// The document held, as a `sidebar.get` reply.
    pub fn document(&self) -> Vec<u8> {
        serde_json::to_vec(&DocEnvelope { ok: true, result: self.mirror.confirmed() })
            .unwrap_or_default()
    }

    /// Takes one `sidebar-doc-changed` event.
    pub fn apply(&mut self, event: &[u8]) -> Step {
        let Ok(batch) = serde_json::from_slice::<EventBatch<'_>>(event) else {
            return Step::Reread;
        };
        // A row of a kind this build does not know (a newer Mac's) is not skipped: the document
        // without it would not be the Mac's.
        let known = |change: &EventChange<'_>| {
            matches!(
                (change.kind.as_deref(), change.resource.as_deref()),
                (Some("state_upsert" | "state_delete"), Some("sidebar_item" | "sidebar_section"))
            )
        };
        if !batch.changes.iter().all(known) {
            return Step::Reread;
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
        for change in &batch.changes {
            if change.kind.as_deref() != Some("state_upsert") {
                continue;
            }
            let id = change.id.as_deref().unwrap_or_default();
            let Some(sent) = change.value.as_ref() else {
                // `change.get("value")` is `None`; held is `Some(...)` if present, `None` if absent.
                let has_held = match change.resource.as_deref() {
                    Some("sidebar_item") => document.item(id).is_some(),
                    Some("sidebar_section") => document.section(id).is_some(),
                    _ => continue,
                };
                if has_held {
                    return Step::Reread;
                }
                continue;
            };
            let matches = match change.resource.as_deref() {
                Some("sidebar_item") => document.item(id).is_some_and(|item| value_eq(item, sent)),
                Some("sidebar_section") => {
                    document.section(id).is_some_and(|section| value_eq(section, sent))
                }
                _ => continue,
            };
            if !matches {
                return Step::Reread;
            }
        }
        Step::Applied(self.document())
    }
}
