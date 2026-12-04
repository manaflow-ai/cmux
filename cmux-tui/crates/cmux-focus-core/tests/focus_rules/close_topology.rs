//! Cmd-W's focus at the one place that picks it (plans/cmux-next/close-focus.md): when the focused
//! pane leaves the topology, the reducer picks the successor by `layout.closeFocus` and says so once,
//! with one `RevealPane` (the layout's ring and camera follow it) and one `MoveResponder` (the keys).
//! The app's layout mirrors that pick and makes none of its own: it used to move its ring and camera
//! to the closed pane's neighbour while the keys went to the pane used last.

use cmux_focus_core::event::FocusEffect;
use cmux_focus_core::reducer;
use cmux_focus_core::state::{CloseFocusPolicy, FocusState};
use cmux_focus_core::topology::Topology;
use serde_json::{Value, json};

fn pane(id: &str, tabs: &[&str]) -> Value {
    let tabs: Vec<Value> = tabs.iter().map(|tab| json!({"id": tab, "kind": "terminal"})).collect();
    json!({"id": id, "tabs": tabs, "selected": tabs.first().map(|tab| tab["id"].clone())})
}

/// One strip, one column per pane, in this order; each pane holds its own tab (`<pane>-t`) and the
/// extra tabs `extra` lists for it.
fn row(panes: &[&str], extra: &[(&str, &str)]) -> Topology {
    let columns: Vec<Value> =
        panes.iter().map(|id| json!({"id": format!("c-{id}"), "panes": [id]})).collect();
    let panes: Vec<Value> = panes
        .iter()
        .map(|id| {
            let own = format!("{id}-t");
            let tabs: Vec<&str> = std::iter::once(own.as_str())
                .chain(extra.iter().filter(|(pane, _)| pane == id).map(|(_, tab)| *tab))
                .collect();
            pane(id, &tabs)
        })
        .collect();
    serde_json::from_value(json!({"workspace": "w", "panes": panes, "screens": [columns]})).unwrap()
}

/// A topology as the app reports it (`set_topology`, as `FocusCoordinator` does).
fn report(state: &mut FocusState, topology: Topology) -> Vec<FocusEffect> {
    let mut effects = Vec::new();
    reducer::set_topology(state, topology, &mut effects);
    effects
}

fn send(state: &mut FocusState, event: Value) -> Vec<FocusEffect> {
    let mut effects = Vec::new();
    reducer::reduce(state, &serde_json::from_value(event).unwrap(), &mut effects);
    effects
}

fn reveals(effects: &[FocusEffect]) -> Vec<String> {
    effects
        .iter()
        .filter_map(|effect| match effect {
            FocusEffect::RevealPane { pane } => Some(pane.clone()),
            _ => None,
        })
        .collect()
}

fn moves_keys(effects: &[FocusEffect]) -> bool {
    effects.iter().any(|effect| matches!(effect, FocusEffect::MoveResponder { .. }))
}

/// A, B and C in a row; the person went to A, then C, then B (so the pane used last before B is C,
/// and B's neighbour on the left is A).
fn visited(policy: CloseFocusPolicy) -> FocusState {
    let mut state = FocusState { close_focus: policy, ..FocusState::default() };
    report(&mut state, row(&["a", "b", "c"], &[]));
    for pane in ["a", "c", "b"] {
        send(&mut state, json!({"focusPane": {"_0": pane, "source": "keyboard"}}));
    }
    assert_eq!(state.pane.as_deref(), Some("b"), "set-up");
    state
}

#[test]
fn cmd_w_on_a_middle_panes_last_tab_goes_to_the_pane_used_last_not_its_neighbour() {
    let mut state = visited(CloseFocusPolicy::MostRecent);
    let effects = report(&mut state, row(&["a", "c"], &[]));
    assert_eq!(state.pane.as_deref(), Some("c"));
    assert_eq!(
        reveals(&effects),
        ["c"],
        "the ring and the camera get one pane, the keys' pane: {effects:?}"
    );
    assert!(moves_keys(&effects), "the keys stayed on the closed pane: {effects:?}");
}

#[test]
fn the_previous_neighbour_setting_goes_left_and_says_so_once() {
    let mut state = visited(CloseFocusPolicy::PreviousNeighbor);
    let effects = report(&mut state, row(&["a", "c"], &[]));
    assert_eq!(state.pane.as_deref(), Some("a"));
    assert_eq!(reveals(&effects), ["a"], "{effects:?}");
    assert!(moves_keys(&effects), "{effects:?}");
}

/// C1: a close of a pane without the focus (the CLI, another client, a background Close Pane) never
/// moves the focus, so it gives the layout nothing to mirror.
#[test]
fn a_close_of_a_pane_without_the_focus_keeps_the_focus_and_moves_nothing() {
    let mut state = visited(CloseFocusPolicy::MostRecent);
    send(&mut state, json!({"focusPane": {"_0": "c", "source": "keyboard"}}));
    let effects = report(&mut state, row(&["a", "c"], &[]));
    assert_eq!(state.pane.as_deref(), Some("c"));
    assert!(
        reveals(&effects).is_empty() && !moves_keys(&effects),
        "an unfocused close moved the focus: {effects:?}"
    );
}

/// A pending focus (a creation still on its way) does not land on a close's topology unless that
/// topology shows its tab: the close keeps its successor, and the creation takes the focus only when
/// its tab arrives, as the person asked before the Cmd-W.
#[test]
fn a_close_lands_no_pending_focus_whose_tab_it_does_not_show() {
    let mut state = visited(CloseFocusPolicy::MostRecent);
    let generation = state.generation;
    send(
        &mut state,
        json!({"expect": {"_0": {"tab": {"_0": "new"}}, "target": {"content": {}}, "generation": generation}}),
    );
    assert!(state.expectation.is_some(), "set-up: the expectation landed at once");
    report(&mut state, row(&["a", "c"], &[]));
    assert_eq!(state.pane.as_deref(), Some("c"), "the pending focus took the close's place");
    assert!(state.expectation.is_some(), "the close dropped the creation's pending focus");
    let effects = report(&mut state, row(&["a", "c"], &[("a", "new")]));
    assert_eq!(state.pane.as_deref(), Some("a"));
    assert_eq!(reveals(&effects), ["a"], "{effects:?}");
}

/// A tab moved out of the focused pane empties it: the close's topology carries the tab to its new
/// pane, and the focus follows the tab there (focus.md), not the close rule.
#[test]
fn a_move_that_empties_the_focused_pane_follows_the_tab_not_the_close_rule() {
    let mut state = visited(CloseFocusPolicy::MostRecent);
    send(&mut state, json!({"dragEnded": {"_0": {"dropped": {"tabs": ["b-t"], "awayFrom": "b"}}}}));
    let effects = report(&mut state, row(&["a", "c"], &[("a", "b-t")]));
    assert_eq!(state.pane.as_deref(), Some("a"));
    assert_eq!(reveals(&effects), ["a"], "{effects:?}");
}
