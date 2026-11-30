//! The cases of the Swift rules these replace (`PersonalSidebar+MixedOrder.swift`,
//! `PersonalGroupLifecycle.swift`), one per branch.

use super::*;

fn g(id: &str, top: Option<i64>) -> MixedGroup {
    MixedGroup { id: id.into(), top_index: top }
}
fn ws(row: i64) -> MixedNode {
    MixedNode::Workspace { row: Some(row) }
}
fn grp(id: &str) -> MixedNode {
    MixedNode::Group { id: id.into() }
}
fn set(items: &[&str]) -> BTreeSet<String> {
    items.iter().map(|s| s.to_string()).collect()
}
fn rows(items: &[&str]) -> Vec<String> {
    items.iter().map(|s| s.to_string()).collect()
}

#[test]
fn an_unknown_group_sends_nothing() {
    assert_eq!(
        group_placement("x", None, None, &[g("a", None)], 3, None, true),
        GroupPlacement::none()
    );
}

#[test]
fn before_a_group_it_takes_its_place_and_moves_before_it() {
    let groups = [g("a", Some(1)), g("b", Some(2)), g("c", None)];
    // c before a: takes a's place 1, moves to insertion 0.
    let placed = group_placement("c", None, Some(&grp("a")), &groups, 5, None, true);
    assert_eq!(
        placed,
        GroupPlacement { top: TopChange::Set, top_index: Some(1), move_to: Some(0) }
    );
    // a before b: insertion 1 lands where a already is: no move.
    let placed = group_placement("a", None, Some(&grp("b")), &groups, 5, None, true);
    assert_eq!(placed, GroupPlacement { top: TopChange::Set, top_index: Some(2), move_to: None });
}

#[test]
fn before_a_group_past_the_rows_it_clears_its_place() {
    let groups = [g("a", Some(9)), g("b", None)];
    let placed = group_placement("b", None, Some(&grp("a")), &groups, 3, None, true);
    assert_eq!(placed, GroupPlacement { top: TopChange::Clear, top_index: None, move_to: Some(0) });
}

#[test]
fn without_the_mixed_order_only_the_group_order_moves() {
    let groups = [g("a", Some(1)), g("b", None), g("c", None)];
    let before = group_placement("c", None, Some(&grp("a")), &groups, 5, None, false);
    assert_eq!(
        before,
        GroupPlacement { top: TopChange::Unchanged, top_index: None, move_to: Some(0) }
    );
    let after = group_placement("a", Some(&grp("c")), None, &groups, 5, None, false);
    assert_eq!(
        after,
        GroupPlacement { top: TopChange::Unchanged, top_index: None, move_to: Some(3) }
    );
    let loose = group_placement("a", Some(&ws(2)), Some(&ws(3)), &groups, 5, None, false);
    assert_eq!(loose, GroupPlacement::none());
}

#[test]
fn before_a_loose_row_it_takes_the_row_never_at_or_before_home() {
    let groups = [g("a", None)];
    let placed = group_placement("a", None, Some(&ws(3)), &groups, 5, Some(0), true);
    assert_eq!(placed, GroupPlacement { top: TopChange::Set, top_index: Some(3), move_to: None });
    let placed = group_placement("a", None, Some(&ws(0)), &groups, 5, Some(0), true);
    assert_eq!(placed, GroupPlacement { top: TopChange::Set, top_index: Some(1), move_to: None });
}

#[test]
fn a_row_without_an_index_or_the_end_clears_the_place() {
    let groups = [g("a", Some(2))];
    let placed = group_placement(
        "a",
        Some(&ws(1)),
        Some(&MixedNode::Workspace { row: None }),
        &groups,
        5,
        None,
        true,
    );
    assert_eq!(placed, GroupPlacement { top: TopChange::Clear, top_index: None, move_to: None });
}

#[test]
fn it_follows_the_other_groups_at_the_same_place() {
    // a moves to row 2 where b and c already are: after c (insertion 3).
    let groups = [g("a", None), g("b", Some(2)), g("c", Some(2))];
    let placed = group_placement("a", None, Some(&ws(2)), &groups, 5, None, true);
    assert_eq!(
        placed,
        GroupPlacement { top: TopChange::Set, top_index: Some(2), move_to: Some(3) }
    );
    // c already follows a, b at the end: no move when the last one is before it.
    let groups = [g("a", None), g("b", None), g("c", Some(1))];
    let placed = group_placement("a", None, None, &groups, 5, None, true);
    assert_eq!(placed, GroupPlacement { top: TopChange::Clear, top_index: None, move_to: Some(2) });
    let placed = group_placement("b", None, None, &groups, 5, None, true);
    assert_eq!(placed, GroupPlacement { top: TopChange::Clear, top_index: None, move_to: None });
}

#[test]
fn anchor_is_the_first_staying_row_at_or_after_top() {
    let all = rows(&["s/a", "s/b", "s/c", "s/d"]);
    assert_eq!(anchor_index(Some(1), &all, &set(&["s/b"])), 1); // s/c, second staying
    assert_eq!(anchor_index(Some(0), &all, &set(&["s/b"])), 0);
    assert_eq!(anchor_index(Some(3), &all, &set(&["s/d"])), 3); // none stays after: end
    assert_eq!(anchor_index(None, &all, &set(&[])), 4);
    assert_eq!(anchor_index(Some(7), &all, &set(&[])), 4);
}

#[test]
fn a_drop_before_a_group_takes_its_row_and_after_groups_regroups_them() {
    let groups = [g("x", Some(2)), g("y", None)];
    let all = rows(&["s/a", "s/b", "s/c"]);
    let nodes = [ws(0), grp("x"), grp("y"), ws(1)];
    let before = mixed_drop(&nodes, 1, &groups, &all, &set(&["s/a"]));
    assert_eq!(before, MixedDrop { index: Some(1), regroup: vec![] });
    let after = mixed_drop(&nodes, 3, &groups, &all, &set(&[]));
    assert_eq!(after, MixedDrop { index: None, regroup: vec!["x".into(), "y".into()] });
    let between = mixed_drop(&nodes, 2, &groups, &all, &set(&[]));
    assert_eq!(between, MixedDrop { index: Some(3), regroup: vec!["x".into()] });
    let clamped = mixed_drop(&nodes, 99, &groups, &all, &set(&[]));
    assert_eq!(clamped, MixedDrop::default());
}

fn lg(id: &str, pinned: bool) -> LifeGroup {
    LifeGroup { id: id.into(), pinned }
}
fn lr(member: &str, group: Option<&str>, live: bool) -> LifeRow {
    LifeRow { member: member.into(), group: group.map(Into::into), live }
}

#[test]
fn leaving_the_last_live_member_empties_an_unpinned_group() {
    let groups = [lg("g", false), lg("p", true), lg("h", false)];
    let rows = [
        lr("s/a", Some("g"), true),
        lr("s/b", Some("g"), false), // closed: holds no group open
        lr("s/c", Some("p"), true),
        lr("s/d", Some("h"), true),
        lr("s/e", Some("h"), true),
    ];
    assert_eq!(emptied(&groups, &rows, &set(&["s/a", "s/c", "s/d"]), None), vec!["g".to_string()]);
    assert!(emptied(&groups, &rows, &set(&["s/a"]), Some("g")).is_empty());
}

#[test]
fn whole_is_the_group_whose_live_members_are_exactly_these() {
    let groups = [lg("g", false), lg("h", false)];
    let rows = [
        lr("s/a", Some("g"), true),
        lr("s/b", Some("g"), false),
        lr("s/c", Some("h"), true),
        lr("s/d", Some("h"), true),
    ];
    assert_eq!(whole(&groups, &rows, &set(&["s/a"])), Some("g".into()));
    assert_eq!(whole(&groups, &rows, &set(&["s/c"])), None);
    assert_eq!(whole(&groups, &rows, &set(&[])), None);
}

#[test]
fn empty_and_prunable() {
    let rows = [lr("s/a", Some("g"), false), lr("s/b", Some("h"), true)];
    assert!(is_empty(&rows, "g"));
    assert!(!is_empty(&rows, "h"));
    assert!(is_empty(&rows, "none"));
    let groups = [lg("g", false), lg("p", true)];
    assert_eq!(prunable(&groups, &set(&["g", "p", "gone"])), vec!["g".to_string()]);
}

#[test]
fn the_requests_answer_on_the_wire() {
    let request: MixedOrderRequest = serde_json::from_value(serde_json::json!({
        "rule": "groupPlacement", "group": "a", "follower": {"workspace": {"row": 2}},
        "groups": [{"id": "a"}], "rows": 4, "mixed": true
    }))
    .unwrap();
    assert_eq!(respond_mixed_order(&request), serde_json::json!({"top": "set", "topIndex": 2}));
    let request: LifecycleRequest = serde_json::from_value(serde_json::json!({
        "rule": "whole", "groups": [{"id": "g"}], "rows": [{"member": "s/a", "group": "g", "live": true}], "members": ["s/a"]
    }))
    .unwrap();
    assert_eq!(respond_lifecycle(&request), serde_json::json!({"group": "g"}));
}
