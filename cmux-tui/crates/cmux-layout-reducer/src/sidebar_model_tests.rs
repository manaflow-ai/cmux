//! Parity with the Swift `SidebarModel` rules this module took over: each case is one the Swift
//! model answered (`FloatingSidebarTests`, `SidebarSelectionBatchCloseTests` and the model's own
//! doc comments), run here on Linux.

use super::*;
use crate::sidebar_sections::{Group, Workspace};
use serde_json::json;

fn ids(list: &[&str]) -> BTreeSet<Id> {
    list.iter().map(|s| (*s).to_owned()).collect()
}

fn vec_ids(list: &[&str]) -> Vec<Id> {
    list.iter().map(|s| (*s).to_owned()).collect()
}

const WIDTHS: Widths = Widths {
    width: 260.0,
    titlebar_controls_width: 0.0,
    min_width: 180.0,
    max_width: 480.0,
    rail_width: 6.0,
};

fn hidden() -> View {
    View { presentation: Presentation::Hidden, ..View::default() }
}

#[test]
fn a_floating_hidden_sidebar_takes_its_width_but_not_the_contents_place() {
    assert_eq!(geometry(&hidden(), &WIDTHS).display_width, 0.0);
    let float = View { floating: true, ..hidden() };
    let g = geometry(&float, &WIDTHS);
    assert_eq!(g.display_width, 260.0, "the float is the sidebar at the user's width");
    assert_eq!(g.content_inset, 0.0, "the content keeps the window edge under the float");
    assert!(g.hidden, "a float is a hidden sidebar");
}

#[test]
fn toggle_sidebar_while_floating_shows_it_where_it_is() {
    let next = toggle(View { floating: true, ..hidden() });
    assert_eq!(next.view.presentation, Presentation::Shown);
    assert!(!next.view.floating, "shown, the sidebar has its place beside the content");
    assert!(next.changed);
    let g = geometry(&next.view, &WIDTHS);
    assert_eq!((g.display_width, g.content_inset), (260.0, 260.0));
}

#[test]
fn showing_the_sidebar_from_any_path_ends_the_float() {
    let next = present(View { floating: true, ..hidden() }, Presentation::Shown);
    assert!(!next.view.floating);
    assert!(next.changed);
    // Hiding keeps a float as it is; setting the same presentation tells no one.
    let float = View { floating: true, ..hidden() };
    assert_eq!(present(float, Presentation::Hidden), Presented { view: float, changed: false });
}

#[test]
fn the_rail_toggle_opens_and_closes_its_full_sidebar() {
    let rail = View { style: Style::Rail, ..View::default() };
    assert_eq!(geometry(&rail, &WIDTHS).display_width, 6.0);
    assert_eq!(geometry(&rail, &WIDTHS).content_inset, 6.0);
    let open = toggle(rail);
    assert!(open.view.rail_open && !open.changed);
    assert_eq!(open.view.presentation, Presentation::Shown);
    let g = geometry(&open.view, &WIDTHS);
    assert_eq!(g.display_width, 260.0, "the full sidebar opens over the content");
    assert_eq!(g.content_inset, 6.0, "the content keeps the rail's width beside it");
    assert!(!toggle(open.view).view.rail_open);
    // A hidden rail sidebar shows on toggle.
    let hidden_rail = View { presentation: Presentation::Hidden, ..rail };
    assert_eq!(toggle(hidden_rail).view.presentation, Presentation::Shown);
    assert_eq!(geometry(&hidden_rail, &WIDTHS).content_inset, 0.0);
}

#[test]
fn the_titlebar_row_raises_the_minimum_and_clamps_a_narrower_width() {
    // Lawrence 2026-10-30: Forward drew over the + at 160 pt.
    let w = Widths { width: 160.0, titlebar_controls_width: 214.0, ..WIDTHS };
    let g = geometry(&View::default(), &w);
    assert_eq!(g.minimum_width, 214.0);
    assert_eq!(g.width, 214.0);
    assert_eq!(g.width_range, [214.0, 480.0]);
    // Wider than the maximum: the range never inverts.
    let wide = Widths { titlebar_controls_width: 600.0, ..w };
    assert_eq!(width_range(&wide), [600.0, 600.0]);
    assert_eq!(clamp_width(900.0, &WIDTHS), 480.0);
    assert_eq!(clamp_width(10.0, &WIDTHS), 180.0);
}

#[test]
fn ordered_selection_puts_tiles_first_in_drawn_order() {
    let selection = ids(&["a", "b", "t2", "t1"]);
    let listed = vec_ids(&["b", "a"]);
    let drawn = vec_ids(&["t1", "x", "t2", "b", "a"]);
    assert_eq!(ordered_selection(&selection, &listed, &drawn), vec_ids(&["t1", "t2", "b", "a"]));
    // Every selected row listed: the tree order alone.
    assert_eq!(ordered_selection(&ids(&["a", "b"]), &listed, &drawn), listed);
}

#[test]
fn action_targets_are_the_selection_only_for_a_selected_row_among_several() {
    let ordered = vec_ids(&["b", "a"]);
    assert_eq!(action_targets(&ids(&["a", "b"]), &ordered, "a"), ordered);
    assert_eq!(action_targets(&ids(&["a", "b"]), &ordered, "c"), vec_ids(&["c"]));
    assert_eq!(action_targets(&ids(&["a"]), &vec_ids(&["a"]), "a"), vec_ids(&["a"]));
}

#[test]
fn reorder_locks_while_filtering_without_the_document_or_grouped() {
    assert!(!locks_reorder(false, false, false));
    assert!(locks_reorder(true, false, false));
    assert!(
        !locks_reorder(true, true, false),
        "the document's drag moves by anchor while filtering"
    );
    assert!(locks_reorder(false, true, true));
}

#[test]
fn a_click_between_shown_rows_never_reprojects() {
    let shown = Reprojection {
        workspace: Some("w".into()),
        listed: true,
        hides_sections: true,
        ..Default::default()
    };
    assert!(!selection_reprojects(&shown));
    assert!(selection_reprojects(&Reprojection { listed: false, ..shown.clone() }));
    assert!(selection_reprojects(&Reprojection { hidden_workspace: true, ..shown.clone() }));
    assert!(selection_reprojects(&Reprojection {
        spared: true,
        workspace: None,
        ..Default::default()
    }));
    assert!(!selection_reprojects(&Reprojection {
        workspace: None,
        hidden_workspace: true,
        ..Default::default()
    }));
}

fn ws(id: &str) -> Workspace {
    Workspace { id: id.into(), ..Workspace::default() }
}

fn section(id: &str, nodes: Vec<Node>) -> Section {
    Section { id: id.into(), nodes, ..Section::default() }
}

#[test]
fn lists_once_counts_loose_rows_and_group_members() {
    let group = Group { id: "g".into(), workspaces: vec![ws("b"), ws("c")], ..Group::default() };
    let sections = vec![
        section("s1", vec![Node::Workspace(ws("a")), Node::Group(group)]),
        section("s2", vec![Node::Workspace(ws("c")), Node::Item { id: "i".into(), key: None }]),
    ];
    assert!(lists_once("a", &sections));
    assert!(lists_once("b", &sections));
    assert!(!lists_once("c", &sections), "listed twice");
    assert!(!lists_once("z", &sections), "not listed");
    assert!(!lists_once("i", &sections), "an item is no workspace");
}

#[test]
fn closing_the_shown_workspace_shows_its_successor() {
    let after = drop_closed(
        &ids(&["a", "b", "c"]),
        Some(&"a".into()),
        &ids(&["a", "b"]),
        Some(&"c".into()),
    );
    assert_eq!(after, AfterClose { selection: ids(&["c"]), active: Some("c".into()), moved: true });
    let none_left = drop_closed(&ids(&["a"]), Some(&"a".into()), &ids(&["a"]), None);
    assert_eq!(none_left, AfterClose { selection: ids(&[]), active: None, moved: true });
    let other = drop_closed(&ids(&["a", "b"]), Some(&"a".into()), &ids(&["b"]), Some(&"z".into()));
    assert_eq!(
        other,
        AfterClose { selection: ids(&["a"]), active: Some("a".into()), moved: false }
    );
}

#[test]
fn the_shown_workspace_opens_the_sections_that_hide_it() {
    let listings = vec![
        Listing { id: "machine:m".into(), collapsed: false, layout: None },
        Listing { id: "pinned".into(), collapsed: true, layout: None },
        Listing { id: "custom:x".into(), collapsed: false, layout: Some("x".into()) },
    ];
    let out = expand_sections(&listings, &ids(&["machine:m", "other"]), &ids(&["x", "y"]));
    assert_eq!(out.sections, ids(&["machine:m", "pinned"]));
    assert_eq!(out.layout_sections, ids(&["x"]));
    assert_eq!(expand_sections(&[], &ids(&["a"]), &ids(&["x"])), Expand::default());
}

#[test]
fn group_fold_and_the_user_move_mark() {
    assert_eq!(group_fold(None, true), Fold::Missing);
    assert_eq!(group_fold(Some(true), true), Fold::Unchanged);
    assert_eq!(group_fold(Some(false), true), Fold::Changes);
    assert_eq!(take_user_move(None, 3), (false, None));
    assert_eq!(take_user_move(Some(3), 3), (false, Some(3)), "the same set as the move: not yet");
    assert_eq!(take_user_move(Some(3), 4), (true, None));
}

fn machine(id: &str, kind: &str, attention: bool) -> Machine {
    Machine { id: id.into(), kind: kind.into(), holds_status_label: false, attention }
}

#[test]
fn machine_marks_need_two_computers_and_hide_this_mac_by_default() {
    let one = vec![machine("m1", "cloud", false)];
    assert_eq!(list_machines(&one, true, false).marked, Vec::<Id>::new());
    assert_eq!(list_machines(&one, true, false).cloud, ids(&["m1"]));
    let listed = vec![
        machine("here", "local", true),
        machine("c", "cloud", true),
        machine("r", "remote", false),
    ];
    assert_eq!(list_machines(&listed, true, false).marked, vec_ids(&["c", "r"]));
    assert_eq!(list_machines(&listed, true, true).marked, vec_ids(&["here", "c", "r"]));
    assert!(list_machines(&listed, true, false).status_labels.is_empty(), "headers show status");
    assert_eq!(list_machines(&listed, false, false).status_labels, vec_ids(&["c"]));
    let mut held = listed.clone();
    held[1].holds_status_label = true;
    assert!(list_machines(&held, false, false).status_labels.is_empty());
    // A machine listed twice is one mark.
    let twice = vec![
        machine("c", "cloud", false),
        machine("c", "cloud", false),
        machine("d", "remote", false),
    ];
    assert_eq!(list_machines(&twice, true, false).marked, vec_ids(&["c", "d"]));
}

#[test]
fn row_limit_and_clock() {
    assert_eq!(row_limit(true, 0, 5), 5);
    assert_eq!(row_limit(true, 8, 5), 8);
    assert_eq!(row_limit(false, 0, 5), 0);
    assert_eq!(clock(true, 1_000_059.9), Some(1_000_020.0));
    assert_eq!(clock(false, 1_000_059.9), None);
}

#[test]
fn the_json_rules_answer_as_the_functions_do() {
    let cases = [
        (
            json!({"rule": "presentation", "view": {"presentation": "hidden", "floating": true},
                   "widths": {"width": 260, "minWidth": 180, "maxWidth": 480, "railWidth": 6}}),
            json!({"displayWidth": 260.0, "contentInset": 0.0, "minimumWidth": 180.0,
                   "widthRange": [180.0, 480.0], "width": 260.0, "hidden": true}),
        ),
        (
            json!({"rule": "toggle", "view": {"presentation": "hidden", "floating": true}}),
            json!({"view": {"presentation": "shown", "style": "standard", "railOpen": false, "floating": false},
                   "changed": true}),
        ),
        (
            json!({"rule": "actionTargets", "selection": ["a", "b"], "ordered": ["b", "a"], "id": "a"}),
            json!({"targets": ["b", "a"]}),
        ),
        (json!({"rule": "locksReorder", "filtering": true}), json!({"locks": true})),
        (
            json!({"rule": "selectionReprojects", "workspace": "w", "hidesSections": true}),
            json!({"reprojects": true}),
        ),
        (
            json!({"rule": "listsOnce", "id": "a",
                   "sections": [{"id": "s", "nodes": [{"workspace": {"id": "a"}}]}]}),
            json!({"once": true}),
        ),
        (
            json!({"rule": "dropClosed", "selection": ["a"], "active": "a", "closed": ["a"], "successor": "b"}),
            json!({"selection": ["b"], "active": "b", "moved": true}),
        ),
        (
            json!({"rule": "expandSections", "listings": [{"id": "p", "collapsed": true, "layout": "x"}],
                   "collapsedLayout": ["x"]}),
            json!({"sections": ["p"], "layoutSections": ["x"]}),
        ),
        (json!({"rule": "groupFold", "current": false, "to": true}), json!({"fold": "changes"})),
        (
            json!({"rule": "takeUserMove", "mark": 2, "revision": 3}),
            json!({"taken": true, "mark": null}),
        ),
        (
            json!({"rule": "listMachines", "machines": [{"id": "a", "kind": "cloud"}, {"id": "b", "kind": "local"}]}),
            json!({"cloud": ["a"], "marked": ["a"], "statusLabels": []}),
        ),
        (
            json!({"rule": "rowLimit", "groupsByRecents": true, "projectLimit": 5}),
            json!({"limit": 5}),
        ),
        (json!({"rule": "clock", "relative": true, "now": 125.0}), json!({"now": 120.0})),
    ];
    for (request, expect) in cases {
        let parsed: Request = serde_json::from_value(request.clone()).expect("parses");
        assert_eq!(respond(parsed), expect, "{request}");
    }
}
