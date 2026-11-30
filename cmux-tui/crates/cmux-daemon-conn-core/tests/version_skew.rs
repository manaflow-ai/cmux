//! Version-skew detector (hq `docs/rfd/drafts/compat-rules-capabilities.md`):
//! an older peer's hello and a newer peer's hello both connect against this
//! build, and a capability one side lacks degrades the session (`Limited`)
//! instead of refusing it. Only a protocol outside the window refuses, and
//! then as a typed "update the daemon" or "update the app" verdict.

use cmux_daemon_conn_core::compat::{self, Level};
use cmux_daemon_conn_core::handshake::{
    self, PROTOCOL_MIN, PROTOCOL_VERSION, Verdict, page_relay_verdict, serves_machine_metadata,
    verdict,
};
use cmux_daemon_conn_core::identity::Identity;
use std::collections::BTreeSet;

fn hello(protocol: i64, min_protocol: Option<i64>, caps: &[&str]) -> Identity {
    let mut data = serde_json::json!({
        "app": handshake::DAEMON_APP,
        "version": "1.0.0",
        "protocol": protocol,
        "capabilities": caps,
        "session": "main",
        "generation": "g1",
    });
    if let Some(min) = min_protocol {
        data["min_protocol"] = min.into();
    }
    Identity::from_reply(&serde_json::json!({"id": 1, "ok": true, "data": data}).to_string())
        .expect("hello decodes")
}

fn names(list: &[&str]) -> Vec<String> {
    list.iter().map(|s| s.to_string()).collect()
}

const REQUIRED: &[&str] = &["origin-claim-v1"];
const OPTIONAL: &[&str] = &["origin-claim-v1", "page-router-v1", "machine-identity-v1"];

#[test]
fn older_daemon_with_fewer_capabilities_connects_limited() {
    // A daemon built before this app: oldest protocol in the window, no
    // `min_protocol` field, and none of the newer optional capabilities.
    let old = hello(PROTOCOL_MIN, None, &["origin-claim-v1"]);
    assert_eq!(verdict(&old, &names(REQUIRED)), Verdict::Accept);
    assert_eq!(page_relay_verdict(&old, Some("history")), Ok(None), "no page ids: degrade");
    assert!(!serves_machine_metadata(&old), "no metadata: degrade, not error");
    let compat = compat::of_identity(&old, &names(REQUIRED), &names(OPTIONAL), &BTreeSet::new());
    assert_eq!(compat.level, Level::Limited);
    assert_eq!(compat.missing_optional, names(&["page-router-v1", "machine-identity-v1"]));
}

#[test]
fn newer_daemon_with_more_capabilities_connects() {
    // A daemon built after this app: a newer protocol, still serving ours,
    // advertising capabilities this build has never heard of.
    let new = hello(
        PROTOCOL_VERSION + 1,
        Some(PROTOCOL_MIN),
        &["origin-claim-v1", "page-router-v1", "machine-identity-v1", "future-thing-v9"],
    );
    assert_eq!(verdict(&new, &names(REQUIRED)), Verdict::Accept);
    assert_eq!(page_relay_verdict(&new, Some("history")), Ok(Some("history".to_string())));
    assert!(serves_machine_metadata(&new));
    let compat = compat::of_identity(&new, &names(REQUIRED), &names(OPTIONAL), &BTreeSet::new());
    assert_eq!(compat.level, Level::Current);
}

#[test]
fn newer_daemon_missing_a_capability_degrades() {
    // Newer protocol is not a promise of every feature: capabilities decide.
    let new = hello(PROTOCOL_VERSION + 3, None, &["origin-claim-v1"]);
    assert_eq!(verdict(&new, &names(REQUIRED)), Verdict::Accept);
    let compat = compat::of_identity(&new, &names(REQUIRED), &names(OPTIONAL), &BTreeSet::new());
    assert_eq!(compat.level, Level::Limited);
}

#[test]
fn daemon_below_the_window_asks_for_a_daemon_update() {
    let ancient = hello(PROTOCOL_MIN - 1, None, &["origin-claim-v1"]);
    assert_eq!(verdict(&ancient, &names(REQUIRED)), Verdict::UnsupportedProtocol(PROTOCOL_MIN - 1));
    assert_eq!(
        page_relay_verdict(&ancient, None),
        Err(Verdict::UnsupportedProtocol(PROTOCOL_MIN - 1))
    );
}

#[test]
fn daemon_past_this_app_asks_for_an_app_update() {
    let future = hello(PROTOCOL_VERSION + 2, Some(PROTOCOL_VERSION + 1), &["origin-claim-v1"]);
    let want = Verdict::AppTooOld { min: PROTOCOL_VERSION + 1 };
    assert_eq!(verdict(&future, &names(REQUIRED)), want);
    assert_eq!(page_relay_verdict(&future, None), Err(want));
    assert!(!serves_machine_metadata(&future));
}

#[test]
fn a_hello_without_min_protocol_still_decodes() {
    // Older daemons never send `min_protocol`; the field is optional.
    assert_eq!(hello(PROTOCOL_VERSION, None, &[]).min_protocol, None);
}
