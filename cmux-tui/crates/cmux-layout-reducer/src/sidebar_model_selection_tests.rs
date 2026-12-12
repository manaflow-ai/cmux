//! Parity with `SidebarModel+Selection.swift` and the `SidebarModel.swift` checks this module took.

#![allow(clippy::needless_update)]

use super::*;
use crate::sidebar_model::{Request, respond};
use serde_json::json;

fn ids(list: &[&str]) -> BTreeSet<Id> {
    list.iter().map(|s| s.to_string()).collect()
}

fn order(list: &[&str]) -> Vec<Id> {
    list.iter().map(|s| s.to_string()).collect()
}

fn id(s: &str) -> Id {
    s.to_string()
}

fn state(
    selection: &[&str],
    anchor: Option<&str>,
    extent: Option<&str>,
    shown: Option<&str>,
) -> SelectionState {
    SelectionState {
        selection: ids(selection),
        anchor: anchor.map(id),
        extent: extent.map(id),
        shown: shown.map(id),
        pending: BTreeSet::new(),
        ..Default::default()
    }
}

#[test]
fn a_click_selects_only_the_row_and_shows_it() {
    let s = state(&["a", "b"], Some("a"), Some("b"), Some("a"));
    let out = click(&s, &id("c")).unwrap();
    assert_eq!(out.selection, ids(&["c"]));
    assert_eq!(out.anchor, Some(id("c")));
    assert_eq!(out.extent, None);
    assert_eq!(out.select, Some(id("c")));
    assert!(!out.preserve);
}

#[test]
fn a_row_still_being_made_takes_no_gesture() {
    let mut s = state(&["a"], Some("a"), None, Some("a"));
    s.pending = ids(&["p"]);
    assert_eq!(click(&s, &id("p")), None);
    assert_eq!(toggle_selection(&s, &id("p"), &[], &[]), None);
    assert_eq!(extend_selection(&s, &id("p"), &order(&["a", "p"]), false), None);
}

#[test]
fn cmd_click_adds_a_row_and_anchors_on_it() {
    let s = state(&["a"], Some("a"), Some("a"), Some("a"));
    let out = toggle_selection(&s, &id("b"), &[], &[]).unwrap();
    assert_eq!(out.selection, ids(&["a", "b"]));
    assert_eq!(out.anchor, Some(id("b")));
    assert_eq!(out.extent, None);
    assert_eq!(out.select, None);
}

#[test]
fn cmd_click_keeps_the_last_selected_row() {
    let s = state(&["a"], Some("a"), None, Some("a"));
    assert_eq!(toggle_selection(&s, &id("a"), &order(&["a"]), &[]), None);
}

#[test]
fn cmd_click_off_the_shown_row_shows_the_first_left_in_drawn_order() {
    let s = state(&["a", "b", "t"], Some("a"), None, Some("a"));
    // The pinned tile `t` is drawn first; the list draws `a` then `b`.
    let out = toggle_selection(&s, &id("a"), &order(&["a", "b"]), &order(&["t"])).unwrap();
    assert_eq!(out.selection, ids(&["b", "t"]));
    assert_eq!(out.select, Some(id("t")));
    assert!(out.preserve);
    assert_eq!(out.anchor, Some(id("a")));
}

#[test]
fn cmd_click_off_another_row_shows_the_same_workspace() {
    let s = state(&["a", "b"], Some("a"), Some("b"), Some("a"));
    let out = toggle_selection(&s, &id("b"), &order(&["a", "b"]), &[]).unwrap();
    assert_eq!(out.selection, ids(&["a"]));
    assert_eq!(out.select, None);
    assert_eq!(out.extent, None);
}

#[test]
fn shift_click_selects_the_range_from_the_anchor() {
    let s = state(&["b"], Some("b"), None, Some("b"));
    let out = extend_selection(&s, &id("d"), &order(&["a", "b", "c", "d", "e"]), false).unwrap();
    assert_eq!(out.selection, ids(&["b", "c", "d"]));
    assert_eq!(out.anchor, Some(id("b")));
    assert_eq!(out.extent, Some(id("d")));
    assert_eq!(out.select, None);
    let back = extend_selection(&s, &id("a"), &order(&["a", "b", "c"]), false).unwrap();
    assert_eq!(back.selection, ids(&["a", "b"]));
}

#[test]
fn cmd_shift_click_adds_the_range() {
    let s = state(&["e", "b"], Some("b"), None, Some("b"));
    let out = extend_selection(&s, &id("c"), &order(&["a", "b", "c", "d", "e"]), true).unwrap();
    assert_eq!(out.selection, ids(&["b", "c", "e"]));
}

#[test]
fn shift_click_starts_from_the_shown_row_when_the_anchor_left_the_selection() {
    let s = state(&["c"], Some("a"), None, Some("c"));
    let out = extend_selection(&s, &id("e"), &order(&["a", "b", "c", "d", "e"]), false).unwrap();
    assert_eq!(out.selection, ids(&["c", "d", "e"]));
    assert_eq!(out.anchor, Some(id("c")));
}

#[test]
fn shift_click_with_no_anchor_row_is_a_click() {
    let s = state(&[], None, None, None);
    assert_eq!(extend_selection(&s, &id("b"), &order(&["a", "b"]), false), click(&s, &id("b")));
    let gone = state(&["x"], Some("x"), None, Some("x"));
    assert_eq!(
        extend_selection(&gone, &id("b"), &order(&["a", "b"]), false),
        click(&gone, &id("b"))
    );
}

#[test]
fn a_shift_range_skips_rows_still_being_made() {
    let mut s = state(&["a"], Some("a"), None, Some("a"));
    s.pending = ids(&["p"]);
    let out = extend_selection(&s, &id("c"), &order(&["a", "p", "c"]), false).unwrap();
    assert_eq!(out.selection, ids(&["a", "c"]));
}

#[test]
fn an_arrow_steps_to_the_next_row_and_shows_it() {
    let s = state(&["b"], Some("b"), None, Some("b"));
    let out = move_active(&s, 1, false, &order(&["a", "b", "c"])).unwrap();
    assert_eq!(out, click(&s, &id("c")).unwrap());
    let up = move_active(&s, -1, false, &order(&["a", "b", "c"])).unwrap();
    assert_eq!(up.select, Some(id("a")));
}

#[test]
fn an_arrow_steps_over_rows_still_being_made() {
    let mut s = state(&["a"], Some("a"), None, Some("a"));
    s.pending = ids(&["p"]);
    let out = move_active(&s, 1, false, &order(&["a", "p", "c"])).unwrap();
    assert_eq!(out.select, Some(id("c")));
}

#[test]
fn an_arrow_with_nothing_shown_starts_at_an_end() {
    let s = state(&[], None, None, None);
    assert_eq!(move_active(&s, 1, false, &order(&["a", "b"])).unwrap().select, Some(id("a")));
    assert_eq!(move_active(&s, -1, false, &order(&["a", "b"])).unwrap().select, Some(id("b")));
    assert_eq!(move_active(&s, 1, false, &[]), None);
}

#[test]
fn an_arrow_clamped_on_the_shown_row_settles_the_selection_and_sends_nothing() {
    let s = state(&["a", "b"], Some("b"), Some("b"), Some("b"));
    let out = move_active(&s, 1, false, &order(&["a", "b"])).unwrap();
    assert_eq!(out.selection, ids(&["b"]));
    assert_eq!(out.anchor, Some(id("b")));
    assert_eq!(out.extent, None);
    assert_eq!(out.select, None);
    assert_eq!(move_active(&s, 1, true, &order(&["a", "b"])), None);
}

#[test]
fn a_shift_arrow_grows_and_shrinks_the_range_from_the_anchor() {
    let s = state(&["b"], Some("b"), None, Some("b"));
    let rows = order(&["a", "b", "c", "d"]);
    let grown = move_active(&s, 1, true, &rows).unwrap();
    assert_eq!(grown.selection, ids(&["b", "c"]));
    assert_eq!(grown.anchor, Some(id("b")));
    assert_eq!(grown.extent, Some(id("c")));
    assert_eq!(grown.set_active, Some(id("c")));
    assert_eq!(grown.select, Some(id("c")));
    assert!(grown.preserve);
    let next = SelectionState {
        selection: grown.selection,
        anchor: grown.anchor,
        extent: grown.extent,
        shown: Some(id("c")),
        pending: BTreeSet::new(),
        ..Default::default()
    };
    let shrunk = move_active(&next, -1, true, &rows).unwrap();
    assert_eq!(shrunk.selection, ids(&["b"]));
}

#[test]
fn a_shift_arrow_continues_from_a_shift_clicks_moving_end() {
    // Shift-click left the range at `d` while `b` stays shown.
    let s = state(&["b", "c", "d"], Some("b"), Some("d"), Some("b"));
    let out = move_active(&s, 1, true, &order(&["a", "b", "c", "d", "e"])).unwrap();
    assert_eq!(out.selection, ids(&["b", "c", "d", "e"]));
    assert_eq!(out.extent, Some(id("e")));
}

#[test]
fn a_reveal_opens_the_folded_sections_that_list_the_workspace() {
    let listings = vec![
        Listing {
            section: id("s1"),
            section_collapsed: true,
            layout_section: None,
            layout_collapsed: false,
        },
        Listing {
            section: id("s2"),
            section_collapsed: false,
            layout_section: Some(id("l1")),
            layout_collapsed: true,
        },
        Listing {
            section: id("s3"),
            section_collapsed: false,
            layout_section: Some(id("l2")),
            layout_collapsed: false,
        },
    ];
    let out = expand_sections(&listings);
    assert_eq!(out.sections, ids(&["s1"]));
    assert_eq!(out.layout_sections, ids(&["l1"]));
    assert_eq!(expand_sections(&[]), Opened::default());
}

#[test]
fn a_selection_reprojects_when_settings_hide_it_or_it_was_spared() {
    assert!(selection_reprojects(&Reselect { spared: true, ..Reselect::default() }));
    assert!(!selection_reprojects(&Reselect { hidden_by_rule: true, ..Reselect::default() }));
    let ws = Some(id("w"));
    assert!(selection_reprojects(&Reselect {
        workspace: ws.clone(),
        hidden_by_rule: true,
        ..Reselect::default()
    }));
    assert!(selection_reprojects(&Reselect {
        workspace: ws.clone(),
        hides_sections: true,
        ..Reselect::default()
    }));
    assert!(!selection_reprojects(&Reselect {
        workspace: ws.clone(),
        hides_sections: true,
        listed: true,
        ..Reselect::default()
    }));
    assert!(!selection_reprojects(&Reselect { workspace: ws, ..Reselect::default() }));
}

fn node(ws: Option<&str>, listed: usize) -> EditNode {
    EditNode { workspace: ws.map(id), listed }
}

#[test]
fn loose_edits_splice_a_move_an_add_and_a_removal() {
    let moved = vec![
        SectionEdit { removed: vec![node(Some("a"), 1)], inserted: vec![] },
        SectionEdit { removed: vec![], inserted: vec![node(Some("a"), 1)] },
    ];
    assert!(splices_loose_edits(&moved));
    assert!(splices_loose_edits(&[SectionEdit {
        removed: vec![],
        inserted: vec![node(Some("n"), 0)]
    }]));
    assert!(splices_loose_edits(&[SectionEdit {
        removed: vec![node(Some("a"), 1)],
        inserted: vec![]
    }]));
    assert!(splices_loose_edits(&[]));
}

#[test]
fn loose_edits_refuse_what_a_splice_cannot_draw() {
    // A group or item node.
    assert!(!splices_loose_edits(&[SectionEdit {
        removed: vec![node(None, 0)],
        inserted: vec![]
    }]));
    assert!(!splices_loose_edits(&[SectionEdit {
        removed: vec![],
        inserted: vec![node(None, 0)]
    }]));
    // A workspace listed twice taken out of one place.
    assert!(!splices_loose_edits(&[SectionEdit {
        removed: vec![node(Some("a"), 2)],
        inserted: vec![]
    }]));
    // Taken out twice, or added twice.
    let twice =
        SectionEdit { removed: vec![node(Some("a"), 1), node(Some("a"), 1)], inserted: vec![] };
    assert!(!splices_loose_edits(&[twice]));
    let added_twice =
        SectionEdit { removed: vec![], inserted: vec![node(Some("n"), 0), node(Some("n"), 0)] };
    assert!(!splices_loose_edits(&[added_twice]));
    // Added while still listed elsewhere (a copy, not a move).
    assert!(!splices_loose_edits(&[SectionEdit {
        removed: vec![],
        inserted: vec![node(Some("a"), 1)]
    }]));
}

#[test]
fn the_json_rules_answer_as_the_functions_do() {
    let st = json!({ "selection": ["b"], "anchor": "b", "shown": "b" });
    let cases = [
        (
            json!({ "rule": "click", "id": "c" }),
            json!({ "selection": ["c"], "anchor": "c", "extent": null, "setActive": null, "select": "c", "preserve": false }),
        ),
        (json!({ "rule": "click", "state": { "pending": ["p"] }, "id": "p" }), json!(null)),
        (
            json!({ "rule": "toggleSelection", "state": st, "id": "a" }),
            json!({ "selection": ["a", "b"], "anchor": "a", "extent": null, "setActive": null, "select": null, "preserve": false }),
        ),
        (
            json!({ "rule": "extendSelection", "state": st, "id": "d", "visibleOrder": ["a", "b", "c", "d"] }),
            json!({ "selection": ["b", "c", "d"], "anchor": "b", "extent": "d", "setActive": null, "select": null, "preserve": false }),
        ),
        (
            json!({ "rule": "moveActive", "state": st, "delta": 1, "extending": true, "visibleOrder": ["a", "b", "c"] }),
            json!({ "selection": ["b", "c"], "anchor": "b", "extent": "c", "setActive": "c", "select": "c", "preserve": true }),
        ),
        (
            json!({ "rule": "actionTargets", "selection": ["a", "b"], "id": "b", "listed": ["b", "a"] }),
            json!({ "targets": ["b", "a"] }),
        ),
        (
            json!({ "rule": "actionTargets", "selection": ["a", "b"], "id": "c" }),
            json!({ "targets": ["c"] }),
        ),
        (
            json!({ "rule": "expandSections", "listings": [
                { "section": "s1", "sectionCollapsed": true },
                { "section": "s2", "layoutSection": "l1", "layoutCollapsed": true }
            ] }),
            json!({ "sections": ["s1"], "layoutSections": ["l1"] }),
        ),
        (
            json!({ "rule": "selectionReprojects", "workspace": "w", "hidesSections": true }),
            json!({ "reprojects": true }),
        ),
        (
            json!({ "rule": "looseEdits", "edits": [{ "removed": [{ "workspace": "a", "listed": 1 }], "inserted": [{ "workspace": "a", "listed": 1 }] }] }),
            json!({ "splices": true }),
        ),
    ];
    for (request, expected) in cases {
        let parsed: Request = serde_json::from_value(request.clone()).unwrap();
        assert_eq!(respond(parsed), expected, "{request}");
    }
}
