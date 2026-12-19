//! A drag's drop on or inside an archived group: the row joins the group, the group stays archived,
//! its own Unarchive brings the row back, and no other group changes. The user, 2026-12-08: "i
//! should be able to move archived and unarchived workspaces alike into an archived group".

use serde_json::json;

use super::super::order_key;
use super::super::plan::{PlanRequest, plan};
use super::super::reduce::check;
use super::*;

const SESSION: &str = "s1";

fn ws(id: &str) -> ItemId {
    workspace_item_id(&WorkspaceRef::new(SESSION, id))
}

fn machine() -> SectionId {
    machine_section_id(SESSION)
}

fn run(doc: &mut Doc, ops: Vec<Op>) {
    let mut mint = || "minted".to_string();
    apply_in_place(doc, &ops, &mut mint).expect("the reducer takes the ops");
    check(doc).expect("the document keeps its invariants");
}

fn group(id: &str, parent: Option<&str>, members: &[&str]) -> Op {
    Op::GroupCreate {
        id: Some(id.into()),
        name: id.into(),
        color: None,
        icon: None,
        profile: None,
        items: members.iter().map(|id| ws(id)).collect(),
        to: parent.map(|parent| Target {
            section: machine(),
            parent: Some(parent.into()),
            ..Target::default()
        }),
    }
}

/// The Pinned band, empty, and the machine section: w0, ga (a1, a2), gb (b1, b2), gs (s1, s2), w8, w9.
fn fixture() -> Doc {
    let mut keys = order_key::spread(2).into_iter();
    let mut band = Section::pinned();
    band.order = keys.next().expect("a key");
    let mut section = Section::machine(SESSION);
    section.order = keys.next().expect("a key");
    let mut doc = Doc::from_parts(0, vec![band, section], vec![]);
    let refs = ["w0", "a1", "a2", "b1", "b2", "s1", "s2", "w8", "w9"]
        .map(|id| WorkspaceRef::new(SESSION, id))
        .to_vec();
    run(&mut doc, vec![Op::Adopt { refs, to: None }]);
    run(
        &mut doc,
        vec![
            group("ga", None, &["a1", "a2"]),
            group("gb", None, &["b1", "b2"]),
            group("gs", None, &["s1", "s2"]),
        ],
    );
    assert_eq!(list(&doc, None), ["w0", "ga", "gb", "gs", "w8", "w9"]);
    doc
}

/// One sibling list of the machine section, in order, workspace ids unwrapped.
fn list(doc: &Doc, parent: Option<&str>) -> Vec<String> {
    doc.list(&machine(), parent)
        .map(|item| {
            item.body.workspace().map_or_else(|| item.id.clone(), |r| r.workspace_id.clone())
        })
        .collect()
}

fn is_archived(doc: &Doc, id: &str) -> bool {
    doc.item(id).or_else(|| doc.item(&ws(id))).expect("item").archived()
}

/// Archive rows by their workspace ids.
fn archive_rows(doc: &mut Doc, ids: &[&str]) {
    run(doc, vec![Op::Archive { items: ids.iter().map(|id| ws(id)).collect() }]);
}

/// Archive a group itself, as Archive Group does.
fn archive_group(doc: &mut Doc, id: &str) {
    run(doc, vec![Op::Archive { items: vec![id.into()] }]);
}

fn into(group: &str) -> Target {
    Target { section: machine(), parent: Some(group.into()), ..Target::default() }
}

fn after(group: &str, member: &str) -> Target {
    Target { after: Some(ws(member)), ..into(group) }
}

/// The names of `ops`, in order.
fn names(ops: &[Op]) -> Vec<String> {
    ops.iter()
        .map(|op| {
            let op = serde_json::to_value(op).expect("an op serializes");
            op["op"].as_str().unwrap_or_default().to_string()
        })
        .collect()
}

/// Plan a drop of the workspaces `rows` at `to`, apply it, and return the ops' names.
fn drop_rows(doc: &mut Doc, rows: &[&str], to: Target) -> Vec<String> {
    let items: Vec<ItemId> = rows.iter().map(|id| ws(id)).collect();
    let ops = drop(doc, &items, &to).expect("the drop is planned");
    let names = names(&ops);
    run(doc, ops);
    names
}

#[test]
fn a_drop_that_meets_no_archived_group_is_the_one_move() {
    let mut doc = fixture();
    assert_eq!(drop_rows(&mut doc, &["w9"], into("ga")), ["move"]);
    assert_eq!(list(&doc, Some("ga")), ["a1", "a2", "w9"]);
    let top = Target { section: machine(), index: Some(0), ..Target::default() };
    assert_eq!(drop_rows(&mut doc, &["w9"], top), ["move"]);
    assert_eq!(list(&doc, None), ["w9", "w0", "ga", "gb", "gs", "w8"]);
}

#[test]
fn a_live_row_dropped_on_a_group_archived_by_hand_joins_it_and_the_group_stays_archived() {
    let mut doc = fixture();
    archive_group(&mut doc, "ga");
    assert_eq!(drop_rows(&mut doc, &["w9"], into("ga")), ["move", "archive"]);
    assert!(is_archived(&doc, "ga"), "the group is live again");
    assert!(!is_archived(&doc, "w9"), "the row took a mark of its own");
    assert_eq!(list(&doc, Some("ga")), ["a1", "a2", "w9"]);
    assert_eq!(list(&doc, None), ["w0", "gb", "gs", "w8", "ga"]);
    // The group's own Unarchive brings the row back with the rest.
    run(&mut doc, vec![Op::Unarchive { items: vec!["ga".into()] }]);
    assert!(!is_archived(&doc, "ga") && !is_archived(&doc, "w9"));
    assert_eq!(list(&doc, None), ["w0", "ga", "gb", "gs", "w8"]);
}

#[test]
fn a_live_row_dropped_between_the_members_of_a_group_archived_by_hand_rests_at_that_gap() {
    let mut doc = fixture();
    archive_group(&mut doc, "ga");
    assert_eq!(drop_rows(&mut doc, &["w9"], after("ga", "a1")), ["move", "archive"]);
    assert!(is_archived(&doc, "ga") && !is_archived(&doc, "w9"));
    assert_eq!(list(&doc, Some("ga")), ["a1", "w9", "a2"]);
}

#[test]
fn an_archived_row_joins_a_group_archived_by_hand_as_it_is() {
    let mut doc = fixture();
    archive_rows(&mut doc, &["w9"]);
    archive_group(&mut doc, "ga");
    assert_eq!(drop_rows(&mut doc, &["w9"], into("ga")), ["move"]);
    assert!(is_archived(&doc, "ga") && is_archived(&doc, "w9"));
    assert_eq!(list(&doc, Some("ga")), ["a1", "a2", "w9"]);
}

#[test]
fn a_live_row_dropped_in_a_group_that_archived_with_its_members_is_archived_at_its_gap() {
    let mut doc = fixture();
    archive_rows(&mut doc, &["a1", "a2"]);
    let by = |doc: &Doc| doc.item("ga").expect("ga").extra.get(ARCHIVED_BY_KEY).cloned();
    assert_eq!(by(&doc), Some(json!(ARCHIVED_BY_MEMBERS)));
    assert_eq!(drop_rows(&mut doc, &["w9"], after("ga", "a1")), ["archive", "move"]);
    assert!(is_archived(&doc, "ga") && is_archived(&doc, "w9"));
    assert_eq!(by(&doc), Some(json!(ARCHIVED_BY_MEMBERS)));
    assert_eq!(list(&doc, Some("ga")), ["a1", "w9", "a2"]);
    // On its header: last of its members.
    assert_eq!(drop_rows(&mut doc, &["w8"], into("ga")), ["archive", "move"]);
    assert!(is_archived(&doc, "ga") && is_archived(&doc, "w8"));
    assert_eq!(list(&doc, Some("ga")), ["a1", "w9", "a2", "w8"]);
    assert_eq!(list(&doc, None), ["w0", "gb", "gs", "ga"]);
}

#[test]
fn an_archived_row_joins_a_group_that_archived_with_its_members_as_it_is() {
    let mut doc = fixture();
    archive_rows(&mut doc, &["a1", "a2", "w9"]);
    assert_eq!(drop_rows(&mut doc, &["w9"], after("ga", "a1")), ["move"]);
    assert!(is_archived(&doc, "ga") && is_archived(&doc, "w9"));
    assert_eq!(list(&doc, Some("ga")), ["a1", "w9", "a2"]);
}

#[test]
fn rows_of_both_kinds_dropped_together_join_either_group() {
    let mut doc = fixture();
    archive_rows(&mut doc, &["w9"]);
    archive_group(&mut doc, "ga");
    assert_eq!(drop_rows(&mut doc, &["w8", "w9"], into("ga")), ["move", "archive"]);
    assert!(is_archived(&doc, "ga") && is_archived(&doc, "w9") && !is_archived(&doc, "w8"));
    assert_eq!(list(&doc, Some("ga")), ["a1", "a2", "w8", "w9"]);

    let mut doc = fixture();
    archive_rows(&mut doc, &["w9", "b1", "b2"]);
    assert_eq!(drop_rows(&mut doc, &["w8", "w9"], into("gb")), ["archive", "move"]);
    assert!(is_archived(&doc, "gb") && is_archived(&doc, "w9") && is_archived(&doc, "w8"));
    assert_eq!(list(&doc, Some("gb")), ["b1", "b2", "w8", "w9"]);
}

#[test]
fn the_group_a_last_live_row_left_stays_as_it_was() {
    let mut doc = fixture();
    archive_rows(&mut doc, &["s1", "a1", "a2"]);
    assert!(!is_archived(&doc, "gs") && is_archived(&doc, "ga"));
    let before = list(&doc, None);
    // s2 is the last live row of gs: archiving it where it is would archive gs with it.
    assert_eq!(drop_rows(&mut doc, &["s2"], into("ga")), ["archive", "move", "unarchive"]);
    assert!(!is_archived(&doc, "gs"), "the source group archived");
    assert!(is_archived(&doc, "ga") && is_archived(&doc, "s2") && is_archived(&doc, "s1"));
    assert_eq!(list(&doc, None), before);
    assert_eq!(list(&doc, Some("gs")), ["s1"]);
    assert_eq!(list(&doc, Some("ga")), ["a1", "a2", "s2"]);
}

#[test]
fn a_group_archived_by_hand_keeps_its_place_among_the_archived() {
    let mut doc = fixture();
    archive_group(&mut doc, "ga");
    archive_group(&mut doc, "gb");
    assert_eq!(list(&doc, None), ["w0", "gs", "w8", "w9", "ga", "gb"]);
    // Archived again it would list last, after gb: one more move puts it back before gb.
    assert_eq!(drop_rows(&mut doc, &["w9"], into("ga")), ["move", "archive", "move"]);
    assert_eq!(list(&doc, None), ["w0", "gs", "w8", "ga", "gb"]);
    assert!(is_archived(&doc, "ga") && is_archived(&doc, "gb") && !is_archived(&doc, "w9"));
    // Unarchive still puts it back where it was archived from.
    run(&mut doc, vec![Op::Unarchive { items: vec!["ga".into()] }]);
    assert_eq!(list(&doc, None), ["w0", "ga", "gs", "w8", "gb"]);
}

#[test]
fn a_row_dropped_in_a_live_group_inside_an_archived_one_leaves_the_outer_group_archived() {
    let mut doc = fixture();
    run(&mut doc, vec![group("gi", Some("ga"), &["a2"])]);
    archive_group(&mut doc, "ga");
    assert_eq!(drop_rows(&mut doc, &["w9"], into("gi")), ["move", "archive"]);
    assert!(is_archived(&doc, "ga") && !is_archived(&doc, "gi") && !is_archived(&doc, "w9"));
    assert_eq!(list(&doc, Some("gi")), ["a2", "w9"]);
}

#[test]
fn archiving_the_group_again_does_not_archive_the_live_group_above_it() {
    let mut doc = fixture();
    // go holds gi alone. gi is archived by hand, which archives go with it; go is then unarchived
    // by hand, so it is live with nothing live in it.
    run(&mut doc, vec![group("go", None, &["w8"])]);
    run(&mut doc, vec![group("gi", Some("go"), &["w8"])]);
    assert_eq!(list(&doc, Some("go")), ["gi"]);
    archive_group(&mut doc, "gi");
    assert!(is_archived(&doc, "go"));
    run(&mut doc, vec![Op::Unarchive { items: vec!["go".into()] }]);
    assert!(!is_archived(&doc, "go") && is_archived(&doc, "gi"));
    let before = list(&doc, None);
    assert_eq!(drop_rows(&mut doc, &["w9"], into("gi")), ["move", "archive", "unarchive"]);
    assert!(is_archived(&doc, "gi") && !is_archived(&doc, "go") && !is_archived(&doc, "w9"));
    assert_eq!(list(&doc, Some("gi")), ["w8", "w9"]);
    let mut after = before;
    after.retain(|id| id != "w9");
    assert_eq!(list(&doc, None), after);
}

#[test]
fn a_row_moved_inside_its_group_archived_by_hand_leaves_it_archived() {
    let mut doc = fixture();
    archive_group(&mut doc, "ga");
    let first = Target { index: Some(0), ..into("ga") };
    // The row was in the group already: the move wakes nothing, so there is nothing to archive again.
    assert_eq!(drop_rows(&mut doc, &["a2"], first), ["move"]);
    assert!(is_archived(&doc, "ga"));
    assert_eq!(list(&doc, Some("ga")), ["a2", "a1"]);
}

#[test]
fn a_pinned_row_is_refused_with_the_pin_refusals_code() {
    let mut doc = fixture();
    // b1 is pinned inside gb; w0 is pinned in the band.
    run(&mut doc, vec![Op::Pin { items: vec![ws("b1"), ws("w0")] }]);
    assert!(doc.item(&ws("b1")).expect("b1").pinned_in_group());
    assert_eq!(doc.item(&ws("w0")).expect("w0").section, PINNED_SECTION_ID);
    archive_group(&mut doc, "ga");
    for row in ["b1", "w0"] {
        assert_eq!(drop(&doc, &[ws(row)], &into("ga")), Err(PlanRefusal::Pinned), "{row}");
        assert_eq!(drop(&doc, &[ws("w9"), ws(row)], &into("ga")), Err(PlanRefusal::Pinned));
    }
    // The same rows into a live group are the move's to judge.
    assert_eq!(names(&drop(&doc, &[ws("b1")], &into("gs")).expect("planned")), ["move"]);
    let code = serde_json::to_value(PlanRefusal::Pinned).expect("a code");
    assert_eq!(code, json!(Refusal::Pinned.as_str()));
}

#[test]
fn a_row_or_a_group_the_document_does_not_hold_is_left_to_the_move() {
    let mut doc = fixture();
    archive_group(&mut doc, "ga");
    assert_eq!(names(&drop(&doc, &[ws("gone")], &into("ga")).expect("planned")), ["move"]);
    assert_eq!(names(&drop(&doc, &[ws("w9")], &into("g_gone")).expect("planned")), ["move"]);
}

#[test]
fn the_plan_request_reads_a_moves_target() {
    let mut doc = fixture();
    archive_group(&mut doc, "ga");
    let request: PlanRequest = serde_json::from_value(json!({
        "plan": "drop",
        "items": [ws("w9")],
        "to": {"section": machine(), "parent": "ga", "after": ws("a1")},
    }))
    .expect("the request reads");
    let ops = plan(&doc, &request).expect("planned");
    assert_eq!(
        serde_json::to_value(&ops).expect("ops serialize"),
        json!([
            {"op": "move", "items": [ws("w9")], "to": {"section": machine(), "parent": "ga", "after": ws("a1")}},
            {"op": "archive", "items": ["ga"]},
        ])
    );
}
