//! The app's mirror of the sidebar document (CONTRACT.md "FFI"): the
//! confirmed document from `sidebar.get` and the `session.events` batches,
//! plus the app's pending intents replayed on top with the daemon's own
//! reducer, so a row moves the moment the user drops it.
//!
//! - `load`: the confirmed document (a `sidebar.get` result); pending
//!   intents are kept and replayed.
//! - `apply_batch`: one echoed batch `{revision, previous_revision?,
//!   idempotency_key?, changes:[state_upsert|state_delete of sidebar_item,
//!   sidebar_section, sidebar_doc]}`. The document revisions and key come
//!   from the daemon's `sidebar_doc` changes (the first one's
//!   `previous_revision`, the last one's `revision`); the batch's own fields
//!   count only when it has none, and a batch with neither is ignored. The
//!   pending intent with the batch's key is dropped first, in every case. A
//!   batch whose previous revision is not the confirmed revision answers
//!   `{"refetch":true}`; a batch at or below the confirmed revision is stale
//!   and ignored. Every pending intent that no longer applies is dropped.
//!   `{idempotency_key, rejected:true}` drops a refused intent.
//! - `apply_intent`: `{idempotency_key, ops:[op]}` (or `op`) on the shown
//!   document: `{"ok":true,"ops":[...],"inverse":[...]}` (`ops` with the
//!   ids the mirror minted for added items: send those to the daemon) or
//!   `{"refusal":"<code>"}`.
//! - `view`: the flat rows (an array) of a view request on the shown
//!   document.
//! - `drag_begin`: `{items:[id]}` (or a bare array): the acceptance table
//!   `{row_key: {before, into, after, refusal?}}` over the rows of the last
//!   view.
//! - `project`: a view request's rows on the shown document as the sections
//!   the app's list draws (`sidebar_doc::project`); its rows become the last
//!   view's, as `view`'s do.
//! - `plan`: the ops of New Subgroup or of a remote group on the shown
//!   document (`sidebar_doc::plan`): `{"ok":true,"ops":[...]}` or
//!   `{"refusal":"<code>"}`.
//! - `group_members`: `{groups:[id]}`: each group's workspace members on the
//!   shown document, in order, and the ones pinned in it.

//!
//! The engine is `cmux_layout_reducer::sidebar_doc::mirror` (the phone runs
//! the same one); this adds the typed replies' buffers for the C ABI.

use crate::typed::{CAcceptanceTable, CReply, CRows, Out};
use cmux_layout_reducer::sidebar_doc::mirror;
use serde_json::Value;

#[derive(Default)]
pub struct Mirror {
    core: mirror::Mirror,
    /// The buffers of the last typed replies (`*_typed`).
    out: Out,
}

impl Mirror {
    pub fn new() -> Self {
        Mirror { core: mirror::Mirror::new(), out: Out::default() }
    }

    pub fn load(&mut self, input: &[u8]) -> Value {
        self.core.load(input)
    }

    pub fn apply_batch(&mut self, input: &[u8]) -> Value {
        self.core.apply_batch(input)
    }

    pub fn apply_intent(&mut self, input: &[u8]) -> Value {
        self.core.apply_intent(input)
    }

    pub fn view(&mut self, input: &[u8]) -> Value {
        self.core.view(input)
    }

    pub fn project(&mut self, input: &[u8]) -> Value {
        self.core.project(input)
    }

    /// `project`'s answer serialized straight from the kept view
    /// (`cmux_sidebar_mirror_project`).
    pub fn project_json(&mut self, input: &[u8]) -> String {
        self.core.project_json(input)
    }

    pub fn plan(&mut self, input: &[u8]) -> Value {
        self.core.plan(input)
    }

    pub fn group_members(&mut self, input: &[u8]) -> Value {
        self.core.group_members(input)
    }

    pub fn drag_begin(&mut self, input: &[u8]) -> Value {
        self.core.drag_begin(input)
    }

    // Typed replies (crate::typed): the same calls, read with no JSON.

    pub fn view_typed(&mut self, input: &[u8]) -> *const CRows {
        let ok = self.core.view_rows(input).is_ok();
        self.out.rows(ok.then_some(self.core.rows()))
    }

    pub fn drag_begin_typed(&mut self, input: &[u8]) -> *const CAcceptanceTable {
        let table = self.core.acceptance(input).ok();
        self.out.acceptance(table.as_ref())
    }

    pub fn load_typed(&mut self, input: &[u8]) -> *const CReply {
        let reply = self.core.load(input);
        self.out.reply(&reply)
    }

    pub fn apply_batch_typed(&mut self, input: &[u8]) -> *const CReply {
        let reply = self.core.apply_batch(input);
        self.out.reply(&reply)
    }

    pub fn apply_intent_typed(&mut self, input: &[u8]) -> *const CReply {
        let reply = self.core.apply_intent(input);
        self.out.reply(&reply)
    }
}
