//! A tab's helper storage lives as long as the tab can be reopened, and
//! `closed.delete` ends it with the record.

use serde_json::json;

use super::tests::{mutate, read, send, tab_id, terminal_tabs};
use crate::mux::*;
use crate::state::prelude::*;
use crate::surface::SurfaceOptions;

const HELPER: &str = "h0123456789abcdef0123456789abcdef";

fn values(mux: &Arc<Mux>, tab: &str) -> Value {
    read(mux, "helper_storage.open", json!({"helper": HELPER, "tab": tab}))["values"].clone()
}

fn save(mux: &Arc<Mux>, tab: &str, count: u32, key: &str) {
    values(mux, tab);
    let changes = json!({"helper": HELPER, "tab": tab, "changes": {"count": count}});
    mutate(mux, "helper_storage.write", changes, key);
}

#[test]
fn a_tabs_storage_outlives_its_close_and_ends_with_its_closed_record() {
    let mux = Mux::new_for_test("helper-storage-lifetime", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 3);
    let (closed, kept) = (tab_id(&mux, tabs[1]), tab_id(&mux, tabs[2]));
    save(&mux, &closed, 1, "save-1");
    save(&mux, &kept, 2, "save-2");

    mutate(&mux, "tab.close", json!({"tab": closed}), "close-1");
    assert_eq!(values(&mux, &closed), json!({"count": 1}), "a closed tab can come back");
    mutate(&mux, "tab.close", json!({"tab": kept}), "close-2");

    // Newest first: the group of `kept` stays.
    let groups = read(&mux, "closed.list", json!({}));
    mutate(&mux, "closed.delete", json!({"closed": groups[1]["id"]}), "delete");
    assert_eq!(values(&mux, &closed), json!({}));
    assert_eq!(values(&mux, &kept), json!({"count": 2}));

    let reopened = mutate(&mux, "closed.reopen", json!({"closed": groups[0]["id"]}), "reopen");
    assert_eq!(reopened["tab_ids"][0], json!(kept), "the tab comes back under its id");
    // Its record is gone now, but the tab is open.
    mutate(&mux, "closed.delete", json!({"all": true}), "clear");
    assert_eq!(values(&mux, &kept), json!({"count": 2}));
    mux.shutdown();
}

/// An incognito tab leaves nothing behind: its helper's storage lives in the
/// helper only.
#[test]
fn an_incognito_tab_gets_no_storage() {
    let mux = Mux::new_for_test("helper-storage-incognito", SurfaceOptions::default());
    let created = mutate(
        &mux,
        "workspace.create",
        json!({"name": "private", "initial_content": "terminal", "ephemeral": true}),
        "create",
    );
    let workspace = created["workspace_id"].as_str().unwrap().to_string();
    let surface = mux
        .with_state(|state| {
            state.surfaces.keys().copied().find(|surface| {
                state.pane_of(*surface).and_then(|pane| state.screen_of(pane)).is_some_and(
                    |(index, _)| state.workspaces[index].public_id.to_string() == workspace,
                )
            })
        })
        .unwrap();
    let tab = tab_id(&mux, surface);
    let error =
        send(&mux, "helper_storage.open", json!({"helper": HELPER, "tab": tab}), None).unwrap_err();
    assert!(format!("{error:?}").contains("incognito"), "{error:?}");
    mux.shutdown();
}
