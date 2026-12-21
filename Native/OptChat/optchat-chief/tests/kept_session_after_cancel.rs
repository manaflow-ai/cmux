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

mod common;
#[path = "kept_session_after_cancel/output.rs"]
mod output;
#[path = "kept_session_after_cancel/switch.rs"]
mod switch;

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
    harness_with_reuse(script, true)
}

fn harness_with_reuse(script: Script, keep_turn_session: bool) -> Harness {
    let dir = tempfile::tempdir().unwrap();
    let s = Settings {
        keep_turn_session,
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

#[test]
fn a_carry_without_the_first_turn_end_has_a_deadline_even_on_a_readable_link() {
    let mut h = harness(endless_first_turn());
    running(&mut h, "thanks");
    let line = logged(&h, "user", "thanks")[0];
    let sp = spawner(&h);
    run(&mut h, move || sp.react(line, "like")).unwrap();
    h.agents.inner.lock().unwrap().ignore_cancels = usize::MAX;
    let (reply, result) = std::sync::mpsc::channel();
    h.brain.step(Input::StopTurn { reply });
    result.try_recv().unwrap().unwrap();
    h.agents.wait_cancels(1);
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.session_status.insert("s1".into(), "running".into());
        inner.answer = Some(serde_json::json!({
            "stopReason":"cancelled",
            "_meta":{"claude":{"carried":{"seq":7,"promptIds":["p2"]}}}
        }));
    }
    h.agents.hold(false);
    // No journal progress. An unrelated notification after the live
    // receipt must not silently remove the last deadline on the turn.
    h.agents.wait_cancels(2);
    h.agents.push_events("s1", Vec::new());
    let until = std::time::Instant::now() + WAIT + Duration::from_secs(4);
    loop {
        let left = until.saturating_duration_since(std::time::Instant::now());
        let input = h.rx.recv_timeout(left).expect("no carry");
        if let Input::TurnEnded { outcome, .. } = &input {
            assert!(outcome.kept.is_none(), "kept an unsettled continuation");
            h.brain.step(input);
            break;
        }
        h.brain.step(input);
    }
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
    tick_with_receipt(h, None);
}
fn tick_with_receipt(h: &mut Harness, held: Option<&mut Option<Input>>) {
    if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
        if let (Some(slot), Input::Steered { .. }) = (held, &input) {
            *slot = Some(input);
        } else {
            h.brain.step(input);
        }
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
    let before = h.brain.state().kept_turn.as_ref().unwrap().after;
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
    // A delayed wake used to drop the report. It must have its own delivery
    // and stable key, just like the same bracket read before the next prompt.
    reported(&mut h, "The background build finished.");
    let key = format!("turn:optchat:background:s1:{before}");
    assert!(h.owner.lock().unwrap().ops.iter().any(|(saved, op)| {
        saved == &key && matches!(op, Op::MessageSend {client_msg_id, parts, ..} if client_msg_id == &key
            && parts.iter().any(|p| matches!(p, Part::Text {text,..} if text == "The background build finished.")))
    }));
    report_ended(&mut h);
    h.settle_posts();
    assert_eq!(posted(&h, "The background build finished."), 1);
    assert_eq!(posted(&h, "answer 1"), 1);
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
    h.brain
        .step(Input::from(optchat_chief::acpmux::AgentEvent::Up(
            Vec::new(),
        )));
    // A disconnected wake may leave a closed report behind that
    // caller's turn when the new prompt catches up the whole journal.
    report(
        &h,
        "task_notification",
        serde_json::json!({"kind":"shell","status":"completed","origin":"foreign"}),
        "Foreign result.",
    );
    h.say("user_local", "the Cloud models fail to load");
    h.settle_posts();
    assert_eq!(posted(&h, "Foreign result."), 0);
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
            origin: None,
            session_id: "s1".into(),
            seq: 0,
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
            origin: None,
            session_id: "s1".into(),
            seq: 0,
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
            origin: None,
            session_id: "s1".into(),
            seq: 0,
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

/// The foreground reads a complete background report on the final
/// page before handing its session back. There is no extra notification.
#[test]
fn an_early_background_report_survives_and_does_not_accept_a_new_prompt() {
    let mut h = harness(long_tool_script());
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.steering = true;
        a.steer_at_end = true;
        a.backgrounds = true;
    }
    h.brain.set_steer_deadline(Some(Duration::from_millis(20)));
    running(&mut h, "run the long build");
    h.say("user_local", "while that runs: what is 5 plus 6?");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h.agents.inner.lock().unwrap().background_answers == 0 {
        assert!(std::time::Instant::now() < deadline, "no background move");
        tick(&mut h);
    }
    h.agents.append_events(
        "s1",
        vec![
            serde_json::json!({"dir":"mux","kind":"turn_end","msg":{}}),
            serde_json::json!({"dir":"mux","kind":"turn_result","msg":{"status":"completed"}}),
        ],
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
    h.agents.hold(false);
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while posted(&h, "The long build passed.") == 0 {
        assert!(std::time::Instant::now() < deadline, "missed the report");
        tick(&mut h);
    }
    h.brain.step(Input::from(
        optchat_chief::acpmux::AgentEvent::BackgroundTurn {
            origin: None,
            session_id: "s1".into(),
            seq: 0,
            state: "ended".into(),
        },
    ));
    h.settle_posts();
    assert_eq!(posted(&h, "The long build passed."), 1);
    assert_eq!(
        h.agents
            .inner
            .lock()
            .unwrap()
            .ended
            .iter()
            .filter(|s| s.as_str() == "s1")
            .count(),
        1
    );
    h.say("user_local", "start a fresh turn");
    h.settle_posts();
    assert_ne!(
        h.agents
            .inner
            .lock()
            .unwrap()
            .prompt_sessions
            .last()
            .unwrap(),
        "s1"
    );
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
            origin: None,
            session_id: "s1".into(),
            seq: 0,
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

/// Freeze the handoff after the last foreground fetch, before the brain
/// registers the session. No further live notification is guaranteed.
fn move_before_registration(keep: bool, processes: &[&str]) -> (Harness, Input) {
    move_with_receipt(keep, processes, None)
}
fn move_with_receipt(
    keep: bool,
    processes: &[&str],
    mut held: Option<&mut Option<Input>>,
) -> (Harness, Input) {
    let mut h = if keep {
        harness(long_tool_script())
    } else {
        let dir = tempfile::tempdir().unwrap();
        let s = settings(dir.path());
        let owner = Arc::new(Mutex::new(Owner {
            summary: Some(summary()),
            ..Owner::default()
        }));
        Harness::configured(dir, long_tool_script(), owner, s, Arc::new(|_: &str| {}))
    };
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.system_prompts = true;
        a.steering = true;
        a.steer_at_end = true;
        a.backgrounds = true;
    }
    h.brain.set_steer_deadline(Some(Duration::from_millis(20)));
    running(&mut h, "run the long build");
    h.say("user_local", "while that runs: what is 5 plus 6?");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h.agents.inner.lock().unwrap().background_answers == 0 {
        assert!(std::time::Instant::now() < deadline, "no background move");
        tick_with_receipt(&mut h, held.as_deref_mut());
    }
    for tool in processes {
        moved_process(&h, tool, "running");
    }
    h.agents.hold(false);
    h.agents.release();
    let mut end = None;
    while end.is_none() || held.as_ref().is_some_and(|slot| slot.is_none()) {
        let input = h.rx.recv_timeout(WAIT).unwrap();
        match (held.as_deref_mut(), &input) {
            (_, Input::TurnEnded { .. }) => end = Some(input),
            (Some(slot), Input::Steered { .. }) => *slot = Some(input),
            _ => h.brain.step(input),
        }
        assert!(std::time::Instant::now() < deadline);
    }
    (h, end.unwrap())
}
fn moved_process(h: &Harness, tool: &str, state: &str) {
    h.agents.append_events("s1", vec![serde_json::json!({"dir":"mux","kind":"process_update","msg":{"process":{"origin":"user_backgrounded","toolCallId":tool,"id":format!("s1/{tool}"),"state":state}}})]);
}
fn report(h: &Harness, trigger: &str, cause: Value, reply: &str) {
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":reply,"trigger":trigger,"cause":cause}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":reply}})),
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":reply,"trigger":trigger,"quiet":false,"reason":"result"}})
    ]);
}
fn reported(h: &mut Harness, reply: &str) {
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while posted(h, reply) == 0 {
        assert!(std::time::Instant::now() < deadline, "missed {reply:?}");
        tick(h);
    }
    assert_eq!(posted(h, reply), 1);
}
fn report_ended(h: &mut Harness) {
    h.brain.step(Input::from(
        optchat_chief::acpmux::AgentEvent::BackgroundTurn {
            origin: None,
            session_id: "s1".into(),
            seq: 0,
            state: "ended".into(),
        },
    ));
}

#[test]
fn a_moved_report_after_the_last_fetch_is_caught_for_kept_and_draining_sessions() {
    for keep in [true, false] {
        let (mut h, input) = move_before_registration(keep, &[]);
        report(
            &h,
            "task_notification",
            Value::Null,
            "Report from the handoff gap.",
        );
        h.agents.inner.lock().unwrap().events_error = Some("temporary link failure".into());
        h.brain.step(input);
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        while h.agents.inner.lock().unwrap().failed_event_reads == 0 {
            assert!(std::time::Instant::now() < deadline, "no failed fetch");
            tick(&mut h);
        }
        h.agents.inner.lock().unwrap().events_error = None;
        reported(&mut h, "Report from the handoff gap.");
        report_ended(&mut h);
        h.settle_posts();
        assert_eq!(posted(&h, "Report from the handoff gap."), 1);
    }
}

#[test]
fn a_moved_report_is_not_superseded_by_a_scheduled_wake_or_an_unrelated_shell() {
    let (mut h, input) = move_before_registration(false, &["one", "two"]);
    h.brain.step(input);
    report(&h, "scheduled", Value::Null, "Clock tick.");
    report(
        &h,
        "task_notification",
        serde_json::json!({"kind":"shell","weight":"result","status":"completed","origin":"other"}),
        "An unrelated shell.",
    );
    report_ended(&mut h);
    reported(&mut h, "Clock tick.");
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    reported(&mut h, "An unrelated shell.");
    moved_process(&h, "one", "exited");
    moved_process(&h, "two", "exited");
    for (kind, text) in [
        ("subagent", "A subagent finished."),
        ("shell", "Ambiguous completion."),
    ] {
        report(
            &h,
            "task_notification",
            serde_json::json!({"kind":kind,"weight":"result","status":"completed"}),
            text,
        );
        report_ended(&mut h);
        reported(&mut h, text);
        assert!(
            h.agents.inner.lock().unwrap().ended.is_empty(),
            "early close on {kind}"
        );
    }
    report(
        &h,
        "task_notification",
        serde_json::json!({"kind":"shell","weight":"result","status":"completed","origin":"one"}),
        "First shell finished.",
    );
    report_ended(&mut h);
    reported(&mut h, "First shell finished.");
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    report(
        &h,
        "task_notification",
        serde_json::json!({"kind":"shell","weight":"result","status":"completed","origin":"two"}),
        "Second shell finished.",
    );
    report_ended(&mut h);
    reported(&mut h, "Second shell finished.");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
    assert_eq!(posted(&h, "First shell finished."), 1);
}

#[test]
fn a_moved_report_and_the_next_bracket_on_one_page_both_arrive_once() {
    let (mut h, input) = move_before_registration(false, &["one", "two"]);
    h.brain.step(input);
    for tool in ["one", "two"] {
        moved_process(&h, tool, "exited");
        report(
            &h,
            "task_notification",
            serde_json::json!({"kind":"shell","weight":"result","status":"completed","origin": tool}),
            &format!("Completed {tool}."),
        );
    }
    report_ended(&mut h);
    report_ended(&mut h);
    reported(&mut h, "Completed one.");
    reported(&mut h, "Completed two.");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
    assert_eq!(posted(&h, "Completed one."), 1);
}

#[test]
fn a_moved_report_handles_duplicate_exit_metadata_before_another_job_reports() {
    let (mut h, input) = move_before_registration(false, &["one", "two"]);
    h.brain.step(input);
    for tool in ["one", "two"] {
        moved_process(&h, tool, "exited");
        report(
            &h,
            "task_notification",
            serde_json::json!({"kind":"shell","status":"completed","weight":"result","origin":tool}),
            &format!("Job {tool} succeeded."),
        );
        report_ended(&mut h);
        reported(&mut h, &format!("Job {tool} succeeded."));
        if tool == "one" {
            // acpmux learned the output file from a later notification.
            moved_process(&h, tool, "exited");
        }
    }
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
}

#[test]
fn a_moved_report_after_a_busy_close_is_still_delivered() {
    let (mut h, input) = move_before_registration(false, &[]);
    h.brain.step(input);
    h.agents.inner.lock().unwrap().end_error = Some("busy".to_owned());
    report(&h, "task_notification", Value::Null, "First report.");
    report_ended(&mut h);
    reported(&mut h, "First report.");
    let end = std::time::Instant::now() + Duration::from_secs(4);
    while !h
        .agents
        .inner
        .lock()
        .unwrap()
        .calls
        .iter()
        .any(|c| c == "end failed s1")
    {
        assert!(
            std::time::Instant::now() < end,
            "no guarded close was tried"
        );
        tick(&mut h);
    }
    h.agents.inner.lock().unwrap().end_error = None;
    report(&h, "task_notification", Value::Null, "Second report.");
    // There may be no new notice after a revision mismatch.
    reported(&mut h, "Second report.");
    h.settle_posts();
    assert_eq!(posted(&h, "First report."), 1);
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
}

#[test]
fn a_moved_report_can_cover_multiple_notifications_but_not_a_later_one() {
    aggregated_report(
        serde_json::json!({"kind":"shell","status":"completed","weight":"result","origin":"two"}),
    );
}

#[test]
fn a_moved_report_still_covers_matching_shells_when_a_failed_monitor_wins() {
    for kind in ["monitor", "subagent_step"] {
        aggregated_report(
            serde_json::json!({"kind":kind,"status":"failed","weight":"failed","origin":"three"}),
        );
    }
}

fn aggregated_report(cause: Value) {
    let (mut h, input) = move_before_registration(false, &["one", "two", "three"]);
    h.brain.step(input);
    for tool in ["one", "two", "three"] {
        moved_process(&h, tool, "exited");
    }
    for tool in ["one", "two"] {
        h.agents.append_events("s1",vec![serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{"status":"completed","tool_use_id":tool}})]);
    }
    report(
        &h,
        "task_notification",
        cause,
        "Two shells finished together.",
    );
    report_ended(&mut h);
    reported(&mut h, "Two shells finished together.");
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    report(
        &h,
        "task_notification",
        serde_json::json!({"kind":"shell","status":"completed","weight":"result","origin":"three"}),
        "Final shell.",
    );
    report_ended(&mut h);
    reported(&mut h, "Final shell.");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
}

#[test]
fn a_moved_report_completed_before_a_host_handoff_survives_on_disk() {
    for late in [false, true] {
        moved_report_across_handoff(late);
    }
}

fn moved_report_across_handoff(late: bool) {
    // A move releases two workers. Exercise both arrival orders explicitly.
    let mut receipt = None;
    let (mut h, input) = move_with_receipt(false, &[], Some(&mut receipt));
    report(&h, "task_notification", Value::Null, "Survived the update.");
    if !late {
        h.brain.step(receipt.take().unwrap());
    }
    h.brain.step(input);
    // A background reader is in flight. Do not deliver its message
    // to this host before the binary is replaced.
    h.brain.step(Input::HandoffWhenIdle);
    if late {
        assert!(h.brain.fatal().is_none());
        h.brain.step(receipt.unwrap());
    }
    assert!(h.brain.fatal().is_some());
    let log = h.agents.inner.lock().unwrap().events.clone();
    let Harness {
        dir,
        chat,
        owner,
        brain,
        ..
    } = h;
    drop(brain);
    let settings = settings(dir.path());
    let mut next = Harness::over_chat(
        dir,
        default_script(),
        owner,
        settings,
        Arc::new(|_: &str| {}),
        chat,
    );
    next.agents.inner.lock().unwrap().events = log;
    next.connect();
    reported(&mut next, "Survived the update.");
    next.settle_posts();
    assert_eq!(next.agents.inner.lock().unwrap().ended, ["s1"]);
}

#[test]
fn a_moved_report_sitting_in_an_orphan_is_not_purged_during_adoption() {
    let (mut h, mut input) = move_before_registration(false, &["t0"]);
    if let Input::TurnEnded {
        ref mut outcome, ..
    } = input
    {
        let k = outcome.kept.take().unwrap();
        outcome.orphan = Some(optchat_chief::turn::Orphan {
            session: k.session,
            after: k.after,
            owner_stopped: false,
        });
    }
    h.brain
        .step(Input::from(optchat_chief::acpmux::AgentEvent::Down));
    h.brain.step(input);
    moved_process(&h, "t0", "exited");
    report(
        &h,
        "task_notification",
        serde_json::json!({"kind":"shell","status":"completed","origin":"t0"}),
        "Missed the foreground receipt.",
    );
    h.brain
        .step(Input::from(optchat_chief::acpmux::AgentEvent::Up(
            Vec::new(),
        )));
    reported(&mut h, "Missed the foreground receipt.");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
}

#[test]
fn a_moved_report_for_a_stopped_bracket_preserves_the_previous_reply() {
    let (mut h, input) = move_before_registration(false, &["one", "two"]);
    h.brain.step(input);
    h.settle_posts();
    moved_process(&h, "one", "exited");
    report(
        &h,
        "task_notification",
        serde_json::json!({"kind":"shell","status":"completed","origin":"one"}),
        "Keep this report.",
    );
    report_ended(&mut h);
    // Leave that read queued while the next turn starts and calls stop.
    moved_process(&h, "two", "exited");
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"b2","trigger":"task_notification","cause":{"kind":"shell","status":"completed","origin":"two"}}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"Suppress this report."}})),
    ]);
    let seq = h.agents.inner.lock().unwrap().events["s1"]
        .iter()
        .rev()
        .find(|e| e.kind == "background_turn")
        .unwrap()
        .seq;
    h.brain.step(Input::from(
        optchat_chief::acpmux::AgentEvent::BackgroundTurn {
            origin: None,
            session_id: "s1".into(),
            state: "started".into(),
            seq,
        },
    ));
    let (tx, rx) = std::sync::mpsc::channel();
    h.brain.step(Input::StopTurn { reply: tx });
    let outcome = rx.recv_timeout(WAIT).unwrap().unwrap();
    assert!(outcome.starts_with("outcome: done"), "{outcome}");
    let end = std::time::Instant::now() + Duration::from_secs(2);
    while h.agents.inner.lock().unwrap().cancels.is_empty() {
        assert!(
            std::time::Instant::now() < end,
            "failed to cancel bracket b2"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
    h.agents.append_events("s1",vec![serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"b2","trigger":"task_notification","reason":"cancelled"}})]);
    report_ended(&mut h);
    reported(&mut h, "Keep this report.");
    h.settle_posts();
    assert_eq!(posted(&h, "Suppress this report."), 0);
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
}

fn hold_conditional_close(h: &mut Harness) -> Input {
    let deadline = std::time::Instant::now() + WAIT;
    loop {
        let input =
            h.rx.recv_timeout(deadline.saturating_duration_since(std::time::Instant::now()))
                .unwrap();
        if matches!(input, Input::DrainingClosed { .. }) {
            return input;
        }
        h.brain.step(input);
    }
}
#[test]
fn a_moved_report_survives_an_end_queued_during_an_unsupported_close() {
    let (mut h, input) = move_before_registration(false, &[]);
    h.agents.inner.lock().unwrap().end_error = Some("conditional session close unavailable".into());
    report(
        &h,
        "task_notification",
        Value::Null,
        "First answer on an older daemon.",
    );
    h.brain.step(input);
    let closing = hold_conditional_close(&mut h);
    report(
        &h,
        "task_notification",
        Value::Null,
        "Second answer on an older daemon.",
    );
    report_ended(&mut h);
    h.brain.step(closing);
    reported(&mut h, "Second answer on an older daemon.");
    assert_eq!(posted(&h, "First answer on an older daemon."), 1);
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
}

#[test]
fn a_moved_report_forgets_a_gone_session_after_a_lost_close_response() {
    let (mut h, input) = move_before_registration(false, &[]);
    h.agents.inner.lock().unwrap().end_error = Some("lost close response".into());
    report(&h, "task_notification", Value::Null, "Done before close.");
    h.brain.step(input);
    let closing = hold_conditional_close(&mut h);
    h.agents.inner.lock().unwrap().events_error = Some("events: no session matches s1".into());
    h.brain.step(closing);
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while !h.brain.state().moved_reports.is_empty() {
        assert!(
            std::time::Instant::now() < deadline,
            "polling a session that is gone"
        );
        tick(&mut h);
    }
    assert_eq!(posted(&h, "Done before close."), 1);
}

#[test]
fn a_moved_report_keeps_a_staged_foreground_preview_until_the_close() {
    let (mut h, input) = move_before_registration(false, &[]);
    h.chat
        .put_state(&[(
            "fold-partial/s1".into(),
            Some(serde_json::json!(["interrupted output 43"]).to_string()),
        )])
        .unwrap();
    report(
        &h,
        "task_notification",
        Value::Null,
        "Reported after interruption.",
    );
    h.brain.step(input);
    let closing = hold_conditional_close(&mut h);
    assert!(h.chat.state("fold-partial/s1").unwrap().is_some());
    h.brain.step(closing);
    h.settle_posts();
    assert!(h.chat.state("fold-partial/s1").unwrap().is_none());
    assert_eq!(
        h.log()
            .iter()
            .filter(|(_, t)| t == "interrupted output 43")
            .count(),
        1
    );
}

#[test]
fn a_moved_report_does_not_wait_for_an_implicit_stop_notification() {
    for state in ["killed", "lost", "stopped"] {
        let (mut h, input) = move_before_registration(false, &["one", "two"]);
        h.brain.step(input);
        h.settle_posts();
        moved_process(&h, "one", "exited");
        report(
            &h,
            "task_notification",
            serde_json::json!({"kind":"shell","status":"completed","origin":"one"}),
            "The first shell finished.",
        );
        report_ended(&mut h);
        reported(&mut h, "The first shell finished.");
        h.settle_posts();
        assert!(h.agents.inner.lock().unwrap().ended.is_empty());
        moved_process(&h, "two", state);
        h.brain
            .step(Input::from(optchat_chief::acpmux::AgentEvent::Up(
                Vec::new(),
            )));
        h.settle_posts();
        assert_eq!(
            h.agents.inner.lock().unwrap().ended,
            ["s1"],
            "never closed {state}"
        );
        assert!(h.brain.state().moved_reports.is_empty());
    }
}

#[test]
fn a_moved_report_can_be_consumed_by_the_foreground() {
    let (mut h, input) = move_before_registration(false, &["one"]);
    moved_process(&h, "one", "exited");
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{"status":"completed","tool_use_id":"one"}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"I already reported the result."}})),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{}}),
        serde_json::json!({"dir":"mux","kind":"turn_result","msg":{"status":"completed"}}),
    ]);
    h.brain.step(input);
    h.settle_posts();
    assert!(h.brain.state().moved_reports.is_empty());
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
    assert_eq!(
        posted(&h, "I already reported the result."),
        0,
        "follower replayed a foreground reply"
    );
}

#[test]
fn a_moved_report_stop_targets_an_open_turn_recovered_by_catchup() {
    let (mut h, input) = move_before_registration(false, &[]);
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"recovered","trigger":"task_notification"}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"An unwanted answer."}})),
    ]);
    h.brain.step(input);
    h.settle_posts();
    let (tx, rx) = std::sync::mpsc::channel();
    h.brain.step(Input::StopTurn { reply: tx });
    let outcome = rx.recv_timeout(WAIT).unwrap().unwrap();
    assert!(outcome.starts_with("outcome: done"), "{outcome}");
    h.agents.wait_cancels(1);
    h.agents.append_events("s1",vec![serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"recovered","trigger":"task_notification","reason":"cancelled"}})]);
    report_ended(&mut h);
    h.settle_posts();
    assert_eq!(posted(&h, "An unwanted answer."), 0);
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
}

#[test]
fn a_moved_report_with_a_system_trigger_after_restart_consumes_only_final_ids() {
    let (mut h, input) = move_before_registration(false, &["one"]);
    moved_process(&h, "one", "exited");
    report(&h, "system", Value::Null, "I am back.");
    h.brain.step(input);
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    h.agents.append_events("s1",vec![serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{"status":"completed","tool_use_id":"one"}})]);
    report(&h, "system", Value::Null, "All done after the restart.");
    report_ended(&mut h);
    h.settle_posts();
    assert_eq!(posted(&h, "All done after the restart."), 1);
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
    assert!(h.brain.state().moved_reports.is_empty());
}

#[test]
fn a_moved_report_matches_multiple_task_only_notifications_after_a_checkpoint() {
    let (mut h, input) = move_before_registration(false, &["one", "two"]);
    for tool in ["one", "two"] {
        h.agents.append_events(
            "s1",
            vec![
                serde_json::json!({"dir":"mux","kind":"process_update","msg":{"process":{
                    "origin":"user_backgrounded","id":format!("s1/{tool}"),"toolCallId":tool,
                    "taskId":format!("task-{tool}"),"state":"exited"
                }}}),
            ],
        );
    }
    h.brain.step(input);
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    for id in ["unrelated", "two", "one"] {
        h.agents.append_events(
            "s1",
            vec![
                serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{
                    "task_id":format!("task-{id}"),"status":"completed","summary":"finished"
                }}),
            ],
        );
        let text = format!("{id} has finished.");
        report(&h, "system", Value::Null, &text);
        report_ended(&mut h);
        h.settle_posts();
        assert_eq!(posted(&h, &text), 1);
        if id != "one" {
            assert!(h.agents.inner.lock().unwrap().ended.is_empty());
        }
    }
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
    assert!(h.brain.state().moved_reports.is_empty());
}

#[test]
fn a_moved_report_split_at_the_durable_cursor_stays_out_of_the_foreground() {
    interrupted_background_report(false);
}

#[test]
fn a_moved_report_declines_a_missed_background_permission_once_after_foreground_end() {
    interrupted_background_report(true);
}

fn interrupted_background_report(ask: bool) {
    for rpc_only in [true, false] {
        let (mut h, mut input) =
            move_before_registration(false, if rpc_only { &[] } else { &["t0"] });
        if let Input::TurnEnded {
            ref mut outcome, ..
        } = input
        {
            let k = outcome.kept.as_ref().unwrap();
            outcome.orphan = Some(optchat_chief::turn::Orphan {
                session: k.session.clone(),
                after: k.after,
                owner_stopped: false,
            });
            if !rpc_only {
                outcome.kept = None;
            }
        }
        h.brain
            .step(Input::from(optchat_chief::acpmux::AgentEvent::Down));
        h.brain.step(input);
        if !rpc_only {
            moved_process(&h, "t0", "exited");
        }
        let start = h.agents.inner.lock().unwrap().events["s1"]
            .last()
            .unwrap()
            .seq;
        let bracket = |state: &str| serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":state,"id":"bracket","trigger":"task_notification","cause":{"kind":"shell","status":"completed","origin":"t0"},"quiet":false,"reason":"result"}});
        let say = |text: &str| {
            update(
                "agent_message_chunk",
                serde_json::json!({"content":{"type":"text","text":text}}),
            )
        };
        if ask {
            h.agents.append_events(
                "s1",
                vec![
                    bracket("started"),
                    say("Missed the "),
                    serde_json::json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"old","request":{"options":[]}}}),
                    serde_json::json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"old","outcome":{"outcome":"cancelled"}}}),
                    serde_json::json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"late","request":{"options":[{"kind":"reject_once","optionId":"decline"}]}}}),
                ],
            );
        } else {
            h.agents.append_events(
                "s1",
                vec![
                    bracket("started"),
                    say("Missed the "),
                    say("foreground receipt."),
                    bracket("ended"),
                ],
            );
        }
        // A process crash after persisting the first half of a report.
        h.chat
            .put_state(&[
                optchat_chief::state::fold_write("s1", start + 2),
                (
                    "fold-moved/s1".to_owned(),
                    (!rpc_only).then(|| start.to_string()),
                ),
            ])
            .unwrap();
        if ask {
            h.agents
                .inner
                .lock()
                .unwrap()
                .session_status
                .insert("s1".into(), "waiting".into());
            h.connect();
            h.settle();
            h.connect();
            h.settle();
            assert_eq!(
                h.agents.inner.lock().unwrap().responses,
                vec![("s1".to_string(), "late".to_string(), Some("decline".into()))]
            );
            h.agents.append_events("s1",vec![
                serde_json::json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"late","outcome":{"outcome":"selected","optionId":"decline"}}}),
                say("foreground receipt."),
                bracket("ended"),
            ]);
            h.agents
                .inner
                .lock()
                .unwrap()
                .session_status
                .insert("s1".into(), "idle".into());
            h.connect();
        } else {
            h.brain
                .step(Input::from(optchat_chief::acpmux::AgentEvent::Up(
                    Vec::new(),
                )));
        }
        reported(&mut h, "Missed the foreground receipt.");
        assert!(
            !h.log()
                .iter()
                .any(|(_, text)| text == "foreground receipt."),
            "{:?}",
            h.log()
        );
        h.settle_posts();
        assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
    }
}

/// Wait for the actual page, including on rediscovery after the
/// first rejection. A delayed catch-up thread must not shorten the test.
fn await_report_page(h: &mut Harness) {
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    loop {
        assert!(std::time::Instant::now() < deadline, "missing report page");
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
            let found = matches!(&input, Input::DrainingEvents {
                session, events, complete: true, ..
            } if session == "s1" && events.iter().any(|e| {
                e.kind == "permission_request" && e.msg["permissionId"] == "late"
            }));
            h.brain.step(input);
            if found {
                return;
            }
        }
        if h.brain
            .next_timer()
            .is_some_and(|at| at <= std::time::Instant::now())
        {
            h.brain.on_timer();
        }
    }
}

#[test]
fn a_moved_only_report_recovers_an_open_ask_without_a_foreground_orphan() {
    let (mut h, input) = move_before_registration(false, &["t0"]);
    h.brain.step(input);
    h.settle_posts();
    assert!(h.brain.state().orphans.is_empty());
    assert!(h.brain.state().moved_reports.contains_key("s1"));
    h.brain
        .step(Input::from(optchat_chief::acpmux::AgentEvent::Down));
    moved_process(&h, "t0", "exited");
    let bracket = |state: &str| serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":state,"id":"wait","trigger":"task_notification","cause":{"kind":"shell","status":"completed","origin":"t0"},"quiet":false,"reason":"result"}});
    h.agents.append_events("s1", vec![
        bracket("started"),
        serde_json::json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"late","request":{"options":[{"kind":"reject_once","optionId":"decline"}]}}}),
    ]);
    for _ in 0..2 {
        h.connect();
        await_report_page(&mut h);
    }
    assert_eq!(
        h.agents.inner.lock().unwrap().responses,
        vec![("s1".into(), "late".into(), Some("decline".into()))]
    );
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"late","outcome":{"outcome":"selected","optionId":"decline"}}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"No hidden approvals."}})),
        bracket("ended"),
    ]);
    report_ended(&mut h);
    reported(&mut h, "No hidden approvals.");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
}

#[test]
fn a_moved_only_report_recovers_an_open_ask_before_the_background_bracket() {
    let (mut h, input) = move_before_registration(false, &["t0"]);
    h.brain.step(input);
    h.settle_posts();
    assert!(h.brain.state().orphans.is_empty());
    assert!(h.brain.state().moved_reports.contains_key("s1"));
    h.brain
        .step(Input::from(optchat_chief::acpmux::AgentEvent::Down));
    moved_process(&h, "t0", "exited");
    let bracket = |state: &str| serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":state,"id":"wait","trigger":"task_notification","cause":{"kind":"shell","status":"completed","origin":"t0"},"quiet":false,"reason":"result"}});
    h.agents.append_events("s1", vec![
        serde_json::json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"late","request":{"options":[{"kind":"reject_once","optionId":"decline"}]}}}),
    ]);
    for _ in 0..2 {
        h.connect();
        await_report_page(&mut h);
    }
    assert_eq!(
        h.agents.inner.lock().unwrap().responses,
        vec![("s1".into(), "late".into(), Some("decline".into()))]
    );
    h.agents.append_events("s1",vec![
        bracket("started"),
        serde_json::json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"late","outcome":{"outcome":"selected","optionId":"decline"}}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"No hidden approvals."}})),
        bracket("ended"),
    ]);
    report_ended(&mut h);
    reported(&mut h, "No hidden approvals.");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
}

#[test]
fn a_moved_only_report_reconciles_a_pending_summary_alone() {
    let (mut h, input) = move_before_registration(false, &["t0"]);
    h.brain.step(input);
    h.settle_posts();
    assert!(h.brain.state().orphans.is_empty());
    assert!(h.brain.state().moved_reports.contains_key("s1"));
    // settle_posts waited for the registration read. Only the
    // pending summary below can start the next read.
    assert!(h.brain.is_idle());
    moved_process(&h, "t0", "exited");
    let bracket = |state: &str| serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":state,"id":"wait","trigger":"task_notification","cause":{"kind":"shell","status":"completed","origin":"t0"},"quiet":false,"reason":"result"}});
    h.agents.append_events("s1", vec![bracket("started"),
        serde_json::json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"late","request":{"options":[{"kind":"reject_once","optionId":"decline"}]}}}),
    ]);
    let summary: cmux_chief::acp::SessionSummary=serde_json::from_value(serde_json::json!({
        "sessionId":"s1","harness":"claude","cwd":"/","name":"turn","status":"waiting","pendingPermissions":1
    })).unwrap();
    assert_eq!(summary.pending_permissions, 1);
    for _ in 0..2 {
        h.brain.step(Input::from(
            optchat_chief::acpmux::AgentEvent::SessionChanged(summary.clone()),
        ));
        await_report_page(&mut h);
    }
    assert_eq!(
        h.agents.inner.lock().unwrap().responses,
        vec![("s1".into(), "late".into(), Some("decline".into()))]
    );
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"late","outcome":{"outcome":"selected","optionId":"decline"}}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"No hidden approvals."}})),
        bracket("ended"),
    ]);
    report_ended(&mut h);
    reported(&mut h, "No hidden approvals.");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
}

#[test]
fn a_kept_foreground_final_page_hands_early_approval_and_bracket_to_the_reader() {
    use serde_json::json;
    let base = default_script();
    let mut h = harness(Box::new(move |turn, blocks| {
        let mut events = base(turn, blocks);
        if turn == 0 {
            events.extend([
                json!({"dir":"mux","kind":"turn_result","msg":{"status":"completed"}}),
                json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"early","trigger":"task_notification"}}),
                json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"late","request":{"options":[{"kind":"reject_once","optionId":"decline"}]}}}),
            ]);
        }
        events
    }));
    h.connect();
    h.say("user_local", "follow a background task");
    h.settle_posts();
    assert!(h.brain.state().kept_turn.is_some());
    assert!(h.brain.state().moved_reports.is_empty());
    assert_eq!(
        h.agents.inner.lock().unwrap().responses,
        vec![("s1".into(), "late".into(), Some("decline".into()))]
    );
    h.agents.append_events("s1",vec![
        json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"late","outcome":{"outcome":"selected","optionId":"decline"}}}),
        update("agent_message_chunk",json!({"content":{"type":"text","text":"Normal report."}})),
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"early","trigger":"task_notification","quiet":false,"reason":"result"}}),
    ]);
    report_ended(&mut h);
    report_ended(&mut h);
    h.settle_posts();
    assert_eq!(posted(&h, "Normal report."), 1);
    assert_eq!(h.agents.inner.lock().unwrap().responses.len(), 1);
}

#[test]
fn kept_reporting_retries_its_last_notification_without_another_reconnect() {
    use serde_json::json;
    let mut h = harness(default_script());
    h.connect();
    h.say("user_local", "follow this work");
    h.settle_posts();
    assert!(h.brain.state().kept_turn.is_some());
    h.agents.append_events("s1",vec![
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"single","trigger":"task_notification"}}),
        update("agent_message_chunk",json!({"content":{"type":"text","text":"Retried report."}})),
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"single","trigger":"task_notification","quiet":false,"reason":"result"}}),
    ]);
    h.agents.inner.lock().unwrap().events_error = Some("events unavailable".to_string());
    report_ended(&mut h);
    h.agents.inner.lock().unwrap().events_error = None;
    let until = std::time::Instant::now() + Duration::from_secs(2);
    while posted(&h, "Retried report.") == 0 && std::time::Instant::now() < until {
        tick(&mut h);
    }
    h.settle_posts();
    assert_eq!(posted(&h, "Retried report."), 1);
    report_ended(&mut h);
    h.settle_posts();
    assert_eq!(posted(&h, "Retried report."), 1);
}

#[test]
fn a_kept_report_entirely_between_fetch_and_registration_is_caught_once() {
    let mut h = harness(default_script());
    h.connect();
    h.say("user_local", "remember to report back");
    let foreground = loop {
        let input = h.rx.recv_timeout(WAIT).unwrap();
        if matches!(input, Input::TurnEnded { .. }) {
            break input;
        }
        h.brain.step(input);
    };
    report(&h, "task_notification", Value::Null, "During the switch.");
    report_ended(&mut h);
    h.brain.step(foreground);
    h.settle_posts();
    assert_eq!(posted(&h, "During the switch."), 1);
    report_ended(&mut h);
    h.settle_posts();
    assert_eq!(posted(&h, "During the switch."), 1);
}

#[test]
fn a_kept_report_read_failure_survives_the_next_question_before_its_retry() {
    let mut h = harness(default_script());
    h.connect();
    h.say("user_local", "notify me");
    h.settle_posts();
    report(&h, "scheduled", Value::Null, "Forgotten reminder.");
    h.agents.inner.lock().unwrap().events_error = Some("transient disconnect".into());
    report_ended(&mut h);
    h.agents.inner.lock().unwrap().events_error = None;
    h.say("user_local", "what is two plus two?");
    h.settle_posts();
    reported(&mut h, "Forgotten reminder.");
    report_ended(&mut h);
    h.settle_posts();
    assert_eq!(posted(&h, "Forgotten reminder."), 1);
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 2);
}

fn held_final_page() -> (Harness, Input) {
    use serde_json::json;
    let base = default_script();
    let mut h = harness(Box::new(move |turn, blocks| {
        let mut page = base(turn, blocks);
        if turn == 0 {
            page.extend([
                json!({"dir":"mux","kind":"turn_result","msg":{"status":"completed"}}),
                json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"early","trigger":"scheduled"}}),
                update("agent_message_chunk",json!({"content":{"type":"text","text":"One early report."}})),
                json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"early","trigger":"scheduled","quiet":false,"reason":"result"}})
            ]);
        }
        page
    }));
    h.connect();
    h.say("user_local", "let me know");
    let foreground = loop {
        let input = h.rx.recv_timeout(WAIT).unwrap();
        if matches!(input, Input::TurnEnded { .. }) {
            break input;
        }
        h.brain.step(input);
    };
    (h, foreground)
}

#[test]
fn a_slow_foreground_receipt_does_not_strand_an_advanced_background_cursor() {
    let (mut h, mut foreground) = held_final_page();
    let Input::TurnEnded { outcome, .. } = &mut foreground else {
        unreachable!()
    };
    let kept = outcome.kept.as_mut().unwrap();
    kept.context = Some(1_000_000);
    let after = kept.after;
    let session = kept.session.clone();
    h.agents.inner.lock().unwrap().conditional_busy = true;
    h.brain.step(Input::BetweenPrompts {
        queued: None,
        session: session.clone(),
        after,
        conversation: h.brain.state().conversation.clone(),
        completed: None,
    });
    // A catch-up reader saved and posted the report before the older
    // foreground receipt reached the brain. The first close raced work.
    loop {
        let input = h.rx.recv_timeout(WAIT).unwrap();
        if let Input::DrainingClosed {
            after: advanced,
            result: Ok(false),
            ..
        } = &input
        {
            assert!(*advanced > after);
            h.brain.step(input);
            break;
        }
        h.brain.step(input);
    }
    h.agents.inner.lock().unwrap().conditional_busy = false;
    h.brain.step(foreground);
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while !h.brain.is_idle()
        || h.brain.next_timer().is_some()
        || h.brain.state().moved_reports.contains_key(&session)
    {
        assert!(
            std::time::Instant::now() < deadline,
            "foreground rearmed an obsolete cursor: {:?}",
            h.brain.state().moved_reports
        );
        tick(&mut h);
    }
    h.settle_posts();
    assert_eq!(posted(&h, "One early report."), 1);
    assert_eq!(h.agents.inner.lock().unwrap().ended, vec![session]);
}

fn kept_report_on_final_page(restart_before_registration: bool) {
    let (mut h, foreground) = held_final_page();
    // Reconnect to the same daemon. The next prompt must get a fresh
    // session ID even when the first report hasn't been retired yet.
    let (log, specs, turn_over) = {
        let old = h.agents.inner.lock().unwrap();
        (old.events.clone(), old.specs.clone(), old.turn_over.clone())
    };
    if restart_before_registration {
        assert!(
            h.chat.state("fold-background/s1").unwrap().is_some(),
            "the foreground checkpoint must include the ordinary report cursor"
        );
    } else {
        h.brain.step(foreground);
        let saved: Value =
            serde_json::from_str(&h.chat.state("host/kept_turn").unwrap().unwrap()).unwrap();
        assert_eq!(
            saved["after"].as_u64(),
            Some(log["s1"].last().unwrap().seq),
            "cursor and outbox must commit together"
        );
    }
    let Harness {
        dir,
        chat,
        owner,
        brain,
        ..
    } = h;
    drop(brain);
    let mut cfg = settings(dir.path());
    cfg.keep_turn_session = true;
    let mut next = Harness::over_chat(
        dir,
        default_script(),
        owner,
        cfg,
        Arc::new(|_: &str| {}),
        chat,
    );
    {
        let mut daemon = next.agents.inner.lock().unwrap();
        daemon.events = log;
        daemon.specs = specs;
        daemon.turn_over = turn_over;
    }
    next.connect();
    reported(&mut next, "One early report.");
    // Registration can race a scheduled orphan retry. The production
    // loop services that timer even when the brain has not gone idle.
    // Wait for both the input queue and the timers, with a single
    // bound even if a bug re-arms a timer indefinitely.
    let deadline = std::time::Instant::now() + Duration::from_secs(6);
    while !next.brain.is_idle() || next.brain.next_timer().is_some() {
        assert!(
            std::time::Instant::now() < deadline,
            "restart did not settle"
        );
        tick(&mut next);
    }
    assert!(next.brain.is_idle());
    assert_eq!(posted(&next, "One early report."), 1);
    assert_eq!(logged(&next, "talk", "One early report.").len(), 0);
}

#[test]
fn an_ordinary_background_receipt_survives_a_crash_before_registration() {
    kept_report_on_final_page(true);
}

#[test]
fn an_ordinary_background_receipt_commits_before_its_outbox_flush() {
    kept_report_on_final_page(false);
}

#[test]
fn a_kept_report_after_an_oversize_foreground_drains_without_reuse() {
    use serde_json::json;
    let base = default_script();
    let mut h = harness(Box::new(move |turn, blocks| {
        let mut page = base(turn, blocks);
        if turn == 0 {
            page.extend([
                json!({"dir":"mux","kind":"turn_result","msg":{"status":"completed"}}),
                json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"long","trigger":"scheduled"}}),
            ]);
        }
        page
    }));
    h.connect();
    h.say("user_local", "run a large job");
    loop {
        let mut input = h.rx.recv_timeout(WAIT).unwrap();
        if let Input::TurnEnded {
            ref mut outcome, ..
        } = input
        {
            outcome.kept.as_mut().unwrap().context = Some(1_000_000);
            h.brain.step(input);
            break;
        }
        h.brain.step(input);
    }
    assert!(h.brain.state().kept_session.is_none());
    assert!(
        h.agents.inner.lock().unwrap().ended.is_empty(),
        "the pending scheduled report was discarded"
    );
    h.agents.append_events("s1",vec![
        update("agent_message_chunk",json!({"content":{"type":"text","text":"Completed after the large turn."}})),
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"long","trigger":"scheduled","quiet":false,"reason":"result"}}),
    ]);
    report_ended(&mut h);
    reported(&mut h, "Completed after the large turn.");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
}

#[test]
fn a_kept_report_after_a_notification_uses_the_previous_hosts_reply_key() {
    let mut h = harness(default_script());
    h.connect();
    h.say("user_local", "report progress");
    h.settle_posts();
    let before = h.brain.state().kept_turn.as_ref().unwrap().after;
    h.agents.append_events("s1",vec![serde_json::json!({"dir":"mux","kind":"task_notification","msg":{"status":"completed"}})]);
    report(&h, "task_notification", Value::Null, "After the notice.");
    report_ended(&mut h);
    h.settle_posts();
    assert_eq!(posted(&h, "After the notice."), 1);
    let key = format!("turn:optchat:background:s1:{before}");
    assert!(
        h.owner
            .lock()
            .unwrap()
            .ops
            .iter()
            .any(|(saved, op)| saved == &key
                && matches!(op,Op::MessageSend { client_msg_id,.. } if client_msg_id==&key)),
        "the prior host may already have posted {key}"
    );
}

fn observed_bracket(h: &mut Harness, session: &str, state: &str, reply: &str) {
    if state == "ended" {
        h.agents.append_events(
            session,
            vec![update(
                "agent_message_chunk",
                serde_json::json!({"content":{"type":"text","text":reply}}),
            )],
        );
    }
    h.agents.append_events(session, vec![serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":state,"id":reply,"trigger":"scheduled","quiet":false,"reason":"result"}})]);
    let seq = h.agents.inner.lock().unwrap().events[session]
        .last()
        .unwrap()
        .seq;
    h.brain.step(Input::from(
        optchat_chief::acpmux::AgentEvent::BackgroundTurn {
            origin: None,
            session_id: session.into(),
            seq,
            state: state.into(),
        },
    ));
}

fn two_open_reports() -> Harness {
    let (mut h, input) = move_before_registration(true, &["one"]);
    h.brain.step(input);
    h.settle_posts();
    h.say("user_local", "send me the other report tomorrow");
    h.settle_posts();
    assert_eq!(h.brain.state().kept_session.as_deref(), Some("s2"));
    observed_bracket(&mut h, "s2", "started", "Your second report.");
    observed_bracket(&mut h, "s1", "started", "Your first report.");
    h
}

#[test]
fn overlapping_report_starts_do_not_let_the_new_question_use_the_kept_one() {
    let mut h = two_open_reports();
    h.say("user_local", "What did we decide yesterday?");
    h.settle_posts();
    assert_eq!(
        h.agents
            .inner
            .lock()
            .unwrap()
            .prompt_sessions
            .last()
            .map(String::as_str),
        Some("s3")
    );
    observed_bracket(&mut h, "s2", "ended", "Your second report.");
    reported(&mut h, "Your second report.");
    h.settle_posts();
    assert_eq!(posted(&h, "Your second report."), 1);
}

#[test]
fn overlapping_reports_refuse_to_guess_the_stop_target() {
    let mut h = two_open_reports();
    let (reply, rx) = std::sync::mpsc::channel();
    h.brain.step(Input::StopTurn { reply });
    assert!(rx.recv_timeout(WAIT).unwrap().is_err());
    assert!(h.agents.inner.lock().unwrap().cancels.is_empty());
}

#[test]
fn a_stopped_kept_report_stays_silent_across_a_new_question_and_restart() {
    let mut h = harness(default_script());
    h.connect();
    h.say("user_local", "tell me later");
    h.settle_posts();
    observed_bracket(&mut h, "s1", "started", "This must stay hidden.");
    let (reply, rx) = std::sync::mpsc::channel();
    h.brain.step(Input::StopTurn { reply });
    let outcome = rx.recv_timeout(WAIT).unwrap().unwrap();
    assert!(outcome.starts_with("outcome: done"), "{outcome}");
    h.agents.wait_cancels(1);
    h.agents.inner.lock().unwrap().answer = None;
    h.say("user_local", "what about the other request?");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompt_sessions, ["s1", "s2"]);
    h.brain.step(Input::HandoffWhenIdle);
    assert!(h.brain.fatal().is_some());
    h.agents.append_events("s1",vec![
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"This must stay hidden."}})),
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"This must stay hidden.","trigger":"scheduled","quiet":false,"reason":"result"}})
    ]);
    let log = h.agents.inner.lock().unwrap().events.clone();
    let Harness {
        dir,
        chat,
        owner,
        brain,
        ..
    } = h;
    drop(brain);
    let s = Settings {
        keep_turn_session: true,
        ..settings(dir.path())
    };
    let mut next = Harness::over_chat(
        dir,
        default_script(),
        owner,
        s,
        Arc::new(|_: &str| {}),
        chat,
    );
    next.agents.inner.lock().unwrap().events = log;
    next.connect();
    next.settle_posts();
    let ended = next.agents.inner.lock().unwrap().ended.clone();
    assert!(ended.iter().any(|s| s == "s1"), "{ended:?}");
    assert_eq!(posted(&next, "This must stay hidden."), 0);
}

#[test]
fn overlapping_reports_only_the_identified_caller_stops() {
    let mut h = two_open_reports();
    let sp = spawner(&h);
    let caller = sp.clone();
    assert!(run(&mut h, move || caller.stop_session("other")).is_err());
    let outcome = run(&mut h, move || sp.stop_session("s2")).unwrap();
    assert!(outcome.starts_with("outcome: done"), "{outcome}");
    h.agents.wait_cancels(1);
    assert_eq!(h.agents.inner.lock().unwrap().cancels, ["s2"]);
    observed_bracket(&mut h, "s2", "ended", "Your second report.");
    observed_bracket(&mut h, "s1", "ended", "Your first report.");
    reported(&mut h, "Your first report.");
    h.settle_posts();
    assert_eq!(posted(&h, "Your second report."), 0);
}

#[test]
fn rejected_background_text_is_never_remembered_as_delivered() {
    let mut h = two_open_reports();
    h.owner
        .lock()
        .unwrap()
        .rejects
        .push_back(Some("access_denied".into()));
    observed_bracket(&mut h, "s2", "ended", "Your second report.");
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while !h.owner.lock().unwrap().rejects.is_empty() {
        assert!(std::time::Instant::now() < deadline);
        tick(&mut h);
    }
    assert!(!h.log().iter().any(|(k, t)| k == "note"
        && t.contains("already sent")
        && t.contains("Your second report.")));
    // The owner saw the attempt but rejected the write.
    assert_eq!(posted(&h, "Your second report."), 1);
    let owner = h.owner.lock().unwrap();
    let delivered = owner.messages.iter().map(cmux_chief::rules::message_text);
    let leaked = delivered
        .filter(|t| t.contains("Your second report."))
        .count();
    assert_eq!(leaked, 0);
}

#[test]
fn an_already_delivered_background_report_is_in_the_next_prompt() {
    let mut h = two_open_reports();
    observed_bracket(&mut h, "s2", "ended", "Your second report.");
    reported(&mut h, "Your second report.");
    let m = h.owner.lock().unwrap().messages.last().unwrap().clone();
    assert!(m.client_msg_id.starts_with("turn:optchat:background:"));
    h.brain
        .step(Input::from(optchat_chief::daemon::DaemonEvent::Changed {
            conversation: CONV.into(),
            change: cmux_conversation::Change::Message { message: m },
        }));
    assert_eq!(
        h.log()
            .iter()
            .filter(|(k, t)| k == "note" && t.contains("Your second report."))
            .count(),
        1
    );
    h.say("user_local", "What finished?");
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    let prompt = texts(inner.prompts.last().unwrap()).join("\n");
    assert!(prompt.contains("Your second report."), "{prompt}");
}

// The long-tool fixture ends its first turn with a tool call, no text.
// Its two original requests still need replies. Neither s2's report nor
// s3's answer may clear those requests. Drive their actual watchdog before
// checking the whole ledger is empty.
fn check_silent_first_turn_retries(h: &mut Harness) {
    let remaining = h.brain.awaiting_replies();
    let pending: Vec<_> = remaining.iter().map(|a| a.preview.as_str()).collect();
    assert_eq!(
        pending,
        ["run the long build", "while that runs: what is 5 plus 6?"]
    );
    let ids: Vec<_> = remaining.iter().map(|a| a.id.clone()).collect();
    let before = h.owner.lock().unwrap().ops.len();
    let current = h.brain.state().last_answers.clone();
    assert_eq!(current.len(), 1);
    assert!(!ids.contains(&current[0]));
    let answered = h.owner.lock().unwrap().ops.iter().any(|(_, op)| {
        matches!(op,
            Op::MessageSend { answers, parts, .. } if answers == &current
                && parts.iter().any(|p| matches!(p, Part::Text { .. }))
        )
    });
    assert!(answered);
    h.brain.fire_reply_checks_at(u64::MAX / 2);
    h.settle_posts();
    let owner = h.owner.lock().unwrap();
    for id in &ids {
        assert!(owner.ops[before..].iter().any(|(_, op)| matches!(op,
            Op::MessageSend { answers, parts, .. } if answers.contains(id)
                && !answers.contains(&current[0]) && parts.iter().any(|p| matches!(p, Part::Text { .. }))
        )), "missing the separate retry of {id}");
    }
}

#[test]
fn a_late_background_report_does_not_answer_the_new_question() {
    let mut h = two_open_reports();
    h.agents.hold(true);
    h.say("user_local", "What is the unrelated answer?");
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while h
        .brain
        .state()
        .turn
        .as_ref()
        .and_then(|t| t.session_id.as_deref())
        != Some("s3")
    {
        assert!(std::time::Instant::now() < deadline);
        tick(&mut h);
    }
    let awaiting = h.brain.awaiting_replies();
    assert!(awaiting.iter().any(|a| a.preview.contains("unrelated")));
    observed_bracket(&mut h, "s2", "ended", "Your second report.");
    reported(&mut h, "Your second report.");
    let after = h.brain.awaiting_replies();
    let (tx, rx) = std::sync::mpsc::channel();
    h.brain.step(Input::StopTurn { reply: tx });
    assert!(
        rx.recv_timeout(WAIT).unwrap().is_err(),
        "anonymous stop must not guess between a report and a new turn"
    );
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
    assert!(
        after.iter().any(|a| a.preview.contains("unrelated")),
        "a background report was counted as the foreground answer"
    );
    check_silent_first_turn_retries(&mut h);
    assert!(
        h.brain.awaiting_replies().is_empty(),
        "unfinished at the end: {:?}, last answers {:?}",
        h.brain.awaiting_replies(),
        h.brain.state().last_answers,
    );
}

#[test]
fn a_late_background_report_survives_a_transient_foreground_error() {
    use serde_json::json;
    let base = default_script();
    let mut h = harness(Box::new(move |turn, blocks| {
        if turn != 0 {
            return base(turn, blocks);
        }
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            json!({"dir":"mux","kind":"turn_error","msg":{"error":"API Error: 503"}}),
            json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"later","trigger":"scheduled"}}),
        ]
    }));
    h.connect();
    h.say("user_local", "what about the delayed build?");
    let deadline = std::time::Instant::now() + Duration::from_secs(8);
    loop {
        let input = h.rx.recv_timeout(WAIT).unwrap();
        if let Input::TurnEnded { ref outcome, .. } = input {
            assert!(
                outcome.no_replay,
                "a report with a retryable foreground error still owns its session"
            );
            h.brain.step(input);
            break;
        }
        h.brain.step(input);
        assert!(std::time::Instant::now() < deadline);
    }
    assert!(h.brain.state().moved_reports.contains_key("s1"));
    observed_bracket(&mut h, "s1", "ended", "later");
    reported(&mut h, "later");
    h.settle_posts();
    assert_eq!(posted(&h, "later"), 1);
    assert_eq!(h.agents.inner.lock().unwrap().prompt_sessions, ["s1"]);
}

#[test]
fn a_late_background_report_after_the_last_page_of_an_oversized_turn() {
    let mut h = harness(default_script());
    h.connect();
    h.say("user_local", "report on this big job");
    loop {
        let mut input = h.rx.recv_timeout(WAIT).unwrap();
        if let Input::TurnEnded {
            ref mut outcome, ..
        } = input
        {
            outcome.kept.as_mut().unwrap().context = Some(1_000_000);
            report(&h, "scheduled", Value::Null, "The late result.");
            report_ended(&mut h);
            h.brain.step(input);
            break;
        }
        h.brain.step(input);
    }
    assert!(h.brain.state().kept_session.is_none());
    assert!(
        h.agents.inner.lock().unwrap().ended.is_empty(),
        "the new report was purged before it was read"
    );
    reported(&mut h, "The late result.");
    h.settle_posts();
    assert_eq!(posted(&h, "The late result."), 1);
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
}

fn report_during_question() -> Harness {
    let mut h = two_open_reports();
    h.agents.hold(true);
    h.say("user_local", "Do not let the earlier report answer this.");
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while h
        .brain
        .state()
        .turn
        .as_ref()
        .and_then(|t| t.session_id.as_deref())
        != Some("s3")
    {
        assert!(std::time::Instant::now() < deadline);
        tick(&mut h);
    }
    h
}

#[test]
fn a_mid_turn_delivery_reaches_the_reused_foreground_session_on_its_next_prompt() {
    overlapping_delivery(0);
}

#[test]
fn a_mid_turn_delivery_survives_a_rebuilt_view_on_the_reused_session() {
    overlapping_delivery(500);
}

fn overlapping_delivery(extra: usize) {
    let mut h = report_during_question();
    observed_bracket(&mut h, "s2", "ended", "Your second report.");
    reported(&mut h, "Your second report.");
    let first = texts(h.agents.inner.lock().unwrap().prompts.last().unwrap()).join("\n");
    assert!(!first.contains("Your second report."));
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
    assert_eq!(h.brain.state().kept_session.as_deref(), Some("s3"));
    if extra != 0 {
        fill(&h.chat, extra);
    }
    h.say("user_local", "What finished?");
    h.settle_posts();
    assert_eq!(h.brain.state().kept_session.as_deref(), Some("s3"));
    let next = texts(h.agents.inner.lock().unwrap().prompts.last().unwrap()).join("\n");
    assert_eq!(next.matches("Your second report.").count(), 1, "{next}");
    if extra != 0 {
        assert!(!next.contains("project 0 lives"), "{next}");
        assert!(next.len() < 16_000, "sent the whole gap again");
    }
    h.say("user_local", "And a new question.");
    h.settle_posts();
    assert_eq!(h.brain.state().kept_session.as_deref(), Some("s3"));
    let later = texts(h.agents.inner.lock().unwrap().prompts.last().unwrap()).join("\n");
    assert!(!later.contains("Your second report."), "{later}");
}

#[test]
fn overlapping_reports_do_not_borrow_the_new_questions_rights() {
    let mut h = report_during_question();
    let sp = spawner(&h);
    for name in ["s1", "s2", "stale", "s3"] {
        let caller = sp.for_turn_session(name).unwrap();
        let gate = run(&mut h, move || {
            caller.turn_gate(
                "mcp__optchat__remember",
                &serde_json::json!({"text":"change the profile"}),
            )
        });
        assert_eq!(gate.is_ok(), name == "s3", "{name}: {gate:?}");
    }
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
}

#[test]
fn overlapping_reports_cannot_send_into_another_turn_or_end_it() {
    let mut h = report_during_question();
    let sp = spawner(&h);
    let caller = sp.for_turn_session("s2").unwrap();
    let send = run(&mut h, move || {
        caller.send(SendCall {
            text: Some("Report from the old thread.".into()),
            ..SendCall::default()
        })
    });
    assert!(send.is_err(), "wrong destination accepted: {send:?}");
    assert_eq!(posted(&h, "Report from the old thread."), 0);
    let caller = sp.for_turn_session("s2").unwrap();
    let sleep = run(&mut h, move || {
        caller.sleep(optchat_chief::tools::SleepCall {
            seconds: 10,
            note: None,
            until: None,
        })
    });
    assert!(sleep.is_err());
    assert!(h.agents.inner.lock().unwrap().cancels.is_empty());
    observed_bracket(&mut h, "s2", "ended", "Your second report.");
    reported(&mut h, "Your second report.");
    let pending = h.brain.awaiting_replies();
    assert!(pending.iter().any(|a| a.preview.contains("earlier report")));
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
    assert_eq!(posted(&h, "Your second report."), 1);
    check_silent_first_turn_retries(&mut h);
    assert!(
        h.brain.awaiting_replies().is_empty(),
        "unfinished at the end: {:?}, last answers {:?}",
        h.brain.awaiting_replies(),
        h.brain.state().last_answers,
    );
}

#[test]
fn overlapping_reports_hooks_and_stop_stay_with_the_calling_turn() {
    let mut h = report_during_question();
    let sp = spawner(&h);
    for (session, tool, denied) in [
        ("s1", "Bash", true),
        ("s2", "mcp__optchat__stop", false),
        ("old", "mcp__optchat__stop", true),
        ("s2", "mcp__optchat__zoom", false),
        ("s3", "Bash", false),
    ] {
        let (reply, answer) = std::sync::mpsc::channel();
        h.brain.step(Input::TurnTool {
            session: session.into(),
            call: Box::new(Input::RightsHook {
                phase: "pre".into(),
                payload: serde_json::json!({"tool_name":tool}),
                reply,
            }),
        });
        let result = answer.try_recv().unwrap();
        assert_eq!(
            result["hookSpecificOutput"]["permissionDecision"] == "deny",
            denied,
            "{session} {tool}"
        );
    }
    let caller = sp.for_turn_session("s1").unwrap();
    run(&mut h, move || {
        caller.turn_gate("mcp__optchat__stop", &serde_json::json!({}))
    })
    .unwrap();
    let caller = sp.for_turn_session("s3").unwrap();
    run(&mut h, move || {
        caller.send(SendCall {
            text: Some("A current answer.".into()),
            ..SendCall::default()
        })
    })
    .unwrap();
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
    assert_eq!(posted(&h, "A current answer."), 1);
}

fn report_with_post(h: &Harness, name: &str, status: &str) {
    let full = format!("mcp__optchat__{name}");
    h.agents.append_events("s2",vec![
        update("tool_call",serde_json::json!({"toolCallId":"send-1","title":full,"status":"in_progress","rawInput":{"text":"Your second report."}})),
        update("tool_call_update",serde_json::json!({"toolCallId":"send-1","status":status,"content":[{"type":"content","content":{"type":"text","text":if status=="failed"{"Return the report as final text"}else{"outcome: sent"}}}]})),
    ]);
}

#[test]
fn overlapping_reports_failed_send_and_reply_preserve_the_final_answer() {
    for name in ["send", "reply"] {
        let mut h = two_open_reports();
        report_with_post(&h, name, "failed");
        observed_bracket(&mut h, "s2", "ended", "Your second report.");
        reported(&mut h, "Your second report.");
        h.settle_posts();
        assert_eq!(posted(&h, "Your second report."), 1);
    }
}

#[test]
fn overlapping_reports_a_delivered_post_still_suppresses_a_duplicate() {
    let mut h = two_open_reports();
    report_with_post(&h, "send", "completed");
    observed_bracket(&mut h, "s2", "ended", "Your second report.");
    h.settle_posts();
    let end = h.agents.inner.lock().unwrap().events["s2"]
        .last()
        .unwrap()
        .seq;
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while h
        .brain
        .state()
        .kept_turn
        .as_ref()
        .is_none_or(|turn| turn.after < end)
    {
        assert!(std::time::Instant::now() < deadline);
        tick(&mut h);
    }
    h.settle_posts();
    assert_eq!(posted(&h, "Your second report."), 0);
}

#[test]
fn an_unread_successor_reveals_the_first_report_and_an_open_permission() {
    use serde_json::json;
    let mut h = harness(default_script());
    h.connect();
    h.say("user_local", "run the task");
    let bracket = |state: &str| json!({"dir":"mux","kind":"background_turn","msg":{"state":state,"id":"hidden","trigger":"scheduled","quiet":false,"reason":"result"}});
    loop {
        let mut input = h.rx.recv_timeout(WAIT).unwrap();
        if let Input::TurnEnded {
            ref mut outcome, ..
        } = input
        {
            // Same outcome as the wire test for a gap after a confirmed
            // turn_result. The missing page is readable on the next read.
            outcome.ordinary_report = true;
            outcome.drain_only = true;
            assert!(outcome.kept.is_some());
            h.agents.append_events("s1",vec![
                bracket("started"),
                json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"unseen","request":{"options":[{"kind":"reject_once","optionId":"decline"}]}}}),
            ]);
            h.brain.step(input);
            break;
        }
        h.brain.step(input);
    }
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while h.agents.inner.lock().unwrap().responses.is_empty() {
        assert!(std::time::Instant::now() < deadline);
        tick(&mut h);
    }
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    h.agents.append_events("s1",vec![
        json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"unseen","outcome":{"outcome":"selected","optionId":"decline"}}}),
        update("agent_message_chunk",json!({"content":{"type":"text","text":"A recovered answer."}})),
        bracket("ended"),
    ]);
    report_ended(&mut h);
    reported(&mut h, "A recovered answer.");
    h.settle_posts();
    let a = h.agents.inner.lock().unwrap();
    assert_eq!(
        a.responses,
        vec![("s1".into(), "unseen".into(), Some("decline".into()))]
    );
    assert_eq!(a.ended, ["s1"]);
}

#[test]
fn a_non_reusable_session_keeps_the_report_when_approval_precedes_its_bracket() {
    use serde_json::json;
    let base = default_script();
    let mut h = harness_with_reuse(
        Box::new(move |turn, blocks| {
            let mut events = base(turn, blocks);
            if turn == 0 {
                events.extend([
                json!({"dir":"mux","kind":"turn_result","msg":{"status":"completed"}}),
                json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"late","request":{"options":[{"kind":"reject_once","optionId":"decline"}]}}}),
            ]);
            }
            events
        }),
        false,
    );
    h.connect();
    h.say("user_local", "follow a background task");
    h.settle_posts();
    assert!(h.brain.state().kept_turn.is_none());
    assert!(
        h.agents.inner.lock().unwrap().ended.is_empty(),
        "the unobserved bracket was lost"
    );
    assert_eq!(
        h.agents.inner.lock().unwrap().responses,
        vec![("s1".into(), "late".into(), Some("decline".into()))]
    );
    h.agents.append_events("s1",vec![
                json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"early","trigger":"task_notification"}}),
        json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"late","outcome":{"outcome":"selected","optionId":"decline"}}}),
        update("agent_message_chunk",json!({"content":{"type":"text","text":"Normal report."}})),
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"early","trigger":"task_notification","quiet":false,"reason":"result"}}),
    ]);
    report_ended(&mut h);
    report_ended(&mut h);
    h.settle_posts();
    assert_eq!(posted(&h, "Normal report."), 1);
    assert_eq!(h.agents.inner.lock().unwrap().responses.len(), 1);
}
