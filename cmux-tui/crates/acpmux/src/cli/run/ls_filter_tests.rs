use super::*;
use serde_json::json;

#[test]
fn parses_single_and_multi_status_filters() {
    assert!(parse_status_filters(None).is_empty());
    assert_eq!(parse_status_filters(Some("running")), vec!["running"]);
    assert_eq!(
        parse_status_filters(Some(" Running , waiting , , idle ")),
        vec!["running", "waiting", "idle"]
    );
    assert_eq!(daemon_status_filter(&["running".into()]), Some("running"));
    assert_eq!(daemon_status_filter(&["waiting".into()]), None);
    assert_eq!(daemon_status_filter(&["stuck".into()]), None);
    assert_eq!(daemon_status_filter(&["running".into(), "idle".into()]), None);
    assert!(exclude_closed_for_statuses(&["running".into(), "waiting".into()]));
    assert!(!exclude_closed_for_statuses(&["running".into(), "closed".into()]));
    assert!(!exclude_closed_for_statuses(&[]));
}

#[test]
fn matches_multi_status_and_waiting_and_stuck() {
    let running = json!({"status": "running", "pendingPermissions": 0});
    let waiting = json!({"status": "idle", "pendingPermissions": 2});
    let stuck = json!({"status": "running", "state": "stuck", "pendingPermissions": 0});
    let closed = json!({"status": "closed", "pendingPermissions": 0});

    let rw = parse_status_filters(Some("running,waiting"));
    assert!(status_matches(&running, &rw));
    assert!(status_matches(&waiting, &rw));
    assert!(!status_matches(&closed, &rw));

    let st = parse_status_filters(Some("stuck"));
    assert!(status_matches(&stuck, &st));
    assert!(!status_matches(&running, &st));
}

#[test]
fn matches_cwd_case_insensitively() {
    let row = json!({"cwd": "/Users/cmux/Projects/Cmux-Infra"});
    assert!(cwd_matches(&row, None));
    assert!(cwd_matches(&row, Some("   ")));
    assert!(cwd_matches(&row, Some("cmux-infra")));
    assert!(cwd_matches(&row, Some("/users/cmux")));
    assert!(!cwd_matches(&row, Some("cmux-ci")));
    assert!(!cwd_matches(&json!({}), Some("cmux")));
}

#[test]
fn closed_and_waiting_summary_predicates_handle_multi_status() {
    let rc = parse_status_filters(Some("running,closed"));
    assert!(!exclude_closed_for_statuses(&rc));
    assert!(!only_closed_statuses(&rc));
    assert!(!only_waiting_statuses(&rc));

    let closed_only = parse_status_filters(Some("closed"));
    assert!(!exclude_closed_for_statuses(&closed_only));
    assert!(only_closed_statuses(&closed_only));
    assert!(!only_waiting_statuses(&closed_only));

    let rw = parse_status_filters(Some("running,waiting"));
    assert!(exclude_closed_for_statuses(&rw));
    assert!(!only_closed_statuses(&rw));
    assert!(!only_waiting_statuses(&rw));

    let wait_only = parse_status_filters(Some("waiting"));
    assert!(exclude_closed_for_statuses(&wait_only));
    assert!(!only_closed_statuses(&wait_only));
    assert!(only_waiting_statuses(&wait_only));
}

#[test]
fn quiet_session_key_emits_unambiguous_session_ids() {
    assert_eq!(quiet_session_key(&json!({"name": "review", "sessionId": "sid-1"})), "sid-1");
    assert_eq!(quiet_session_key(&json!({"name": "", "sessionId": "sid-2"})), "sid-2");
    assert_eq!(
        quiet_session_key(&json!({"name": "review", "sessionId": "sid-3", "peer": "host-a"})),
        "host-a/sid-3"
    );
    assert_eq!(
        quiet_session_key(
            &json!({"name": "review", "sessionId": "host-a/sid-4", "peer": "host-a"})
        ),
        "host-a/sid-4"
    );
    let rendered = render_quiet(&[
        json!({"name": "review", "sessionId": "sid-1"}),
        json!({"name": "review", "sessionId": "sid-2", "peer": "host-a"}),
    ]);
    assert_eq!(rendered, "sid-1\nhost-a/sid-2\n");
}
