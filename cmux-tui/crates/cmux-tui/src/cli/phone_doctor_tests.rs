use acpmux::cli::host_join_doctor::{self as doctor, Print};
use acpmux::cli::host_steps::StepState;
use serde_json::json;

use super::*;

const NOW: u64 = 1_796_083_200_000; // 2026-12-01T00:00:00Z

fn phone(id: &str, name: &str) -> PairedPhone {
    PairedPhone { id: id.to_owned(), name: name.to_owned(), user_id: Some("u1".to_owned()) }
}

fn signed_in() -> Account {
    Account::SignedIn { who: Some("leo@example.com".to_owned()), user_id: Some("u1".to_owned()) }
}

fn facts(account: Account, host: Option<HostProcess>, lines: &[&str]) -> Facts {
    let mut log = HostLog::default();
    for line in lines {
        fold_line(&mut log, line);
    }
    Facts { account, allowed: Some(true), host, log, phones: vec![phone("p1", "iPhone (69)")] }
}

fn state(steps: &[JoinStep], step: &str) -> StepState {
    steps.iter().find(|s| s.step == step).map(|s| s.state).unwrap_or(StepState::Skip)
}

/// Leo's case, 2026-12-01: NIGHTLY signed out after an update, no cmux-mobile-host since. The
/// rows say so and the verdict is not "healthy" (it was, with only the acpmux rows).
#[test]
fn signed_out_app_is_red_with_the_sign_in_step() {
    let f = facts(
        Account::SignedOut,
        None,
        &[
            "2026-11-30T23:58:46.541866Z  INFO cmux_mobile_host::control: control input ended; exiting",
        ],
    );
    let steps = steps(&f, NOW);
    assert_eq!(state(&steps, "account"), StepState::Fail);
    assert_eq!(state(&steps, "phone host"), StepState::Fail);
    let account = steps.iter().find(|s| s.step == "account").unwrap();
    assert!(account.fix.as_deref().unwrap().contains("Sign in in the cmux app"), "{account:?}");
    let host = steps.iter().find(|s| s.step == "phone host").unwrap();
    assert!(host.detail.contains("starts once the app is signed in"), "{host:?}");
    assert!(host.detail.contains("exited 1m 13s ago"), "{host:?}");
    let (text, ok) = doctor::render("studio", "this machine", &steps, Print::Human);
    assert!(!ok);
    assert!(text.ends_with("studio (this machine): needs attention\n"), "{text}");
    assert!(!text.contains("token"), "{text}");
}

#[test]
fn online_host_and_a_linked_phone_are_healthy() {
    let f = facts(
        signed_in(),
        Some(HostProcess { pid: 4242, up_secs: Some(3 * 3600) }),
        &[
            "2026-11-30T21:00:00.000Z  INFO cmux_mobile_host: starting device_id=\"d\"",
            "2026-11-30T21:00:01.000Z  INFO cmux_mobile_host::host: signaling connected device_id=\"d\"",
            "2026-11-30T23:50:00.000Z  INFO cmux_mobile_host::host: link up session_id=\"s1\" kind=WireGuard path=Direct phone=\"p1\" video=false",
        ],
    );
    let steps = steps(&f, NOW);
    assert!(steps.iter().all(JoinStep::healthy), "{steps:?}");
    let host = steps.iter().find(|s| s.step == "phone host").unwrap();
    assert_eq!(host.detail, "cmux-mobile-host pid 4242 up 3h 0m, online");
    let phone = steps.iter().find(|s| s.step == "phone").unwrap();
    assert_eq!(phone.detail, "iPhone (69): linked now");
    assert_eq!(phone.data.as_ref().unwrap()["linked"], json!(true));
}

#[test]
fn a_host_that_lost_the_service_is_red_with_why() {
    let f = facts(
        signed_in(),
        Some(HostProcess { pid: 7, up_secs: Some(600) }),
        &[
            "2026-11-30T23:50:01.000Z  INFO cmux_mobile_host::host: signaling connected device_id=\"d\"",
            "2026-11-30T23:55:00.000Z  WARN cmux_mobile_host::host: signaling ended; reconnecting reason=\"signaling keepalive timed out\"",
        ],
    );
    let steps = steps(&f, NOW);
    let host = steps.iter().find(|s| s.step == "phone host").unwrap();
    assert_eq!(host.state, StepState::Fail, "{host:?}");
    assert!(
        host.detail.ends_with("not online with the cmux service: signaling keepalive timed out"),
        "{host:?}"
    );
    assert!(host.detail.contains("last problem 5m 0s ago"), "{host:?}");
}

#[test]
fn signed_in_with_no_host_says_how_to_restart_it() {
    let steps = steps(&facts(signed_in(), None, &[]), NOW);
    let host = steps.iter().find(|s| s.step == "phone host").unwrap();
    assert_eq!(host.state, StepState::Fail);
    assert!(host.fix.as_deref().unwrap().contains("Settings > Mobile"), "{host:?}");
}

#[test]
fn iphone_connections_off_skips_the_rest() {
    let mut f = facts(signed_in(), None, &[]);
    f.allowed = Some(false);
    let steps = steps(&f, NOW);
    assert_eq!(steps.len(), 2, "{steps:?}");
    assert_eq!(state(&steps, "iphone"), StepState::Skip);
    assert!(steps.iter().all(JoinStep::healthy));
}

#[test]
fn a_closed_app_is_red_only_with_a_paired_phone() {
    let mut f = facts(Account::NoApp, None, &[]);
    assert_eq!(state(&steps(&f, NOW), "account"), StepState::Fail);
    f.phones.clear();
    assert!(steps(&f, NOW).iter().all(JoinStep::healthy));
}

#[test]
fn link_down_and_exit_end_the_link_and_keep_last_seen() {
    let mut log = HostLog::default();
    for line in [
        "2026-11-30T19:24:03.939589Z  INFO cmux_mobile_host::host: link up session_id=\"a\" kind=WireGuard path=Direct phone=\"p1\" video=false",
        "2026-11-30T19:28:54.253140Z  INFO cmux_mobile_host::host: link down session_id=\"a\" reason=\"keepalive timed out\"",
    ] {
        fold_line(&mut log, line);
    }
    let link = &log.phones["p1"];
    assert!(!link.linked);
    assert_eq!(
        link.last_seen_ms,
        cmux_chat_index::time::parse_rfc3339_ms("2026-11-30T19:28:54.253140Z").map(|ms| ms as u64)
    );
    fold_line(
        &mut log,
        "2026-11-30T20:00:00.000Z  INFO cmux_mobile_host::services: channel opened service=\"auth\" channel=3 lane=Bulk own_stream=false peer=\"p1\"",
    );
    assert_eq!(
        log.phones["p1"].last_seen_ms,
        cmux_chat_index::time::parse_rfc3339_ms("2026-11-30T20:00:00.000Z").map(|ms| ms as u64)
    );
}

#[test]
fn auth_status_never_needs_a_token() {
    assert_eq!(account_of(&json!({"signed_in": false, "restoring": false})), Account::SignedOut);
    assert_eq!(account_of(&json!({"signed_in": false, "restoring": true})), Account::Restoring);
    assert_eq!(
        account_of(&json!({"signed_in": true, "email": "a@b.c", "user_id": "u1"})),
        Account::SignedIn { who: Some("a@b.c".to_owned()), user_id: Some("u1".to_owned()) }
    );
}

#[test]
fn paired_devices_give_ids_and_names_only() {
    let value = json!({"accounts": [{"userID": "u1", "denied": [], "devices": [
        {"id": "p1", "name": "iPhone (69)", "approvalKey": "k", "identityKey": "k2"}
    ]}]});
    assert_eq!(paired_of(&value), vec![phone("p1", "iPhone (69)")]);
}

/// A host whose start line is past the log's end read: its pid, no uptime, and every line counts.
#[test]
fn a_host_with_no_start_line_counts_every_line() {
    let f = facts(
        signed_in(),
        Some(HostProcess { pid: 9, up_secs: None }),
        &[
            "2026-11-30T20:00:00.000Z  INFO cmux_mobile_host::host: signaling connected device_id=\"d\"",
        ],
    );
    let host = steps(&f, NOW).into_iter().find(|s| s.step == "phone host").unwrap();
    assert_eq!(host.detail, "cmux-mobile-host pid 9, online");
    assert_eq!(host.state, StepState::Ok);
}

#[test]
fn starting_line_dates_the_run() {
    let mut log = HostLog::default();
    fold_line(
        &mut log,
        "2026-11-30T23:59:00.000Z  INFO cmux_mobile_host: starting device_id=\"d\"",
    );
    assert_eq!(log.started_ms.map(|at| (NOW - at) / 1000), Some(60));
}

#[test]
fn span_reads_short() {
    assert_eq!(span(12), "12s");
    assert_eq!(span(250), "4m 10s");
    assert_eq!(span(7500), "2h 5m");
    assert_eq!(span(3 * 86_400 + 4 * 3600), "3d 4h");
}
