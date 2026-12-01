//! Lifecycle journey: workspaces, tabs and closes come back after a relaunch and after a crash
//! (lifecycle-flows-audit part 5, Leo 2026-11-30: "there's prob a lot more lifecycle flows we need
//! to audit and just have down pat for everybody").
//!
//! One person's session, walked as the app drives it: three workspaces, extra terminal tabs in
//! one, a rename, one tab closed and one workspace closed. Then the owner goes away twice, once
//! as a relaunch does it (`server stop` keeps the terminals) and once as a crash does it
//! (SIGKILL), and each time the next owner must serve the same session: the same workspaces in
//! the same order with the same names, the same tabs in each, and nothing closed coming back.
//!
//! `cargo test -p cmux-tui --test it -- restore_journey:: --nocapture` prints `RESTORE-JOURNEY`
//! lines with the time each owner took to be ready.

#![cfg(unix)]

use crate::fault_support;

use std::time::Duration;

use fault_support::{FaultDir, NO_MAINTENANCE, Owner, v2};
use serde_json::{Value, json};

const READY_BOUND: Duration = Duration::from_secs(45);

/// The rows of a list reply: the array itself, or the first array under `value`, `tabs` or
/// `workspaces` (the list operations answer in one of those shapes).
fn rows(reply: &Value) -> Vec<Value> {
    let candidates = [
        reply,
        &reply["value"],
        &reply["tabs"],
        &reply["workspaces"],
        &reply["value"]["tabs"],
        &reply["value"]["workspaces"],
    ];
    candidates.iter().find_map(|value| value.as_array().cloned()).unwrap_or_default()
}

/// What a person sees of the session: each workspace's id and name with its tab ids, in order.
fn shape(dir: &FaultDir) -> Vec<(String, String, Vec<String>)> {
    let listed = v2(&dir.socket(), "workspace.list", json!({}), &format!("rj-ws-{}", nonce()));
    rows(&listed)
        .iter()
        .filter_map(|workspace| {
            let id = workspace["id"].as_str()?.to_string();
            let name = workspace["name"].as_str().unwrap_or_default().to_string();
            Some((id, name))
        })
        .map(|(id, name)| {
            let tabs = v2(
                &dir.socket(),
                "tab.list",
                json!({"workspace": id}),
                &format!("rj-tabs-{}", nonce()),
            );
            let tabs = rows(&tabs)
                .iter()
                .map(|tab| tab["id"].as_str().unwrap_or_default().to_string())
                .collect();
            (id, name, tabs)
        })
        .collect()
}

fn nonce() -> u128 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
}

fn create(dir: &FaultDir, name: &str) -> String {
    let created = v2(
        &dir.socket(),
        "workspace.create",
        json!({"name": name, "initial_content": "terminal"}),
        &format!("rj-create-{name}"),
    );
    let id = created["value"]["workspace_id"].as_str().unwrap_or_default().to_string();
    assert!(!id.is_empty(), "workspace.create {name}: {created}");
    id
}

fn ours(
    shape: &[(String, String, Vec<String>)],
    ids: &[&str],
) -> Vec<(String, String, Vec<String>)> {
    shape.iter().filter(|(id, ..)| ids.contains(&id.as_str())).cloned().collect()
}

/// The journey: build a session, relaunch, crash, and read the same session back each time.
#[test]
fn workspaces_tabs_and_closes_survive_a_relaunch_and_a_crash() {
    let dir = FaultDir::new("restore-journey");
    let session = "restore-journey";
    let owner = Owner::start(&dir, session, &[NO_MAINTENANCE], READY_BOUND);

    // Build it as the app does.
    let alpha = create(&dir, "alpha");
    let beta = create(&dir, "beta");
    let gamma = create(&dir, "gamma");
    for n in 0..2 {
        v2(
            &dir.socket(),
            "tab.create_terminal",
            json!({"workspace": alpha, "name": format!("alpha {n}")}),
            &format!("rj-tab-{n}"),
        );
    }
    v2(
        &dir.socket(),
        "workspace.rename",
        json!({"workspace": beta, "name": "beta renamed"}),
        "rj-rename",
    );
    let before_close = ours(&shape(&dir), &[&alpha]);
    assert_eq!(before_close.len(), 1, "alpha {alpha} is not listed: {:?}", shape(&dir));
    let alpha_tabs = before_close[0].2.clone();
    assert_eq!(
        alpha_tabs.len(),
        3,
        "alpha should hold its first tab and two more: {before_close:?}"
    );
    v2(&dir.socket(), "tab.close", json!({"tab": alpha_tabs[1]}), "rj-tab-close");
    v2(&dir.socket(), "workspace.close", json!({"workspace": gamma}), "rj-close");

    let ids = [alpha.as_str(), beta.as_str(), gamma.as_str()];
    let expected = ours(&shape(&dir), &ids);
    // The list's own order (not creation order) is what a relaunch must keep; it is checked below.
    let mut names: Vec<&str> = expected.iter().map(|(_, name, _)| name.as_str()).collect();
    names.sort_unstable();
    assert_eq!(names, ["alpha", "beta renamed"], "{expected:?}");
    let alpha_now = &ours(&expected, &[&alpha])[0].2;
    assert_eq!(alpha_now.len(), 2, "one alpha tab was closed: {expected:?}");
    assert!(!alpha_now.contains(&alpha_tabs[1]), "{expected:?}");

    // A relaunch: the owner stops as an update or a quit stops it, terminals kept.
    let _ = dir.server(session, "stop", &[]);
    drop(owner);
    let owner = Owner::spawn(&dir, session, &[NO_MAINTENANCE]);
    let mut owner = owner;
    let ready = owner.wait_ready(READY_BOUND);
    eprintln!("RESTORE-JOURNEY relaunch ready_ms={:.0}", ready.as_secs_f64() * 1000.0);
    let after_relaunch = ours(&shape(&dir), &ids);
    assert_eq!(after_relaunch, expected, "the session changed across a relaunch");

    // A crash: SIGKILL, no goodbye.
    owner.kill9();
    let mut owner = Owner::spawn(&dir, session, &[NO_MAINTENANCE]);
    let ready = owner.wait_ready(READY_BOUND);
    eprintln!("RESTORE-JOURNEY crash ready_ms={:.0}", ready.as_secs_f64() * 1000.0);
    let after_crash = ours(&shape(&dir), &ids);
    assert_eq!(after_crash, expected, "the session changed across a crash");

    owner.stop();
    assert!(dir.recovered(session).is_empty(), "{:?}", dir.recovered(session));
}
