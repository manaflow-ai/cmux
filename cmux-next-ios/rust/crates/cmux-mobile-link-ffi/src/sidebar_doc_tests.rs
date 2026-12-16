//! The binding as Swift uses it: a `sidebar.get` reply from the daemon's own types, then the
//! events the daemon writes for its changes (`sidebar-doc-changed`).

use cmux_layout_reducer::sidebar_doc::{Doc, Item, Section, WorkspaceRef, machine_section_id, order_key};
use serde_json::{Value, json};

use super::*;

const SESSION: &str = "S1";

fn doc(revision: u64, resources: &[&str]) -> Doc {
    let machine = machine_section_id(SESSION);
    let mut sections = vec![Section::machine(SESSION), Section::pinned()];
    for (section, key) in sections.iter_mut().zip(order_key::spread(2)) {
        section.order = key;
    }
    let mut items = Vec::new();
    for (resource, key) in resources.iter().zip(order_key::spread(resources.len())) {
        let mut item = Item::workspace(WorkspaceRef::new(SESSION, resource), &machine);
        item.order = key;
        items.push(item);
    }
    Doc::from_parts(revision, sections, items)
}

fn reply(doc: &Doc) -> Vec<u8> {
    serde_json::to_vec(&json!({"ok": true, "result": doc})).unwrap()
}

/// The event the daemon writes for the step from `before` to `after`
/// (cmux-tui-core `server/sidebar_doc_follow.rs`).
fn event(before: &Doc, after: &Doc) -> Vec<u8> {
    let mut changes = Vec::new();
    for item in after.items_in_order() {
        if before.item(&item.id) != Some(item) {
            changes.push(
                json!({"kind": "state_upsert", "resource": "sidebar_item", "id": item.id, "value": item}),
            );
        }
    }
    for item in before.items_in_order() {
        if after.item(&item.id).is_none() {
            changes.push(json!({"kind": "state_delete", "resource": "sidebar_item", "id": item.id}));
        }
    }
    serde_json::to_vec(&json!({
        "event": "sidebar-doc-changed",
        "previous_revision": before.revision.to_string(),
        "revision": after.revision.to_string(),
        "changes": changes,
    }))
    .unwrap()
}

fn document(step: SidebarDocStep) -> Value {
    match step {
        SidebarDocStep::Applied { document } => serde_json::from_slice(&document).unwrap(),
        other => panic!("not applied: {other:?}"),
    }
}

#[test]
fn rows_that_follow_the_revision_held_give_the_document_a_fresh_read_answers() {
    let first = doc(4, &["r1", "r2"]);
    let follower = sidebar_doc_follower(reply(&first)).expect("the daemon's own document is followed");
    assert_eq!(follower.revision(), 4);
    // One added, then one gone and one added.
    let second = doc(5, &["r1", "r2", "r3"]);
    let third = doc(6, &["r1", "r3", "r4"]);
    let held = document(follower.apply(event(&first, &second)));
    assert_eq!(held, serde_json::from_slice::<Value>(&reply(&second)).unwrap());
    let held = document(follower.apply(event(&second, &third)));
    assert_eq!(held, serde_json::from_slice::<Value>(&reply(&third)).unwrap());
    assert_eq!(follower.revision(), 6);
}

#[test]
fn an_event_at_or_below_the_revision_held_changes_nothing() {
    let first = doc(4, &["r1"]);
    let second = doc(5, &["r1", "r2"]);
    // The reply was read after the change: its event comes after it.
    let follower = sidebar_doc_follower(reply(&second)).unwrap();
    assert_eq!(follower.apply(event(&first, &second)), SidebarDocStep::Held);
    assert_eq!(follower.revision(), 5);
}

#[test]
fn an_event_that_skips_a_revision_or_cannot_be_read_asks_for_the_document() {
    let first = doc(4, &["r1"]);
    let second = doc(5, &["r1", "r2"]);
    let third = doc(6, &["r1", "r2", "r3"]);
    let follower = sidebar_doc_follower(reply(&first)).unwrap();
    assert_eq!(follower.apply(event(&second, &third)), SidebarDocStep::Reread);
    assert_eq!(follower.apply(b"{not json".to_vec()), SidebarDocStep::Reread);
    // The daemon could not say what changed: `previous_revision` is `revision`.
    assert_eq!(follower.apply(event(&third, &third)), SidebarDocStep::Reread);
    assert_eq!(follower.revision(), 4, "nothing was applied");
}

#[test]
fn a_row_this_build_would_not_write_back_as_sent_is_not_followed() {
    let first = doc(4, &["r1"]);
    // A newer Mac's document: a field this build does not know.
    let mut newer: Value = serde_json::from_slice(&reply(&first)).unwrap();
    newer["result"]["items"][0]["from_a_newer_mac"] = json!(true);
    assert!(sidebar_doc_follower(serde_json::to_vec(&newer).unwrap()).is_none());
    assert!(sidebar_doc_follower(b"{\"ok\":false}".to_vec()).is_none());

    // The same in an event: the phone reads the document again.
    let follower = sidebar_doc_follower(reply(&first)).unwrap();
    let second = doc(5, &["r1", "r2"]);
    let mut batch: Value = serde_json::from_slice(&event(&first, &second)).unwrap();
    batch["changes"][0]["value"]["from_a_newer_mac"] = json!(true);
    assert_eq!(follower.apply(serde_json::to_vec(&batch).unwrap()), SidebarDocStep::Reread);
    // A row kind this build cannot read at all.
    let mut batch: Value = serde_json::from_slice(&event(&first, &second)).unwrap();
    batch["changes"][0]["value"]["body"] = json!({"type": "a-kind-from-the-future"});
    let follower = sidebar_doc_follower(reply(&first)).unwrap();
    assert_eq!(follower.apply(serde_json::to_vec(&batch).unwrap()), SidebarDocStep::Reread);
    // A resource this build does not know: not skipped.
    let mut batch: Value = serde_json::from_slice(&event(&first, &second)).unwrap();
    batch["changes"]
        .as_array_mut()
        .unwrap()
        .push(json!({"kind": "state_upsert", "resource": "sidebar_note", "id": "n1", "value": {}}));
    let follower = sidebar_doc_follower(reply(&first)).unwrap();
    assert_eq!(follower.apply(serde_json::to_vec(&batch).unwrap()), SidebarDocStep::Reread);
    assert_eq!(follower.revision(), 4);
}
