//! Moving the focused pane from the Command Palette by the words a person types (Lawrence,
//! 2026-11-28: "we need move pane to workspace cmd shift p action thing"). Each pane move is its
//! own row: to another workspace (a picker over every workspace, in this window and the others),
//! to a new workspace, to a new window; the tab moves keep their own words.
//!
//! The rows are the catalog's own palette rows in English (`support/catalog.rs`), ranked by the
//! real ranker, so a catalog edit that loses one of these phrases fails here.

#[path = "support/catalog.rs"]
mod catalog;

use catalog::{ranked, ranked_rows};

/// What a person types, and the action that must be the first row.
const FIRST: &[(&str, &str)] = &[
    ("move pane to workspace", "pane.moveToWorkspace"),
    ("move pane to other workspace", "pane.moveToWorkspace"),
    ("send pane to workspace", "pane.moveToWorkspace"),
    ("move split to workspace", "pane.moveToWorkspace"),
    ("move pane to new workspace", "pane.moveToNewWorkspace"),
    ("move pane to new window", "pane.moveToNewWindow"),
    ("move tab to workspace", "tab.moveToWorkspace"),
    ("move to workspace", "tab.moveToWorkspace"),
];

fn misses(top: impl Fn(&str) -> Vec<String>) -> Vec<String> {
    FIRST
        .iter()
        .filter_map(|(query, id)| {
            let top = top(query);
            let want = format!("action:{id}");
            (top.first() != Some(&want))
                .then(|| format!("{query:?}: want {want}, got {:?}", &top[..top.len().min(4)]))
        })
        .collect()
}

#[test]
fn each_pane_move_phrase_puts_its_action_first() {
    let failed = misses(ranked);
    assert!(failed.is_empty(), "{failed:#?}");
}

/// The rows' own aliases alone (no alias table in the request) rank the same way.
#[test]
fn each_pane_move_phrase_puts_its_action_first_by_the_rows_own_aliases() {
    let failed = misses(|query| ranked_rows(query, false).into_iter().map(|row| row.id).collect());
    assert!(failed.is_empty(), "{failed:#?}");
}

/// "move pane" lists the workspace move with the other pane moves, near the top.
#[test]
fn move_pane_lists_the_workspace_move_near_the_top() {
    let top = ranked("move pane");
    assert!(
        top.iter().take(6).any(|id| id == "action:pane.moveToWorkspace"),
        "{:?}",
        &top[..top.len().min(6)]
    );
}
