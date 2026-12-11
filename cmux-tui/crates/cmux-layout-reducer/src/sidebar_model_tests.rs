//! Parity with the Swift `SidebarModel` rules this module took over: each case is one the Swift
//! model answered (`FloatingSidebarTests`, `SidebarSelectionBatchCloseTests` and the model's own
//! doc comments), run here on Linux.

use super::*;
use serde_json::json;

fn ids(list: &[&str]) -> BTreeSet<Id> {
    list.iter().map(|s| (*s).to_owned()).collect()
}

fn vec_ids(list: &[&str]) -> Vec<Id> {
    list.iter().map(|s| (*s).to_owned()).collect()
}

fn hidden() -> View {
    View { presentation: Presentation::Hidden, ..View::default() }
}

#[test]
fn toggle_sidebar_while_floating_shows_it_where_it_is() {
    let next = toggle(View { floating: true, ..hidden() });
    assert_eq!(next.view.presentation, Presentation::Shown);
    assert!(!next.view.floating, "shown, the sidebar has its place beside the content");
    assert!(next.changed);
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
    let open = toggle(rail);
    assert!(open.view.rail_open && !open.changed);
    assert_eq!(open.view.presentation, Presentation::Shown);
    assert!(!toggle(open.view).view.rail_open);
    // A hidden rail sidebar shows on toggle.
    let hidden_rail = View { presentation: Presentation::Hidden, ..rail };
    assert_eq!(toggle(hidden_rail).view.presentation, Presentation::Shown);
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
    let mut held = listed;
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
fn the_json_rules_answer_as_the_functions_do() {
    let cases = [
        (
            json!({"rule": "toggle", "view": {"presentation": "hidden", "floating": true}}),
            json!({"view": {"presentation": "shown", "style": "standard", "railOpen": false, "floating": false},
                   "changed": true}),
        ),
        (
            json!({"rule": "dropClosed", "selection": ["a"], "active": "a", "closed": ["a"], "successor": "b"}),
            json!({"selection": ["b"], "active": "b", "moved": true}),
        ),
        (
            json!({"rule": "listMachines", "machines": [{"id": "a", "kind": "cloud"}, {"id": "b", "kind": "local"}]}),
            json!({"cloud": ["a"], "marked": ["a"], "statusLabels": [], "markedAt": [0], "statusLabelsAt": []}),
        ),
        // The app's request in a Space on build-box: this Mac's rows carry the mark, build-box's none.
        (
            json!({"rule": "listMachines", "defaultMachine": "r",
                   "machines": [{"id": "here", "kind": "local"}, {"id": "r", "kind": "remote"}]}),
            json!({"cloud": [], "marked": ["here"], "statusLabels": [], "markedAt": [0], "statusLabelsAt": []}),
        ),
    ];
    for (request, expect) in cases {
        let parsed: Request = serde_json::from_value(request.clone()).expect("parses");
        assert_eq!(respond(parsed), expect, "{request}");
    }
}

#[test]
fn machine_lists_match_the_app_on_ids_listed_twice() {
    // This Mac first, then the same id as another kind: the mark keeps the later entry.
    let mixed = vec![
        machine("x", "local", false),
        machine("x", "cloud", false),
        machine("d", "ssh", false),
    ];
    let out = list_machines(&mixed, true, false);
    assert_eq!(out.marked, vec_ids(&["x", "d"]));
    assert_eq!(out.marked_at, vec![1, 2]);
    // Every labelled entry, in order, so the last one of an id names its status.
    let twice =
        vec![machine("c", "cloud", true), machine("c", "cloud", true), machine("h", "local", true)];
    let out = list_machines(&twice, false, false);
    assert_eq!(out.status_labels, vec_ids(&["c"]));
    assert_eq!(out.status_labels_at, vec![0, 1]);
}
