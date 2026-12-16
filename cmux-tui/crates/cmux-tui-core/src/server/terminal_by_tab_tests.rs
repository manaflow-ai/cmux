//! `terminal-by-tab-v1`: `resolve-terminal` and `close-terminal` name a terminal by the tab that
//! shows it. A phone that reads the second slim row (`list-workspaces-slim-v2`) holds each tab's
//! `tab_resource_id` and no terminal id.

use super::super::tests::captured_writer;
use crate::server::remote_relay::MuxRemoteRelayTestExt;
use crate::server::{Command, handle_command};
use crate::{Mux, SurfaceOptions};
use serde_json::{Value, json};
use std::sync::Arc;

fn ask(mux: &Arc<Mux>, request: Value) -> anyhow::Result<Value> {
    let (writer, _) = captured_writer();
    let command: Command = serde_json::from_value(request)?;
    handle_command(mux, mux.local_test_client(0), command, &writer)
}

/// A new workspace's terminal tab: its `tab_resource_id`, its slot, and its terminal's host id,
/// incarnation and public id.
struct Listed {
    tab: String,
    surface: u64,
    terminal_id: String,
    incarnation: String,
    public_id: String,
}

fn new_terminal_tab(mux: &Arc<Mux>) -> Listed {
    let source = mux.new_workspace(None, Some((80, 24))).unwrap();
    let host = mux.resource_terminal_host_identity(&source).expect("a hosted terminal");
    Listed {
        tab: mux
            .with_state(|state| state.resource_indexes.tab_ids[&source.id].as_str().to_string()),
        surface: source.id,
        terminal_id: host.terminal_id,
        incarnation: host.incarnation,
        public_id: source.terminal_public_id().unwrap().as_str().to_string(),
    }
}

#[cfg(unix)]
#[test]
fn resolve_terminal_by_tab_says_where_the_tab_is_and_which_terminal_it_shows() {
    let mux = Mux::new_for_test("terminal-by-tab-resolve", SurfaceOptions::default());
    let listed = new_terminal_tab(&mux);
    let by_tab = ask(&mux, json!({"cmd": "resolve-terminal", "tab": listed.tab})).unwrap();
    assert_eq!(by_tab["surface"], json!(listed.surface), "{by_tab}");
    assert_eq!(by_tab["terminal_id"], json!(listed.terminal_id));
    assert_eq!(by_tab["terminal_incarnation"], json!(listed.incarnation));
    assert_eq!(by_tab["terminal_resource_id"], json!(listed.public_id));
    assert_eq!(by_tab["tabs"], json!([listed.tab]));
    assert_eq!(by_tab["lifecycle"], json!("running"));

    // The ids an older phone holds answer as they did.
    for id in [&listed.terminal_id, &listed.public_id] {
        let by_id = ask(&mux, json!({"cmd": "resolve-terminal", "terminal_id": id})).unwrap();
        assert_eq!(by_id["surface"], json!(listed.surface), "{by_id}");
        assert_eq!(by_id["terminal_id"], json!(listed.terminal_id));
        assert!(by_id.get("tabs").is_none(), "the reply by id is what it was: {by_id}");
    }

    let unknown = ask(&mux, json!({"cmd": "resolve-terminal", "tab": format!("tab_{:032x}", 9)}));
    assert_eq!(unknown.unwrap_err().to_string(), "terminal_not_found");
    for bad in [
        json!({"cmd": "resolve-terminal"}),
        json!({"cmd": "resolve-terminal", "tab": listed.tab, "terminal_id": listed.terminal_id}),
    ] {
        let error = ask(&mux, bad).unwrap_err().to_string();
        assert!(error.starts_with("bad request"), "{error}");
    }
    mux.shutdown();
}

#[cfg(unix)]
#[test]
fn close_terminal_by_tab_ends_the_terminal_the_tab_shows() {
    let mux = Mux::new_for_test("terminal-by-tab-close", SurfaceOptions::default());
    let first = new_terminal_tab(&mux);
    let other = new_terminal_tab(&mux);
    let ended = |terminal_id: &str| match ask(
        &mux,
        json!({"cmd": "resolve-terminal", "terminal_id": terminal_id}),
    ) {
        Ok(reply) => reply["lifecycle"] != json!("running"),
        Err(error) => error.to_string() == "terminal_not_found",
    };
    assert!(!ended(&first.terminal_id) && !ended(&other.terminal_id));
    let closed = ask(&mux, json!({"cmd": "close-terminal", "tab": first.tab})).unwrap();
    assert_eq!(closed["closed"], json!(true), "{closed}");
    assert_eq!(closed["terminal_id"], json!(first.terminal_id));
    assert!(ended(&first.terminal_id), "the tab's terminal ended");
    assert!(!ended(&other.terminal_id), "and no other");

    // By id, with its incarnation, as an older phone closes one.
    let closed = ask(
        &mux,
        json!({"cmd": "close-terminal", "terminal_id": other.terminal_id, "terminal_incarnation": other.incarnation}),
    )
    .unwrap();
    assert_eq!(closed["closed"], json!(true));
    assert!(ended(&other.terminal_id));
    let error = ask(&mux, json!({"cmd": "close-terminal"})).unwrap_err().to_string();
    assert!(error.starts_with("bad request"), "{error}");
    mux.shutdown();
}
