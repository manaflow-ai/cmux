//! [`project_delta`]: a delta folded onto the projection it came from reads
//! as the projection made fresh, and a pin's delta stays the size of the pin.

use super::doc::Doc;
use super::model::*;
use super::node_diff::NodeEdit;
use super::order_key;
use super::project::{Projection, project};
use super::project_delta::{apply, diff, normalized};
use super::reduce::apply_in_place;
use super::view::{LiveWorkspace, ViewRequest, view};
use serde_json::json;

const S: &str = "s1";

fn reference(id: &str) -> WorkspaceRef {
    WorkspaceRef::new(S, id)
}

fn item_id(id: &str) -> ItemId {
    workspace_item_id(&reference(id))
}

fn run(doc: &mut Doc, ops: serde_json::Value) {
    let ops: Vec<Op> = serde_json::from_value(ops).expect("ops");
    let mut next = 0;
    let mut mint = || {
        next += 1;
        format!("minted{next}")
    };
    apply_in_place(doc, &ops, &mut mint).expect("the reducer takes the ops");
}

/// A machine section with `n` workspaces and a group of the first three, and an empty Pinned.
fn fixture(n: usize) -> (Doc, Vec<LiveWorkspace>) {
    let mut sections = vec![Section::machine(S), Section::pinned()];
    for (section, key) in sections.iter_mut().zip(order_key::spread(2)) {
        section.order = key;
    }
    let mut doc = Doc::from_parts(0, sections, vec![]);
    let ids: Vec<String> = (0..n).map(|i| format!("w{i}")).collect();
    let refs: Vec<WorkspaceRef> = ids.iter().map(|id| reference(id)).collect();
    run(&mut doc, json!([{"op": "adopt", "refs": refs}]));
    let members: Vec<ItemId> = ids.iter().take(3).map(|id| item_id(id)).collect();
    run(&mut doc, json!([{"op": "group.create", "id": "g1", "name": "G", "items": members}]));
    let live = ids
        .iter()
        .map(|id| LiveWorkspace { session_id: S.into(), workspace_id: id.clone(), title: None })
        .collect();
    (doc, live)
}

fn projected(doc: &Doc, live: &[LiveWorkspace]) -> Projection {
    let request =
        ViewRequest { live: live.to_vec(), collapsed: Some(vec![]), ..Default::default() };
    project(doc, &view(doc, &request))
}

/// The delta from `before` to the projection after `ops`, folded back on, reads as that projection.
fn roundtrip(doc: &mut Doc, live: &[LiveWorkspace], ops: serde_json::Value) -> usize {
    let before = projected(doc, live);
    run(doc, ops);
    let after = projected(doc, live);
    let delta = diff(&before, &after);
    let mut folded = before;
    assert!(apply(&mut folded, &delta), "the delta fits the projection it came from");
    assert_eq!(normalized(&folded), normalized(&after));
    assert!(diff(&after, &after).is_empty(), "no change, no delta");
    serde_json::to_vec(&delta).expect("delta").len()
}

#[test]
fn a_pin_and_an_unpin_fold_back_to_the_fresh_projection() {
    let (mut doc, live) = fixture(12);
    roundtrip(&mut doc, &live, json!([{"op": "pin", "items": [item_id("w7")]}]));
    roundtrip(&mut doc, &live, json!([{"op": "pin", "items": [item_id("w1")]}]));
    roundtrip(&mut doc, &live, json!([{"op": "pin", "items": ["g1"]}]));
    roundtrip(&mut doc, &live, json!([{"op": "unpin", "items": [item_id("w7")]}]));
    roundtrip(&mut doc, &live, json!([{"op": "unpin", "items": ["g1", item_id("w1")]}]));
}

#[test]
fn a_move_a_delete_and_a_live_change_fold_back() {
    let (mut doc, mut live) = fixture(12);
    let machine = machine_section_id(S);
    roundtrip(
        &mut doc,
        &live,
        json!([{"op": "move", "items": [item_id("w9")], "to": {"section": machine, "index": 0}}]),
    );
    roundtrip(&mut doc, &live, json!([{"op": "item.delete", "id": item_id("w5")}]));
    // A workspace closes (leaves the live set) and a new one is not placed yet.
    let before = projected(&doc, &live);
    live.retain(|w| w.workspace_id != "w4");
    live.push(LiveWorkspace { session_id: S.into(), workspace_id: "new".into(), title: None });
    let after = projected(&doc, &live);
    let mut folded = before.clone();
    assert!(apply(&mut folded, &diff(&before, &after)));
    assert_eq!(normalized(&folded), normalized(&after));
}

#[test]
fn a_pins_delta_does_not_grow_with_the_sidebar() {
    let small = {
        let (mut doc, live) = fixture(50);
        roundtrip(&mut doc, &live, json!([{"op": "pin", "items": [item_id("w20")]}]))
    };
    let large = {
        let (mut doc, live) = fixture(5_000);
        roundtrip(&mut doc, &live, json!([{"op": "pin", "items": [item_id("w2000")]}]))
    };
    assert!(
        large <= small * 2,
        "a pin's delta is {large} bytes at 5,000 workspaces vs {small} at 50"
    );
}

#[test]
fn an_edit_on_another_base_does_not_fit() {
    let (mut doc, live) = fixture(6);
    let before = projected(&doc, &live);
    run(&mut doc, json!([{"op": "pin", "items": [item_id("w5")]}]));
    let delta = diff(&before, &projected(&doc, &live));
    let mut other = Projection::default();
    other.machines.insert(S.into(), vec![]);
    assert!(
        delta
            .machines
            .iter()
            .any(|edit| edit.edits.iter().any(|e| matches!(e, NodeEdit::Remove { .. })))
    );
    assert!(!apply(&mut other, &delta));
}
