//! Chief fast evals, deterministic group `replies` (plans/cmux-next/
//! agent-evals-DESIGN.md, "Chief fast evals"). Found by the first model
//! baseline (2026-10-26): a person's "thanks" that the Chief answered with a
//! tapback still sat in the reply ledger, so a `[no reply]` retry turn ran
//! 5 s later and posted words ("I liked your message."); and a turn that
//! called `stop` before it said anything paid a whole second turn (the
//! retry) to answer. Now a reaction answers the message it is on, and `stop`
//! or `sleep` with a seen person message still unanswered is refused inside
//! the turn, which then replies in the same turn.

use crate::common;

use std::sync::Arc;
use std::time::Duration;

use common::*;
use optchat_chief::subagents::{Spawner, SubagentSettings};
use optchat_chief::tools::{Orchestrator, SendCall, SleepCall};
use serde_json::json;

fn spawner(h: &Harness) -> Arc<Spawner> {
    Arc::new(Spawner::new(
        h.chat.clone(),
        h.agents.clone(),
        SubagentSettings {
            harness: "claude".into(),
            policy: "approve-all".into(),
            model: None,
            effort: None,
            preset: Some("optchat-sub-h0me".into()),
            cwd: h.dir.path().join("subagent"),
            prefix: "optchat-sub-h0me".into(),
            parent: optchat_chief::brain::PARENT.into(),
            claude_md: None,
        },
        h.tx.clone(),
        Arc::new(|_: &str| {}),
    ))
}

fn run<T: Send + 'static>(h: &mut Harness, f: impl FnOnce() -> T + Send + 'static) -> T {
    let worker = std::thread::spawn(f);
    while !worker.is_finished() {
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(10)) {
            h.brain.step(input);
        }
    }
    worker.join().unwrap()
}

/// Every turn says nothing (a turn that only reacts, or only stops).
fn silent() -> Script {
    Box::new(|_, _| {
        vec![
            json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
            json!({"dir": "mux", "kind": "turn_end", "msg": {}}),
        ]
    })
}

/// The first turn never ends on its own (held at the fake agent).
fn endless_first_turn() -> Script {
    let base = default_script();
    Box::new(move |turn, blocks| {
        let mut events = base(turn, blocks);
        if turn == 0 {
            events.pop();
        }
        events
    })
}

fn running(h: &mut Harness, text: &str) {
    h.agents.hold(true);
    h.connect();
    h.say("user_local", text);
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
}

fn line_of(h: &Harness, seq: u64) -> u64 {
    h.chat
        .logged_id(&format!("{CONV}#{seq}"))
        .expect("the message is in the log")
}

fn prompts(h: &Harness) -> usize {
    h.agents.inner.lock().unwrap().prompts.len()
}

#[test]
fn a_tapback_from_before_retry_cannot_dismiss_an_edited_question() {
    let mut h = Harness::new(silent());
    h.connect();
    let m = h.say("user_local", "thanks");
    h.settle_posts();
    let line = line_of(&h, 1);
    let sp = spawner(&h);
    run(&mut h, move || sp.react(line, "like")).unwrap();
    assert!(h.brain.awaiting_replies().is_empty());
    h.owner.lock().unwrap().messages[0].parts = vec![cmux_conversation::Part::Text {
        text: "What was the result?".into(),
        runs: None,
    }];
    h.agents.hold(true);
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(optchat_chief::brain::Input::Retry {
        reply,
        message: m.id,
    });
    assert_eq!(answer.try_recv().unwrap()["retried"], true);
    h.step_to_prompts(2);
    let sp = spawner(&h);
    let result = run(&mut h, move || sp.react(line, "like")).unwrap();
    assert!(result.starts_with("outcome: noop"), "{result}");
    assert_eq!(h.brain.awaiting_replies().len(), 1);
    let sp = spawner(&h);
    assert!(run(&mut h, move || sp.stop_turn()).is_err());
    h.agents.hold(false);
    h.settle_posts();
}

#[test]
fn a_tapback_awaiting_reconnect_cannot_race_a_watchdog_retry() {
    check_pending_reaction(false);
}

#[test]
fn a_tapback_refused_after_reconnect_releases_the_watchdog() {
    check_pending_reaction(true);
}

fn check_pending_reaction(refused: bool) {
    let mut h = Harness::new(silent());
    running(&mut h, "thanks");
    let line = line_of(&h, 1);
    h.owner.lock().unwrap().reaction_error =
        Some(optchat_chief::daemon::OpError::Transport("offline".into()));
    let sp = spawner(&h);
    let answer = run(&mut h, move || sp.react(line, "like")).unwrap();
    assert!(answer.starts_with("outcome: queued"), "{answer}");
    h.agents.hold(false);
    h.settle();
    let due = h.brain.awaiting_replies()[0].due_ms.unwrap();
    h.brain.fire_reply_checks_at(due + 1);
    assert_eq!(h.brain.awaiting_replies()[0].tries, 0);
    if refused {
        h.owner.lock().unwrap().reaction_error =
            Some(optchat_chief::daemon::OpError::Rejected("not_found".into()));
    }
    h.connect();
    h.settle_posts();
    if refused {
        let next = h.brain.awaiting_replies()[0].due_ms.unwrap();
        h.brain.fire_reply_checks_at(next + 1);
        h.settle_posts();
        assert_eq!(prompts(&h), 2);
        assert_eq!(h.brain.awaiting_replies()[0].tries, 1);
        return;
    }
    assert!(h.brain.awaiting_replies().is_empty());
    assert_eq!(prompts(&h), 1);
    assert!(h.owner.lock().unwrap().sends().is_empty());
}

#[test]
fn a_tapback_answers_the_message_it_is_on() {
    let mut h = Harness::new(silent());
    h.connect();
    h.say("user_local", "thanks");
    h.settle_posts();
    let line = line_of(&h, 1);
    let sp = spawner(&h);
    let answer = run(&mut h, move || sp.react(line, "like")).expect("react answers");
    assert!(answer.starts_with("outcome: done"), "{answer}");
    assert!(
        h.brain.awaiting_replies().is_empty(),
        "a tapback is the answer to an acknowledgement: {:?}",
        h.brain.awaiting_replies()
    );
    h.brain.fire_reply_checks_at(u64::MAX / 2);
    h.settle_posts();
    assert_eq!(prompts(&h), 1, "no [no reply] retry turn");
}

#[test]
fn stop_with_an_unanswered_person_message_is_refused_in_the_turn() {
    let mut h = Harness::new(endless_first_turn());
    running(&mut h, "start the work");
    let sp = spawner(&h);
    let refused = run(&mut h, move || sp.stop_turn());
    let why = refused.expect_err("stop before any reply is refused");
    assert!(why.contains("start the work"), "names the message: {why}");
    assert!(
        h.agents.inner.lock().unwrap().cancels.is_empty(),
        "the turn goes on"
    );
    // Said in words: now stop ends it.
    let sp = spawner(&h);
    run(&mut h, move || {
        sp.send(SendCall {
            text: Some("On it.".into()),
            ..SendCall::default()
        })
    })
    .expect("send answers");
    let sp = spawner(&h);
    let answer = run(&mut h, move || sp.stop_turn()).expect("stop answers");
    assert!(answer.starts_with("outcome: done"), "{answer}");
}

#[test]
fn stop_after_a_tapback_is_allowed() {
    let mut h = Harness::new(endless_first_turn());
    running(&mut h, "thanks!");
    let line = line_of(&h, 1);
    let sp = spawner(&h);
    run(&mut h, move || sp.react(line, "love")).expect("react answers");
    let sp = spawner(&h);
    let answer = run(&mut h, move || sp.stop_turn()).expect("stop answers");
    assert!(answer.starts_with("outcome: done"), "{answer}");
}

#[test]
fn sleep_with_an_unanswered_person_message_is_refused_in_the_turn() {
    let mut h = Harness::new(endless_first_turn());
    running(&mut h, "watch the nightly");
    let sp = spawner(&h);
    let refused = run(&mut h, move || {
        sp.sleep(SleepCall {
            seconds: 600,
            note: Some("check the nightly".into()),
            until: None,
        })
    });
    assert!(refused.is_err(), "{refused:?}");
    assert!(h.brain.pending_wakes().is_empty(), "no wake saved");
}

#[test]
fn upgrade_rechecks_old_ledger_before_a_stop_can_quote_a_report_as_the_owner() {
    let mut old = Harness::new(silent());
    old.connect();
    old.say("user_local", "[inbox] New messages from other agents in 1 thread.\n- 1 new in release from Basil: deploy (thread topic:release)");
    old.settle_posts();
    let mut state = old.brain.state().clone();
    state.inbox_origins_migrated = false;
    state.awaiting[0].sender_checked = false;
    state.awaiting[0].due_ms = Some(u64::MAX / 2);
    {
        let mut owner = old.owner.lock().unwrap();
        let row = &mut owner.messages[0];
        row.client_msg_id = "cli-1234567890abcdef1234567890abcdef".into();
    }
    let dir = tempfile::tempdir().unwrap();
    optchat_chief::state::StateFile::new(&dir.path().join("host.json"))
        .save(&state)
        .unwrap();
    let mut h = Harness::in_dir(dir, endless_first_turn(), old.owner.clone());
    running(&mut h, "check the weather");
    let sp = spawner(&h);
    let why =
        run(&mut h, move || sp.stop_turn()).expect_err("the real message still needs a reply");
    assert!(why.contains("check the weather"), "{why}");
    assert!(!why.contains("[inbox]"), "{why}");
}
