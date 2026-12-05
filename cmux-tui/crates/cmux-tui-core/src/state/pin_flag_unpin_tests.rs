//! Unpin through the pin flag (`set-workspace-metadata {pinned: false}`,
//! `workspace-pin-v1`) lands the workspace at the top of its machine section,
//! as every other unpin does (Austin 2026-12-04: "an unpinned workspace goes
//! to the top of the unpinned list, not the bottom"). The flag sync followed
//! only a set flag, so the flag's Pin moved the workspace into Pinned and the
//! flag's Unpin left it there: the palette, row menu and CLI on a workspace
//! the app's document did not show yet, iOS without the document, and the
//! flag the Mac mirrors to a workspace's own daemon never unpinned it.

use serde_json::json;

use super::tests::{Session, empty_workspace, read, send};
use crate::mux::*;
use crate::state::prelude::*;
use crate::workspace_registry::WorkspacePresentationUpdate;

/// The registry key of public workspace `id` (what `set-workspace-metadata` names).
fn key_of(mux: &Arc<Mux>, id: &str) -> String {
    mux.read_registry_state(|connection| {
        Ok(connection.query_row(
            "SELECT workspace_key FROM resource_workspaces WHERE public_id = ?1",
            [id],
            |row| row.get::<_, String>(0),
        )?)
    })
    .unwrap()
}

/// `set-workspace-metadata {pinned}` of `id`, as the Mac, iOS and the CLI send it.
fn set_flag(mux: &Arc<Mux>, id: &str, pinned: bool) {
    let update = WorkspacePresentationUpdate { pinned: Some(pinned), ..Default::default() };
    mux.set_workspace_metadata(
        None,
        Some(&key_of(mux, id)),
        update,
        None,
        None,
        &WorkspaceMutation::daemon_local("pin-flag-unpin-test"),
    )
    .unwrap();
}

/// The top-level workspaces of Pinned and of this machine's section, in document order.
fn rows(mux: &Arc<Mux>) -> (Vec<String>, Vec<String>) {
    let doc = read(mux, "sidebar.get", json!({}));
    let list = |pinned: bool| {
        let mut items: Vec<(String, String, String)> = doc["items"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|item| item["body"]["type"] == "workspace" && item["parent"].is_null())
            .filter(|item| {
                let section = item["section"].as_str().unwrap_or_default();
                if pinned { section == "sec_pinned" } else { section.starts_with("sec_m_") }
            })
            .map(|item| {
                (
                    item["order"].as_str().unwrap_or_default().to_string(),
                    item["id"].as_str().unwrap_or_default().to_string(),
                    item["body"]["ref"]["workspace_id"].as_str().unwrap_or_default().to_string(),
                )
            })
            .collect();
        items.sort();
        items.into_iter().map(|(_, _, workspace)| workspace).collect::<Vec<_>>()
    };
    (list(true), list(false))
}

/// The item id of workspace `id` in the document.
fn item_of(mux: &Arc<Mux>, id: &str) -> String {
    let doc = read(mux, "sidebar.get", json!({}));
    doc["items"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|item| item["body"]["ref"]["workspace_id"] == id)
        .and_then(|item| item["id"].as_str())
        .unwrap_or_else(|| panic!("no item for {id}: {doc}"))
        .to_string()
}

fn four_workspaces(mux: &Arc<Mux>) -> Vec<String> {
    for name in ["w1", "w2", "w3", "w4"] {
        empty_workspace(mux, name);
    }
    let (pinned, machine) = rows(mux);
    assert!(pinned.is_empty(), "nothing is pinned yet: {pinned:?}");
    assert_eq!(machine.len(), 4, "every workspace is in its machine section: {machine:?}");
    machine
}

#[test]
fn a_flag_unpin_puts_the_bottom_workspace_at_the_top_of_its_machine_section() {
    let session = Session::new("pin-flag-unpin-bottom");
    let mux = session.open();
    let start = four_workspaces(&mux);
    let bottom = start.last().unwrap().clone();

    set_flag(&mux, &bottom, true);
    let (pinned, machine) = rows(&mux);
    assert_eq!(pinned, std::slice::from_ref(&bottom), "the flag pins it");
    assert!(!machine.contains(&bottom));

    set_flag(&mux, &bottom, false);
    let (pinned, machine) = rows(&mux);
    assert!(pinned.is_empty(), "the cleared flag unpins it, it stayed in Pinned: {pinned:?}");
    let mut expected = vec![bottom.clone()];
    expected.extend(start.iter().filter(|id| **id != bottom).cloned());
    assert_eq!(machine, expected, "it lands first among the unpinned, not back at the bottom");
    mux.shutdown();
}

/// The Mac's own sequence: `sidebar.pin` then the flag mirror, `sidebar.unpin`
/// then the flag mirror. The mirrored clear follows an unpin the document
/// already made and moves nothing again.
#[test]
fn the_mirrored_flag_after_a_document_unpin_keeps_it_at_the_top() {
    let session = Session::new("pin-flag-unpin-mirror");
    let mux = session.open();
    let start = four_workspaces(&mux);
    let middle = start[2].clone();

    send(&mux, "sidebar.pin", json!({"items": [item_of(&mux, &middle)]}), Some("pin")).unwrap();
    set_flag(&mux, &middle, true);
    assert_eq!(rows(&mux).0, std::slice::from_ref(&middle));

    send(&mux, "sidebar.unpin", json!({"items": [item_of(&mux, &middle)]}), Some("unpin")).unwrap();
    set_flag(&mux, &middle, false);
    let (pinned, machine) = rows(&mux);
    assert!(pinned.is_empty(), "{pinned:?}");
    assert_eq!(machine.first(), Some(&middle), "first among the unpinned: {machine:?}");
    assert_eq!(machine.len(), 4);
    mux.shutdown();
}
