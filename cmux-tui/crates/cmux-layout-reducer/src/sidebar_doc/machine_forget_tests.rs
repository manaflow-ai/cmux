//! `machine.forget`: a machine that is gone for good takes its section and
//! every placement of its workspaces with it (issue 74711: one Mac held 55
//! machine sections of deleted Cloud machines, and the sidebar refused new
//! sections once it reached 64).

use serde_json::json;

use super::reduce::{apply_in_place, apply_rows, check};
use super::*;

const HOME: &str = "home-mac";
const GONE: &str = "deleted-vm";

fn minter() -> impl FnMut() -> ItemId {
    let mut n = 0;
    move || {
        n += 1;
        format!("itm_minted_{n}")
    }
}

fn ws(session: &str, id: &str) -> ItemId {
    workspace_item_id(&WorkspaceRef::new(session, id))
}

/// Home's and GONE's machine sections and Pinned. GONE's section holds a
/// group with g1, g2 and a loose g3; Pinned holds GONE's g4 alone in a
/// pinned group, GONE's g5 loose, and home's h2; home's section holds h1.
fn doc() -> Doc {
    let mut pinned = Section::pinned();
    pinned.order = "a".into();
    let mut home = Section::machine(HOME);
    home.order = "b".into();
    let mut gone = Section::machine(GONE);
    gone.order = "c".into();
    let group = |id: &str, section: &str, order: &str| {
        let mut item = Item::new(
            id,
            section,
            Body::Group {
                name: id.into(),
                color: None,
                icon: None,
                collapsed: false,
                profile: None,
            },
        );
        item.order = order.into();
        item
    };
    let workspace = |session: &str, id: &str, section: &str, parent: Option<&str>, order: &str| {
        let mut item = Item::workspace(WorkspaceRef::new(session, id), section);
        item.parent = parent.map(str::to_string);
        item.order = order.into();
        item
    };
    let gone_id = machine_section_id(GONE);
    let home_id = machine_section_id(HOME);
    let items = vec![
        workspace(HOME, "h1", &home_id, None, "a"),
        group("grp_gone", &gone_id, "a"),
        workspace(GONE, "g1", &gone_id, Some("grp_gone"), "a"),
        workspace(GONE, "g2", &gone_id, Some("grp_gone"), "b"),
        workspace(GONE, "g3", &gone_id, None, "b"),
        group("grp_pinned", PINNED_SECTION_ID, "a"),
        workspace(GONE, "g4", PINNED_SECTION_ID, Some("grp_pinned"), "a"),
        workspace(GONE, "g5", PINNED_SECTION_ID, None, "b"),
        workspace(HOME, "h2", PINNED_SECTION_ID, None, "c"),
    ];
    let doc = Doc::from_parts(1, vec![pinned, home, gone], items);
    check(&doc).expect("fixture passes the invariants");
    doc
}

fn forget(session: &str) -> Op {
    serde_json::from_value(json!({"op": "machine.forget", "session_id": session}))
        .expect("machine.forget reads from the wire")
}

#[test]
fn forgetting_a_machine_takes_its_section_and_every_placement_of_it() {
    let mut doc = doc();
    let applied = apply_in_place(&mut doc, &[forget(GONE)], &mut minter()).expect("forget");
    assert!(doc.section(&machine_section_id(GONE)).is_none());
    assert!(doc.machine_section(GONE).is_none());
    for gone in [ws(GONE, "g1"), ws(GONE, "g2"), ws(GONE, "g3"), ws(GONE, "g4"), ws(GONE, "g5")] {
        assert!(doc.item(&gone).is_none(), "{gone} stayed");
    }
    // Its group, and the pinned group it left empty, went too.
    assert!(doc.item("grp_gone").is_none());
    assert!(doc.item("grp_pinned").is_none());
    // Home's rows stay where they were.
    assert_eq!(
        doc.item(&ws(HOME, "h1")).map(|i| i.section.as_str()),
        Some(&*machine_section_id(HOME))
    );
    assert_eq!(doc.item(&ws(HOME, "h2")).map(|i| i.section.as_str()), Some(PINNED_SECTION_ID));
    assert!(doc.section(PINNED_SECTION_ID).is_some());
    assert_eq!(doc.item_count(), 2);
    check(&doc).expect("the document still passes the invariants");
    assert_eq!(applied.changes.deleted_sections, vec![machine_section_id(GONE)]);
    assert_eq!(applied.changes.deleted_items.len(), 7);
}

#[test]
fn a_pinned_group_of_the_machine_goes_with_all_its_members() {
    let mut doc = doc();
    let mut other = Item::workspace(WorkspaceRef::new(GONE, "g6"), PINNED_SECTION_ID);
    other.parent = Some("grp_pinned".into());
    other.order = "b".into();
    // A group holds one machine's workspaces: every member goes, so the group does.
    apply_in_place(&mut doc, &[Op::ItemPut { item: other }], &mut minter()).expect("put");
    apply_in_place(&mut doc, &[forget(GONE)], &mut minter()).expect("forget");
    assert!(doc.item("grp_pinned").is_none());
    assert!(doc.item(&ws(GONE, "g6")).is_none());
}

#[test]
fn another_machines_pinned_group_stays() {
    let mut doc = doc_with_home_group();
    apply_in_place(&mut doc, &[forget(GONE)], &mut minter()).expect("forget");
    assert!(doc.item("grp_home").is_some());
    assert!(doc.item(&ws(HOME, "h3")).is_some());
}

fn doc_with_home_group() -> Doc {
    let mut doc = doc();
    let group = Item::new(
        "grp_home",
        PINNED_SECTION_ID,
        Body::Group {
            name: "Home".into(),
            color: None,
            icon: None,
            collapsed: false,
            profile: None,
        },
    );
    let mut member = Item::workspace(WorkspaceRef::new(HOME, "h3"), PINNED_SECTION_ID);
    member.parent = Some("grp_home".into());
    let mut group = group;
    group.order = "d".into();
    member.order = "a".into();
    apply_in_place(
        &mut doc,
        &[Op::ItemPut { item: group }, Op::ItemPut { item: member }],
        &mut minter(),
    )
    .expect("put");
    check(&doc).expect("fixture passes the invariants");
    doc
}

#[test]
fn forgetting_is_undone_by_its_inverse() {
    let before = doc();
    let mut doc = before.clone();
    let applied = apply_in_place(&mut doc, &[forget(GONE)], &mut minter()).expect("forget");
    apply_rows(&mut doc, &applied.inverse);
    doc.revision = before.revision;
    assert_eq!(doc, before);
    assert_eq!(doc.machine_section(GONE).map(|s| s.id.clone()), Some(machine_section_id(GONE)));
}

#[test]
fn forgetting_a_machine_the_sidebar_does_not_hold_changes_nothing() {
    let mut doc = doc();
    let before = doc.clone();
    let applied =
        apply_in_place(&mut doc, &[forget("never-seen")], &mut minter()).expect("a no-op");
    assert!(applied.changes.is_empty());
    assert_eq!(doc, before);
    // Twice is once.
    apply_in_place(&mut doc, &[forget(GONE)], &mut minter()).expect("forget");
    let applied = apply_in_place(&mut doc, &[forget(GONE)], &mut minter()).expect("again");
    assert!(applied.changes.is_empty());
}

#[test]
fn a_forgotten_machine_that_comes_back_gets_a_fresh_section() {
    let mut doc = doc();
    apply_in_place(&mut doc, &[forget(GONE)], &mut minter()).expect("forget");
    let adopt = Op::Adopt { refs: vec![WorkspaceRef::new(GONE, "g9")], to: None };
    apply_in_place(&mut doc, &[adopt], &mut minter()).expect("adopt");
    let section = doc.machine_section(GONE).expect("a new machine section");
    assert_eq!(doc.item(&ws(GONE, "g9")).map(|i| i.section.clone()), Some(section.id.clone()));
    check(&doc).expect("invariants");
}
