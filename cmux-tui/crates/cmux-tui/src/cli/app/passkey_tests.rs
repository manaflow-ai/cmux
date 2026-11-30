//! `cmux browser … passkey` (Leo, 2026-11-30: "ok i did passkey for you. but
//! oyu should be able to just request that"): an agent asks for the passkey
//! with a reason, and `--wait` waits for the person's click on the banner.

use serde_json::json;

use super::super::{AppCommand, parse, run};
use super::{args, fake_app, global_for};

#[test]
fn passkey_sends_the_reason_and_the_selector() {
    let command = parse(&args(&[
        "browser",
        "tab_a",
        "passkey",
        "e11",
        "--reason",
        "GitHub sudo",
        "--agent",
        "Chief",
    ]))
    .unwrap()
    .unwrap();
    let AppCommand::Call { method, params, .. } = command else { panic!("{command:?}") };
    assert_eq!(method, "browser.page.passkey");
    assert_eq!(params["selector"], "e11");
    assert_eq!(params["reason"], "GitHub sudo");
    assert_eq!(params["agent"], "Chief");
}

#[test]
fn passkey_status_reads_one_request() {
    let command = parse(&args(&["browser", "page", "passkey-status", "r1"])).unwrap().unwrap();
    let AppCommand::Call { method, params, .. } = command else { panic!("{command:?}") };
    assert_eq!(method, "browser.page.passkey_status");
    assert_eq!(params["request"], "r1");
}

#[test]
fn passkey_wait_polls_until_the_person_clicks() {
    let raised = json!({ "id": 1, "ok": true, "result": { "tab": "tab_a", "request": "r1", "status": "pending" } });
    let pending =
        json!({ "id": 2, "ok": true, "result": { "request": "r1", "status": "pending" } });
    let clicked =
        json!({ "id": 3, "ok": true, "result": { "request": "r1", "status": "triggered" } });
    let (socket, app) = fake_app(vec![raised, pending, clicked]);
    let command = parse(&args(&["browser", "tab_a", "passkey", "--wait", "--agent", "Chief"]))
        .unwrap()
        .unwrap();
    assert!(matches!(command, AppCommand::PasskeyWait { .. }), "{command:?}");
    assert_eq!(run(&global_for(&socket), command), 0);
    let connections = app.join().unwrap();
    let [first, second, third] = connections[0].as_slice() else { panic!("{connections:?}") };
    assert_eq!(first["method"], "browser.page.passkey");
    assert_eq!(first["params"]["tab"], "tab_a");
    assert!(first["params"].get("wait").is_none(), "the CLI waits, not the app");
    assert_eq!(second["method"], "browser.page.passkey_status");
    assert_eq!(second["params"]["request"], "r1");
    assert_eq!(third["method"], "browser.page.passkey_status");
}

#[test]
fn passkey_wait_fails_when_the_request_lapses() {
    let raised = json!({ "id": 1, "ok": true, "result": { "tab": "tab_a", "request": "r1", "status": "pending" } });
    let lapsed = json!({ "id": 2, "ok": true, "result": { "request": "r1", "status": "expired" } });
    let (socket, app) = fake_app(vec![raised, lapsed]);
    let command = parse(&args(&["browser", "tab_a", "passkey", "--wait"])).unwrap().unwrap();
    assert_eq!(run(&global_for(&socket), command), 1);
    app.join().unwrap();
}

#[test]
fn passkey_wait_on_right_runs_on_the_agents_own_tab() {
    let resolved = json!({ "id": 1, "ok": true, "result": { "tab": "tab_own", "created": false, "navigated": false } });
    let raised = json!({ "id": 2, "ok": true, "result": { "tab": "tab_own", "request": "r1", "status": "triggered" } });
    let (socket, app) = fake_app(vec![resolved, raised]);
    let command =
        parse(&args(&["browser", "right", "passkey", "e11", "--wait", "--agent", "Chief"]))
            .unwrap()
            .unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    let connections = app.join().unwrap();
    let [first, second] = connections[0].as_slice() else { panic!("{connections:?}") };
    assert_eq!(first["params"]["verb"], "browser.page.passkey");
    assert_eq!(second["method"], "browser.page.passkey");
    assert_eq!(second["params"]["tab"], "tab_own");
    assert_eq!(second["params"]["selector"], "e11");
}
