//! `cmux browser right <verb>` (user, 2026-10-20): every Chief, local or
//! cloud, drives the browser in the column right of the Home chat by one
//! name. The CLI asks the app which tab that is (`browser.page.right`, which
//! may open the agent's own tab there), then runs the verb on that tab.

use serde_json::json;

use super::super::{parse, run};
use super::{args, fake_app, global_for};

#[test]
fn a_verb_on_right_resolves_the_tab_then_runs_on_it() {
    let resolved = json!({ "id": 1, "ok": true, "result": { "tab": "tab_r1", "pane": "pane_r", "created": false, "navigated": false } });
    let clicked = json!({ "id": 2, "ok": true, "result": { "tab": "tab_r1", "value": true } });
    let (socket, app) = fake_app(vec![resolved, clicked]);
    let command =
        parse(&args(&["browser", "right", "click", "#go", "--agent", "Chief"])).unwrap().unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    let connections = app.join().unwrap();
    let [first, second] = connections[0].as_slice() else { panic!("{connections:?}") };
    assert_eq!(first["method"], "browser.page.right");
    assert_eq!(first["params"]["agent"], "Chief");
    assert!(first["params"].get("url").is_none(), "only navigate sends a URL");
    assert_eq!(second["method"], "browser.page.click");
    assert_eq!(second["params"]["tab"], "tab_r1");
    assert_eq!(second["params"]["selector"], "#go");
    assert_eq!(second["params"]["agent"], "Chief");
}

#[test]
fn navigate_on_right_sends_the_url_and_skips_a_second_load_of_a_new_tab() {
    let opened = json!({ "id": 1, "ok": true, "result": { "tab": "tab_new", "created": true, "navigated": true } });
    let loaded = json!({ "id": 2, "ok": true, "result": { "tab": "tab_new", "waited": true } });
    let (socket, app) = fake_app(vec![opened, loaded]);
    let command = parse(&args(&[
        "browser",
        "right",
        "navigate",
        "https://cmux.com",
        "--agent",
        "Cloud Chief",
    ]))
    .unwrap()
    .unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    let connections = app.join().unwrap();
    let [only, wait] = connections[0].as_slice() else { panic!("{connections:?}") };
    assert_eq!(only["method"], "browser.page.right");
    assert_eq!(only["params"]["url"], "https://cmux.com");
    assert_eq!(only["params"]["agent"], "Cloud Chief");
    // Then it waits for the new tab's page to load, not a second navigation.
    assert_eq!(wait["method"], "browser.page.wait");
    assert_eq!(wait["params"]["tab"], "tab_new");
    assert_eq!(wait["params"]["load_state"], "complete");
}

/// 2026-12-15: `browser right text h1` straight after `navigate` answered "Element not found: h1", because
/// the navigation returned before its page loaded. A page that does not load in time is reported in the
/// answer (`loaded: false`); the navigation itself ran, so the command still succeeds.
#[test]
fn navigate_on_right_reports_a_page_that_did_not_load_in_time() {
    let opened = json!({ "id": 1, "ok": true, "result": { "tab": "tab_new", "created": true, "navigated": true } });
    let slow = json!({ "id": 2, "ok": false, "error": { "code": "timeout", "message": "browser.page.wait did not finish" } });
    let (socket, app) = fake_app(vec![opened, slow]);
    let command =
        parse(&args(&["browser", "right", "navigate", "https://cmux.com", "--agent", "Chief"]))
            .unwrap()
            .unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    let connections = app.join().unwrap();
    let [_, wait] = connections[0].as_slice() else { panic!("{connections:?}") };
    assert_eq!(wait["method"], "browser.page.wait");
    assert!(super::super::navigate_load::note("tab_new").contains("cmux browser tab_new wait"));
}

#[test]
fn navigate_on_an_own_tab_loads_the_url_there() {
    let own = json!({ "id": 1, "ok": true, "result": { "tab": "tab_own", "created": false, "navigated": false } });
    let navigated = json!({ "id": 2, "ok": true, "result": { "tab": "tab_own" } });
    let loaded = json!({ "id": 3, "ok": true, "result": { "tab": "tab_own", "waited": true } });
    let (socket, app) = fake_app(vec![own, navigated, loaded]);
    let command = parse(&args(&[
        "browser",
        "right",
        "navigate",
        "https://cmux.com/docs",
        "--agent",
        "Chief",
    ]))
    .unwrap()
    .unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    let connections = app.join().unwrap();
    let [_, second, third] = connections[0].as_slice() else { panic!("{connections:?}") };
    assert_eq!(second["method"], "browser.page.navigate");
    assert_eq!(second["params"]["tab"], "tab_own");
    assert_eq!(second["params"]["url"], "https://cmux.com/docs");
    assert_eq!(third["method"], "browser.page.wait");
    assert_eq!(third["params"]["tab"], "tab_own");
    assert_eq!(third["params"]["load_state"], "complete");
}

#[test]
fn a_held_tab_is_reported_and_no_verb_runs() {
    let held = json!({ "id": 1, "ok": false, "error": { "code": "lease_held", "message": "Chief drives this tab", "data": { "holder": "Chief" } } });
    let (socket, app) = fake_app(vec![held]);
    let command = parse(&args(&["browser", "right", "click", "#go", "--agent", "Cloud Chief"]))
        .unwrap()
        .unwrap();
    assert_eq!(run(&global_for(&socket), command), 1);
    let connections = app.join().unwrap();
    assert_eq!(connections[0].len(), 1, "{connections:?}");
}

#[test]
fn release_gives_the_agents_tabs_back() {
    let released = json!({ "id": 1, "ok": true, "result": { "released": ["tab_r1"] } });
    let (socket, app) = fake_app(vec![released]);
    let command =
        parse(&args(&["browser", "right", "release", "--agent", "Chief"])).unwrap().unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    let connections = app.join().unwrap();
    let [only] = connections[0].as_slice() else { panic!("{connections:?}") };
    assert_eq!(only["method"], "browser.page.right");
    assert_eq!(only["params"]["agent"], "Chief");
    assert_eq!(only["params"]["release"], true);
}

/// The app lets only reads run on the person's shown tab, so the CLI names the
/// verb it will run (plans/cmux-next/agent-browser-passkey-DESIGN.md).
#[test]
fn right_names_the_verb_so_the_app_can_keep_writes_off_the_persons_tab() {
    let resolved = json!({ "id": 1, "ok": true, "result": { "tab": "tab_r1", "created": false, "navigated": false } });
    let snap = json!({ "id": 2, "ok": true, "result": { "tab": "tab_r1" } });
    let (socket, app) = fake_app(vec![resolved, snap]);
    let command =
        parse(&args(&["browser", "right", "snapshot", "--agent", "Chief"])).unwrap().unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    let connections = app.join().unwrap();
    let first = &connections[0][0];
    assert_eq!(first["params"]["verb"], "browser.page.snapshot");
    assert!(first["params"].get("take").is_none(), "no takeover unless asked");
}

#[test]
fn take_hands_the_persons_tab_over_only_when_given() {
    let resolved = json!({ "id": 1, "ok": true, "result": { "tab": "tab_user", "created": false, "navigated": false } });
    let clicked = json!({ "id": 2, "ok": true, "result": { "tab": "tab_user" } });
    let (socket, app) = fake_app(vec![resolved, clicked]);
    let command = parse(&args(&["browser", "right", "click", "#go", "--take", "--agent", "Chief"]))
        .unwrap()
        .unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    let connections = app.join().unwrap();
    let [first, second] = connections[0].as_slice() else { panic!("{connections:?}") };
    assert_eq!(first["params"]["verb"], "browser.page.click");
    assert_eq!(first["params"]["take"], true);
    assert_eq!(second["method"], "browser.page.click");
    assert!(second["params"].get("take").is_none());
}

#[test]
fn passkey_on_right_asks_the_app_to_hand_the_ceremony_to_the_person() {
    let resolved = json!({ "id": 1, "ok": true, "result": { "tab": "tab_own", "created": false, "navigated": false } });
    let asked = json!({ "id": 2, "ok": true, "result": { "tab": "tab_own", "request": "r1", "status": "pending" } });
    let (socket, app) = fake_app(vec![resolved, asked]);
    let command =
        parse(&args(&["browser", "right", "passkey", "e11", "--agent", "Chief"])).unwrap().unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    let connections = app.join().unwrap();
    let [first, second] = connections[0].as_slice() else { panic!("{connections:?}") };
    assert_eq!(first["params"]["verb"], "browser.page.passkey");
    assert_eq!(second["method"], "browser.page.passkey");
    assert_eq!(second["params"]["selector"], "e11");
    assert_eq!(second["params"]["tab"], "tab_own");
    assert_eq!(second["params"]["agent"], "Chief");
}

// `passkey --reason/--wait` and `passkey-status` (Leo, 2026-11-30: "ok i did passkey for you. but oyu should be
// able to just request that"): the agent asks, then waits for the person's click on the banner.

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
    let super::super::AppCommand::Call { method, params, .. } = command else {
        panic!("{command:?}")
    };
    assert_eq!(method, "browser.page.passkey");
    assert_eq!(params["selector"], "e11");
    assert_eq!(params["reason"], "GitHub sudo");
    assert_eq!(params["agent"], "Chief");
}

#[test]
fn passkey_status_reads_one_request() {
    let command = parse(&args(&["browser", "page", "passkey-status", "r1"])).unwrap().unwrap();
    let super::super::AppCommand::Call { method, params, .. } = command else {
        panic!("{command:?}")
    };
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
    assert!(matches!(command, super::super::AppCommand::PasskeyWait { .. }), "{command:?}");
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

/// Leo (2026-11-30): `passkey` works with no selector; the app then finds the page's passkey control.
#[test]
fn passkey_with_no_selector_sends_none_so_the_app_finds_the_control() {
    let resolved = json!({ "id": 1, "ok": true, "result": { "tab": "tab_own", "created": false, "navigated": false } });
    let asked =
        json!({ "id": 2, "ok": true, "result": { "tab": "tab_own", "status": "triggered" } });
    let (socket, app) = fake_app(vec![resolved, asked]);
    let command =
        parse(&args(&["browser", "right", "passkey", "--agent", "Chief"])).unwrap().unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    let connections = app.join().unwrap();
    let [_, second] = connections[0].as_slice() else { panic!("{connections:?}") };
    assert_eq!(second["method"], "browser.page.passkey");
    assert!(second["params"].get("selector").is_none(), "{second}");
    assert_eq!(second["params"]["agent"], "Chief");
}

/// Leo 2026-12-10: "randomly, a white new tab in our built in browwser sometimes opens". `right new-tab URL` with
/// no tab of the agent's asked the app for a tab with no URL (a blank New Tab page), then opened a second one.
/// It sends its URL as `navigate` does, and the tab the app opened at that URL is the answer.
#[test]
fn new_tab_on_right_sends_its_url_and_opens_one_tab() {
    let opened = json!({ "id": 1, "ok": true, "result": { "tab": "tab_new", "created": true, "navigated": true } });
    let loaded = json!({ "id": 2, "ok": true, "result": { "tab": "tab_new", "waited": true } });
    let (socket, app) = fake_app(vec![opened, loaded]);
    let command =
        parse(&args(&["browser", "right", "new-tab", "https://cmux.com", "--agent", "Chief"]))
            .unwrap()
            .unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    let connections = app.join().unwrap();
    let [only, wait] = connections[0].as_slice() else { panic!("{connections:?}") };
    assert_eq!(only["method"], "browser.page.right");
    assert_eq!(only["params"]["url"], "https://cmux.com");
    assert_eq!(wait["method"], "browser.page.wait");
}

/// With no URL, `right new-tab` sends none: the app opens no blank tab for it.
#[test]
fn new_tab_on_right_without_a_url_sends_no_url() {
    let refused = json!({ "id": 1, "ok": false, "error": { "code": "no_tab", "message": "No tab of yours to run this on" } });
    let (socket, app) = fake_app(vec![refused]);
    let command =
        parse(&args(&["browser", "right", "new-tab", "--agent", "Chief"])).unwrap().unwrap();
    assert_ne!(run(&global_for(&socket), command), 0);
    let connections = app.join().unwrap();
    let [only] = connections[0].as_slice() else { panic!("{connections:?}") };
    assert_eq!(only["method"], "browser.page.right");
    assert!(only["params"].get("url").is_none());
}
