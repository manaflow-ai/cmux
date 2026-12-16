//! Lifecycle journey: create and close workspaces and tabs as the app drives them
//! (lifecycle-flows-audit part 5, Leo 2026-11-30: "there's prob a lot more lifecycle flows we need
//! to audit and just have down pat for everybody").
//!
//! One person's session on a fresh daemon: a terminal workspace and an empty one, a retried
//! create, a terminal tab added, tabs closed down to none, the focused workspace closed, a close
//! retried and repeated, and the last workspace closed. Each step is read back through
//! `workspace.list` / `tab.list`, the reads the app's sidebar and tab strip make.
//!
//! `cargo test -p cmux-tui --test it -- create_close_journey:: --nocapture` prints
//! `CREATE-CLOSE-JOURNEY` lines with each step's time.

#![cfg(unix)]

use crate::fault_support;

use std::path::Path;
use std::time::{Duration, Instant};

use fault_support::{FaultDir, NO_MAINTENANCE, Owner, request, v2};
use serde_json::{Value, json};

const READY_BOUND: Duration = Duration::from_secs(45);
/// A create or close the person clicked: well under a second on an idle daemon.
const STEP_BOUND: Duration = Duration::from_secs(2);

/// A v2 mutation that may fail: the whole reply.
fn attempt(socket: &Path, operation: &str, params: Value, key: &str) -> Value {
    let mut scoped = json!({"machine": "current", "session": "current"});
    for (name, value) in params.as_object().into_iter().flatten() {
        scoped[name] = value.clone();
    }
    request(
        socket,
        json!({"protocol": "cmux.protocol/2", "type": "request", "id": key,
               "operation": operation, "params": scoped, "idempotency_key": key}),
        Duration::from_secs(30),
    )
    .unwrap_or_else(|| panic!("no answer to {operation} {key}"))
}

/// `v2`, timed against `STEP_BOUND`.
fn step(socket: &Path, operation: &str, params: Value, key: &str) -> Value {
    let started = Instant::now();
    let result = v2(socket, operation, params, key);
    let took = started.elapsed();
    eprintln!("CREATE-CLOSE-JOURNEY {operation} {key} ms={:.0}", took.as_secs_f64() * 1000.0);
    assert!(took < STEP_BOUND, "{operation} {key} took {took:?}");
    result
}

/// The sidebar: workspace ids and names, in order.
fn workspaces(socket: &Path) -> Vec<(String, String)> {
    let listed = v2(socket, "workspace.list", json!({}), "ccj-workspaces");
    listed
        .as_array()
        .unwrap_or_else(|| panic!("workspace.list: {listed}"))
        .iter()
        .map(|w| {
            (
                w["id"].as_str().unwrap().to_string(),
                w["name"].as_str().unwrap_or_default().to_string(),
            )
        })
        .collect()
}

/// A workspace's tab strip: tab ids in order, and the focused one.
fn tabs(socket: &Path, workspace: &str) -> (Vec<String>, Option<String>) {
    let listed = v2(socket, "tab.list", json!({"workspace": workspace}), "ccj-tabs");
    let rows = listed.as_array().unwrap_or_else(|| panic!("tab.list: {listed}"));
    let ids = rows.iter().map(|t| t["id"].as_str().unwrap().to_string()).collect();
    let focused =
        rows.iter().find(|t| t["focused"] == true).map(|t| t["id"].as_str().unwrap().to_string());
    (ids, focused)
}

#[test]
fn workspaces_and_tabs_create_and_close_as_the_app_drives_them() {
    let dir = FaultDir::new("create-close-journey");
    let owner = Owner::start(&dir, "create-close-journey", &[NO_MAINTENANCE], READY_BOUND);
    let s = dir.socket();
    assert!(workspaces(&s).is_empty(), "a fresh session starts with no workspace");

    // New workspace with a terminal, as the sidebar's + does.
    let a = step(
        &s,
        "workspace.create",
        json!({"name": "alpha", "initial_content": "terminal"}),
        "ccj-a",
    );
    assert_eq!(a["replayed"], false, "{a}");
    let alpha = a["value"]["workspace_id"].as_str().map(str::to_string);
    let first_tab =
        a["value"]["tab_id"].as_str().expect("a terminal workspace names its tab").to_string();
    // A retried create (the app's request crossed a reconnect) is the same workspace, not a second.
    let again = step(
        &s,
        "workspace.create",
        json!({"name": "alpha", "initial_content": "terminal"}),
        "ccj-a",
    );
    assert_eq!(again["replayed"], true, "{again}");
    assert_eq!(again["value"], a["value"], "a replayed create answers the first create's ids");

    let b =
        step(&s, "workspace.create", json!({"name": "beta", "initial_content": "empty"}), "ccj-b");
    let beta = b["value"]["workspace_id"].as_str().expect("workspace_id").to_string();
    let listed = workspaces(&s);
    assert_eq!(listed.len(), 2, "two creates, one retry: {listed:?}");
    let alpha =
        alpha.unwrap_or_else(|| listed.iter().find(|(_, n)| n == "alpha").unwrap().0.clone());
    let names: Vec<&str> = listed.iter().map(|(_, n)| n.as_str()).collect();
    assert!(names.contains(&"alpha") && names.contains(&"beta"), "{listed:?}");
    assert_eq!(
        tabs(&s, &alpha).0,
        std::slice::from_ref(&first_tab),
        "alpha opens with its one terminal tab"
    );
    assert!(tabs(&s, &beta).0.is_empty(), "an empty workspace has no tab");

    // New tab: focused, after the others.
    let t =
        step(&s, "tab.create_terminal", json!({"workspace": alpha, "name": "second"}), "ccj-tab");
    let second = t["value"]["tab_id"].as_str().expect("tab_id").to_string();
    let (ids, focused) = tabs(&s, &alpha);
    assert_eq!(ids, [first_tab.clone(), second.clone()], "the new tab is added");
    assert_eq!(focused.as_deref(), Some(second.as_str()), "the new tab takes focus");

    // Close the focused tab: the other one stays and holds focus.
    step(&s, "tab.close", json!({"tab": second}), "ccj-close-second");
    let (ids, focused) = tabs(&s, &alpha);
    assert_eq!(ids, std::slice::from_ref(&first_tab), "closed tab is gone");
    assert_eq!(focused.as_deref(), Some(first_tab.as_str()), "focus moves to the tab left");
    // A closed tab closed again is refused, not a second close of something else.
    let twice = attempt(&s, "tab.close", json!({"tab": second}), "ccj-close-second-again");
    assert_eq!(twice["ok"], false, "{twice}");

    // Close the workspace's last tab.
    step(&s, "tab.close", json!({"tab": first_tab}), "ccj-close-last-tab");
    let after_last = workspaces(&s);
    eprintln!("CREATE-CLOSE-JOURNEY after-last-tab {after_last:?}");
    if after_last.iter().any(|(id, _)| *id == alpha) {
        assert!(tabs(&s, &alpha).0.is_empty(), "the last tab is gone");
    }

    // Close the focused workspace, then retry it and repeat it.
    step(&s, "workspace.focus", json!({"workspace": beta}), "ccj-focus-beta");
    let closed = step(
        &s,
        "workspace.close",
        json!({"workspace": beta, "report_closed_ids": true}),
        "ccj-close-beta",
    );
    assert_eq!(closed["value"]["closed_ids"].as_array().map(Vec::len), Some(1), "{closed}");
    let replay = attempt(
        &s,
        "workspace.close",
        json!({"workspace": beta, "report_closed_ids": true}),
        "ccj-close-beta",
    );
    assert_eq!(replay["ok"], true, "a retried close answers the first close: {replay}");
    assert_eq!(replay["result"]["replayed"], true, "{replay}");
    let conflict = attempt(&s, "workspace.close", json!({"workspace": beta}), "ccj-close-beta");
    assert_eq!(conflict["error"]["code"], "idempotency.conflict", "{conflict}");
    let gone = attempt(&s, "workspace.close", json!({"workspace": beta}), "ccj-close-beta-again");
    assert_eq!(gone["error"]["code"], "selector.not_found", "{gone}");
    assert!(workspaces(&s).iter().all(|(id, _)| *id != beta), "beta is closed");

    // Close the last workspace: the session is empty, the daemon still serves.
    for (id, _) in workspaces(&s) {
        step(&s, "workspace.close", json!({"workspace": id}), &format!("ccj-close-{id}"));
    }
    assert!(workspaces(&s).is_empty(), "every workspace closed");
    let fresh = step(
        &s,
        "workspace.create",
        json!({"name": "after", "initial_content": "terminal"}),
        "ccj-after",
    );
    assert!(fresh["value"]["workspace_id"].is_string(), "{fresh}");
    assert_eq!(workspaces(&s).len(), 1);

    owner.stop();
}
