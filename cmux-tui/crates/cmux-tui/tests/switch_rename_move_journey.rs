//! Lifecycle journey: switch, rename and move workspaces and tabs as the app drives them, and
//! the result kept across a relaunch (lifecycle-flows-audit part 5, Leo 2026-11-30: "there's
//! prob a lot more lifecycle flows we need to audit and just have down pat for everybody").
//!
//! `create_close_journey` covers create and close, `restore_journey` covers relaunch and crash
//! of a created session. This one covers the other flows of the sidebar and the tab strip:
//! - switch: `workspace.focus` and `tab.focus`, read back as the focused row;
//! - rename: `workspace.rename` and `tab.rename`, a retry replays, an empty name is refused;
//! - move: `workspace.move` (sidebar drag) and `tab.move` (tab strip drag, and to another
//!   workspace's pane);
//! - restore: after `server stop` the next owner serves the same names, order and focus.
//!
//! `cargo test -p cmux-tui --test it -- switch_rename_move_journey:: --nocapture` prints
//! `SRM-JOURNEY` lines with each step's time.

#![cfg(unix)]

use crate::fault_support;

use std::path::Path;
use std::time::{Duration, Instant};

use fault_support::{FaultDir, NO_MAINTENANCE, Owner, request, v2};
use serde_json::{Value, json};

const READY_BOUND: Duration = Duration::from_secs(45);
/// A click or a drag the person made: well under a second on an idle daemon.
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
    eprintln!("SRM-JOURNEY {operation} {key} ms={:.0}", took.as_secs_f64() * 1000.0);
    assert!(took < STEP_BOUND, "{operation} {key} took {took:?}");
    result
}

fn rows(listed: &Value, what: &str) -> Vec<Value> {
    listed.as_array().unwrap_or_else(|| panic!("{what}: {listed}")).clone()
}

fn id(row: &Value) -> String {
    row["id"].as_str().unwrap_or_else(|| panic!("row without id: {row}")).to_string()
}

/// The sidebar: (id, name) in `workspace.list` order, and the focused workspace.
fn workspaces(socket: &Path) -> (Vec<(String, String)>, Option<String>) {
    let listed = rows(&v2(socket, "workspace.list", json!({}), "srm-workspaces"), "workspace.list");
    let order = listed
        .iter()
        .map(|w| (id(w), w["name"].as_str().unwrap_or_default().to_string()))
        .collect();
    let focused = listed.iter().find(|w| w["focused"] == true).map(id);
    (order, focused)
}

fn names(order: &[(String, String)]) -> Vec<&str> {
    order.iter().map(|(_, n)| n.as_str()).collect()
}

/// A workspace's tab strip: (id, name) in order, and the focused tab.
fn tabs(socket: &Path, workspace: &str) -> (Vec<(String, String)>, Option<String>) {
    let listed =
        rows(&v2(socket, "tab.list", json!({"workspace": workspace}), "srm-tabs"), "tab.list");
    let order = listed
        .iter()
        .map(|t| (id(t), t["name"].as_str().unwrap_or_default().to_string()))
        .collect();
    let focused = listed.iter().find(|t| t["focused"] == true).map(id);
    (order, focused)
}

fn tab_ids(order: &[(String, String)]) -> Vec<&str> {
    order.iter().map(|(id, _)| id.as_str()).collect()
}

/// The one pane of a single-pane workspace and its screen: where a dropped tab lands.
fn only_pane(socket: &Path, workspace: &str) -> (String, String) {
    let listed =
        rows(&v2(socket, "pane.list", json!({"workspace": workspace}), "srm-panes"), "pane.list");
    assert_eq!(listed.len(), 1, "one pane in {workspace}: {listed:?}");
    let screen = listed[0]["screen_id"]
        .as_str()
        .or_else(|| listed[0]["screen"].as_str())
        .unwrap_or_else(|| panic!("pane row without its screen: {}", listed[0]))
        .to_string();
    (id(&listed[0]), screen)
}

fn terminal_workspace(socket: &Path, name: &str, key: &str) -> (String, String) {
    let made =
        step(socket, "workspace.create", json!({"name": name, "initial_content": "terminal"}), key);
    let workspace = made["value"]["workspace_id"].as_str().expect("workspace_id").to_string();
    let tab = made["value"]["tab_id"].as_str().expect("tab_id").to_string();
    (workspace, tab)
}

#[test]
fn workspaces_and_tabs_switch_rename_and_move_and_keep_it_across_a_relaunch() {
    let dir = FaultDir::new("srm-journey");
    let owner = Owner::start(&dir, "srm-journey", &[NO_MAINTENANCE], READY_BOUND);
    let s = dir.socket();

    let (alpha, a1) = terminal_workspace(&s, "alpha", "srm-a");
    let (beta, b1) = terminal_workspace(&s, "beta", "srm-b");
    let (gamma, _g1) = terminal_workspace(&s, "gamma", "srm-g");
    let a2 = step(&s, "tab.create_terminal", json!({"workspace": alpha, "name": "two"}), "srm-a2")
        ["value"]["tab_id"]
        .as_str()
        .expect("tab_id")
        .to_string();
    let a3 = step(
        &s,
        "tab.create_terminal",
        json!({"workspace": alpha, "name": "three"}),
        "srm-a3",
    )["value"]["tab_id"]
        .as_str()
        .expect("tab_id")
        .to_string();
    let (order, _) = workspaces(&s);
    // The sidebar puts a new workspace on top by default (`NewWorkspacePlacement::Top`).
    assert_eq!(names(&order), ["gamma", "beta", "alpha"], "a new workspace goes on top");

    // Switch: clicking a sidebar row focuses that workspace; only one row is focused.
    for (target, key) in
        [(&beta, "srm-focus-beta"), (&alpha, "srm-focus-alpha"), (&gamma, "srm-focus-gamma")]
    {
        step(&s, "workspace.focus", json!({"workspace": target}), key);
        let listed = rows(&v2(&s, "workspace.list", json!({}), "srm-focus-read"), "workspace.list");
        let focused: Vec<String> = listed.iter().filter(|w| w["focused"] == true).map(id).collect();
        assert_eq!(focused, [target.clone()], "one focused workspace after {key}: {listed:?}");
    }
    let gone =
        attempt(&s, "workspace.focus", json!({"workspace": "no-such-workspace"}), "srm-focus-none");
    assert_eq!(gone["ok"], false, "focusing a missing workspace is refused: {gone}");
    assert_eq!(workspaces(&s).1.as_deref(), Some(gamma.as_str()), "a refused switch keeps focus");

    // Switch tabs: clicking a tab focuses it; the workspace's other tabs are not focused.
    step(&s, "tab.focus", json!({"tab": a1}), "srm-tab-focus-a1");
    assert_eq!(tabs(&s, &alpha).1.as_deref(), Some(a1.as_str()), "the clicked tab is focused");
    step(&s, "tab.focus", json!({"tab": a3}), "srm-tab-focus-a3");
    assert_eq!(tabs(&s, &alpha).1.as_deref(), Some(a3.as_str()));
    // `tab.focus` moves keyboard focus to the tab's pane, so its workspace is focused too
    // (`tab.select` is the one that leaves focus where it is).
    assert_eq!(
        workspaces(&s).1.as_deref(),
        Some(alpha.as_str()),
        "focusing a tab focuses its workspace"
    );

    // Rename a workspace; a retried rename replays; an empty name is refused.
    let renamed = step(
        &s,
        "workspace.rename",
        json!({"workspace": beta, "name": "beta renamed"}),
        "srm-rename-beta",
    );
    eprintln!("SRM-JOURNEY workspace.rename -> {renamed}");
    let replay = attempt(
        &s,
        "workspace.rename",
        json!({"workspace": beta, "name": "beta renamed"}),
        "srm-rename-beta",
    );
    assert_eq!(replay["ok"], true, "a retried rename answers the first: {replay}");
    assert_eq!(names(&workspaces(&s).0), ["gamma", "beta renamed", "alpha"]);
    let empty = attempt(
        &s,
        "workspace.rename",
        json!({"workspace": beta, "name": "  "}),
        "srm-rename-empty",
    );
    eprintln!("SRM-JOURNEY workspace.rename empty -> {empty}");
    assert_eq!(empty["ok"], false, "a blank workspace name is refused: {empty}");
    assert_eq!(
        names(&workspaces(&s).0),
        ["gamma", "beta renamed", "alpha"],
        "a refused rename keeps the name"
    );

    // Rename a tab, in a workspace that is not the focused one.
    step(&s, "tab.rename", json!({"tab": b1, "name": "server logs"}), "srm-rename-b1");
    let (b_tabs, _) = tabs(&s, &beta);
    assert_eq!(b_tabs, [(b1.clone(), "server logs".to_string())], "the tab shows its new name");
    let empty_tab =
        attempt(&s, "tab.rename", json!({"tab": b1, "name": ""}), "srm-rename-b1-empty");
    eprintln!("SRM-JOURNEY tab.rename empty -> {empty_tab}");

    // Move a workspace in the sidebar: alpha to the top, then gamma to the end.
    step(&s, "workspace.move", json!({"workspace": alpha, "index": 0}), "srm-move-alpha");
    assert_eq!(
        names(&workspaces(&s).0),
        ["alpha", "gamma", "beta renamed"],
        "alpha moved to the top"
    );
    step(&s, "workspace.move", json!({"workspace": gamma, "index": 2}), "srm-move-gamma");
    assert_eq!(
        names(&workspaces(&s).0),
        ["alpha", "beta renamed", "gamma"],
        "gamma moved to the end"
    );
    assert_eq!(
        workspaces(&s).1.as_deref(),
        Some(alpha.as_str()),
        "a move keeps focus where it was"
    );
    let past =
        attempt(&s, "workspace.move", json!({"workspace": gamma, "index": 99}), "srm-move-past");
    eprintln!("SRM-JOURNEY workspace.move past end -> {past}");
    let (after_past, _) = workspaces(&s);
    assert_eq!(after_past.len(), 3, "a move never adds or drops a workspace: {after_past:?}");

    // Move a tab within its strip: three to the front.
    let (alpha_pane, alpha_screen) = only_pane(&s, &alpha);
    step(
        &s,
        "tab.move",
        json!({"tab": a3, "destination_workspace": alpha, "destination_screen": alpha_screen,
               "destination_pane": alpha_pane, "index": 0}),
        "srm-tab-move-front",
    );
    let (order, focused) = tabs(&s, &alpha);
    assert_eq!(
        tab_ids(&order),
        [a3.as_str(), a1.as_str(), a2.as_str()],
        "three moved to the front"
    );
    assert_eq!(focused.as_deref(), Some(a3.as_str()), "the dragged tab stays focused");

    // Move a tab to another workspace: two goes to beta, after its tab.
    let (beta_pane, beta_screen) = only_pane(&s, &beta);
    step(
        &s,
        "tab.move",
        json!({"tab": a2, "destination_workspace": beta, "destination_screen": beta_screen,
               "destination_pane": beta_pane, "index": 1}),
        "srm-tab-move-beta",
    );
    assert_eq!(tab_ids(&tabs(&s, &alpha).0), [a3.as_str(), a1.as_str()], "two left alpha");
    let (b_order, _) = tabs(&s, &beta);
    assert_eq!(tab_ids(&b_order), [b1.as_str(), a2.as_str()], "two arrived in beta at the end");
    assert_eq!(b_order[1].1, "two", "a moved tab keeps its name");

    // Restore: what the person arranged is what the next owner serves.
    let before_ws = workspaces(&s);
    let before_tabs: Vec<_> = [&alpha, &beta, &gamma].iter().map(|w| tabs(&s, w)).collect();
    owner.stop();
    let started = Instant::now();
    let next = Owner::start(&dir, "srm-journey", &[NO_MAINTENANCE], READY_BOUND);
    eprintln!("SRM-JOURNEY relaunch ready ms={:.0}", started.elapsed().as_secs_f64() * 1000.0);
    let after_ws = workspaces(&s);
    assert_eq!(after_ws.0, before_ws.0, "same workspaces, names and order after a relaunch");
    assert_eq!(after_ws.1, before_ws.1, "the focused workspace is focused again");
    for (w, before) in [&alpha, &beta, &gamma].iter().zip(before_tabs) {
        let after = tabs(&s, w);
        assert_eq!(after.0, before.0, "{w}: same tabs, names and order after a relaunch");
        assert_eq!(after.1, before.1, "{w}: the focused tab is focused again");
    }
    next.stop();
}

/// DIAG (temporary): which step loses a workspace's tabs across a relaunch.
#[test]
fn diag_tab_moves_across_relaunch() {
    let dir = FaultDir::new("srm-diag");
    let mut owner = Owner::start(&dir, "srm-diag", &[NO_MAINTENANCE], READY_BOUND);
    let s = dir.socket();
    let (alpha, _a1) = terminal_workspace(&s, "alpha", "d-a");
    let (beta, _b1) = terminal_workspace(&s, "beta", "d-b");
    let a2 = step(&s, "tab.create_terminal", json!({"workspace": alpha, "name": "two"}), "d-a2")
        ["value"]["tab_id"].as_str().expect("tab_id").to_string();
    let a3 = step(&s, "tab.create_terminal", json!({"workspace": alpha, "name": "three"}), "d-a3")
        ["value"]["tab_id"]
        .as_str()
        .expect("tab_id")
        .to_string();
    fn relaunch<'a>(
        dir: &'a FaultDir,
        s: &Path,
        ws: &[&String],
        label: &str,
        owner: Owner<'a>,
    ) -> Owner<'a> {
        let before: Vec<_> = ws.iter().map(|w| tabs(s, w)).collect();
        owner.stop();
        let next = Owner::start(dir, "srm-diag", &[NO_MAINTENANCE], READY_BOUND);
        let after: Vec<_> = ws.iter().map(|w| tabs(s, w)).collect();
        eprintln!(
            "SRM-DIAG {label}: before={before:?}\nSRM-DIAG {label}: after={after:?}\nSRM-DIAG {label}: same={}",
            before == after
        );
        next
    }
    owner = relaunch(&dir, &s, &[&alpha, &beta], "created", owner);
    step(&s, "tab.focus", json!({"tab": a3}), "d-focus-a3");
    owner = relaunch(&dir, &s, &[&alpha, &beta], "focused", owner);
    let (alpha_pane, alpha_screen) = only_pane(&s, &alpha);
    step(
        &s,
        "tab.move",
        json!({"tab": a3, "destination_workspace": alpha, "destination_screen": alpha_screen,
        "destination_pane": alpha_pane, "index": 0}),
        "d-move-front",
    );
    owner = relaunch(&dir, &s, &[&alpha, &beta], "moved-within", owner);
    let (beta_pane, beta_screen) = only_pane(&s, &beta);
    step(
        &s,
        "tab.move",
        json!({"tab": a2, "destination_workspace": beta, "destination_screen": beta_screen,
        "destination_pane": beta_pane, "index": 1}),
        "d-move-beta",
    );
    owner = relaunch(&dir, &s, &[&alpha, &beta], "moved-across", owner);
    owner.stop();
}
