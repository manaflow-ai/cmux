//! One list of every machine's workspaces: a machine section holds other
//! machines' loose workspaces, so `cmux ssh` lists its workspace right below
//! the one it ran in, as Cmd-N does. Groups and remote groups stay one machine's.

use std::collections::BTreeMap;

use super::accept::{Acceptance, drag_begin};
use super::project::{Node, project};
use super::reduce::{apply_in_place, check, repair};
use super::view::{LiveWorkspace, ViewRequest, view};
use super::*;

const MAC: &str = "mac";
const BOX: &str = "tinybox";
const GROUP: &str = "grp_mac";

fn ws(session: &str, id: &str) -> ItemId {
    workspace_item_id(&WorkspaceRef::new(session, id))
}

fn apply(doc: &mut Doc, ops: &[Op]) -> Result<(), Refusal> {
    apply_in_place(doc, ops, &mut || "itm_x".to_string()).map(|_| ())
}

fn adopt(session: &str, id: &str) -> Op {
    Op::Adopt { refs: vec![WorkspaceRef::new(session, id)], to: None }
}

fn below(session: &str, id: &str, anchor: ItemId) -> Op {
    let to = Target { after: Some(anchor), ..Target::end(&machine_section_id(MAC)) };
    Op::Move { items: vec![ws(session, id)], to }
}

/// The Mac's m1, m2, m3 and a group with g1; tinybox's b1 in its own section.
fn doc() -> Doc {
    let mut doc = Doc::from_parts(1, vec![Section::machine(MAC)], vec![]);
    let mut ops: Vec<Op> = ["m1", "m2", "m3", "g1"].iter().map(|id| adopt(MAC, id)).collect();
    ops.push(Op::GroupCreate {
        id: Some(GROUP.into()),
        name: "work".into(),
        color: None,
        icon: None,
        profile: None,
        items: vec![ws(MAC, "g1")],
        to: Some(Target::end(&machine_section_id(MAC))),
    });
    ops.push(adopt(BOX, "b1"));
    apply(&mut doc, &ops).expect("fixture");
    doc
}

fn list(doc: &Doc, session: &str) -> Vec<ItemId> {
    doc.list(&machine_section_id(session), None).map(|item| item.id.clone()).collect()
}

#[test]
fn a_remote_workspace_lists_right_below_a_local_one() {
    let mut doc = doc();
    apply(&mut doc, &[adopt(BOX, "b2"), below(BOX, "b2", ws(MAC, "m1"))]).expect("placed");
    check(&doc).expect("valid");
    let order = list(&doc, MAC);
    let at = order.iter().position(|id| *id == ws(MAC, "m1")).expect("m1");
    assert_eq!(order.get(at + 1), Some(&ws(BOX, "b2")));
    assert_eq!(list(&doc, BOX), vec![ws(BOX, "b1")], "its other workspaces stay");
    // The rows the app draws carry it in the Mac's list.
    let live = |session: &str, id: &str| LiveWorkspace {
        session_id: session.into(),
        workspace_id: id.into(),
        title: None,
    };
    let request = ViewRequest {
        live: vec![live(MAC, "m1"), live(BOX, "b1"), live(BOX, "b2")],
        ..ViewRequest::default()
    };
    let projection = project(&doc, &view(&doc, &request));
    let nodes = projection.machines.get(MAC).expect("the Mac's list");
    assert!(nodes.iter().any(
        |node| matches!(node, Node::Workspace { reference, .. } if reference.session_id == BOX)
    ));
}

#[test]
fn a_group_takes_no_other_machines_workspace() {
    let mut doc = doc();
    let to = Target { parent: Some(GROUP.into()), ..Target::end(&machine_section_id(MAC)) };
    let into = Op::Move { items: vec![ws(BOX, "b1")], to };
    assert_eq!(apply(&mut doc, &[into]), Err(Refusal::CrossMachine));
}

#[test]
fn a_group_does_not_move_into_another_machines_list() {
    let mut doc = doc();
    let into = Op::Move { items: vec![GROUP.into()], to: Target::end(&machine_section_id(BOX)) };
    assert_eq!(apply(&mut doc, &[into]), Err(Refusal::CrossMachine));
}

#[test]
fn repair_keeps_a_mixed_list() {
    let mut doc = doc();
    apply(&mut doc, &[below(BOX, "b1", ws(MAC, "m1"))]).expect("placed");
    let before = doc.clone();
    assert!(!repair(&mut doc));
    assert_eq!(doc, before);
}

#[test]
fn forgetting_a_machine_keeps_other_machines_rows_it_listed() {
    let mut doc = doc();
    let away = Op::Move { items: vec![ws(MAC, "m2")], to: Target::end(&machine_section_id(BOX)) };
    apply(&mut doc, &[away, below(BOX, "b1", ws(MAC, "m1"))]).expect("placed");
    apply(&mut doc, &[Op::MachineForget { session_id: BOX.into() }]).expect("forgotten");
    check(&doc).expect("valid");
    assert!(doc.item(&ws(BOX, "b1")).is_none(), "its workspace in the Mac's list goes");
    let section = doc.item(&ws(MAC, "m2")).map(|item| item.section.clone());
    assert_eq!(section, Some(machine_section_id(MAC)), "the Mac's workspace comes home");
}

#[test]
fn a_remote_group_gathers_its_machines_rows() {
    let mut doc = doc();
    let away = Op::Move { items: vec![ws(MAC, "m2")], to: Target::end(&machine_section_id(BOX)) };
    apply(&mut doc, &[away, below(BOX, "b1", ws(MAC, "m1"))]).expect("placed");
    let patch = SectionPatch { host_group: Some(true), ..SectionPatch::default() };
    apply(&mut doc, &[Op::SectionUpdate { id: machine_section_id(BOX), patch }]).expect("grouped");
    check(&doc).expect("valid");
    assert_eq!(list(&doc, BOX), vec![ws(BOX, "b1")]);
    assert!(list(&doc, MAC).contains(&ws(MAC, "m2")));
}

/// A drag reorders the row in the list that holds it. A drop on another
/// machine's rows is still refused: the app reads that as moving the chat there.
#[test]
fn a_drag_reorders_a_listed_remote_row_and_still_refuses_another_machines_list() {
    let mut doc = doc();
    apply(&mut doc, &[adopt(BOX, "b2"), below(BOX, "b2", ws(MAC, "m1"))]).expect("placed");
    let live =
        ["m1", "m2", "m3", "g1"].map(|id| (MAC, id)).into_iter().chain([(BOX, "b1"), (BOX, "b2")]);
    let live = live
        .map(|(session, id)| LiveWorkspace {
            session_id: session.into(),
            workspace_id: id.into(),
            title: None,
        })
        .collect();
    let rows = view(&doc, &ViewRequest { live, ..ViewRequest::default() });
    let table: BTreeMap<String, Acceptance> = drag_begin(&doc, &rows, &[ws(BOX, "b2")]);
    assert!(table[&ws(MAC, "m3")].after, "reorders among the Mac's rows");
    assert!(!table[&ws(MAC, "g1")].after, "not into the Mac's group");
    let unlisted: BTreeMap<String, Acceptance> = drag_begin(&doc, &rows, &[ws(BOX, "b1")]);
    assert!(!unlisted[&ws(MAC, "m3")].after);
}

#[test]
fn a_group_made_from_a_listed_remote_row_forms_on_its_own_machine() {
    let mut doc = doc();
    apply(&mut doc, &[adopt(BOX, "b2"), below(BOX, "b2", ws(MAC, "m1"))]).expect("placed");
    let to = Target { before: Some(ws(BOX, "b2")), ..Target::end(&machine_section_id(MAC)) };
    for (id, to) in [("grp_a", None), ("grp_b", Some(to))] {
        let mut doc = doc.clone();
        let create = Op::GroupCreate {
            id: Some(id.into()),
            name: "remote".into(),
            color: None,
            icon: None,
            profile: None,
            items: vec![ws(BOX, "b2")],
            to,
        };
        apply(&mut doc, &[create]).expect("grouped");
        check(&doc).expect("valid");
        assert_eq!(doc.item(id).map(|g| g.section.clone()), Some(machine_section_id(BOX)));
        assert_eq!(doc.item(&ws(BOX, "b2")).and_then(|i| i.parent.clone()), Some(id.into()));
    }
}

/// A raw put (undo, redo) checks the rows a section holds when it becomes a remote group.
#[test]
fn a_remote_group_put_over_another_machines_row_is_refused() {
    let mut doc = doc();
    let away = Op::Move { items: vec![ws(MAC, "m2")], to: Target::end(&machine_section_id(BOX)) };
    apply(&mut doc, &[away]).expect("placed");
    let mut section = doc.section(&machine_section_id(BOX)).expect("tinybox").clone();
    section.host_group = true;
    assert_eq!(apply(&mut doc, &[Op::SectionPut { section }]), Err(Refusal::CrossMachine));
}
