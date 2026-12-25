//! The sidebar document's changes on a `subscribe` stream (`sidebar-doc-deltas-v1`): a client that
//! holds a `sidebar.get` reply is sent the rows that changed since, instead of reading the whole
//! document again after every change.
//!
//! Before, a phone learned of a new workspace's place from `personal-changed` and read
//! `sidebar.get`, `list-personal` and `sidebar_layout.get` whole each time: on a Mac with 1,200 to
//! 1,400 workspaces, 100 creates in a minute cost it 24 to 30 `sidebar.get` replies of 38 to 41 KB
//! each on the wire (0.9 to 1.2 MB of a 1.5 Mbit/s link, 2026-12-11), where the changed rows of
//! one create are a few hundred bytes.
//!
//! The event is the batch the document's mirror reads
//! (`cmux_layout_reducer::sidebar_doc::mirror::Mirror::apply_batch`, the one `session.events`
//! carries): `{"event":"sidebar-doc-changed","previous_revision","revision","changes":[...]}` with a
//! `state_upsert` or `state_delete` per `sidebar_item` and `sidebar_section` row. A client applies
//! it only when `previous_revision` is the revision it holds, and reads `sidebar.get` again
//! otherwise.
//!
//! Nothing here trusts a commit path to say what it wrote: the rows are the difference between the
//! document this subscription was last told and the stored one, read when one of the events a
//! client refetched on before is about to be written ([`Follower::triggers`]). A change no such
//! event follows waits for the next one, as it did for a client that refetched.

use cmux_layout_reducer::sidebar_doc::{Doc, reduce};
use serde_json::{Value, json};

use crate::state::sidebar_doc_store as store;
use crate::{Mux, MuxEvent};

/// A subscriber that says this in `set-client-info` before `subscribe` gets `sidebar-doc-changed`.
/// `identify` lists it.
pub(crate) const SIDEBAR_DOC_DELTAS_CAPABILITY: &str = "sidebar-doc-deltas-v1";

/// What a client's filter says of a batch of changed rows.
pub(in crate::server) enum Judged {
    /// The rows left in it are sent.
    Send,
    /// None of its rows is for this client.
    Nothing,
    /// The filter could not read what it judges by, so it says nothing of any row: they are
    /// judged again with the next change.
    Unread,
}

/// What one subscription was last told of the document.
pub(in crate::server) struct Follower {
    /// The `(registry id, epoch)` of the document's write and the document, none before it exists.
    held: Option<((String, String), Doc)>,
    /// The revision the client was last sent rows up to: behind `held` after a change of which it
    /// was sent nothing, so its next rows follow the revision it holds.
    told: Option<u64>,
}

impl Follower {
    /// The follower of a subscription that starts now: a `sidebar.get` the client reads after its
    /// `subscribe` is this document or a later one.
    pub(in crate::server) fn start(mux: &Mux) -> Self {
        let held = mux
            .read_registry_state(|connection| store::read_if_written(connection, None))
            .unwrap_or_default();
        let told = held.as_ref().map(|(_, doc): &(_, Doc)| doc.revision);
        Self { held, told }
    }

    /// Whether the document is read again before `event` is written: the events a client read
    /// `sidebar.get` again on (a tree, layout or personal change, a terminal's end).
    pub(in crate::server) fn triggers(event: &MuxEvent) -> bool {
        matches!(
            event,
            MuxEvent::PersonalChanged { .. }
                | MuxEvent::TreeChanged
                | MuxEvent::TreeDelta(_)
                | MuxEvent::TreeSelectionChanged(_)
                | MuxEvent::WorkspacePresentationChanged(_)
                | MuxEvent::LayoutChanged(..)
                | MuxEvent::SurfaceExited(..)
        )
    }

    /// The `sidebar-doc-changed` event for what was written since this subscription was last
    /// told, if anything was. The registry lock is held for two `meta` reads when nothing was, and
    /// for a copy of the document when something was; the rows are compared after it is released.
    /// `judge` takes out the rows this client is not sent.
    pub(in crate::server) fn changed(
        &mut self,
        mux: &Mux,
        judge: impl FnOnce(&mut Value) -> Judged,
    ) -> Option<Value> {
        let key = self.held.as_ref().map(|(key, _)| key);
        let (key, doc) = mux
            .read_registry_state(|connection| store::read_if_written(connection, key))
            .ok()
            .flatten()?;
        let event = match &self.held {
            // The same registry's document at another revision: its changed rows. A write that
            // changed no row and no revision (a rewrite of the same rows) says nothing.
            Some(((registry, _), before)) if *registry == key.0 => {
                let changes = reduce::diff(before, &doc);
                (before.revision != doc.revision || !changes.is_empty())
                    .then(|| sidebar_doc_changed_json(self.told, doc.revision, &changes))
            }
            // No document held, or another registry's: nothing to compare with. The revision alone
            // makes a client that holds any other read the document again.
            _ => Some(sidebar_doc_changed_json(None, doc.revision, &reduce::Changes::default())),
        };
        let revision = doc.revision;
        let Some(mut event) = event else {
            self.held = Some((key, doc));
            return None;
        };
        let judged = judge(&mut event);
        if matches!(judged, Judged::Unread) {
            // `held` stays: the next comparison has these rows again.
            return None;
        }
        self.held = Some((key, doc));
        if matches!(judged, Judged::Nothing) {
            return None;
        }
        self.told = Some(revision);
        Some(event)
    }
}

fn sidebar_doc_changed_json(
    previous: Option<u64>,
    revision: u64,
    changes: &reduce::Changes,
) -> Value {
    let mut rows = Vec::new();
    let upsert = |resource: &str, id: &str, value: Value| json!({"kind": "state_upsert", "resource": resource, "id": id, "value": value});
    let delete =
        |resource: &str, id: &str| json!({"kind": "state_delete", "resource": resource, "id": id});
    for section in &changes.sections {
        rows.push(upsert(store::SECTION_RESOURCE, &section.id, json!(section)));
    }
    for item in &changes.items {
        rows.push(upsert(store::ITEM_RESOURCE, &item.id, json!(item)));
    }
    for id in &changes.deleted_items {
        rows.push(delete(store::ITEM_RESOURCE, id));
    }
    for id in &changes.deleted_sections {
        rows.push(delete(store::SECTION_RESOURCE, id));
    }
    // No document to compare with: `previous_revision` is `revision` itself, a step no document
    // can take. A client that holds this revision ignores the event; one that holds any other
    // reads the document again. (Left out, a mirror would take `revision - 1` and apply nothing.)
    json!({
        "event": "sidebar-doc-changed",
        "previous_revision": previous.unwrap_or(revision).to_string(),
        "revision": revision.to_string(),
        "changes": rows,
    })
}
