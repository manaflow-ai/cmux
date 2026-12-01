//! `HomeChiefConnectionsSection`'s rules, pinned to the Swift behaviour (`HomeChiefConnection.action`,
//! `isOffered`, `show(_:)`'s section and group visibility, the link's connect/disconnect choice).

use cmux_home_rules::call;
use serde_json::{Value, json};

fn view(rows: Value, failed: bool) -> Value {
    call("chief_settings.connectionsView", &json!({ "rows": rows, "failed": failed }))
        .expect("view")
}

fn row(provider: &str, state: Value, can_disconnect: bool, working: bool) -> Value {
    json!({ "provider": provider, "state": state, "canDisconnect": can_disconnect, "working": working })
}

fn kind(kind: &str) -> Value {
    json!({ "kind": kind })
}

#[test]
fn every_state_and_flag_picks_the_swift_action() {
    let cases = [
        (kind("signedOut"), false, Value::Null),
        (kind("unavailable"), true, Value::Null),
        (kind("notConnected"), false, json!("connect")),
        (kind("pending"), true, json!("connect")),
        (kind("needsReauth"), false, json!("reconnect")),
        (json!({ "kind": "connected", "account": "a@b.c" }), true, json!("disconnect")),
        (json!({ "kind": "connected", "account": "a@b.c" }), false, Value::Null),
    ];
    for (state, can, want) in cases {
        let v = view(json!([row("gmail", state.clone(), can, false)]), false);
        assert_eq!(v["rows"][0]["action"], want, "{state}");
        let v = view(json!([row("gmail", state.clone(), can, true)]), false);
        assert_eq!(v["rows"][0]["action"], Value::Null, "{state} working");
        assert_eq!(v["rows"][0]["actionTitle"], Value::Null);
    }
}

#[test]
fn words_follow_the_state_and_the_link() {
    let v = view(
        json!([
            row("gmail", json!({ "kind": "connected", "account": "me@x.io" }), true, false),
            row("google_calendar", kind("needsReauth"), false, false),
        ]),
        false,
    );
    assert_eq!(v["rows"][0]["title"], "Gmail");
    assert_eq!(v["rows"][0]["status"], "me@x.io");
    assert_eq!(v["rows"][0]["actionTitle"], "Disconnect");
    assert_eq!(v["rows"][0]["connect"], false);
    assert_eq!(v["rows"][1]["title"], "Google Calendar");
    assert_eq!(v["rows"][1]["status"], "Access ended");
    assert_eq!(v["rows"][1]["actionTitle"], "Connect Again");
    assert_eq!(v["rows"][1]["connect"], true);
    for (state, want) in [
        ("signedOut", "Sign in to cmux"),
        ("unavailable", "Not available"),
        ("notConnected", "Not connected"),
        ("pending", "Finish in your browser"),
    ] {
        let v = view(json!([row("gmail", kind(state), false, false)]), false);
        assert_eq!(v["rows"][0]["status"], want, "{state}");
    }
}

#[test]
fn the_apps_words_replace_the_english() {
    let reply = call(
        "chief_settings.connectionsView",
        &json!({ "rows": [row("gmail", kind("notConnected"), false, false)],
                 "strings": { "gmail": "Courrier", "notConnected": "Pas connecte", "connect": "Relier" } }),
    )
    .expect("view");
    assert_eq!(reply["rows"][0]["title"], "Courrier");
    assert_eq!(reply["rows"][0]["status"], "Pas connecte");
    assert_eq!(reply["rows"][0]["actionTitle"], "Relier");
}

#[test]
fn rows_and_section_hide_as_the_swift_show_does() {
    let out = || row("gmail", kind("signedOut"), false, false);
    let un = || row("google_calendar", kind("unavailable"), false, false);
    let on = || row("google_calendar", kind("notConnected"), false, false);

    let v = view(json!([out(), un()]), false);
    assert_eq!(
        (&v["rows"][0]["offered"], &v["rows"][1]["offered"]),
        (&json!(false), &json!(false))
    );
    assert_eq!(
        (&v["groupHidden"], &v["hidden"], &v["failureShown"]),
        (&json!(true), &json!(true), &json!(false))
    );

    let v = view(json!([out(), un()]), true);
    assert_eq!(
        (&v["groupHidden"], &v["hidden"], &v["failureShown"]),
        (&json!(true), &json!(false), &json!(true))
    );

    let v = view(json!([out(), on()]), false);
    assert_eq!((&v["groupHidden"], &v["hidden"]), (&json!(false), &json!(false)));
    assert_eq!(v["rows"][1]["offered"], true);

    let v = view(json!([]), false);
    assert_eq!((&v["groupHidden"], &v["hidden"]), (&json!(true), &json!(true)));
}
