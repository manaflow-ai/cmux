//! `closed.lookup`: a tab is `gone` only once nothing can bring it back.

use serde_json::json;

use super::tests::{mutate, read, send, tab_id, terminal_tabs};
use crate::mux::*;
use crate::state::prelude::*;
use crate::surface::SurfaceOptions;

fn status(mux: &Arc<Mux>, tab: &str) -> String {
    let found = read(mux, "closed.lookup", json!({"tabs": [tab]}));
    assert_eq!(found[0]["tab"], tab, "{found}");
    found[0]["status"].as_str().unwrap().to_string()
}

#[test]
fn a_closed_tab_is_gone_only_once_its_history_entry_is_deleted() {
    let mux = Mux::new_for_test("closed-lookup", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 3);
    let (closed, kept) = (tab_id(&mux, tabs[1]), tab_id(&mux, tabs[2]));
    let stranger = format!("tab_{}", "0".repeat(32));
    assert_eq!(status(&mux, &closed), "open");
    assert_eq!(status(&mux, &stranger), "unknown", "never this registry's");

    mutate(&mux, "tab.close", json!({"tab": closed}), "close-1");
    mutate(&mux, "tab.close", json!({"tab": kept}), "close-2");
    assert_eq!(status(&mux, &closed), "reopenable");

    // Reopen Closed (Cmd-Shift-T) names no group: the newest comes back under its id.
    let reopened = mutate(&mux, "closed.reopen", json!({}), "reopen");
    assert_eq!(reopened["tab_ids"][0], json!(kept));
    let found = read(&mux, "closed.lookup", json!({"tabs": [closed, kept, stranger]}));
    let statuses =
        found.as_array().unwrap().iter().map(|tab| tab["status"].clone()).collect::<Vec<_>>();
    assert_eq!(statuses, [json!("reopenable"), json!("open"), json!("unknown")]);

    // Clear Recently Closed: the open tab stays open, the closed one is gone for good.
    mutate(&mux, "closed.delete", json!({"all": true}), "clear");
    assert_eq!(status(&mux, &kept), "open");
    assert_eq!(status(&mux, &closed), "gone");
    assert!(
        send(&mux, "closed.reopen", json!({"tab": closed}), Some("reopen-gone")).is_err(),
        "nothing reopens a tab that is gone"
    );
    mux.shutdown();
}

/// Retention deletes through the same operation: only what it drops is gone.
#[test]
fn a_tab_past_the_history_limit_is_gone_and_a_newer_one_is_not() {
    let mux = Mux::new_for_test("closed-lookup-retention", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 3);
    let (older, newer) = (tab_id(&mux, tabs[1]), tab_id(&mux, tabs[2]));
    mutate(&mux, "tab.close", json!({"tab": older}), "close-1");
    mutate(&mux, "tab.close", json!({"tab": newer}), "close-2");
    mutate(&mux, "closed.delete", json!({"all": true, "keep_newest": 1}), "retention");
    assert_eq!(status(&mux, &older), "gone");
    assert_eq!(status(&mux, &newer), "reopenable");
    mux.shutdown();
}

/// A helper app's tab (a page tab with its route) in `pane`, by its id.
fn helper_tab(mux: &Arc<Mux>, pane: PaneId) -> String {
    use crate::state::conversation_tabs::ConversationTabTarget;
    use crate::state::conversation_tabs_store::ConversationTabRecord;
    let record = json!({"page": "remote-layer", "route": "launch:/Applications/Watch.app"});
    let record = ConversationTabRecord::from_wire(&record).unwrap();
    let target = ConversationTabTarget::Pane(Some(pane));
    let created = mux
        .new_conversation_tab_as(&crate::Actor::local_user(), target, record, None, None, None)
        .unwrap();
    tab_id(mux, created.surface.id)
}

/// Two helper tabs beside a terminal in a workspace, and another that stays.
fn workspace_of_helpers(mux: &Arc<Mux>) -> Vec<String> {
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let first = mux.new_workspace(Some("helpers".into()), None).unwrap().id;
    let pane = mux.with_state(|state| state.pane_of(first)).unwrap();
    vec![helper_tab(mux, pane), helper_tab(mux, pane)]
}

fn workspace_id(mux: &Arc<Mux>) -> String {
    mux.with_state(|state| {
        let found = state.workspaces.iter().find(|workspace| workspace.name == "helpers").unwrap();
        found.public_id.to_string()
    })
}

fn all(mux: &Arc<Mux>, tabs: &[String], wanted: &str) {
    let found = tabs.iter().map(|tab| status(mux, tab)).collect::<Vec<_>>();
    assert_eq!(found, vec![wanted; tabs.len()]);
}

/// A closed workspace holds its tabs: a helper's come back with it, under
/// their own ids, until the workspace leaves the history.
#[test]
fn the_helper_tabs_of_a_closed_workspace_are_reopenable_with_it() {
    let mux = Mux::new_for_test("closed-lookup-workspace", SurfaceOptions::default());
    let tabs = workspace_of_helpers(&mux);
    mutate(&mux, "workspace.close", json!({"workspace": workspace_id(&mux)}), "close-1");
    all(&mux, &tabs, "reopenable");
    mutate(&mux, "closed.reopen", json!({}), "reopen");
    all(&mux, &tabs, "open");
    mutate(&mux, "workspace.close", json!({"workspace": workspace_id(&mux)}), "close-2");
    mutate(&mux, "closed.delete", json!({"all": true}), "clear");
    all(&mux, &tabs, "gone");
    mux.shutdown();
}

/// A stash is the other way back, and clearing the history leaves it.
#[test]
fn stashed_helper_tabs_are_reopenable_until_the_stash_is_deleted() {
    let mux = Mux::new_for_test("closed-lookup-stash", SurfaceOptions::default());
    let tabs = workspace_of_helpers(&mux);
    let stash = |key: &str| {
        let made = mutate(&mux, "stash.create", json!({"workspaces": [workspace_id(&mux)]}), key);
        made["stash_id"].clone()
    };
    let first = stash("stash-1");
    mutate(&mux, "closed.delete", json!({"all": true}), "clear-1");
    all(&mux, &tabs, "reopenable");
    mutate(&mux, "stash.restore", json!({"stash": first}), "restore");
    all(&mux, &tabs, "open");
    let second = stash("stash-2");
    mutate(&mux, "stash.delete", json!({"stash": second}), "delete");
    mutate(&mux, "closed.delete", json!({"all": true}), "clear-2");
    all(&mux, &tabs, "gone");
    mux.shutdown();
}
