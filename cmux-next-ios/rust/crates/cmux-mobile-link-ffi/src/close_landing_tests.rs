//! Where the phone lands after the tab it showed closes under it (close_landing.rs): the
//! Mac's close-focus rule over the closed tab's pane, then over the workspace's whole list.

use super::*;

fn tab(id: &str, pane: Option<&str>) -> ClosedTabPlace {
    ClosedTabPlace { id: id.into(), pane: pane.map(Into::into) }
}

/// Tabs as `(id, pane)` pairs, `""` for a pane the phone does not know.
fn tabs(list: &[(&str, &str)]) -> Vec<ClosedTabPlace> {
    list.iter().map(|(id, pane)| tab(id, (!pane.is_empty()).then_some(*pane))).collect()
}

/// `before` without the ids in `gone`, in the same order.
fn without(before: &[ClosedTabPlace], gone: &[&str]) -> Vec<ClosedTabPlace> {
    before.iter().filter(|tab| !gone.contains(&tab.id.as_str())).cloned().collect()
}

fn land(closed: &str, before: &[ClosedTabPlace], after: &[ClosedTabPlace]) -> Option<String> {
    close_landing_tab(closed.into(), before.to_vec(), after.to_vec())
}

#[test]
fn next_tab_in_the_same_pane() {
    let before = tabs(&[("a", "P"), ("b", "P"), ("c", "P"), ("d", "Q")]);
    assert_eq!(land("b", &before, &without(&before, &["b"])), Some("c".into()));
}

#[test]
fn last_tab_of_a_pane_lands_on_the_previous_in_that_pane_not_the_next_panes_first() {
    let before = tabs(&[("a", "P"), ("b", "P"), ("c", "Q"), ("d", "Q")]);
    assert_eq!(land("b", &before, &without(&before, &["b"])), Some("a".into()));
}

#[test]
fn a_panes_only_tab_lands_on_the_whole_list_neighbor_next_else_previous() {
    let before = tabs(&[("a", "P"), ("b", "Q"), ("c", "R")]);
    assert_eq!(land("b", &before, &without(&before, &["b"])), Some("c".into()));
    assert_eq!(land("c", &before, &without(&before, &["c"])), Some("b".into()));
}

#[test]
fn unknown_panes_land_on_the_whole_list_neighbor() {
    let before = tabs(&[("a", ""), ("b", ""), ("c", "")]);
    assert_eq!(land("b", &before, &without(&before, &["b"])), Some("c".into()));
    assert_eq!(land("c", &before, &without(&before, &["c"])), Some("b".into()));
    // Only the closed tab's pane is unknown: the whole list, not the next tab's pane.
    let mixed = tabs(&[("a", "P"), ("b", ""), ("c", "Q"), ("d", "Q")]);
    assert_eq!(land("b", &mixed, &without(&mixed, &["b"])), Some("c".into()));
}

#[test]
fn the_last_tab_of_the_workspace_lands_nowhere() {
    let before = tabs(&[("a", "P")]);
    assert_eq!(land("a", &before, &[]), None);
    let unknown = tabs(&[("a", "")]);
    assert_eq!(land("a", &unknown, &[]), None);
}

#[test]
fn a_closed_id_the_phone_did_not_list_lands_on_the_first_survivor() {
    let before = tabs(&[("a", "P"), ("b", "Q")]);
    let after = tabs(&[("b", "Q"), ("a", "P")]);
    assert_eq!(land("z", &before, &after), Some("b".into()));
}

#[test]
fn several_tabs_closed_at_once_land_on_the_nearest_survivor() {
    let before = tabs(&[("a", "P"), ("b", "P"), ("c", "P"), ("d", "P"), ("e", "Q")]);
    // In the pane: past the other closed tab to the next survivor.
    assert_eq!(land("b", &before, &without(&before, &["b", "c"])), Some("d".into()));
    // Nothing after it in the pane survives: the nearest one before it.
    assert_eq!(land("c", &before, &without(&before, &["b", "c", "d"])), Some("a".into()));
    // The whole pane went: the nearest survivor in the whole list.
    assert_eq!(land("b", &before, &without(&before, &["a", "b", "c", "d"])), Some("e".into()));
}

#[test]
fn a_tab_that_did_not_close_stays() {
    let before = tabs(&[("a", "P"), ("b", "P"), ("c", "Q")]);
    // It moved to another pane: still listed, so the phone keeps it.
    let after = tabs(&[("a", "P"), ("b", "Q"), ("c", "Q")]);
    assert_eq!(land("b", &before, &after), Some("b".into()));
}

#[test]
fn a_survivor_that_moved_away_does_not_count_for_the_closed_tabs_pane() {
    let before = tabs(&[("a", "P"), ("b", "P"), ("c", "P"), ("d", "Q")]);
    // `c` moved to Q as `b` closed; `a` is the closed tab's pane's only survivor.
    let after = tabs(&[("a", "P"), ("d", "Q"), ("c", "Q")]);
    assert_eq!(land("b", &before, &after), Some("a".into()));
}
