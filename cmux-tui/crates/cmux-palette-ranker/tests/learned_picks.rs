//! A learned pick lifts its row for the queries that start like the one it was picked for, but a
//! query longer than the stored start that is another row's whole title keeps that row first.
//!
//! Picks are stored for the query's first 8 characters. The macOS VM fuzz (26.4) ran "New
//! Workspace with Browser Profile" twice after typing its title; then typing "New Workspace" in
//! full and pressing Return opened the browser-profile chooser instead of a new workspace.

use cmux_palette_ranker::{RankRequest, RankedSection, rank_request};
use serde_json::{Value, json};

const NOW: f64 = 1_000_000.0;

fn rows() -> Value {
    json!([
        {"title": "New Workspace", "actionID": "workspace.new", "frecencyKey": "action:workspace.new"},
        {"title": "New Workspace with Browser Profile", "actionID": "workspace.newWithProfile",
         "frecencyKey": "action:workspace.newWithProfile"},
        {"title": "New Window", "actionID": "window.new", "frecencyKey": "action:window.new"},
    ])
}

fn rank(query: &str, picks: Value) -> Vec<usize> {
    let request: RankRequest = serde_json::from_value(json!({
        "operation": "rank",
        "entries": rows(),
        "query": query,
        "now": NOW,
        "frecency": {"picks": picks},
    }))
    .expect("request");
    rank_request(&request)
        .into_iter()
        .flat_map(|section: RankedSection| section.rows.into_iter().map(|row| row.index))
        .collect()
}

fn picked_profile_twice() -> Value {
    json!([{"prefix": "new work", "key": "action:workspace.newWithProfile", "score": 2.0,
            "lastUsed": NOW, "last": true}])
}

#[test]
fn a_pick_does_not_pass_the_row_the_query_names_in_full() {
    for query in ["New Workspace", "new workspace", "NEW WORKSPACE"] {
        let order = rank(query, picked_profile_twice());
        assert_eq!(order.first(), Some(&0), "{query:?}: {order:?}");
    }
}

#[test]
fn a_pick_still_lifts_its_row_for_a_partial_query() {
    for query in ["new work", "new works", "new worksp"] {
        let order = rank(query, picked_profile_twice());
        assert_eq!(order.first(), Some(&1), "{query:?}: {order:?}");
    }
}

#[test]
fn a_pick_for_the_whole_short_query_still_passes_an_exact_title() {
    // The pick was learned for this very query ("new tab", 7 characters): the user's choice wins.
    let rows = json!([
        {"title": "New Tab", "frecencyKey": "action:tab.new"},
        {"title": "New Terminal Tab", "frecencyKey": "action:terminal.newTab"},
    ]);
    let request: RankRequest = serde_json::from_value(json!({
        "operation": "rank", "entries": rows, "query": "new tab", "now": NOW,
        "frecency": {"picks": [{"prefix": "new tab", "key": "action:terminal.newTab", "score": 2.0,
                                "lastUsed": NOW, "last": true}]},
    }))
    .expect("request");
    let order: Vec<usize> = rank_request(&request)
        .into_iter()
        .flat_map(|section: RankedSection| section.rows.into_iter().map(|row| row.index))
        .collect();
    assert_eq!(order.first(), Some(&1), "{order:?}");
}

#[test]
fn a_pick_lifts_its_row_when_the_query_is_its_own_whole_title() {
    let order = rank("New Workspace with Browser Profile", picked_profile_twice());
    assert_eq!(order.first(), Some(&1), "{order:?}");
}
