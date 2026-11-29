//! The waits' rules and the start's words (moved from the app's `CloudStartCoreTests`,
//! `CloudStartChatMachineTests` and the Swift `CloudWait`, `CloudStartRuns` and `CloudListFreshness`).

use super::*;
use serde_json::json;

#[test]
fn a_failure_that_showed_before_the_wait_ends_it_only_after_it_cleared() {
    // The last link's failure shows when the wait begins: not this connect's.
    assert_eq!(
        link_look(LinkLook { connected: false, failed: true, cleared: false }),
        (false, false)
    );
    // It clears: the connect is running.
    assert_eq!(
        link_look(LinkLook { connected: false, failed: false, cleared: false }),
        (false, true)
    );
    // It fails again: this connect's failure ends the wait.
    assert_eq!(link_look(LinkLook { connected: false, failed: true, cleared: true }), (true, true));
    assert!(link_look(LinkLook { connected: true, failed: true, cleared: false }).0);
}

#[test]
fn a_start_connects_an_ended_link_again_on_a_running_machine() {
    // Staging app-chat probe 2026-11-08 14:36Z: the new machine's updater restarted its services
    // 2 s after the create, the first connect's handshake ended, and nothing dialed again.
    let ended = RedialLook { ended: true, running: true, ..RedialLook::default() };
    assert_eq!(start_redial(ended), Redial::Connect);
    assert_eq!(start_redial(RedialLook { redials: START_REDIALS - 1, ..ended }), Redial::Connect);
    assert_eq!(
        start_redial(RedialLook { redials: START_REDIALS, ..ended }),
        Redial::Nothing,
        "a link refused every time stops after its redials"
    );
    // A link that is up or connecting, or a machine that does not run, is left alone.
    assert_eq!(start_redial(RedialLook { ended: false, ..ended }), Redial::Nothing);
    assert_eq!(start_redial(RedialLook { running: false, ..ended }), Redial::Nothing);
}

#[test]
fn a_start_resumes_a_paused_machine_once() {
    let paused = RedialLook { paused: true, ended: true, ..RedialLook::default() };
    assert_eq!(start_redial(paused), Redial::Resume);
    assert_eq!(start_redial(RedialLook { resumed: true, ..paused }), Redial::Nothing);
    let read: RedialLook =
        serde_json::from_value(json!({"ended": true, "running": true, "redials": 3})).unwrap();
    assert_eq!(start_redial(read), Redial::Connect);
    assert_eq!(serde_json::to_value(Redial::Connect).unwrap(), json!("connect"));
}

#[test]
fn a_new_link_is_a_changed_handshake() {
    assert!(relinked(Some("old"), Some("new"), false));
    assert!(!relinked(Some("old"), Some("old"), false));
    assert!(!relinked(Some("old"), None, false));
    assert!(relinked(None, Some("new"), false));
    assert!(!relinked(Some("old"), Some("refused"), false), "a refused handshake is no new link");
    assert!(relinked(Some("old"), Some("refused"), true), "for a copy any other link is one");
}

#[test]
fn only_a_closed_connection_or_a_gone_or_refused_socket_is_a_dropped_link() {
    assert!(link_dropped(&StartFailure::ConnectionClosed));
    assert!(link_dropped(&StartFailure::ConnectFailed { code: ENOENT }));
    assert!(link_dropped(&StartFailure::ConnectFailed { code: ECONNREFUSED }));
    assert!(!link_dropped(&StartFailure::ConnectFailed { code: 13 }));
    assert!(!link_dropped(&StartFailure::Other));
    let read: StartFailure =
        serde_json::from_value(json!({"kind": "connectFailed", "code": 2})).unwrap();
    assert!(link_dropped(&read));
}

#[test]
fn a_start_its_machines_acpmux_refused_as_restarting_is_a_dropped_link() {
    let refused =
        |reason: Option<&str>| StartFailure::Refused { reason: reason.map(str::to_owned) };
    assert!(link_dropped(&refused(Some(DAEMON_RESTARTING))));
    assert!(!link_dropped(&refused(Some("permission.denied"))), "a refusal with a cause stays one");
    assert!(!link_dropped(&refused(None)));
    let read: StartFailure =
        serde_json::from_value(json!({"kind": "refused", "reason": "daemon.restarting"})).unwrap();
    assert!(link_dropped(&read));
    let bare: StartFailure = serde_json::from_value(json!({"kind": "refused"})).unwrap();
    assert!(!link_dropped(&bare));
    assert!(!link_stale(&read), "the held link to the machine's daemon is fine");
}

#[test]
fn a_timeout_on_a_fresh_connections_first_request_is_a_dropped_link() {
    let timed_out = |what: &str| StartFailure::TimedOut { what: what.to_owned() };
    assert!(link_dropped(&timed_out("identify (no reply within 10.0 seconds)")));
    assert!(link_dropped(&timed_out("set-client-info (no reply within 10.0 seconds)")));
    assert!(
        !link_dropped(&timed_out("agent-session-start (no reply within 10.0 seconds)")),
        "the start itself may have run on the machine"
    );
    assert!(!link_dropped(&timed_out("identify-extra (no reply within 10.0 seconds)")));
    assert!(!link_dropped(&timed_out("")));
    let read: StartFailure = serde_json::from_value(
        json!({"kind": "timedOut", "what": "identify (no reply within 10.0 seconds)"}),
    )
    .unwrap();
    assert!(link_dropped(&read));
}

#[test]
fn only_a_first_request_timeout_says_the_held_link_is_stale() {
    let timed_out = |what: &str| StartFailure::TimedOut { what: what.to_owned() };
    assert!(link_stale(&timed_out("identify (no progress for 10.0 s)")));
    assert!(link_stale(&timed_out("set-client-info (no progress for 10.0 s)")));
    assert!(!link_stale(&timed_out("agent-session-start (no progress for 10.0 s)")));
    assert!(
        !link_stale(&StartFailure::ConnectionClosed),
        "a closed link ends and redials by itself"
    );
    assert!(!link_stale(&StartFailure::ConnectFailed { code: ENOENT }));
    assert!(!link_stale(&StartFailure::Other));
}

#[test]
fn only_the_machines_older_daemon_refusing_updates_it_first() {
    assert!(updates_before_copying_again(false, Some("machine_outdated"), Some("target")));
    assert!(updates_before_copying_again(false, Some("machine_outdated"), None));
    assert!(
        !updates_before_copying_again(false, Some("machine_outdated"), Some("source")),
        "this Mac's own daemon"
    );
    assert!(!updates_before_copying_again(true, Some("machine_outdated"), None));
    assert!(!updates_before_copying_again(false, Some("io"), None));
}

#[test]
fn a_kept_run_lasts_ten_minutes_and_at_most_thirty_two_are_kept() {
    assert!(run_reusable(600_000));
    assert!(!run_reusable(600_001));
    let kept: Vec<KeptRun> = (0..5).map(|id| KeptRun { id, age_ms: 1_000 * (5 - id) }).collect();
    assert_eq!(runs_to_drop(&kept, 3), [0, 1], "the oldest beyond the limit");
    let expired = [KeptRun { id: 9, age_ms: 700_000 }, KeptRun { id: 1, age_ms: 10 }];
    assert_eq!(runs_to_drop(&expired, 32), [9]);
    assert_eq!(DEADLINES.runs_kept, 32);
}

#[test]
fn a_list_answers_only_for_its_account_while_fresh() {
    let me = [Some("u".to_owned()), None];
    let team = [Some("u".to_owned()), Some("t".to_owned())];
    assert!(list_current(Some(10), Some(&me), &me, 30_000));
    assert!(!list_current(Some(30_000), Some(&me), &me, 30_000));
    assert!(!list_current(Some(10), Some(&team), &me, 30_000), "another team's list");
    assert!(!list_current(None, Some(&me), &me, 30_000));
    assert!(!list_current(Some(10), None, &me, 30_000));
}

/// A start that is not an agent chat's starts as the person's when the person asked for it or
/// lets agents start without asking (#35191).
#[test]
fn a_start_is_the_persons_when_they_asked_or_let_agents_start_without_asking() {
    assert!(starts_as_person(true, false));
    assert!(starts_as_person(true, true));
    assert!(starts_as_person(false, true));
    assert!(!starts_as_person(false, false));
}

/// Only a personal send on a non-production sign-in copies through the content-addressed store (#34604).
#[test]
fn only_a_personal_send_on_a_non_production_sign_in_copies_through_the_store() {
    let user = |team: Option<&str>| vec![Some("user".to_owned()), team.map(str::to_owned)];
    assert!(copies_through_store(&[], false));
    assert!(copies_through_store(&user(None), false));
    assert!(!copies_through_store(&user(None), true));
    assert!(!copies_through_store(&user(Some("team")), false));
    assert!(!copies_through_store(&user(Some("team")), true));
}

#[test]
fn a_start_command_word_is_one_shell_word() {
    assert_eq!(shell_quoted("dev-1"), "dev-1");
    assert_eq!(shell_quoted(""), "''");
    assert_eq!(shell_quoted("my dev"), "'my dev'");
    assert_eq!(shell_quoted("it's"), r"'it'\''s'");
    assert_eq!(shell_quoted("a;rm -rf ~"), "'a;rm -rf ~'");
    assert_eq!(shell_quoted("Renée"), "'Renée'");
}

#[test]
fn the_plan_request_carries_the_send_its_account_workspace_and_the_listed_machines() {
    let me = Some("user-leo".to_owned());
    let read = |facts: PlanFacts| serde_json::from_str::<Value>(&plan_request(&facts)).unwrap();
    let request = read(PlanFacts {
        key: "K".into(),
        account: vec![me.clone(), Some("team-a".into())],
        workspace: Some("ws-1".into()),
        user: me,
        stored: vec!["vm-new".into()],
        ..PlanFacts::default()
    });
    assert_eq!(
        request,
        json!({"key": "K", "account": "user-leo/team-a", "workspace": "ws-1", "user": "user-leo", "loaded": true,
        "machines": [], "stored": ["vm-new"], "credential_on_stdin": false})
    );
    let unsigned =
        read(PlanFacts { key: "K".into(), account: vec![None, None], ..PlanFacts::default() });
    assert!(unsigned.get("user").is_none() && unsigned.get("workspace").is_none());
    // Zero-setup hot start: the folder, the chosen environment and that the token is on stdin.
    let hot = read(PlanFacts {
        local: Some("/Users/me/src/paint".into()),
        environment: Some("env_1".into()),
        access: true,
        ..PlanFacts::default()
    });
    assert_eq!(
        (hot["local"].as_str(), hot["environment"].as_str(), hot["credential_on_stdin"].as_bool()),
        (Some("/Users/me/src/paint"), Some("env_1"), Some(true))
    );
    let warm = read(PlanFacts {
        reservation_key: Some("R".into()),
        platform: Some("https://p".into()),
        team: Some("team_1".into()),
        ensure_project: Some(false),
        machines: vec![json!({"id": "vm-a"})],
        ..PlanFacts::default()
    });
    assert_eq!(
        (
            warm["reservation_key"].as_str(),
            warm["platform"].as_str(),
            warm["team"].as_str(),
            warm["ensure_project"].as_bool()
        ),
        (Some("R"), Some("https://p"), Some("team_1"), Some(false))
    );
    assert_eq!(warm["machines"], json!([{"id": "vm-a"}]));
}

#[test]
fn an_attach_reads_again_only_a_record_no_fresh_answer_gave() {
    // A claimed spare: the claim's answer says running a few ms ago, so no list read.
    let claimed = RecordLook { running: true, answered_ago_ms: Some(5), ..RecordLook::default() };
    assert!(!rereads_record(claimed));
    assert!(!rereads_record(RecordLook { answered_ago_ms: Some(ANSWER_FRESH_MS - 1), ..claimed }));
    // Older than that, a list's record, or a record that does not read running: read again.
    assert!(rereads_record(RecordLook { answered_ago_ms: Some(ANSWER_FRESH_MS), ..claimed }));
    assert!(rereads_record(RecordLook { answered_ago_ms: None, ..claimed }));
    assert!(rereads_record(RecordLook { running: false, ..claimed }));
    // Connected, or paused (the attach resumes it): nothing to read.
    assert!(!rereads_record(RecordLook { connected: true, answered_ago_ms: None, ..claimed }));
    assert!(!rereads_record(RecordLook {
        paused: true,
        running: false,
        answered_ago_ms: None,
        ..claimed
    }));
    let read: RecordLook =
        serde_json::from_value(json!({"running": true, "answeredAgoMs": 40})).unwrap();
    assert!(!rereads_record(read));
    assert!(rereads_record(RecordLook::default()), "an empty look reads again, as before");
}

/// Cloud chat proof run 46245954782 (prod, 2026-11-29): a start sent 6 ms after the app's keyed
/// acpmux restart answered was refused `daemon.restarting`, and so was the one more try sent at
/// once. A restarting refusal now pauses, growing, before each try, and stops once spent.
#[test]
fn a_start_refused_as_restarting_pauses_growing_before_each_try_then_stops() {
    let restarting = StartFailure::Refused { reason: Some(DAEMON_RESTARTING.to_owned()) };
    let pauses: Vec<u64> =
        (0..).map_while(|attempt| restart_pause_ms(&restarting, attempt)).collect();
    assert_eq!(pauses, RESTART_PAUSES_MS);
    assert!(pauses.windows(2).all(|pair| pair[0] < pair[1]), "each pause is longer than the last");
    assert!(pauses[0] > 0, "the first try again is not sent at once");
    assert!(pauses.iter().sum::<u64>() < DEADLINES.relink_ms, "bounded inside the relink wait");
    let other = StartFailure::Refused { reason: Some("permission.denied".to_owned()) };
    assert_eq!(restart_pause_ms(&other, 0), None, "a refusal with a cause is not waited out");
    assert_eq!(
        restart_pause_ms(&StartFailure::ConnectionClosed, 0),
        None,
        "an EOF keeps its relink"
    );
}
