use super::*;
use crate::moves::ledger::Shown;

fn retry_move() -> Option<Retry> {
    Some(Retry::Move { machine_id: "m1".to_owned() })
}

#[test]
fn every_phase_failure_names_step_and_own_words_and_offers_retry() {
    let cases = [
        ("gate", "agent_transfer.unavailable", "target", "this daemon has no acpmux"),
        ("connect", "source_unreachable", "source", "cannot connect to /tmp/mux.sock"),
        ("begin", "agent_transfer.busy", "source", "another move operation is running"),
        ("frozen_sync", "sync_failed", "target", "the folder's last changes: broken pipe"),
        ("receive", "target_unreachable", "target", "agent-transfer-receive: closed"),
        ("copy", "target_unreachable", "target", "agent-transfer-write: no answer in 45s"),
        ("finish", "move_unresolved", "target", "the finish was not answered (EOF)"),
        ("commit", "move_unresolved", "source", "the chat landed there but did not close here"),
    ];
    for (step, code, side, words) in cases {
        for direction in [Direction::Move, Direction::BringBack] {
            let verdict = classify(&Request {
                direction,
                stage: Stage::Agent,
                machine: "paint-dev".to_owned(),
                answer: Some(Answer {
                    ok: false,
                    error_code: Some(code.to_owned()),
                    error: Some(words.to_owned()),
                    side: Some(side.to_owned()),
                    failed_step: Some(step.to_owned()),
                    ..Answer::default()
                }),
                raw_error: None,
                retry_target: retry_move(),
                asked_first: false,
            });
            assert_eq!(verdict.step, step, "{direction:?} {step}");
            assert!(
                verdict.message.contains(&verdict.step_label),
                "{direction:?} {step}: message {:?} missing step label {:?}",
                verdict.message,
                verdict.step_label
            );
            assert!(
                verdict.message.contains(words),
                "{direction:?} {step}: message {:?} missing own words {:?}",
                verdict.message,
                words
            );
            assert!(
                verdict.retry.is_some(),
                "{direction:?} {step}: expected Retry for {code}, got None"
            );
            assert_eq!(verdict.retry_label.as_deref(), Some("Retry"));
        }
    }
}

#[test]
fn bring_back_restarting_and_generic_errors_offer_retry() {
    let restarting = classify(&Request {
        direction: Direction::BringBack,
        stage: Stage::Agent,
        machine: "paint-dev".to_owned(),
        answer: Some(Answer {
            ok: false,
            error_code: Some("agent_transfer.unavailable".to_owned()),
            error: Some("this daemon has no acpmux or host to move chats with".to_owned()),
            side: Some("source".to_owned()),
            failed_step: Some("begin".to_owned()),
            ..Answer::default()
        }),
        retry_target: retry_move(),
        ..Request::default()
    });
    assert_eq!(restarting.outcome, Outcome::Stayed);
    assert!(restarting.message.contains("paint-dev is restarting"), "{}", restarting.message);
    assert!(restarting.message.contains("freezing the chat"), "{}", restarting.message);
    assert!(
        restarting.message.contains("this daemon has no acpmux or host to move chats with"),
        "{}",
        restarting.message
    );
    assert_eq!(restarting.retry, retry_move());

    let timeout = classify(&Request {
        direction: Direction::BringBack,
        stage: Stage::Agent,
        machine: "paint-dev".to_owned(),
        answer: Some(Answer {
            ok: false,
            error_code: Some("agent_transfer.timeout".to_owned()),
            error: Some("acpmux did not answer in time".to_owned()),
            side: Some("source".to_owned()),
            failed_step: Some("copy".to_owned()),
            ..Answer::default()
        }),
        retry_target: retry_move(),
        ..Request::default()
    });
    assert_eq!(timeout.outcome, Outcome::Stayed);
    assert!(timeout.message.contains("transferring the chat"), "{}", timeout.message);
    assert!(timeout.message.contains("acpmux did not answer in time"), "{}", timeout.message);
    assert_eq!(timeout.retry, retry_move());
}

#[test]
fn crashed_process_with_no_answer_is_unresolved_and_retryable() {
    let verdict = classify(&Request {
        direction: Direction::Move,
        stage: Stage::Agent,
        machine: "paint-dev".to_owned(),
        answer: None,
        raw_error: Some("process terminated by SIGKILL".to_owned()),
        retry_target: retry_move(),
        ..Request::default()
    });
    assert_eq!(verdict.outcome, Outcome::Unresolved);
    assert_eq!(verdict.step, "agent");
    assert!(verdict.message.contains("moving the chat"), "{}", verdict.message);
    assert!(verdict.message.contains("process terminated by SIGKILL"), "{}", verdict.message);
    assert_eq!(verdict.retry, retry_move());
}

#[test]
fn outdated_machine_offers_update_and_permanent_refusals_omit_retry() {
    let outdated = classify(&Request {
        direction: Direction::Move,
        stage: Stage::Agent,
        machine: "paint-dev".to_owned(),
        answer: Some(Answer {
            ok: false,
            error_code: Some(OUTDATED_CODE.to_owned()),
            error: Some("the target daemon runs an older cmux-tui".to_owned()),
            side: Some("target".to_owned()),
            failed_step: Some("gate".to_owned()),
            ..Answer::default()
        }),
        retry_target: retry_move(),
        ..Request::default()
    });
    assert_eq!(outdated.retry, Some(Retry::Update { machine_id: "m1".to_owned() }));
    assert_eq!(outdated.retry_label.as_deref(), Some("Update Machine"));
    assert!(outdated.message.contains("checking machine compatibility"), "{}", outdated.message);

    for permanent_code in
        ["agent_session.team_vm_blocked", "agent_session.host_unverified", TOO_LARGE_CODE]
    {
        let refused = classify(&Request {
            direction: Direction::Move,
            stage: Stage::Agent,
            machine: "paint-dev".to_owned(),
            answer: Some(Answer {
                ok: false,
                error_code: Some(permanent_code.to_owned()),
                error: Some("refused by policy".to_owned()),
                failed_step: Some("receive".to_owned()),
                ..Answer::default()
            }),
            retry_target: retry_move(),
            ..Request::default()
        });
        assert_eq!(refused.outcome, Outcome::Stayed);
        assert_eq!(refused.retry, None, "{permanent_code} should not offer Retry");
        assert!(refused.message.contains("refused by policy"), "{}", refused.message);
    }
}

#[test]
fn tab_failure_marks_landed_and_keeps_show_retry() {
    let show = Retry::Show {
        shown: Shown {
            session: "s1".to_owned(),
            harness: None,
            machine_id: "m1".to_owned(),
            folder: "/work/app".to_owned(),
            name: None,
            key: "tr-1".to_owned(),
            host: None,
            moved_session: None,
        },
    };
    let verdict = classify(&Request {
        direction: Direction::Move,
        stage: Stage::Tab,
        machine: "paint-dev".to_owned(),
        raw_error: Some("daemon connection closed".to_owned()),
        retry_target: Some(show.clone()),
        ..Request::default()
    });
    assert_eq!(verdict.outcome, Outcome::LandedNeedsTab);
    assert_eq!(verdict.retry, Some(show));
    assert!(verdict.message.contains("opening the chat's tab"), "{}", verdict.message);
    assert!(verdict.message.contains("daemon connection closed"), "{}", verdict.message);
}

#[test]
fn cli_parse_reads_failed_step() {
    let output = crate::moves::cli::Output {
        stdout: r#"{"ok":false,"error":"agent-transfer-write: broken pipe","error_code":"target_unreachable","side":"target","failed_step":"copy"}"#.to_owned(),
        stderr: String::new(),
        status: 1,
    };
    let (answer, _) = crate::moves::cli::parse(&output);
    assert_eq!(answer.failed_step.as_deref(), Some("copy"));
    assert_eq!(answer.side.as_deref(), Some("target"));
}
