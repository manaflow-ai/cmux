use super::PaneKind::{Agent, Browser, Other, Simulator, Terminal};
use super::*;

const AGENTS: PaneFilter = PaneFilter { scope: PaneScope::Agents, show_browsers: false };
const AGENTS_TERMINALS: PaneFilter =
    PaneFilter { scope: PaneScope::AgentsAndTerminals, show_browsers: false };
const AGENTS_BROWSERS: PaneFilter = PaneFilter { scope: PaneScope::Agents, show_browsers: true };
const EVERYTHING: PaneFilter = PaneFilter { scope: PaneScope::AgentsAndTerminals, show_browsers: true };

fn mixed() -> Vec<PaneKind> {
    vec![Agent, Terminal, Browser, Agent, Simulator, Terminal, Other]
}

#[test]
fn the_default_shows_browsers() {
    assert_eq!(pane_filter_default(), EVERYTHING);
    let result = pane_filter_apply(mixed(), None, pane_filter_default());
    assert_eq!(result.shown, vec![0, 1, 2, 3, 4, 5, 6]);
    assert_eq!(result.hidden_browsers, 0);
    assert!(!result.filtering);
}

#[test]
fn showing_browsers_shows_every_pane() {
    let result = pane_filter_apply(mixed(), None, EVERYTHING);
    assert_eq!(result.shown, vec![0, 1, 2, 3, 4, 5, 6]);
    assert!(!result.filtering);
}

#[test]
fn agents_only_hides_terminals_and_browsers() {
    let result = pane_filter_apply(mixed(), None, AGENTS);
    assert_eq!(result.shown, vec![0, 3, 6]);
    assert_eq!((result.hidden_terminals, result.hidden_browsers), (2, 2));
    assert!(result.filtering);
}

#[test]
fn agents_and_terminals_hides_browsers_and_simulators() {
    let result = pane_filter_apply(mixed(), None, AGENTS_TERMINALS);
    assert_eq!(result.shown, vec![0, 1, 3, 5, 6]);
    assert_eq!((result.hidden_terminals, result.hidden_browsers), (0, 2));
}

#[test]
fn the_browser_toggle_stands_on_its_own() {
    let result = pane_filter_apply(mixed(), None, AGENTS_BROWSERS);
    assert_eq!(result.shown, vec![0, 2, 3, 4, 6]);
    assert_eq!((result.hidden_terminals, result.hidden_browsers), (2, 0));
}

#[test]
fn the_open_pane_always_shows() {
    let result = pane_filter_apply(mixed(), Some(2), AGENTS);
    assert_eq!(result.shown, vec![0, 2, 3, 6]);
    assert_eq!(result.hidden_browsers, 1);
    let out_of_range = pane_filter_apply(mixed(), Some(99), AGENTS);
    assert_eq!(out_of_range.shown, vec![0, 3, 6]);
}

#[test]
fn an_unknown_kind_is_never_hidden() {
    for filter in [AGENTS, AGENTS_TERMINALS, AGENTS_BROWSERS, EVERYTHING] {
        assert!(pane_filter_shows(filter, Other));
        assert!(pane_filter_shows(filter, Agent));
    }
}

#[test]
fn a_filter_that_matches_nothing_hides_everything_it_names() {
    let result = pane_filter_apply(vec![Terminal, Browser], None, AGENTS);
    assert!(result.shown.is_empty());
    assert!(result.filtering);
    assert!(pane_filter_apply(vec![], None, AGENTS).shown.is_empty());
}

#[test]
fn every_filter_round_trips_through_its_saved_word() {
    for filter in [AGENTS, AGENTS_TERMINALS, AGENTS_BROWSERS, EVERYTHING] {
        assert_eq!(pane_filter_decode(pane_filter_encode(filter)), filter);
    }
    assert_eq!(pane_filter_encode(EVERYTHING), "agents+terminals+browsers");
}

#[test]
fn an_unreadable_saved_filter_is_the_default() {
    for saved in ["", "terminals", "agents+", "+browsers", "everything+browsers"] {
        assert_eq!(pane_filter_decode(saved.to_owned()), PaneFilter::default(), "{saved}");
    }
}

/// The overview's cost per pane is constant: a thousand panes take one
/// pass and keep their order.
#[test]
fn many_panes_keep_their_order() {
    let kinds: Vec<PaneKind> = (0..1000).map(|i| if i % 3 == 0 { Agent } else { Terminal }).collect();
    let result = pane_filter_apply(kinds, Some(1), AGENTS);
    assert_eq!(result.shown.len(), 335);
    assert!(result.shown.windows(2).all(|pair| pair[0] < pair[1]));
    // 666 terminals, less the open one.
    assert_eq!(result.hidden_terminals, 665);
}
