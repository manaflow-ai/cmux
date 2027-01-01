//! A turn cancelled at a point the next turn can go on from keeps its Claude
//! Code session (`Settings::keep_turn_session`): the Chief's own `stop` after
//! its reply, and a person's newer message that cannot reach the turn.
//!
//! Nearly every live Chief turn ends with its own `stop` or `sleep`, and
//! until 2026-11-19 every cancel ended the session: 8 of ~1,400 turns kept
//! one (Lawrence's Chief, Nov 12-19). Each turn then started a new Claude
//! Code and wrote its whole input (55-80k tokens) to the cache again, which
//! is most of its first request's 3-4 s before the first token. A person who
//! writes during a turn lost the turn's work too: the next turn started over
//! from the view instead of going on with the message, as Claude Code does
//! when a person interrupts and writes again.

use crate::common;

use std::sync::{Arc, Mutex};
use std::time::Duration;

use cmux_conversation::{Op, Part};
use common::*;
use optchat_chief::brain::{Input, Settings};
use optchat_chief::subagents::{Spawner, SubagentSettings};
use optchat_chief::tools::{Orchestrator, SendCall};
use optchat_core::Kind;
use serde_json::Value;

fn fill(chat: &optchat_host::OptChat, n: usize) {
    for i in 0..n {
        chat.append(
            Kind::Note,
            &format!("note {i:04}: the build cache for project {i} lives in /srv/cache/{i}"),
        )
        .unwrap();
    }
    assert!(chat.wait_idle(None, Some(WAIT)));
}

fn texts(blocks: &[Value]) -> Vec<String> {
    blocks
        .iter()
        .map(|b| b["text"].as_str().unwrap_or_default().to_owned())
        .collect()
}

fn harness(script: Script) -> Harness {
    let dir = tempfile::tempdir().unwrap();
    let s = Settings {
        keep_turn_session: true,
        ..settings(dir.path())
    };
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    let h = Harness::configured(dir, script, owner, s, Arc::new(|_: &str| {}));
    h.agents.inner.lock().unwrap().system_prompts = true;
    fill(&h.chat, 120);
    h
}

fn logged(h: &Harness, kind: &str, text: &str) -> Vec<u64> {
    h.log()
        .iter()
        .enumerate()
        .filter(|(_, (k, t))| k == kind && t == text)
        .map(|(i, _)| i as u64)
        .collect()
}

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

/// Runs `f` on its own thread while the brain takes its inputs.
fn run<T: Send + 'static>(h: &mut Harness, f: impl FnOnce() -> T + Send + 'static) -> T {
    let worker = std::thread::spawn(f);
    while !worker.is_finished() {
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(10)) {
            h.brain.step(input);
        }
    }
    worker.join().unwrap()
}

/// The default script, except that turn 0 never ends by itself.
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

/// Turn 0 sits in a long tool call (no result, no turn end yet).
fn long_tool_script() -> Script {
    let rest = default_script();
    Box::new(move |turn, blocks| {
        if turn > 0 {
            return rest(turn, blocks);
        }
        vec![
            serde_json::json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
            update(
                "tool_call",
                serde_json::json!({"toolCallId": "t0", "title": "Bash", "rawInput": {"command": "sleep 600"}, "_meta": {"claude": {"tool": "Bash"}}}),
            ),
        ]
    })
}

/// Turn 0 thinks with no tool call running (no output, no turn end yet): a
/// steer left unread past the deadline cuts it, as no call can be killed.
fn long_think_script() -> Script {
    let rest = default_script();
    Box::new(move |turn, blocks| {
        if turn > 0 {
            return rest(turn, blocks);
        }
        vec![serde_json::json!({"dir": "mux", "kind": "turn_started", "msg": {}})]
    })
}

/// A turn runs for `text`, held at the fake agent, and the brain knows its
/// session.
fn running(h: &mut Harness, text: &str) {
    h.agents.hold(true);
    h.connect();
    h.say("user_local", text);
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h
        .brain
        .state()
        .turn
        .as_ref()
        .and_then(|t| t.session_id.as_ref())
        .is_none()
    {
        assert!(std::time::Instant::now() < deadline, "no turn session");
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
            h.brain.step(input);
        }
    }
}

fn tick(h: &mut Harness) {
    if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
        h.brain.step(input);
    }
    if h.brain
        .next_timer()
        .is_some_and(|at| at <= std::time::Instant::now())
    {
        h.brain.on_timer();
    }
}

/// Releases the held agent once the stop's cancel reached it. Released
/// before, the held prompt could answer `end_turn` ahead of the cancel, and
/// the turn ended by itself with no cancel (4 of 400 loaded runs of
/// a_turn_the_chief_stops_itself_keeps_its_session_for_the_next_turn,
/// cmux-ci fleet job 6f17958018e3fd4e29aad67d, 2026-12-14).
fn release_after_cancel(h: &mut Harness) {
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h.agents.inner.lock().unwrap().cancels.is_empty() {
        assert!(
            std::time::Instant::now() < deadline,
            "the stop sent no cancel"
        );
        tick(h);
    }
    h.agents.hold(false);
}

fn until_prompts(h: &mut Harness, n: usize) {
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h.agents.inner.lock().unwrap().prompts.len() < n {
        assert!(std::time::Instant::now() < deadline, "no prompt {n}");
        tick(h);
    }
}

fn assert_run_end(h: &Harness, want: &str) {
    let owner = h.owner.lock().unwrap();
    let states: Vec<_> = owner
        .runs
        .iter()
        .filter_map(|r| r["status"].as_str())
        .filter(|s| matches!(*s, "done" | "failed" | "cancelled"))
        .collect();
    assert_eq!(states, [want], "{:?}", owner.runs);
}

#[test]
fn a_like_followed_by_a_tool_stop_completes_the_run() {
    let mut h = harness(endless_first_turn());
    running(&mut h, "thanks");
    let line = logged(&h, "user", "thanks")[0];
    let sp = spawner(&h);
    run(&mut h, move || sp.react(line, "like")).unwrap();
    let sp = spawner(&h);
    run(&mut h, move || sp.stop_turn()).unwrap();
    release_after_cancel(&mut h);
    h.settle_posts();
    assert_run_end(&h, "done");
    assert!(h.brain.awaiting_replies().is_empty());
    let owner = h.owner.lock().unwrap();
    assert_eq!(
        owner
            .ops
            .iter()
            .filter(|(_, op)| matches!(op, Op::ReactionAdd { .. }))
            .count(),
        1
    );
    assert!(owner.sends().is_empty());
}

#[test]
fn a_failed_like_does_not_let_a_tool_stop_discard_the_question() {
    let mut h = harness(endless_first_turn());
    running(&mut h, "thanks");
    let line = logged(&h, "user", "thanks")[0];
    h.owner.lock().unwrap().reaction_error =
        Some(optchat_chief::daemon::OpError::Rejected("not_found".into()));
    let sp = spawner(&h);
    let rejected = run(&mut h, move || sp.react(line, "like")).unwrap_err();
    assert!(rejected.contains("not accepted"), "{rejected}");
    let sp = spawner(&h);
    let refused = run(&mut h, move || sp.stop_turn()).unwrap_err();
    assert!(refused.contains("no reply"), "{refused}");
    assert!(h.agents.inner.lock().unwrap().cancels.is_empty());
    let (reply, _) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    release_after_cancel(&mut h);
    h.settle_posts();
    assert_run_end(&h, "cancelled");
}

#[test]
fn a_disconnected_like_completes_only_after_the_same_op_is_accepted() {
    let mut h = harness(endless_first_turn());
    running(&mut h, "thanks");
    let line = logged(&h, "user", "thanks")[0];
    h.owner.lock().unwrap().reaction_error =
        Some(optchat_chief::daemon::OpError::Transport("offline".into()));
    let sp = spawner(&h);
    let queued = run(&mut h, move || sp.react(line, "like")).unwrap();
    assert!(queued.starts_with("outcome: queued"), "{queued}");
    assert_eq!(h.brain.awaiting_replies().len(), 1);
    let sp = spawner(&h);
    let refusal = run(&mut h, move || sp.stop_turn()).unwrap_err();
    assert!(refusal.contains("no reply"), "{refusal}");
    h.connect();
    assert!(h.brain.awaiting_replies().is_empty());
    let sp = spawner(&h);
    let noop = run(&mut h, move || sp.react(line, "like")).unwrap();
    assert!(noop.starts_with("outcome: noop"), "{noop}");
    let sp = spawner(&h);
    run(&mut h, move || sp.stop_turn()).unwrap();
    release_after_cancel(&mut h);
    h.settle_posts();
    assert_run_end(&h, "done");
    let owner = h.owner.lock().unwrap();
    let attempts: Vec<_> = owner
        .ops
        .iter()
        .filter(|(_, op)| matches!(op, Op::ReactionAdd { .. }))
        .map(|(key, _)| key)
        .collect();
    assert_eq!(attempts.len(), 2);
    assert_eq!(attempts[0], attempts[1]);
    assert!(owner.sends().is_empty());
}

#[test]
fn a_tool_stop_already_reported_to_the_brain_still_yields_to_the_owners_stop() {
    owner_stop_in_mailbox(true);
}

#[test]
fn a_tool_stop_waiting_for_its_turn_end_still_yields_to_the_owners_stop() {
    owner_stop_in_mailbox(false);
}

fn worker_tool_completion() -> (Harness, Input) {
    let mut h = harness(endless_first_turn());
    h.agents.inner.lock().unwrap().steering = false;
    running(&mut h, "thanks");
    let line = logged(&h, "user", "thanks")[0];
    let sp = spawner(&h);
    run(&mut h, move || sp.react(line, "like")).unwrap();
    // Keep the mailbox intact until we see the worker's last run update.
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(Input::StopTurn { reply });
    let outcome = answer.try_recv().unwrap().unwrap();
    assert!(outcome.starts_with("outcome: done"), "{outcome}");
    h.agents.wait_cancels(1);
    h.agents.hold(false);
    loop {
        let input = h.rx.recv_timeout(WAIT).unwrap();
        if matches!(&input,Input::Run(u) if u.run.get("status").and_then(Value::as_str).is_some_and(|s|matches!(s,"done"|"cancelled")))
        {
            return (h, input);
        }
        h.brain.step(input);
    }
}

#[test]
fn a_tool_stop_followed_by_a_refused_steer_is_superseded() {
    let (mut h, input) = worker_tool_completion();
    h.brain.step(input);
    h.say("user_local", "wait, wrong repo");
    h.settle_posts();
    let owner = h.owner.lock().unwrap();
    let states: Vec<_> = owner
        .runs
        .iter()
        .filter_map(|r| r["status"].as_str())
        .filter(|s| matches!(*s, "done" | "failed" | "cancelled"))
        .collect();
    assert_eq!(states, ["cancelled", "done"], "{:?}", owner.runs);
    let agent = h.agents.inner.lock().unwrap();
    assert_eq!(agent.prompts.len(), 2);
    assert_eq!(agent.prompt_sessions, ["s1", "s1"]);
}

fn owner_stop_in_mailbox(stop_first: bool) {
    let (mut h, input) = worker_tool_completion();
    let (reply, answer) = std::sync::mpsc::channel();
    let stop = Input::Stop { reply };
    // Either order is possible, especially if TurnEnded is
    // waiting for a steering receipt.
    let queue = if stop_first {
        [stop, input]
    } else {
        [input, stop]
    };
    for event in queue {
        h.brain.step(event);
    }
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    h.settle_posts();
    assert_run_end(&h, "cancelled");
    assert!(h.brain.state().kept_session.is_none());
}

#[test]
fn a_tool_stop_cannot_settle_a_carry_announced_before_the_first_turn_end() {
    let mut h = harness(endless_first_turn());
    running(&mut h, "thanks");
    let line = logged(&h, "user", "thanks")[0];
    let sp = spawner(&h);
    run(&mut h, move || sp.react(line, "like")).unwrap();
    h.agents.inner.lock().unwrap().ignore_cancels = 1;
    let (reply, result) = std::sync::mpsc::channel();
    h.brain.step(Input::StopTurn { reply });
    result.try_recv().unwrap().unwrap();
    h.agents.wait_cancels(1);
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.events_error = Some("offline before turn_end".into());
        inner.answer = Some(serde_json::json!({
            "stopReason":"cancelled",
            "_meta":{"claude":{"carried":{"seq":7,"promptIds":["p2"]}}}
        }));
    }
    h.agents.hold(false);
    loop {
        let input = h.rx.recv_timeout(WAIT).unwrap();
        if let Input::TurnEnded { outcome, .. } = &input {
            assert!(outcome.kept.is_none(), "kept an unsettled continuation");
            h.brain.step(input);
            break;
        }
        h.brain.step(input);
    }
    let owner = h.owner.lock().unwrap();
    assert_ne!(owner.runs.last().unwrap()["status"], "done");
}

#[test]
fn a_tool_stop_forced_in_the_journal_cannot_complete_a_recovered_run() {
    replay_tool_stop(Some(true), false, false, false);
}

#[test]
fn a_tool_stop_without_a_readable_journal_is_not_a_confirmed_completion() {
    replay_tool_stop(Some(true), true, false, false);
}

#[test]
fn a_tool_stop_request_alone_is_not_a_confirmed_completion() {
    replay_tool_stop(None, false, false, false);
}

#[test]
fn a_tool_stop_with_a_confirmed_ordinary_cancel_can_resume() {
    replay_tool_stop(Some(false), false, false, true);
}

#[test]
fn a_tool_stop_cannot_take_another_prompts_result_for_confirmation() {
    replay_tool_stop(Some(false), false, true, false);
}

fn replay_tool_stop(forced: Option<bool>, unreadable: bool, other: bool, confirmed: bool) {
    let mut h = harness(endless_first_turn());
    running(&mut h, "thanks");
    let line = logged(&h, "user", "thanks")[0];
    let sp = spawner(&h);
    run(&mut h, move || sp.react(line, "like")).unwrap();
    h.agents.inner.lock().unwrap().ignore_cancels = 1;
    let sp = spawner(&h);
    run(&mut h, move || sp.stop_turn()).unwrap();
    h.agents.wait_cancels(1);
    let prompt = if other {
        "someone-else".to_owned()
    } else {
        h.agents.inner.lock().unwrap().prompt_ids[0].clone()
    };
    let mut journal = vec![serde_json::json!({"dir":"mux","kind":"turn_stop_requested","msg":{}})];
    if let Some(forced) = forced {
        journal.extend([
            serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"cancelled"}}),
            serde_json::json!({"dir":"mux","kind":"turn_result","msg":{"status":"cancelled","stopReason":"cancelled","cancelForced":forced,"promptId":prompt}}),
        ]);
    }
    h.agents.append_events("s1", journal);
    if unreadable {
        h.agents.inner.lock().unwrap().events_error = Some("journal offline".into());
    }
    h.agents.inner.lock().unwrap().answer = Some(
        serde_json::json!({"stopReason":"cancelled","_meta":{"acpmux":{"duplicate":true,"status":"cancelled"}}}),
    );
    h.agents.hold(false);
    h.settle_posts();
    assert_run_end(&h, if confirmed { "done" } else { "cancelled" });
    assert_eq!(h.brain.state().kept_session.is_some(), confirmed);
}

#[test]
fn a_turn_the_chief_stops_itself_keeps_its_session_for_the_next_turn() {
    let mut h = harness(endless_first_turn());
    running(&mut h, "one");
    let sp = spawner(&h);
    run(&mut h, move || {
        sp.send(SendCall {
            text: Some("On it.".into()),
            ..SendCall::default()
        })
    })
    .expect("send answers");
    let sp = spawner(&h);
    run(&mut h, move || sp.stop_turn()).expect("stop answers");
    release_after_cancel(&mut h);
    h.settle_posts();
    assert_run_end(&h, "done");
    assert!(
        !h.agents.inner.lock().unwrap().cancels.is_empty(),
        "the stop cancelled the session"
    );
    h.say("user_local", "two");
    h.settle();
    let two = logged(&h, "user", "two")[0];
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.specs.len(), 1, "one session for both turns");
    assert_eq!(inner.prompt_sessions, vec!["s1", "s1"]);
    assert!(!inner.ended.contains(&"s1".to_owned()), "the session stays");
    let tb = texts(inner.prompts.last().unwrap());
    assert!(
        tb.iter().all(|t| !t.contains("<chat>")),
        "no view again: {tb:?}"
    );
    assert_eq!(tb[0], format!("{two}+1|user: two\n"));
}

#[test]
fn a_person_message_that_cannot_reach_the_turn_goes_on_in_the_same_session() {
    let mut h = harness(long_tool_script());
    // acpmux refuses the steer: the turn is cut for the message once its
    // running tool call ends (never mid-call, issue 74440).
    h.agents.inner.lock().unwrap().steering = false;
    running(&mut h, "fix the sidebar");
    h.say("user_local", "wait, wrong repo");
    h.agents.push_events(
        "s1",
        vec![update(
            "tool_call_update",
            serde_json::json!({"toolCallId": "t0", "status": "completed", "content": [{"type": "content", "content": {"type": "text", "text": "done"}}]}),
        )],
    );
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h.agents.inner.lock().unwrap().cancels.is_empty() {
        assert!(std::time::Instant::now() < deadline, "no cancel");
        tick(&mut h);
    }
    h.agents.hold(false);
    until_prompts(&mut h, 2);
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(
        inner.prompt_sessions,
        vec!["s1", "s1"],
        "the message goes into the session that holds the work so far"
    );
    assert!(!inner.ended.contains(&"s1".to_owned()), "the session stays");
    let tb = texts(&inner.prompts[1]);
    assert!(
        tb.iter().all(|t| !t.contains("<chat>")),
        "only the new message, no view again: {tb:?}"
    );
    assert!(tb.iter().any(|t| t.contains("wait, wrong repo")), "{tb:?}");
}

/// The posted texts that contain `needle`.
fn posted(h: &Harness, needle: &str) -> usize {
    h.owner
        .lock()
        .unwrap()
        .ops
        .iter()
        .filter(|(_, op)| match op {
            Op::MessageSend { parts, .. } => parts
                .iter()
                .any(|p| matches!(p, Part::Text { text, .. } if text.contains(needle))),
            _ => false,
        })
        .count()
}

#[test]
fn the_next_turn_in_a_kept_session_posts_its_reply_once() {
    let mut h = harness(endless_first_turn());
    running(&mut h, "one");
    let sp = spawner(&h);
    run(&mut h, move || {
        sp.send(SendCall {
            text: Some("On it.".into()),
            ..SendCall::default()
        })
    })
    .expect("send answers");
    let sp = spawner(&h);
    run(&mut h, move || sp.stop_turn()).expect("stop answers");
    release_after_cancel(&mut h);
    h.settle_posts();
    h.say("user_local", "two");
    h.settle_posts();
    assert_eq!(
        h.agents.inner.lock().unwrap().prompt_sessions,
        vec!["s1", "s1"]
    );
    assert_eq!(posted(&h, "answer 1"), 1, "the second turn's reply, once");
    assert_eq!(posted(&h, "On it."), 1, "the first turn's line, once");
}

#[test]
fn the_owners_stop_after_the_chiefs_own_stop_still_ends_the_session() {
    let mut h = harness(endless_first_turn());
    running(&mut h, "one");
    let sp = spawner(&h);
    run(&mut h, move || {
        sp.send(SendCall {
            text: Some("On it.".into()),
            ..SendCall::default()
        })
    })
    .expect("send answers");
    // The harness does not end the turn at the first cancel (the runner sends
    // it again each second), so the owner's Stop lands while the turn runs.
    h.agents.inner.lock().unwrap().ignore_cancels = 1;
    let sp = spawner(&h);
    run(&mut h, move || sp.stop_turn()).expect("stop answers");
    // The owner presses Stop before the turn has ended.
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    assert_eq!(
        answer.try_recv().expect("chief.stop answers at once")["stopped"],
        true,
        "the turn still ran when the owner stopped it"
    );
    // The turn answers once the runner's second cancel reaches it (it ends
    // cancelled). Letting go of the hold before that would let it answer
    // clean, a turn the stop never reached.
    let deadline = std::time::Instant::now() + WAIT;
    while h.agents.inner.lock().unwrap().answered_turns == 0 {
        assert!(std::time::Instant::now() < deadline, "no cancel reached s1");
        if let Ok(input) = h.rx.recv_timeout(std::time::Duration::from_millis(20)) {
            h.brain.step(input);
        }
    }
    h.agents.hold(false);
    h.settle_posts();
    assert_run_end(&h, "cancelled");
    h.say("user_local", "two");
    h.settle();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.specs.len(), 2, "a new session after the owner's Stop");
    assert!(
        inner.ended.contains(&"s1".to_owned()),
        "the stopped session ended"
    );
}

#[test]
fn a_message_left_unread_in_the_session_ends_it() {
    let mut h = harness(long_think_script());
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.steering = true;
        // Claude Code is in a long think: the steer waits unread in it.
        inner.steer_at_end = true;
    }
    h.brain.set_steer_deadline(Some(Duration::from_millis(20)));
    running(&mut h, "fix the sidebar");
    h.say("user_local", "stop, do the composer first");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h.agents.inner.lock().unwrap().cancels.is_empty() {
        assert!(std::time::Instant::now() < deadline, "no cancel");
        tick(&mut h);
    }
    h.agents.hold(false);
    until_prompts(&mut h, 2);
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(
        inner.prompt_sessions,
        vec!["s1", "s2"],
        "the session that may still hold the message is not prompted again"
    );
    assert!(inner.ended.contains(&"s1".to_owned()));
}

#[test]
fn an_unread_message_taken_back_from_the_session_goes_on_in_it() {
    let mut h = harness(long_think_script());
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.steering = true;
        // Claude Code is in a long think: the steer waits unread in it,
        // and Claude Code drops it when asked (cancel_async_message).
        inner.steer_at_end = true;
        inner.withdraws = true;
    }
    h.brain.set_steer_deadline(Some(Duration::from_millis(20)));
    running(&mut h, "fix the sidebar");
    h.say("user_local", "stop, do the composer first");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h.agents.inner.lock().unwrap().cancels.is_empty() {
        assert!(std::time::Instant::now() < deadline, "no cancel");
        tick(&mut h);
    }
    h.agents.hold(false);
    until_prompts(&mut h, 2);
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.withdrawn.len(), 1, "the unread steer was asked back");
    assert!(
        inner.withdrawn[0].1.starts_with("optchat-steer:"),
        "{:?}",
        inner.withdrawn
    );
    assert_eq!(
        inner.prompt_sessions,
        vec!["s1", "s1"],
        "the message goes into the session that holds the work so far"
    );
    let tb = texts(&inner.prompts[1]);
    assert!(
        tb.iter().any(|t| t.contains("stop, do the composer first")),
        "{tb:?}"
    );
    assert!(tb.iter().all(|t| !t.contains("<chat>")), "{tb:?}");
}

#[test]
fn a_turn_claude_code_ran_on_its_own_between_turns_never_joins_the_next_reply() {
    let mut h = harness(default_script());
    h.connect();
    h.say("user_local", "one");
    h.settle_posts();
    // Between the two Chief turns, a background task of the kept session
    // ended and Claude Code answered it in a turn of its own.
    h.agents.append_events(
        "s1",
        vec![
            serde_json::json!({"dir": "mux", "kind": "background_turn", "msg": {"state": "started", "id": "b1", "trigger": "task_notification"}}),
            update(
                "agent_message_chunk",
                serde_json::json!({"content": {"type": "text", "text": "The background build finished."}}),
            ),
            serde_json::json!({"dir": "in", "kind": "claude.result", "msg": {"type": "result", "subtype": "success", "result": "The background build finished."}}),
            serde_json::json!({"dir": "mux", "kind": "background_turn", "msg": {"state": "ended", "id": "b1", "trigger": "task_notification", "quiet": false, "reason": "result"}}),
        ],
    );
    h.say("user_local", "two");
    h.settle_posts();
    assert_eq!(
        h.agents.inner.lock().unwrap().prompt_sessions,
        vec!["s1", "s1"]
    );
    assert_eq!(posted(&h, "answer 1"), 1, "the second turn's reply");
    assert_eq!(
        posted(&h, "The background build finished."),
        0,
        "a turn Claude Code ran on its own is not the next turn's reply"
    );
}

/// Issue 74440: between two Chief turns, acpmux prompted the kept turn
/// session with an agent's report (a `cmux agents chat` child reports to the
/// session that started it), and Claude Code answered it there in a turn of
/// its own, with no `background_turn` bracket. The next turn folded those
/// events as its own: it posted that stale answer as its reply to an
/// unrelated message and ended on the stale `turn_end`.
#[test]
fn an_agent_report_answered_between_turns_is_logged_and_never_the_next_reply() {
    let mut h = harness(default_script());
    h.connect();
    h.say("user_local", "one");
    h.settle_posts();
    h.agents.append_events(
        "s1",
        vec![
            serde_json::json!({"dir": "mux", "kind": "user_message", "msg": {"text": "From another agent (74419: Agent browser own workspace, claude-sr2), not the person:\nThe fix is committed and pushing."}}),
            serde_json::json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
            update(
                "agent_message_chunk",
                serde_json::json!({"content": {"type": "text", "text": "I didn't send you anything about this one."}}),
            ),
            serde_json::json!({"dir": "mux", "kind": "turn_end", "msg": {"stopReason": "end_turn"}}),
        ],
    );
    h.say("user_local", "the Cloud models fail to load");
    h.settle_posts();
    assert_eq!(
        h.agents.inner.lock().unwrap().prompt_sessions,
        vec!["s1", "s1"],
        "the kept session still serves the next turn"
    );
    assert_eq!(posted(&h, "answer 1"), 1, "the second turn's own reply");
    assert_eq!(
        posted(&h, "I didn't send you anything"),
        0,
        "what the session said outside a turn is never posted"
    );
    let log = h.log();
    assert!(
        log.iter()
            .all(|(k, t)| !(k == "talk" && t.contains("I didn't send you anything"))),
        "never logged as the Chief's words: {log:?}"
    );
    assert!(
        log.iter().any(|(k, t)| k == "note"
            && t.contains("[between turns]")
            && t.contains("From another agent (74419")),
        "the report is in the log: {log:?}"
    );
    assert!(
        log.iter().any(|(k, t)| k == "note"
            && t.contains("not posted")
            && t.contains("I didn't send you anything")),
        "its unposted answer is in the log: {log:?}"
    );
}

#[test]
fn a_message_during_a_long_tool_call_moves_the_call_to_the_background_and_the_turn_goes_on() {
    let mut h = harness(long_tool_script());
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.steering = true;
        // Claude Code is in a long tool call and reads the steer only when
        // the step ends; Ctrl-B ends it.
        inner.steer_at_end = true;
        inner.backgrounds = true;
    }
    h.brain.set_steer_deadline(Some(Duration::from_millis(20)));
    running(&mut h, "run the long build");
    h.say("user_local", "while that runs: what is 5 plus 6?");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h.agents.inner.lock().unwrap().backgrounded.is_empty() {
        assert!(std::time::Instant::now() < deadline, "no background move");
        tick(&mut h);
    }
    // The message is read (logged) and nothing cuts the turn.
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !h
        .log()
        .iter()
        .any(|(k, t)| k == "user" && t.contains("5 plus 6"))
    {
        assert!(
            std::time::Instant::now() < deadline,
            "the message was never read"
        );
        tick(&mut h);
    }
    for _ in 0..20 {
        tick(&mut h);
    }
    let inner = h.agents.inner.lock().unwrap();
    assert!(
        inner.cancels.is_empty(),
        "the turn was not cut: {:?}",
        inner.cancels
    );
    assert!(inner.withdrawn.is_empty(), "nothing was taken back");
    assert_eq!(inner.prompts.len(), 1, "no second turn");
}

#[test]
fn a_background_task_claude_code_answers_on_its_own_after_the_turn_posts_its_reply_once() {
    let mut h = harness(default_script());
    h.connect();
    h.say(
        "user_local",
        "start the build in the background and tell me when it ends",
    );
    h.settle_posts();
    // The turn ended with its session kept; then the build ended and Claude
    // Code answered it in a turn of its own.
    h.agents.append_events(
        "s1",
        vec![
            serde_json::json!({"dir": "mux", "kind": "background_turn", "msg": {"state": "started", "id": "b1", "trigger": "task_notification"}}),
            update(
                "agent_message_chunk",
                serde_json::json!({"content": {"type": "text", "text": "The build finished: 0 errors."}}),
            ),
            serde_json::json!({"dir": "mux", "kind": "background_turn", "msg": {"state": "ended", "id": "b1", "trigger": "task_notification", "quiet": false, "reason": "result"}}),
        ],
    );
    let ended = || {
        Input::from(optchat_chief::acpmux::AgentEvent::BackgroundTurn {
            session_id: "s1".into(),
            state: "ended".into(),
        })
    };
    h.brain.step(ended());
    // acpmux may say it twice (a reconnect): one post.
    h.brain.step(ended());
    h.settle_posts();
    assert_eq!(
        posted(&h, "The build finished: 0 errors."),
        1,
        "the background report reaches the person once"
    );
    // The next turn does not post it again.
    h.say("user_local", "thanks");
    h.settle_posts();
    assert_eq!(posted(&h, "The build finished: 0 errors."), 1);
    assert_eq!(
        h.agents.inner.lock().unwrap().prompt_sessions,
        vec!["s1", "s1"]
    );
}

/// `stop` while Claude Code runs a turn of its own in the kept session (a
/// background task ended): it was a noop ("no turn is running") and the
/// model wrote on (a summary, `NO_REPLY`), about 5 s each time (Leo's Chief,
/// Dec 7-13: 6 times). Now it ends that turn: the session is cancelled once
/// no tool call runs, and nothing the turn said is posted.
#[test]
fn stop_in_a_turn_claude_code_runs_on_its_own_ends_that_turn() {
    let mut h = harness(default_script());
    h.connect();
    h.say(
        "user_local",
        "start the build in the background and tell me when it ends",
    );
    h.settle_posts();
    h.agents.append_events(
        "s1",
        vec![
            serde_json::json!({"dir": "mux", "kind": "background_turn", "msg": {"state": "started", "id": "b1", "trigger": "task_notification"}}),
            update(
                "agent_message_chunk",
                serde_json::json!({"content": {"type": "text", "text": "Summary of the build so far."}}),
            ),
        ],
    );
    h.brain.step(Input::from(
        optchat_chief::acpmux::AgentEvent::BackgroundTurn {
            session_id: "s1".into(),
            state: "started".into(),
        },
    ));
    let (tx, rx) = std::sync::mpsc::channel();
    h.brain.step(Input::StopTurn { reply: tx });
    let answer = rx.recv_timeout(WAIT).unwrap().unwrap();
    assert!(answer.starts_with("outcome: done"), "{answer}");
    h.agents.wait_cancels(1);
    {
        let mut inner = h.agents.inner.lock().unwrap();
        assert_eq!(inner.cancels, vec!["s1"], "the session's own turn is cut");
        // The fake's cancel answers its next prompt; acpmux's cuts only
        // the turn that runs.
        inner.answer = None;
    }
    h.agents.append_events(
        "s1",
        vec![
            serde_json::json!({"dir": "mux", "kind": "background_turn", "msg": {"state": "ended", "id": "b1", "trigger": "task_notification", "quiet": false, "reason": "cancelled"}}),
        ],
    );
    h.brain.step(Input::from(
        optchat_chief::acpmux::AgentEvent::BackgroundTurn {
            session_id: "s1".into(),
            state: "ended".into(),
        },
    ));
    h.settle_posts();
    assert_eq!(
        posted(&h, "Summary of the build so far."),
        0,
        "a stopped turn posts nothing"
    );
    // The session is still kept for the next turn.
    h.say("user_local", "thanks");
    h.settle_posts();
    assert_eq!(
        h.agents.inner.lock().unwrap().prompt_sessions,
        vec!["s1", "s1"]
    );
}

#[test]
fn a_session_with_moved_work_outlives_its_turn_until_the_work_reports() {
    moved_work_outlives_its_turn(false);
}

/// acpmux answers the move after the turn it moved has ended (a loaded host:
/// the answer thread runs late, or Claude Code read the steer and finished
/// first). The runner decided at once and ended the session, killing the
/// moved work and its report: 1 of 192 loaded runs of the test above failed
/// so (cmux-ci fleet job c83af13da9008dc2c1cb75b6, 2026-12-14). The answer is
/// held until the agent answered the turn, not slept on: a 400 ms sleep let a
/// slow turn end after the answer, and the run tested the early case instead.
#[test]
fn moved_work_survives_a_move_answer_that_comes_after_the_turn_ends() {
    moved_work_outlives_its_turn(true);
}

fn moved_work_outlives_its_turn(answer_late: bool) {
    // keep_turn_session off: the session would end with the turn.
    let dir = tempfile::tempdir().unwrap();
    let s = settings(dir.path());
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    let mut h = Harness::configured(dir, long_tool_script(), owner, s, Arc::new(|_: &str| {}));
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.system_prompts = true;
        inner.steering = true;
        inner.steer_at_end = true;
        inner.backgrounds = true;
        inner.background_answer_held = answer_late;
    }
    h.brain.set_steer_deadline(Some(Duration::from_millis(20)));
    running(&mut h, "run the long build");
    h.say("user_local", "while that runs: what is 5 plus 6?");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h.agents.inner.lock().unwrap().backgrounded.is_empty() {
        assert!(std::time::Instant::now() < deadline, "no background move");
        tick(&mut h);
    }
    h.agents.hold(false);
    h.agents.release();
    // Timers too (the re-armed steer deadline): settle alone steps inputs.
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    if answer_late {
        // The agent answered the turn: the runner now waits for the move's
        // answer before it decides the session (6 s), and the brain is idle
        // only after that decision. Holding the answer until the brain was
        // idle outlasted the runner's wait, so the move counted as not made
        // (cmux-ci fleet job ba7ed12a8d9368e05eabc182, 2026-12-14).
        while h.agents.inner.lock().unwrap().answered_turns == 0 {
            assert!(std::time::Instant::now() < deadline, "the turn never ended");
            tick(&mut h);
        }
        assert_eq!(
            h.agents.inner.lock().unwrap().background_answers,
            0,
            "the move answered before its turn ended"
        );
        h.agents.answer_background();
    }
    while !h.brain.is_idle() || h.agents.inner.lock().unwrap().background_answers == 0 {
        assert!(std::time::Instant::now() < deadline, "the turn never ended");
        tick(&mut h);
    }
    assert!(
        !h.agents
            .inner
            .lock()
            .unwrap()
            .ended
            .contains(&"s1".to_owned()),
        "the session that runs the moved build is not ended with its turn"
    );
    h.agents.append_events(
        "s1",
        vec![
            serde_json::json!({"dir": "mux", "kind": "background_turn", "msg": {"state": "started", "id": "b1", "trigger": "task_notification"}}),
            update(
                "agent_message_chunk",
                serde_json::json!({"content": {"type": "text", "text": "The long build passed."}}),
            ),
            serde_json::json!({"dir": "mux", "kind": "background_turn", "msg": {"state": "ended", "id": "b1", "trigger": "task_notification", "quiet": false, "reason": "result"}}),
        ],
    );
    h.brain.step(Input::from(
        optchat_chief::acpmux::AgentEvent::BackgroundTurn {
            session_id: "s1".into(),
            state: "ended".into(),
        },
    ));
    h.settle_posts();
    assert_eq!(
        posted(&h, "The long build passed."),
        1,
        "its report reaches the person"
    );
    assert!(
        h.agents
            .inner
            .lock()
            .unwrap()
            .ended
            .contains(&"s1".to_owned()),
        "the session ends once its work reported"
    );
}

/// Claude Code's `total_cost_usd` is its process's running total. A turn in
/// a kept session counts only its rise: before, every reused turn reported
/// the session's whole total again (bench burst5: $0.50 a probe before kept
/// sessions, $1.83 after), and the audit, ledger and analytics read it.
#[test]
fn a_turn_in_a_kept_session_costs_only_its_own_rise() {
    let mut h = harness(default_script());
    let traces_dir = h.dir.path().join("traces");
    h.brain
        .set_trace(optchat_chief::trace::Trace::open(&traces_dir, false).unwrap());
    h.connect();
    let answer = |total: f64| {
        Some(
            serde_json::json!({"stopReason": "end_turn", "_meta": {"claude": {"cost_usd": total}}}),
        )
    };
    h.agents.inner.lock().unwrap().answer = answer(0.40);
    h.say("user_local", "one");
    h.settle_posts();
    h.agents.inner.lock().unwrap().answer = answer(0.90);
    h.say("user_local", "two");
    h.settle_posts();
    assert_eq!(
        h.agents.inner.lock().unwrap().prompt_sessions,
        vec!["s1", "s1"]
    );
    let costs: Vec<f64> = std::fs::read_dir(&traces_dir)
        .unwrap()
        .flatten()
        .flat_map(|e| {
            std::fs::read_to_string(e.path())
                .unwrap()
                .lines()
                .filter_map(|l| serde_json::from_str::<Value>(l).ok())
                .collect::<Vec<_>>()
        })
        .filter(|e| e["ev"] == "turn.end")
        .filter_map(|e| e["cost_usd"].as_f64())
        .collect();
    assert_eq!(costs.len(), 2, "{costs:?}");
    assert!((costs[0] - 0.40).abs() < 1e-9, "{costs:?}");
    assert!(
        (costs[1] - 0.50).abs() < 1e-9,
        "the second turn's own cost: {costs:?}"
    );
}
