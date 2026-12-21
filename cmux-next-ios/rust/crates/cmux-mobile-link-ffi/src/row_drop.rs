//! A row dragged in the Workspaces list and dropped: the Mac's own plan for it
//! (`cmux_mobile_workspaces_list::row_drop`), and the document drawn with the phone's drops still
//! waiting for the Mac (cmux-next-ios/docs/workspace-drag-reorder.md). JSON in, JSON and document
//! bytes out: Swift only names the gap and sends what this returns.

use cmux_mobile_workspaces_list::row_drop::{self, DropRequest, Outcome, Pending};

/// What a drop does.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum RowDropPlan {
    /// Send `ops` (a JSON array) with `sidebar.apply`; `document` is the `sidebar.get` reply as it
    /// will be, the phone's waiting drops and this one applied.
    Move { ops: Vec<u8>, document: Vec<u8> },
    /// The row is where it was dropped already: nothing to send.
    Unchanged,
    /// The Mac would refuse it: the reducer's code (`pinned`, `cross_machine`, ...), or why the gap
    /// names nothing (`unknown_item`, `no_neighbor`, `unreadable`).
    Refused { code: String },
}

/// A document with the phone's waiting drops on top.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RowDropOverlay {
    /// The `sidebar.get` reply to draw.
    pub document: Vec<u8>,
    /// The waiting drops that no longer apply to this document (their row is gone): forget them.
    pub dropped: Vec<String>,
}

fn pending(json: &[u8]) -> Vec<Pending> {
    serde_json::from_slice(json).unwrap_or_default()
}

/// Plans one drop. `document`: the `sidebar.get` reply the phone holds from the Mac; `pending`: the
/// waiting drops, `[{"key", "ops"}]`, oldest first; `request`: the gap (`row_drop::DropRequest`);
/// `key`: this drop's idempotency key.
#[uniffi::export]
pub fn plan_row_drop(document: Vec<u8>, pending: Vec<u8>, request: Vec<u8>, key: String) -> RowDropPlan {
    let Ok(request) = serde_json::from_slice::<DropRequest>(&request) else {
        return RowDropPlan::Refused { code: "unreadable".into() };
    };
    match row_drop::plan(&document, &self::pending(&pending), &request, &key) {
        Outcome::Move { ops, document, .. } => {
            RowDropPlan::Move { ops: serde_json::to_vec(&ops).unwrap_or_default(), document }
        }
        Outcome::Unchanged => RowDropPlan::Unchanged,
        Outcome::Refused(code) => RowDropPlan::Refused { code },
    }
}

/// The document the Mac sent with `pending` (`[{"key", "ops"}]`) replayed on top; nil when it is
/// not a document this build reads.
#[uniffi::export]
pub fn overlay_row_drops(document: Vec<u8>, pending: Vec<u8>) -> Option<RowDropOverlay> {
    row_drop::overlay(&document, &self::pending(&pending))
        .map(|(document, dropped)| RowDropOverlay { document, dropped })
}

#[cfg(test)]
mod tests {
    use super::*;
    use cmux_layout_reducer::sidebar_doc::{Doc, Item, Section, WorkspaceRef, machine_section_id, order_key};
    use serde_json::json;

    fn reply(names: &[&str]) -> Vec<u8> {
        let machine = machine_section_id("S1");
        let mut sections = vec![Section::machine("S1"), Section::pinned()];
        for (section, key) in sections.iter_mut().zip(order_key::spread(2)) {
            section.order = key;
        }
        let items = names
            .iter()
            .zip(order_key::spread(names.len()))
            .map(|(name, key)| {
                let mut item = Item::workspace(WorkspaceRef::new("S1", name), &machine);
                item.order = key;
                item
            })
            .collect();
        serde_json::to_vec(&json!({"ok": true, "result": Doc::from_parts(3, sections, items)})).unwrap()
    }

    #[test]
    fn a_drop_round_trips_through_the_binding() {
        let request = json!({"item": "itm_w_S1_a", "above": {"id": "itm_w_S1_c"}});
        let RowDropPlan::Move { ops, document } = plan_row_drop(
            reply(&["a", "b", "c"]),
            b"[]".to_vec(),
            serde_json::to_vec(&request).unwrap(),
            "k1".into(),
        ) else {
            panic!("a move")
        };
        let shown: serde_json::Value = serde_json::from_slice(&document).unwrap();
        assert_eq!(shown["ok"], json!(true));
        // Replayed over the Mac's document it is still there; then over a document without the row,
        // it is dropped.
        let pending = serde_json::to_vec(
            &json!([{"key": "k1", "ops": serde_json::from_slice::<serde_json::Value>(&ops).unwrap()}]),
        )
        .unwrap();
        let overlay = overlay_row_drops(reply(&["a", "b", "c"]), pending.clone()).unwrap();
        assert!(overlay.dropped.is_empty());
        assert_eq!(overlay.document, document);
        assert_eq!(overlay_row_drops(reply(&["b", "c"]), pending).unwrap().dropped, vec!["k1".to_string()]);
        assert_eq!(
            plan_row_drop(reply(&["a"]), b"[]".to_vec(), b"{}".to_vec(), "k2".into()),
            RowDropPlan::Refused { code: "unreadable".into() }
        );
    }
}
