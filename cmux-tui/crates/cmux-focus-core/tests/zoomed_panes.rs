//! A zoom is a view state (plans/cmux-next/close-focus.md, Rules, "Zoom:"): Toggle Pane Zoom
//! shows one pane of a screen alone and hides the others; it closes none of them. The topology
//! lists the shown panes in `panes` and the columns, and per screen the panes that exist and are
//! not shown in `hidden`. The focus history keeps a hidden pane, a close on a zoomed screen picks
//! on that screen, and a hidden pane is never a focus target.
//!
//! Driven at the reducer's own boundary: events in, state and effects out. The same cases run
//! through the C topology in cmux-layout-reducer-ffi's focus_zoom.rs.

use cmux_focus_core::event::FocusEffect;
use cmux_focus_core::reducer;
use cmux_focus_core::state::{CloseFocusPolicy, FocusState};
use cmux_focus_core::topology::Topology;
use serde_json::{Value, json};

fn send(state: &mut FocusState, event: Value) -> Vec<FocusEffect> {
    let mut effects = Vec::new();
    reducer::reduce(state, &serde_json::from_value(event).unwrap(), &mut effects);
    effects
}

fn pane(id: &str) -> Value {
    json!({"id": id, "tabs": [{"id": format!("{id}-t"), "kind": "terminal"}], "selected": format!("{id}-t")})
}

/// Workspace `workspace` with panes `all`, one column each; with `zoomed`, only that pane is
/// shown and the others are hidden.
fn layout(workspace: &str, all: &[&str], zoomed: Option<&str>) -> Topology {
    let shown: Vec<&str> = match zoomed {
        Some(id) => vec![id],
        None => all.to_vec(),
    };
    let hidden: Vec<&str> = all.iter().copied().filter(|id| !shown.contains(id)).collect();
    let columns: Vec<Value> =
        shown.iter().map(|id| json!({"id": format!("col-{id}"), "panes": [id]})).collect();
    let panes: Vec<Value> = shown.iter().map(|id| pane(id)).collect();
    serde_json::from_value(
        json!({"workspace": workspace, "panes": panes, "screens": [columns], "hidden": [hidden]}),
    )
    .unwrap()
}

/// What the app sends: `set_topology`, which returns false for a topology the state is settled on.
fn show(state: &mut FocusState, topology: Topology) -> (bool, Vec<FocusEffect>) {
    let mut effects = Vec::new();
    let changed = reducer::set_topology(state, topology, &mut effects);
    (changed, effects)
}

fn focus(state: &mut FocusState, pane: &str) -> Vec<FocusEffect> {
    send(state, json!({"focusPane": {"_0": pane, "source": "keyboard"}}))
}

fn focused(state: &FocusState) -> Option<&str> {
    state.pane.as_deref()
}

/// Columns A B C D shown, the keys visit `walk` in order.
fn walked(walk: &[&str]) -> FocusState {
    let mut state = FocusState::default();
    show(&mut state, layout("w", &["a", "b", "c", "d"], None));
    for pane in walk {
        focus(&mut state, pane);
    }
    state
}

const WALK: [&str; 7] = ["c", "b", "a", "b", "c", "d", "c"];

/// V3 and b1: the keys visit C B A B C D C, C is zoomed, then Cmd-W closes C. The pane used
/// last before C is D.
#[test]
fn closing_a_zoomed_pane_focuses_the_pane_used_last() {
    let mut state = walked(&WALK);
    show(&mut state, layout("w", &["a", "b", "c", "d"], Some("c")));
    assert_eq!(focused(&state), Some("c"), "set-up: the zoom moved the focus");
    assert_eq!(state.full_history(), ["c", "d", "b", "a"], "the zoom dropped hidden panes");
    assert_eq!(state.recent_panes(), ["c"], "the app's list names a hidden pane");
    show(&mut state, layout("w", &["a", "b", "d"], None));
    assert_eq!(focused(&state), Some("d"), "the pane used last before the zoomed pane");
}

/// b2: a zoom and an unzoom leave the history as it was; Cmd-W on C afterwards goes to D.
#[test]
fn closing_a_pane_after_a_zoom_and_an_unzoom_focuses_the_pane_used_last() {
    let mut state = walked(&WALK);
    show(&mut state, layout("w", &["a", "b", "c", "d"], Some("c")));
    show(&mut state, layout("w", &["a", "b", "c", "d"], None));
    assert_eq!(state.recent_panes(), ["c", "d", "b", "a"], "the unzoom lost the order");
    show(&mut state, layout("w", &["a", "b", "d"], None));
    assert_eq!(focused(&state), Some("d"));
}

/// b3: the shell of a hidden pane exits while another pane is zoomed. The closed pane leaves
/// the history, the other hidden pane stays, and the zoomed pane keeps the focus, before and
/// after the unzoom.
#[test]
fn a_hidden_pane_that_closes_leaves_the_history_and_the_focus_stays() {
    let mut state = walked(&["a", "c", "b"]);
    show(&mut state, layout("w", &["a", "b", "c"], Some("b")));
    let (_, effects) = show(&mut state, layout("w", &["a", "b"], Some("b")));
    assert_eq!(focused(&state), Some("b"));
    assert!(!effects.iter().any(|e| matches!(e, FocusEffect::RevealPane { .. })), "{effects:?}");
    assert_eq!(state.full_history(), ["b", "a"]);
    show(&mut state, layout("w", &["a", "b"], None));
    assert_eq!(focused(&state), Some("b"));
}

/// The same zoomed topology again changes nothing: a hidden pane in the history does not make
/// the state look unsettled.
#[test]
fn an_equal_zoomed_topology_changes_nothing() {
    let mut state = walked(&WALK);
    show(&mut state, layout("w", &["a", "b", "c", "d"], Some("c")));
    let (changed, effects) = show(&mut state, layout("w", &["a", "b", "c", "d"], Some("c")));
    assert!(!changed, "{effects:?}");
    assert!(effects.is_empty(), "{effects:?}");
}

/// A focus request for a hidden pane is ignored, and a tab selection in one is a remembered
/// selection only: the zoomed pane keeps the focus.
#[test]
fn a_hidden_pane_is_not_a_focus_target() {
    let mut state = walked(&["b", "d"]);
    focus(&mut state, "b");
    show(&mut state, layout("w", &["a", "b", "c", "d"], Some("b")));
    let effects = focus(&mut state, "d");
    assert_eq!(focused(&state), Some("b"), "a focus request reached a hidden pane");
    let moved = |e: &FocusEffect| {
        matches!(e, FocusEffect::RevealPane { .. } | FocusEffect::MoveResponder { .. })
    };
    assert!(!effects.iter().any(moved), "{effects:?}");
    let effects =
        send(&mut state, json!({"selectTab": {"pane": "d", "tab": "d-t", "source": "cli"}}));
    assert_eq!(focused(&state), Some("b"), "a tab selection moved the focus to a hidden pane");
    assert_eq!(effects, [FocusEffect::Select { pane: "d".into(), tab: "d-t".into() }]);
}

/// No fallback picks a hidden pane: the first show of a zoomed workspace focuses the zoomed
/// pane, and a close that leaves no history pane on the screen goes to a shown pane.
#[test]
fn no_fallback_picks_a_hidden_pane() {
    let mut state = FocusState::default();
    show(&mut state, layout("w", &["a", "b", "c"], Some("c")));
    assert_eq!(focused(&state), Some("c"));
    show(&mut state, layout("v", &["x", "y"], Some("y")));
    assert_eq!(focused(&state), Some("y"));
    // Two screens: the focused one closes while the other shows only its zoomed pane.
    let mut state = FocusState::default();
    let two: Topology = serde_json::from_value(json!({"workspace": "w",
        "panes": [pane("s"), pane("z")],
        "screens": [[{"id": "one", "panes": ["s"]}], [{"id": "two", "panes": ["z"]}]],
        "hidden": [[], ["a"]]}))
    .unwrap();
    show(&mut state, two);
    assert_eq!(focused(&state), Some("s"));
    let one: Topology = serde_json::from_value(json!({"workspace": "w", "panes": [pane("z")],
        "screens": [[{"id": "two", "panes": ["z"]}]], "hidden": [["a"]]}))
    .unwrap();
    show(&mut state, one);
    assert_eq!(focused(&state), Some("z"), "the fallback picked a pane the zoom hides");
}

/// A floating pane (listed, in no column) is a focus target exactly as before.
#[test]
fn a_floating_pane_is_still_a_focus_target() {
    let mut state = FocusState::default();
    let floating: Topology = serde_json::from_value(json!({"workspace": "w",
        "panes": [pane("a"), pane("f")], "screens": [[{"id": "col-a", "panes": ["a"]}]]}))
    .unwrap();
    show(&mut state, floating.clone());
    focus(&mut state, "f");
    assert_eq!(focused(&state), Some("f"));
    focus(&mut state, "a");
    assert_eq!(state.recent_panes(), ["a", "f"]);
}

/// Workspace `w` with two screens, one column per pane: `first` and `second`. With `zoom`
/// (screen, pane), that screen shows only that pane and hides its others.
fn two_screens(first: &[&str], second: &[&str], zoom: Option<(usize, &str)>) -> Topology {
    let all = [first, second];
    let shown_on = |screen: usize| -> Vec<&str> {
        match zoom {
            Some((zoomed, pane)) if zoomed == screen => vec![pane],
            _ => all[screen].to_vec(),
        }
    };
    let screens: Vec<Value> = (0..2)
        .map(|screen| {
            shown_on(screen)
                .iter()
                .map(|id| json!({"id": format!("col-{id}"), "panes": [id]}))
                .collect()
        })
        .collect();
    let panes: Vec<Value> = (0..2).flat_map(shown_on).map(pane).collect();
    let hidden: Vec<Vec<&str>> = (0..2)
        .map(|screen| {
            all[screen].iter().copied().filter(|p| !shown_on(screen).contains(p)).collect()
        })
        .collect();
    serde_json::from_value(
        json!({"workspace": "w", "panes": panes, "screens": screens, "hidden": hidden}),
    )
    .unwrap()
}

/// S1 holds A B C D, S2 holds X; the keys visit A B D X C.
fn two_screens_walked() -> FocusState {
    let mut state = FocusState::default();
    show(&mut state, two_screens(&["a", "b", "c", "d"], &["x"], None));
    for pane in ["a", "b", "d", "x", "c"] {
        focus(&mut state, pane);
    }
    state
}

/// C2/C3 on a zoomed screen: C is zoomed, then Cmd-W closes C. The successor is on C's own screen
/// while it has a pane left: D, the pane of that screen used last, not X on the other screen,
/// though X was used after D.
#[test]
fn a_zoomed_pane_closes_to_a_pane_of_its_own_screen() {
    let mut state = two_screens_walked();
    show(&mut state, two_screens(&["a", "b", "c", "d"], &["x"], Some((0, "c"))));
    assert_eq!(focused(&state), Some("c"));
    assert_eq!(state.full_history(), ["c", "x", "d", "b", "a"]);
    show(&mut state, two_screens(&["a", "b", "d"], &["x"], None));
    assert_eq!(focused(&state), Some("d"), "the close left the zoomed pane's screen");
}

/// The zoom moves from C to D with no unzoom between: the focus follows to D on the same screen,
/// and Cmd-W on D (the screen unzoomed) goes to C, the pane of that screen used last.
#[test]
fn a_zoom_that_moves_to_another_pane_keeps_the_focus_on_its_screen() {
    let mut state = two_screens_walked();
    show(&mut state, two_screens(&["a", "b", "c", "d"], &["x"], Some((0, "c"))));
    show(&mut state, two_screens(&["a", "b", "c", "d"], &["x"], Some((0, "d"))));
    assert_eq!(focused(&state), Some("d"), "the moved zoom left its screen");
    show(&mut state, two_screens(&["a", "b", "c"], &["x"], None));
    assert_eq!(focused(&state), Some("c"), "the close left the zoomed pane's screen");
}

/// The limit under `previousNeighbor`: the zoomed topology has only the zoomed pane's column, so
/// the close sees no neighbor column and enters the rest of the same screen at its most recently
/// focused pane.
#[test]
fn under_previous_neighbor_a_zoomed_close_enters_the_rest_of_its_screen() {
    let mut state = two_screens_walked();
    state.close_focus = CloseFocusPolicy::PreviousNeighbor;
    show(&mut state, two_screens(&["a", "b", "c", "d"], &["x"], Some((0, "c"))));
    show(&mut state, two_screens(&["a", "b", "d"], &["x"], None));
    assert_eq!(focused(&state), Some("d"), "the close left the zoomed pane's screen");
}

/// The same hidden panes in another order are the same topology: the state is settled on it.
#[test]
fn the_same_hidden_panes_in_another_order_are_settled() {
    let mut state = walked(&WALK);
    show(&mut state, layout("w", &["a", "b", "c", "d"], Some("c")));
    let reordered: Topology =
        serde_json::from_value(json!({"workspace": "w", "panes": [pane("c")],
        "screens": [[{"id": "col-c", "panes": ["c"]}]], "hidden": [["d", "a", "b"]]}))
        .unwrap();
    assert_eq!(reordered, layout("w", &["a", "b", "c", "d"], Some("c")));
    let (changed, effects) = show(&mut state, reordered);
    assert!(!changed, "another order of the hidden panes is a change: {effects:?}");
}

/// The window leaves workspace W while W is zoomed: W's list by name names no pane its last
/// topology hid; its history keeps them, so after the unzoom the list has its old order again.
#[test]
fn a_workspace_left_zoomed_lists_no_hidden_pane_by_name() {
    let mut state = walked(&WALK);
    show(&mut state, layout("w", &["a", "b", "c", "d"], Some("c")));
    show(&mut state, layout("v", &["p", "q"], None));
    assert_eq!(state.recent_panes_of("w"), ["c"], "the list by name names a hidden pane");
    show(&mut state, layout("w", &["a", "b", "c", "d"], None));
    assert_eq!(state.recent_panes_of("w"), ["c", "d", "b", "a"], "the unzoom lost the order");
    assert_eq!(state.recent_panes(), ["c", "d", "b", "a"]);
}
