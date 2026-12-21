//! A Chief turn survives a lost acpmux connection and a harness that does
//! not start on the first try (user 2026-10-19: "(turn failed on
//! claude-sr2: the acpmux connection was lost during the turn) this error
//! happens very very often"). Every cmux NIGHTLY update relaunch hands the
//! acpmux daemon off (5 times on 2026-10-19), and the `sr2 claude` harness
//! exits while the sr2 gateway answers 502 or refuses. Neither may post a
//! failure or drop the user's message: the cut turn runs again on the
//! resume note once acpmux is back, and a failed `session/new` is tried
//! again with a backoff.

mod common;

use std::time::{Duration, Instant};

use common::*;
use optchat_chief::acpmux::AgentEvent;
use optchat_chief::brain::Input;
use serde_json::{Value, json};

/// Turn 0 is cut before its end (no `turn_end`: the harness was still at
/// work when the connection went); later turns run as the default does.
fn cut_first_script() -> Script {
    let full = default_script();
    Box::new(move |turn, blocks| {
        if turn == 0 {
            vec![
                json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
                update(
                    "agent_message_chunk",
                    json!({"content": {"type": "text", "text": "Checking."}}),
                ),
            ]
        } else {
            full(turn, blocks)
        }
    })
}

/// Every turn is cut before its end.
fn cut_always_script() -> Script {
    Box::new(|_, _| {
        vec![
            json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
            update(
                "agent_message_chunk",
                json!({"content": {"type": "text", "text": "Checking."}}),
            ),
        ]
    })
}

/// Steps every input that arrives within `quiet` of the last one.
fn drain(h: &mut Harness, quiet: Duration) {
    while let Ok(input) = h.rx.recv_timeout(quiet) {
        h.brain.step(input);
    }
}

fn prompt_text(h: &Harness, n: usize) -> String {
    Value::Array(h.agents.inner.lock().unwrap().prompts[n].clone()).to_string()
}

fn failures(h: &Harness) -> Vec<String> {
    h.owner
        .lock()
        .unwrap()
        .sends()
        .into_iter()
        .map(|(_, text)| text)
        .filter(|t| t.contains("turn failed") || t.contains("connection was lost"))
        .collect()
}

#[test]
fn a_reconnect_before_the_worker_finishes_still_honors_stop() {
    reconnect_before_worker_end(true, false, false);
}

#[test]
fn a_reconnect_before_the_worker_finishes_does_not_wait_for_another_up() {
    reconnect_before_worker_end(false, false, false);
}

#[test]
fn a_reconnect_after_a_refusal_folds_the_old_tool_before_the_correction() {
    reconnect_before_worker_end(false, true, false);
}

#[test]
fn a_replacement_waits_for_a_failed_adoption_to_retry_on_the_same_link() {
    reconnect_before_worker_end(false, true, true);
}

fn reconnect_before_worker_end(stop: bool, correct: bool, retry: bool) {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "check a long task");
    h.step_to_prompts(1);
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    let ended = loop {
        match h.rx.recv_timeout(WAIT).unwrap() {
            input @ Input::TurnEnded { .. } => break input,
            input => h.brain.step(input),
        }
    };
    if correct {
        // The old worker lost its link before the user's correction.
        // This steer receives an explicit refusal.
        {
            let mut agent = h.agents.inner.lock().unwrap();
            agent.steering = true;
            agent.steer_refused = true;
        }
        h.say("user_local", "new plan after reconnect");
        loop {
            let input = h.rx.recv_timeout(WAIT).unwrap();
            if matches!(input, Input::Steered { .. }) {
                h.brain.step(input);
                break;
            }
            h.brain.step(input);
        }
    }
    if stop {
        let (reply, answer) = std::sync::mpsc::channel();
        h.brain.step(Input::Stop { reply });
        assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    }
    h.brain.step(Input::from(AgentEvent::Down));
    {
        let mut agent = h.agents.inner.lock().unwrap();
        agent.lose = false;
        agent.session_status.insert(
            session.clone(),
            if stop || correct { "running" } else { "idle" }.into(),
        );
    }
    h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    assert!(h.brain.state().orphans.is_empty());
    if retry {
        h.agents.inner.lock().unwrap().end_error = Some("temporary kill failure".into());
    }
    h.brain.step(ended);
    drain(&mut h, Duration::from_millis(250));
    if retry {
        assert_eq!(
            h.agents.inner.lock().unwrap().prompts.len(),
            1,
            "old tool still active"
        );
        assert!(!h.brain.state().orphans.is_empty());
        h.agents.inner.lock().unwrap().end_error = None;
        let deadline = Instant::now() + Duration::from_secs(5);
        while !h.brain.state().orphans.is_empty() {
            let at = h.brain.next_timer().expect("adoption must retry");
            assert!(at <= deadline);
            std::thread::sleep(at.saturating_duration_since(Instant::now()));
            h.brain.on_timer();
        }
        h.settle_posts();
    }
    let inner = h.agents.inner.lock().unwrap();
    assert!(inner.ended.contains(&session), "lost session was stranded");
    assert!(h.brain.state().orphans.is_empty());
    assert_eq!(inner.prompts.len(), if stop { 1 } else { 2 });
    if correct {
        let close = inner
            .calls
            .iter()
            .position(|c| c == &format!("end {session}"));
        let next_prompt = inner
            .calls
            .iter()
            .rposition(|c| c.starts_with("prompt "))
            .unwrap();
        assert!(close.is_some_and(|i| i < next_prompt), "{:?}", inner.calls);
        let next = serde_json::to_string(&inner.prompts[1]).unwrap();
        assert_eq!(next.matches("new plan after reconnect").count(), 1);
        assert_eq!(h.brain.state().last_answers.len(), 2);
    }
    assert!(failures(&h).is_empty());
}

#[test]
fn a_turn_cut_by_a_lost_acpmux_connection_resumes_when_acpmux_is_back() {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "please summarize the inbox");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    // The app's update relaunch hands the daemon off: the link goes down,
    // then the running turn hears that its connection is lost.
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    drain(&mut h, Duration::from_millis(500));

    assert!(
        failures(&h).is_empty(),
        "no failure posted: {:?}",
        failures(&h)
    );
    assert_eq!(
        h.agents.inner.lock().unwrap().prompts.len(),
        1,
        "nothing starts while acpmux is down"
    );
    // The cut turn is saved to run again, also across a host restart.
    let rows = h.chat.state_prefix("host/").unwrap();
    assert!(
        rows.iter()
            .any(|(k, v)| k == "host/resumes" && v.contains("please summarize the inbox")),
        "{rows:?}"
    );

    // The next daemon is up: the cut turn runs again on the resume note.
    h.connect();
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 2);
    let resumed = prompt_text(&h, 1);
    assert!(resumed.contains("nothing was lost: go on"), "{resumed}");
    assert!(resumed.contains("please summarize the inbox"), "{resumed}");
    let sends = h.owner.lock().unwrap().sends();
    assert!(
        sends.iter().any(|(_, t)| t.contains("answer 1")),
        "the resumed turn answers: {sends:?}"
    );
    assert!(failures(&h).is_empty(), "{:?}", failures(&h));
}

#[test]
fn a_harness_that_closes_at_session_start_is_started_again() {
    let mut h = Harness::new(default_script());
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_errors_once
        .push_back("session/new: agent process closed".into());
    h.connect();
    h.say("user_local", "hi");
    h.settle_posts();
    assert!(failures(&h).is_empty(), "{:?}", failures(&h));
    let sends = h.owner.lock().unwrap().sends();
    assert!(
        sends.iter().any(|(_, t)| t.contains("answer 0")),
        "{sends:?}"
    );
}

#[test]
fn an_upstream_error_at_session_start_is_tried_again_with_a_backoff() {
    let mut h = Harness::new(default_script());
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner
            .session_errors_once
            .push_back("session/new: API Error: 502 upstream request failed".into());
        inner
            .session_errors_once
            .push_back("session/new: API Error: Connection refused (ECONNREFUSED)".into());
    }
    let began = Instant::now();
    h.connect();
    h.say("user_local", "hi");
    h.settle_posts();
    assert!(failures(&h).is_empty(), "{:?}", failures(&h));
    let sends = h.owner.lock().unwrap().sends();
    assert!(
        sends.iter().any(|(_, t)| t.contains("answer 0")),
        "{sends:?}"
    );
    // Two retries wait between them (no tight loop against a failing upstream).
    assert!(
        began.elapsed() >= Duration::from_millis(500),
        "{:?}",
        began.elapsed()
    );
}

#[test]
fn a_setup_error_at_session_start_fails_at_once() {
    let mut h = Harness::new(default_script());
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_errors_once
        .push_back("session/new: env key X is not one a session may set".into());
    h.connect();
    h.say("user_local", "hi");
    h.settle_posts();
    let failed = failures(&h);
    assert_eq!(failed.len(), 1, "{failed:?}");
    assert!(failed[0].contains("env key X"), "{failed:?}");
}

#[test]
fn a_connection_that_keeps_dropping_fails_the_turn_after_a_few_resumes() {
    let mut h = Harness::new(cut_always_script());
    h.agents.inner.lock().unwrap().lose_always = true;
    h.connect();
    h.say("user_local", "hi");
    // Each loss is followed by the next daemon coming up.
    for _ in 0..6 {
        drain(&mut h, Duration::from_millis(500));
        if h.brain.is_idle() {
            break;
        }
        h.connect();
    }
    h.settle_posts();
    let prompts = h.agents.inner.lock().unwrap().prompts.len();
    assert_eq!(prompts, 4, "resumed 3 times, not forever");
    let failed = failures(&h);
    assert_eq!(failed.len(), 1, "{failed:?}");
    assert!(failed[0].contains("connection was lost"), "{failed:?}");
}

/// Steps inputs and fires due timers until the brain is idle with no timer.
fn settle_with_timers(h: &mut Harness) {
    let deadline = Instant::now() + WAIT;
    loop {
        assert!(Instant::now() < deadline, "the brain did not settle");
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
            h.brain.step(input);
            continue;
        }
        match h.brain.next_timer() {
            Some(at) => {
                std::thread::sleep(at.saturating_duration_since(Instant::now()));
                h.brain.on_timer();
            }
            None if h.brain.is_idle() => return,
            None => {}
        }
    }
}

#[test]
fn a_turn_cut_by_an_upstream_502_runs_again_after_a_backoff() {
    let mut h = Harness::new(cut_first_script());
    h.brain
        .set_upstream_resume_backoff(vec![Duration::from_millis(300)]);
    h.agents.inner.lock().unwrap().answer_error =
        Some("API Error: 502 upstream request failed. This is a server-side issue".into());
    h.connect();
    h.say("user_local", "check the build");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    let began = Instant::now();
    settle_with_timers(&mut h);
    assert!(failures(&h).is_empty(), "{:?}", failures(&h));
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 2);
    let resumed = prompt_text(&h, 1);
    assert!(resumed.contains("check the build"), "{resumed}");
    assert!(
        began.elapsed() >= Duration::from_millis(300),
        "it waits out the backoff"
    );
    let sends = h.owner.lock().unwrap().sends();
    assert!(
        sends.iter().any(|(_, t)| t.contains("answer 1")),
        "{sends:?}"
    );
}

/// An update relaunch (a248, 2026-10-20): the app stops the Chief's acpmux
/// first (the running turn hears its link is lost), then stops the host.
/// The next host resumes the cut turn once and answers it once.
#[test]
fn a_turn_cut_by_an_update_relaunch_resumes_in_the_next_host() {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "tell a187 to rebase");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    drain(&mut h, Duration::from_millis(500));
    assert!(failures(&h).is_empty(), "{:?}", failures(&h));
    // The host stops before the next daemon is up.
    let Harness {
        dir,
        chat,
        owner,
        brain,
        ..
    } = h;
    drop(brain);
    chat.shutdown();
    drop(chat);
    let mut h = Harness::in_dir(dir, default_script(), owner);
    h.connect();
    h.settle_posts();
    let prompts = h.agents.inner.lock().unwrap().prompts.len();
    assert_eq!(prompts, 1, "the next host runs the cut turn once");
    let resumed = prompt_text(&h, 0);
    assert!(resumed.contains("nothing was lost: go on"), "{resumed}");
    assert!(resumed.contains("tell a187 to rebase"), "{resumed}");
    let sends = h.owner.lock().unwrap().sends();
    assert_eq!(sends.len(), 1, "answered once: {sends:?}");
    assert!(failures(&h).is_empty(), "{:?}", failures(&h));
}

/// The user, 2026-10-20: "(turn failed on claude: the acpmux connection was
/// lost during the turn) i see this error every time i update cmux". An
/// update relaunch mid-turn shows no error anywhere: no failed reply, and
/// the cut turn's run record does not say "failed" with the error.
#[test]
fn an_update_relaunch_mid_turn_shows_no_error_in_the_run() {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "what changed today?");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    drain(&mut h, Duration::from_millis(500));
    h.connect();
    h.settle_posts();
    let runs = h.owner.lock().unwrap().runs.clone();
    assert!(!runs.is_empty(), "the turns wrote run records");
    let shown: Vec<&Value> = runs
        .iter()
        .filter(|r| {
            r["status"] == "failed"
                || r["error"]
                    .as_str()
                    .is_some_and(|e| e.contains("connection was lost"))
        })
        .collect();
    assert!(
        shown.is_empty(),
        "no run shows the lost connection: {shown:?}"
    );
    assert!(failures(&h).is_empty(), "{:?}", failures(&h));
    let sends = h.owner.lock().unwrap().sends();
    assert!(
        sends.iter().any(|(_, t)| t.contains("answer 1")),
        "{sends:?}"
    );
}

#[test]
fn terminal_output_first_seen_during_a_failed_adoption_survives_the_retry() {
    use optchat_chief::turn::{Orphan, adopt_orphan};

    let h = Harness::new(default_script());
    let orphan = Orphan {
        session: "pi-restore".into(),
        after: 0,
        owner_stopped: false,
    };
    h.agents.append_events(
        &orphan.session,
        vec![
            update(
                "tool_call",
                json!({"toolCallId":"x","title":"Bash","rawInput":{"command":"receipt"}}),
            ),
            update(
                "tool_call_update",
                json!({"toolCallId":"x","status":"in_progress",
                    "_meta":{"terminal_output":{"terminal_id":"x","data":"first-part"}}}),
            ),
        ],
    );
    h.agents.inner.lock().unwrap().end_error = Some("temporary kill failure".into());
    let adopt = || adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {});
    assert!(adopt().is_err());
    // An unchanged retry must not drop the cursor either.
    assert!(adopt().is_err());
    h.agents.append_events(
        &orphan.session,
        vec![update(
            "tool_call_update",
            json!({"toolCallId":"x","status":"completed","rawOutput":{"exit_code":0}}),
        )],
    );
    h.agents.inner.lock().unwrap().end_error = None;
    adopt().unwrap();
    let log = h.log();
    assert_eq!(
        log.iter().filter(|(_, t)| t.contains("first-part")).count(),
        1,
        "{log:?}"
    );
    assert_eq!(log.iter().filter(|(k, _)| k == "tool").count(), 1);
    assert_eq!(
        log.iter()
            .filter(|(k, t)| k == "echo" && t == "first-part")
            .count(),
        1,
        "{log:?}"
    );
    assert!(h.chat.state_prefix("fold-terminal/").unwrap().is_empty());
}

#[test]
fn terminal_output_before_link_loss_is_in_the_adopted_result_once() {
    recover_bound_terminal("c");
}

#[test]
fn terminal_output_with_a_distinct_binding_survives_adoption() {
    recover_bound_terminal("pty-37");
}

fn recover_bound_terminal(terminal: &'static str) {
    let fallback = default_script();
    let mut h = Harness::new(Box::new(move |turn, blocks| {
        if turn > 0 {
            return fallback(turn, blocks);
        }
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            update(
                "tool_call",
                json!({"toolCallId":"c","title":"Bash","rawInput":{"command":"receipt"},"content":[{"type":"terminal","terminalId":terminal}]}),
            ),
            update(
                "tool_call_update",
                json!({"toolCallId":"c","status":"in_progress",
                    "_meta":{"terminal_output":{"terminal_id":terminal,"data":"receipt-81-"}}}),
            ),
        ]
    }));
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "collect the receipt");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    // The script installs the call and output together. Wake the held
    // reader without adding another event out of order.
    h.agents.push_events(&session, vec![]);
    let deadline = Instant::now() + Duration::from_secs(10);
    while optchat_chief::state::folded(&h.chat, &session) < 3 {
        assert!(Instant::now() < deadline);
        drain(&mut h, Duration::from_millis(10));
    }
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    while !h.brain.state().orphans.iter().any(|o| o.session == session) {
        let input = h.rx.recv_timeout(WAIT).unwrap();
        h.brain.step(input);
    }
    h.agents.append_events(
        &session,
        vec![
            update(
                "tool_call_update",
                json!({"toolCallId":"c","status":"completed","rawOutput":{"exit_code":0},
                    "_meta":{"terminal_output":{"terminal_id":terminal,"data":"tail"}}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{}}),
        ],
    );
    h.connect();
    h.settle_posts();
    let log = h.log();
    assert_eq!(
        log.iter()
            .filter(|(k, t)| k == "echo" && t == "receipt-81-tail")
            .count(),
        1,
        "{log:?}"
    );
    assert_eq!(
        log.iter()
            .filter(|(k, t)| k == "tool" && t.contains("receipt"))
            .count(),
        1
    );
    assert!(h.chat.state_prefix("fold-terminal/").unwrap().is_empty());
}

/// The user, 2026-10-20: "updates must never cut Chief". An update hands the
/// acpmux daemon off, but the turn's harness runs in an agent host the next
/// daemon adopts: the turn goes on. The Chief must not end that adopted
/// session (its work would be lost and done again); it waits for the turn
/// to end, folds all of it into the memory, and only then runs the resume.
#[test]
fn a_turn_the_next_daemon_adopted_runs_to_its_end_and_is_not_ended() {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "rebase a187 and report");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    drain(&mut h, Duration::from_millis(500));
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert(session.clone(), "running".into());
    // The next daemon is up and has adopted the session: it still runs.
    h.connect();
    drain(&mut h, Duration::from_millis(300));
    {
        let inner = h.agents.inner.lock().unwrap();
        assert!(
            !inner.ended.contains(&session),
            "the adopted turn is not ended while it runs: {:?}",
            inner.ended
        );
        assert_eq!(inner.prompts.len(), 1, "no turn starts while it runs");
    }
    // The adopted turn finishes on its own.
    h.agents.append_events(
        &session,
        vec![
            update(
                "agent_message_chunk",
                json!({"content": {"type": "text", "text": "a187 rebased and pushed"}}),
            ),
            json!({"dir": "mux", "kind": "turn_end", "msg": {}}),
        ],
    );
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert(session.clone(), "idle".into());
    let idle: cmux_chief::acp::SessionSummary = serde_json::from_value(json!({
        "sessionId": session, "name": "turn", "harness": "claude", "cwd": "/", "status": "idle",
    }))
    .unwrap();
    h.brain.step(Input::from(AgentEvent::SessionChanged(idle)));
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().ended.contains(&session));
    let log = h.log();
    assert!(
        log.iter()
            .any(|(_, t)| t.contains("a187 rebased and pushed")),
        "the adopted turn's work is in the memory"
    );
    assert!(failures(&h).is_empty(), "{:?}", failures(&h));
}

/// Leo, 2026-11-03, after an app restart left his message unread for
/// minutes: "why does this happen? the app restart/tui restart ?". A
/// turn the next daemon adopted holds every new turn until it ends (up to
/// `ORPHAN_WAIT`); a person's message must not wait for it. It folds and
/// ends that turn at once, and the next turn reads the message.
#[test]
fn a_persons_message_does_not_wait_for_an_adopted_turn() {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "rebase a187 and report");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    drain(&mut h, Duration::from_millis(500));
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert(session.clone(), "running".into());
    h.connect();
    drain(&mut h, Duration::from_millis(300));
    assert_eq!(
        h.agents.inner.lock().unwrap().prompts.len(),
        1,
        "the adopted turn still runs"
    );
    let asked = h.say("user_local", "are you there?");
    {
        let inner = h.agents.inner.lock().unwrap();
        assert!(
            inner.ended.contains(&session),
            "the adopted turn is folded and ended for the message: {:?}",
            inner.ended
        );
    }
    let started = Instant::now();
    while h.agents.inner.lock().unwrap().prompts.len() < 2 {
        assert!(
            started.elapsed() < Duration::from_secs(10),
            "no turn took the message"
        );
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(50)) {
            h.brain.step(input);
        }
    }
    h.settle_posts();
    assert!(
        h.owner
            .lock()
            .unwrap()
            .cursors()
            .iter()
            .any(|c| *c >= asked.seq),
        "the message is read"
    );
    assert!(failures(&h).is_empty(), "{:?}", failures(&h));
}

/// The same, when the message comes before the agent link is back (it
/// was sent while the app restarted): the adoption that follows does not
/// wait for the turn either (router review of #33216).
#[test]
fn a_message_sent_during_the_restart_does_not_wait_for_an_adopted_turn() {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "rebase a187 and report");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    drain(&mut h, Duration::from_millis(500));
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert(session.clone(), "running".into());
    let asked = h.say("user_local", "are you there?");
    h.connect();
    assert!(
        h.agents.inner.lock().unwrap().ended.contains(&session),
        "the adopted turn is folded and ended for the waiting message"
    );
    let started = Instant::now();
    while h.agents.inner.lock().unwrap().prompts.len() < 2 {
        assert!(
            started.elapsed() < Duration::from_secs(10),
            "no turn took the message"
        );
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(50)) {
            h.brain.step(input);
        }
    }
    h.settle_posts();
    assert!(
        h.owner
            .lock()
            .unwrap()
            .cursors()
            .iter()
            .any(|c| *c >= asked.seq),
        "the message is read"
    );
    assert!(failures(&h).is_empty(), "{:?}", failures(&h));
}

/// Steps the brain until it stops (a fatal), at most `within`.
fn until_stopped(h: &mut Harness, within: Duration) -> String {
    let deadline = Instant::now() + within;
    while h.brain.fatal().is_none() {
        assert!(Instant::now() < deadline, "the host did not stop");
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(50)) {
            h.brain.step(input);
        }
    }
    h.brain.fatal().unwrap().to_owned()
}

/// The user, 2026-10-20: updates must never cut the Chief. An update asks
/// the Chief host to hand off when idle (SIGUSR1): the running turn goes on
/// to its end, no new turn starts, and the host stops; the next host
/// answers the message that came in meanwhile.
#[test]
fn a_handoff_when_idle_lets_the_running_turn_end_before_the_host_stops() {
    let mut h = Harness::new(default_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "tell a187 to rebase");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    h.brain.step(Input::HandoffWhenIdle);
    assert!(h.brain.fatal().is_none(), "the host waits for its turn");
    h.say("user_local", "and then a188");
    h.agents.hold(false);
    h.agents.release();
    let fatal = until_stopped(&mut h, Duration::from_secs(10));
    assert!(
        fatal.contains(optchat_chief::brain::HANDOFF_WHEN_IDLE),
        "{fatal}"
    );
    assert_eq!(
        h.agents.inner.lock().unwrap().prompts.len(),
        1,
        "no turn starts after the handoff request"
    );
    let sends = h.owner.lock().unwrap().sends();
    assert!(
        sends.iter().any(|(_, t)| t.contains("answer 0")),
        "{sends:?}"
    );
    assert!(failures(&h).is_empty(), "{:?}", failures(&h));
    let Harness {
        dir,
        chat,
        owner,
        brain,
        ..
    } = h;
    drop(brain);
    chat.shutdown();
    drop(chat);
    let mut h = Harness::in_dir(dir, default_script(), owner);
    h.connect();
    h.settle_posts();
    let prompts = h.agents.inner.lock().unwrap().prompts.len();
    assert_eq!(prompts, 1, "the next host answers the waiting message");
    let text = prompt_text(&h, 0);
    assert!(text.contains("and then a188"), "{text}");
    assert!(
        !text.contains("nothing was lost"),
        "no turn was cut: {text}"
    );
    assert!(failures(&h).is_empty(), "{:?}", failures(&h));
}

/// A handoff request on a host with no turn stops it at once.
#[test]
fn a_handoff_when_idle_stops_an_idle_host_at_once() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "hello");
    h.settle_posts();
    h.brain.step(Input::HandoffWhenIdle);
    let fatal = h.brain.fatal().map(str::to_owned).unwrap_or_default();
    assert!(
        fatal.contains(optchat_chief::brain::HANDOFF_WHEN_IDLE),
        "{fatal:?}"
    );
}

/// A turn that does not end by the handoff deadline does not keep the old
/// acpmux forever: the host stops, and the next host adopts the turn.
#[test]
fn a_handoff_when_idle_stops_the_host_at_its_deadline() {
    let mut h = Harness::new(default_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "a long task");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    h.brain.set_handoff_deadline(Duration::from_millis(200));
    h.brain.step(Input::HandoffWhenIdle);
    assert!(h.brain.fatal().is_none());
    let deadline = Instant::now() + Duration::from_secs(10);
    while h.brain.fatal().is_none() {
        assert!(
            Instant::now() < deadline,
            "the host did not stop at its deadline"
        );
        let at = h.brain.next_timer().expect("a handoff deadline timer");
        std::thread::sleep(at.saturating_duration_since(Instant::now()));
        h.brain.on_timer();
    }
    let fatal = h.brain.fatal().unwrap();
    assert!(
        fatal.contains(optchat_chief::brain::HANDOFF_WHEN_IDLE),
        "{fatal}"
    );
}

#[test]
fn an_unreadable_terminal_cursor_does_not_defeat_stop_or_purge_a_live_orphan() {
    use optchat_chief::turn::{Orphan, adopt_orphan};

    let h = Harness::new(default_script());
    let mut orphan = Orphan {
        session: "pi-cursor".into(),
        after: 3,
        owner_stopped: false,
    };
    let key = "fold-terminal/pi-cursor";
    let db = rusqlite::Connection::open(h.chat.db_path()).unwrap();
    db.execute("INSERT INTO state (key,value) VALUES (?1,x'FF')", [key])
        .unwrap();
    let adopt = |o: &Orphan| adopt_orphan(&*h.agents, &h.chat, o, &|_| {});
    assert!(adopt(&orphan).unwrap_err().contains("cursor"));
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    assert!(h.chat.state(key).is_err());

    orphan.owner_stopped = true;
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.cancel_errors_once.push_back("cannot cancel".into());
        a.end_error = Some("cannot kill".into());
    }
    assert_eq!(adopt(&orphan).unwrap_err(), "cannot kill");
    assert!(h.chat.state(key).is_err());
    h.agents.inner.lock().unwrap().end_error = None;
    adopt(&orphan).unwrap();
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["pi-cursor"]);
    assert_eq!(h.chat.state(key).unwrap(), None);
    assert!(h.log().is_empty());
}

#[test]
fn an_orphan_keeps_its_session_and_cursor_on_a_failed_receipt_write() {
    use optchat_chief::turn::{Orphan, adopt_orphan};
    let h = Harness::new(default_script());
    let orphan = Orphan {
        session: "pi-rollback".into(),
        after: 2,
        owner_stopped: false,
    };
    h.agents.append_events(
        &orphan.session,
        vec![
            update(
                "tool_call",
                json!({"toolCallId":"x","title":"Bash","rawInput":{"command":"receipt"}}),
            ),
            update(
                "tool_call_update",
                json!({"toolCallId":"x","status":"in_progress",
                    "_meta":{"terminal_output":{"terminal_id":"x","data":"retained"}}}),
            ),
            update(
                "tool_call_update",
                json!({"toolCallId":"x","status":"completed","rawOutput":{"exit_code":0}}),
            ),
        ],
    );
    let key = "fold-terminal/pi-rollback";
    h.chat.put_state(&[(key.into(), Some("0".into()))]).unwrap();
    let db = rusqlite::Connection::open(h.chat.db_path()).unwrap();
    db.execute_batch("CREATE TRIGGER fail_echo BEFORE INSERT ON messages BEGIN SELECT RAISE(FAIL, 'simulated write error'); END;").unwrap();
    let result = adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {});
    assert!(result.is_err(), "session removed after rollback");
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    assert_eq!(h.chat.state(key).unwrap().as_deref(), Some("0"));
    assert!(h.log().is_empty());
}

#[test]
fn forced_adoption_preserves_partial_output_without_claiming_success() {
    use optchat_chief::turn::{Orphan, adopt_orphan};

    let h = Harness::new(default_script());
    let orphan = Orphan {
        session: "pi-incomplete".into(),
        after: 0,
        owner_stopped: false,
    };
    h.agents.append_events(
        &orphan.session,
        vec![
            update(
                "tool_call",
                json!({"toolCallId":"x","title":"Bash","rawInput":{"command":"receipt"}}),
            ),
            update(
                "tool_call_update",
                json!({"toolCallId":"x","status":"in_progress",
                    "_meta":{"terminal_output":{"terminal_id":"x","data":"already-created-23"}}}),
            ),
        ],
    );
    let adopt = || adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {});
    h.agents.inner.lock().unwrap().end_error = Some("temporary failure".into());
    assert!(adopt().is_err());
    h.agents.append_events(
        &orphan.session,
        vec![json!({"dir":"mux","kind":"status","msg":{}})],
    );
    assert!(adopt().is_err());
    h.agents.inner.lock().unwrap().end_error = None;
    adopt().unwrap();
    let log = h.log();
    let matching: Vec<_> = log
        .iter()
        .filter(|(_, t)| t.contains("already-created-23"))
        .collect();
    assert_eq!(matching.len(), 1, "{log:?}");
    let (k, text) = matching[0];
    assert_eq!(k, "echo");
    assert!(text.contains("incomplete"), "{text}");
    assert!(h.chat.state_prefix("fold-terminal/").unwrap().is_empty());
}

#[test]
fn staged_terminal_output_survives_a_crash_between_close_and_publication() {
    use optchat_chief::turn::{Orphan, adopt_orphan};
    let dir = tempfile::tempdir().unwrap();
    let agents = FakeAgents::new(default_script());
    let orphan = Orphan {
        session: "pi-staged".into(),
        after: 0,
        owner_stopped: false,
    };
    agents.append_events(
        &orphan.session,
        vec![update(
            "tool_call_update",
            json!({"toolCallId":"x","status":"in_progress",
                "_meta":{"terminal_output":{"terminal_id":"x","data":"tracked-33"}}}),
        )],
    );
    {
        let chat = open_chat(dir.path());
        let db = rusqlite::Connection::open(chat.db_path()).unwrap();
        db.execute_batch("CREATE TRIGGER fail_publish BEFORE INSERT ON messages BEGIN SELECT RAISE(FAIL, 'interrupted'); END;").unwrap();
        assert!(adopt_orphan(&*agents, &chat, &orphan, &|_| {}).is_err());
        assert_eq!(agents.inner.lock().unwrap().ended, ["pi-staged"]);
        db.execute_batch("DROP TRIGGER fail_publish;").unwrap();
    }
    agents.inner.lock().unwrap().events_error = Some("events: no session matches pi-staged".into());
    let chat = open_chat(dir.path());
    for _ in 0..2 {
        adopt_orphan(&*agents, &chat, &orphan, &|_| {}).unwrap();
    }
    assert_eq!(chat.status().messages, 1);
    let (kind, echo) = chat.message(0).unwrap();
    assert_eq!(kind.as_str(), "echo");
    assert!(echo.contains("tracked-33") && echo.contains("incomplete"));
    assert!(chat.state_prefix("fold-partial/").unwrap().is_empty());
    assert!(chat.state_prefix("fold-terminal/").unwrap().is_empty());
}

#[test]
fn a_failed_receipt_write_stops_the_host_for_clean_recovery() {
    let mut h = Harness::new(default_script());
    h.connect();
    let db = rusqlite::Connection::open(h.chat.db_path()).unwrap();
    db.execute_batch("CREATE TRIGGER fail_live_echo BEFORE INSERT ON messages WHEN NEW.kind='echo' BEGIN SELECT RAISE(FAIL,'temporary write failure'); END;").unwrap();
    h.say("user_local", "do it once");
    h.step_to_prompts(1);
    let end = Instant::now() + WAIT;
    while h.brain.state().turn.is_some() && h.brain.fatal().is_none() {
        assert!(Instant::now() < end);
        h.poll_step();
    }
    db.execute_batch("DROP TRIGGER fail_live_echo;").unwrap();
    assert!(h.chat.status().fatal.is_some());
    assert_eq!(h.brain.state().orphans.len(), 1);
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    assert!(
        h.brain.fatal().is_some(),
        "the failed writer cannot adopt its own orphan"
    );
}

#[test]
fn a_correction_waits_for_a_known_live_tool_across_a_history_outage() {
    check_blind_correction(false, false);
}

#[test]
fn a_correction_waits_for_a_hidden_approval_during_a_history_outage() {
    check_blind_correction(true, false);
}

#[test]
fn a_correction_waits_for_a_hidden_successor_during_a_history_outage() {
    check_blind_correction(false, true);
}

fn check_blind_correction(permission: bool, successor: bool) {
    let dir = tempfile::tempdir().unwrap();
    let mut cfg = settings(dir.path());
    cfg.turn_idle_limit = Some(Duration::from_millis(300));
    cfg.turn_limit = Some(Duration::from_secs(24));
    let owner = std::sync::Arc::new(std::sync::Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    let script = default_script();
    let mut h = Harness::configured(
        dir,
        Box::new(move |turn, blocks| {
            if turn > 0 {
                return script(turn, blocks);
            }
            vec![
                json!({"dir":"mux","kind":"turn_started","msg":{}}),
                update(
                    "tool_call",
                    json!({"toolCallId":"update","title":"Bash","status":"in_progress","rawInput":{"command":"perform-once"}}),
                ),
            ]
        }),
        owner,
        cfg,
        std::sync::Arc::new(|_| {}),
    );
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "run the job");
    h.step_to_prompts(1);
    h.agents.push_events("s1", vec![]);
    let end = Instant::now() + WAIT;
    while optchat_chief::state::folded(&h.chat, "s1") < 2 {
        assert!(Instant::now() < end);
        drain(&mut h, Duration::from_millis(10));
    }
    // The approval or the start of the second job is on the
    // unread side of the cursor when the owner corrects the task.
    if permission || successor {
        let first = if permission {
            json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"p9","request":{"toolCall":{"toolCallId":"update"}}}})
        } else {
            update(
                "tool_call_update",
                json!({"toolCallId":"update","status":"completed","rawOutput":"first done"}),
            )
        };
        h.agents.push_events("s1", vec![first]);
        while optchat_chief::state::folded(&h.chat, "s1") < 3 {
            assert!(Instant::now() < end);
            drain(&mut h, Duration::from_millis(10));
        }
    }
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.events_error = Some("history temporarily unavailable".into());
        a.steering = true;
        a.steer_refused = true;
    }
    if permission {
        h.agents.append_events("s1",vec![json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"p9","outcome":{"outcome":"selected","optionId":"yes"}}})]);
    } else if successor {
        h.agents.append_events("s1",vec![update("tool_call", json!({"toolCallId":"second","title":"Bash","status":"in_progress","rawInput":{"command":"perform-second-once"}}))]);
    }
    h.say("user_local", "change the report, wait for the job");
    h.agents.push_events("s1", vec![]);
    let through = Instant::now() + Duration::from_secs(11);
    while Instant::now() < through {
        drain(&mut h, Duration::from_millis(40));
        if h.brain.next_timer().is_some_and(|at| at <= Instant::now()) {
            h.brain.on_timer();
        }
    }
    h.agents.inner.lock().unwrap().events_error = None;
    h.agents.push_events("s1", vec![]);
    let check_until = Instant::now() + Duration::from_secs(2);
    while Instant::now() < check_until {
        drain(&mut h, Duration::from_millis(40));
        if h.brain.next_timer().is_some_and(|at| at <= Instant::now()) {
            h.brain.on_timer();
        }
    }
    assert!(
        h.agents.inner.lock().unwrap().ended.is_empty(),
        "the correction killed the running job"
    );
    assert!(h.brain.state().turn.is_some());
    h.agents.push_events(
        "s1",
        vec![
            update(
                "tool_call_update",
                json!({"toolCallId":if successor {"second"} else {"update"},"status":"completed","rawOutput":"job-421"}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{}}),
        ],
    );
    h.agents.hold(false);
    h.agents.release();
    h.settle();
    assert_eq!(
        h.log()
            .iter()
            .filter(|(k, v)| k == "echo" && v.contains("job-421"))
            .count(),
        1
    );
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 2);
    assert!(prompt_text(&h, 1).contains("change the report"));
}

#[test]
fn an_owner_stop_with_a_failed_receipt_write_keeps_the_log_for_recovery() {
    let mut h = Harness::new(default_script());
    h.agents.hold(true);
    h.connect();
    let db = rusqlite::Connection::open(h.chat.db_path()).unwrap();
    db.execute_batch("CREATE TRIGGER fail_live_echo BEFORE INSERT ON messages WHEN NEW.kind='echo' BEGIN SELECT RAISE(FAIL,'temporary write failure'); END;").unwrap();
    h.say("user_local", "do it once");
    h.step_to_prompts(1);
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    let end = Instant::now() + WAIT;
    while h.brain.state().turn.is_some() && h.brain.fatal().is_none() {
        assert!(Instant::now() < end);
        h.poll_step();
    }
    db.execute_batch("DROP TRIGGER fail_live_echo;").unwrap();
    assert!(h.chat.status().fatal.is_some());
    assert_eq!(h.brain.state().orphans.len(), 1);
    assert!(h.brain.state().orphans[0].owner_stopped);
    let a = h.agents.inner.lock().unwrap();
    assert!(!a.cancels.is_empty());
    assert!(
        a.ended.is_empty(),
        "must retain the only copy of the receipt"
    );
    assert_eq!(a.prompts.len(), 1);
}

fn still_writing() -> Vec<Value> {
    vec![
        update(
            "tool_call",
            json!({"toolCallId":"one","title":"Bash","status":"in_progress","rawInput":{"command":"publish"}}),
        ),
        update(
            "tool_call_update",
            json!({"toolCallId":"one","status":"in_progress","_meta":{"terminal_output":{"terminal_id":"one","data":"PUB-968"}}}),
        ),
    ]
}

#[test]
fn a_correction_waits_for_an_adopted_command_before_and_after_up() {
    for before in [true, false] {
        let mut h = Harness::new(cut_first_script());
        h.agents.hold(true);
        h.connect();
        h.say("user_local", "publish once");
        h.step_to_prompts(1);
        let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
        h.brain.step(Input::from(AgentEvent::Down));
        h.agents.inner.lock().unwrap().lose = true;
        h.agents.hold(false);
        h.agents.release();
        drain(&mut h, Duration::from_millis(300));
        h.agents.append_events(&session, still_writing());
        h.agents
            .inner
            .lock()
            .unwrap()
            .session_status
            .insert(session.clone(), "running".into());
        if before {
            h.say("user_local", "when ready give me the result");
        }
        h.connect();
        if !before {
            h.say("user_local", "when ready give me the result");
        }
        drain(&mut h, Duration::from_millis(100));
        {
            let a = h.agents.inner.lock().unwrap();
            assert!(a.ended.is_empty(), "killed an adopted command");
            assert!(a.cancels.is_empty());
            assert_eq!(a.prompts.len(), 1);
        }
        h.agents.append_events(
            &session,
            vec![
                update(
                    "tool_call_update",
                    json!({"toolCallId":"one","status":"completed","rawOutput":{"exit_code":0}}),
                ),
                json!({"dir":"mux","kind":"turn_end","msg":{}}),
            ],
        );
        h.agents
            .inner
            .lock()
            .unwrap()
            .session_status
            .insert(session.clone(), "idle".into());
        let idle = serde_json::from_value(
            json!({"sessionId":session,"name":"turn","harness":"claude","cwd":"/","status":"idle"}),
        )
        .unwrap();
        h.brain.step(Input::from(AgentEvent::SessionChanged(idle)));
        h.step_to_prompts(2);
        h.settle_posts();
        let log = h.log();
        assert_eq!(
            log.iter().filter(|(_, t)| t == "PUB-968").count(),
            1,
            "missing terminal receipt"
        );
        assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 2);
        let next = serde_json::to_string(&h.agents.inner.lock().unwrap().prompts[1]).unwrap();
        assert!(next.contains("PUB-968"));
        assert!(next.contains("Check uncertain outcomes before repeating"));
        assert!(next.contains("latest correction takes precedence"));
        assert!(!next.contains("finish them first"));
    }
}

#[test]
fn an_owner_stop_cannot_purge_an_active_command_while_the_exit_page_is_unavailable() {
    use optchat_chief::turn::{Orphan, adopt_orphan};
    let h = Harness::new(default_script());
    let orphan = Orphan {
        session: "pi-7".into(),
        after: 1,
        owner_stopped: true,
    };
    h.chat
        .put_state(&[("fold-active/pi-7".into(), Some("0".into()))])
        .unwrap();
    h.agents.append_events(&orphan.session, still_writing());
    h.agents.append_events(
        &orphan.session,
        vec![update(
            "tool_call_update",
            json!({"toolCallId":"one","status":"completed","rawOutput":{"exit_code":0}}),
        )],
    );
    h.agents.inner.lock().unwrap().events_error = Some("first page unavailable".into());
    assert!(adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).is_err());
    assert_eq!(h.agents.inner.lock().unwrap().cancels, ["pi-7"]);
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    h.agents.inner.lock().unwrap().events_error = None;
    adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).unwrap();
    assert_eq!(h.log().iter().filter(|(_, t)| t == "PUB-968").count(), 1);
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["pi-7"]);
}

#[test]
fn an_owner_stop_with_a_failed_first_replay_read_retains_the_cursor() {
    use optchat_chief::turn::{Orphan, adopt_orphan};
    let h = Harness::new(default_script());
    let orphan = Orphan {
        session: "pi-8".into(),
        after: 2,
        owner_stopped: true,
    };
    let key = "fold-terminal/pi-8";
    h.chat.put_state(&[(key.into(), Some("0".into()))]).unwrap();
    h.agents.append_events(&orphan.session, still_writing());
    h.agents.inner.lock().unwrap().events_error = Some("first page unavailable".into());
    assert!(adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).is_err());
    assert_eq!(h.agents.inner.lock().unwrap().cancels, ["pi-8"]);
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    assert_eq!(h.chat.state(key).unwrap().as_deref(), Some("0"));
    h.agents.inner.lock().unwrap().events_error = None;
    h.agents.append_events(
        &orphan.session,
        vec![update(
            "tool_call_update",
            json!({"toolCallId":"one","status":"completed","rawOutput":{"exit_code":0}}),
        )],
    );
    adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).unwrap();
    assert_eq!(h.log().iter().filter(|(_, t)| t == "PUB-968").count(), 1);
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["pi-8"]);
}

#[test]
fn an_owner_stop_keeps_the_only_reply_cursor_after_a_failed_first_read() {
    use optchat_chief::turn::{Orphan, adopt_orphan};
    let h = Harness::new(default_script());
    let orphan = Orphan {
        session: "pi-9".into(),
        after: 2,
        owner_stopped: true,
    };
    // A different corrupt cursor cannot mask this valid one.
    rusqlite::Connection::open(h.chat.db_path())
        .unwrap()
        .execute(
            "INSERT INTO state (key,value) VALUES ('fold-terminal/pi-9',x'FF')",
            [],
        )
        .unwrap();
    let key = "fold-reply/pi-9";
    h.chat.put_state(&[(key.into(), Some("1".into()))]).unwrap();
    h.agents.append_events(
        &orphan.session,
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":"DRAFT-862"}}),
            ),
        ],
    );
    h.agents.inner.lock().unwrap().events_error = Some("first page unavailable".into());
    assert!(adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).is_err());
    assert_eq!(h.agents.inner.lock().unwrap().cancels, ["pi-9"]);
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    assert_eq!(h.chat.state(key).unwrap().as_deref(), Some("1"));
    h.agents.inner.lock().unwrap().events_error = None;
    adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).unwrap();
    assert_eq!(h.log().iter().filter(|(_, t)| t == "DRAFT-862").count(), 1);
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["pi-9"]);
}

#[test]
fn a_missing_session_at_retirement_still_publishes_the_only_saved_draft() {
    use optchat_chief::turn::{Orphan, adopt_orphan};
    let h = Harness::new(default_script());
    let orphan = Orphan {
        session: "pi-10".into(),
        after: 0,
        owner_stopped: false,
    };
    h.agents.inner.lock().unwrap().end_error = Some("no session matches pi-10".into());
    let key = "fold-draft/pi-10";
    h.chat
        .put_state(&[(key.into(), Some("DRAFT-863".into()))])
        .unwrap();
    for _ in 0..2 {
        adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).unwrap();
    }
    assert!(h.chat.state(key).unwrap().is_none());
    assert_eq!(h.log().iter().filter(|(_, t)| t == "DRAFT-863").count(), 1);
}

#[test]
fn an_owner_stop_reaches_an_adopted_command() {
    stop_interrupted_turn(Some("running"));
}

#[test]
fn an_owner_stop_before_reconnect_reaches_the_interrupted_command() {
    stop_interrupted_turn(None);
}

#[test]
fn an_owner_stop_on_the_first_stale_reconnect_still_reaches_the_command() {
    for status in ["idle", "ready"] {
        stop_interrupted_turn(Some(status));
    }
}

fn stop_interrupted_turn(status: Option<&str>) {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "publish once");
    h.step_to_prompts(1);
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    drain(&mut h, Duration::from_millis(300));
    h.agents.append_events(&session, still_writing());
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert(session.clone(), "running".into());
    if let Some(status) = status {
        if status != "running" {
            let mut a = h.agents.inner.lock().unwrap();
            a.session_status.insert(session.clone(), status.into());
            a.events_error = Some("journal unavailable".into());
        }
        h.connect();
    }
    assert_eq!(h.brain.state().orphans.len(), 1);
    // Exercise the separate no-reply watchdog before Stop, too.
    h.brain.fire_reply_checks_at(u64::MAX / 4);
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    assert!(
        h.brain.awaiting_replies().is_empty(),
        "Stop left a watchdog retry"
    );
    h.brain.fire_reply_checks_at(u64::MAX / 2);
    if status != Some("running") {
        h.agents.inner.lock().unwrap().events_error = None;
        h.connect();
    }
    h.settle_posts();
    assert_eq!(
        h.brain
            .state()
            .stopped_reply
            .as_ref()
            .unwrap()
            .messages
            .len(),
        1
    );
    let a = h.agents.inner.lock().unwrap();
    assert!(a.cancels.contains(&session));
    assert_eq!(a.ended, [session]);
    assert_eq!(a.prompts.len(), 1);
    assert!(h.brain.state().resumes.is_empty());
    assert!(h.brain.state().orphans.is_empty());
}

#[test]
fn an_adopted_command_started_between_two_reads_survives_a_correction() {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "publish once");
    h.step_to_prompts(1);
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    drain(&mut h, Duration::from_millis(300));

    {
        let mut a = h.agents.inner.lock().unwrap();
        a.session_status.insert(session.clone(), "running".into());
        a.before_second_read = Some((session.clone(), 0, still_writing()));
    }
    h.connect();
    h.say("user_local", "give me the receipt instead");
    drain(&mut h, Duration::from_millis(100));
    assert!(
        h.agents.inner.lock().unwrap().ended.is_empty(),
        "a command started while we were checking"
    );
    assert_eq!(h.brain.state().orphans.len(), 1);
    h.agents.append_events(
        &session,
        vec![
            update(
                "tool_call_update",
                json!({"toolCallId":"one","status":"completed","rawOutput":{"exit_code":0}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{}}),
        ],
    );
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert(session.clone(), "idle".into());
    h.connect();
    h.settle_posts();
    assert_eq!(h.log().iter().filter(|(_, t)| t == "PUB-968").count(), 1);
    assert_eq!(
        h.agents
            .inner
            .lock()
            .unwrap()
            .ended
            .iter()
            .filter(|s| **s == session)
            .count(),
        1
    );
}

#[test]
fn an_adopted_session_marked_idle_does_not_kill_a_live_unadopted_host() {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "publish once");
    h.step_to_prompts(1);
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    drain(&mut h, Duration::from_millis(300));

    {
        let mut a = h.agents.inner.lock().unwrap();
        a.session_status.insert(session.clone(), "idle".into());
        a.conditional_busy = true;
    }
    h.connect();
    assert!(
        h.agents.inner.lock().unwrap().ended.is_empty(),
        "did not check with the daemon"
    );
    assert_eq!(h.brain.state().orphans.len(), 1);
    h.agents.inner.lock().unwrap().conditional_busy = false;
    h.connect();
    h.settle_posts();
    assert!(h.brain.state().orphans.is_empty());
    assert!(h.agents.inner.lock().unwrap().ended.contains(&session));
}

#[test]
fn an_adopted_legacy_idle_session_must_not_deadlock_an_owner_resume() {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "read the note");
    h.step_to_prompts(1);
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    drain(&mut h, Duration::from_millis(400));
    assert!(!h.brain.state().resumes.is_empty());
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.session_status.insert(session.clone(), "idle".into());
        a.legacy_close = true;
    }
    h.connect();
    h.say("user_local", "continue please");
    drain(&mut h, Duration::from_millis(600));
    {
        let a = h.agents.inner.lock().unwrap();
        assert!(!a.ended.contains(&session));
        assert_eq!(a.prompts.len(), 2, "a retired session held Home");
    }
    h.agents.inner.lock().unwrap().legacy_close = false;
    h.connect();
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().ended.contains(&session));
}

fn queued_after_handoff(status: &str, legacy: bool, live_tool: bool) -> (Harness, String) {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "publish once");
    h.step_to_prompts(1);
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    drain(&mut h, Duration::from_millis(250));
    if live_tool {
        h.agents.append_events(&session, still_writing());
    }
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.session_status.insert(session.clone(), status.into());
        a.legacy_close = legacy;
    }
    h.connect();
    h.say("user_local", "change to green");
    (h, session)
}

#[test]
fn an_adopted_legacy_ready_or_closed_session_cannot_hold_the_queue() {
    for status in ["ready", "closed"] {
        let (mut h, session) = queued_after_handoff(status, true, false);
        drain(&mut h, Duration::from_millis(400));
        let a = h.agents.inner.lock().unwrap();
        assert!(!a.ended.contains(&session));
        assert_eq!(a.prompts.len(), 2, "{status} blocked the next message");
    }
}

#[test]
fn an_adopted_legacy_command_needs_its_exit_before_ready_can_resume() {
    for status in ["idle", "ready"] {
        let (mut h, session) = queued_after_handoff(status, true, true);
        drain(&mut h, Duration::from_millis(350));
        assert_eq!(
            h.agents.inner.lock().unwrap().prompts.len(),
            1,
            "assumed a command had exited"
        );
        // Repeat the full check with only the durable prefix left.
        h.connect();
        assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
        h.agents.append_events(
            &session,
            vec![
                update(
                    "tool_call_update",
                    json!({"toolCallId":"one","status":"completed","rawOutput":{"exit_code":0}}),
                ),
                json!({"dir":"mux","kind":"turn_end","msg":{}}),
            ],
        );
        h.connect();
        drain(&mut h, Duration::from_millis(350));
        assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 2);
        assert_eq!(h.log().iter().filter(|(_, t)| t == "PUB-968").count(), 1);
    }
}

#[test]
fn an_adopted_legacy_text_correction_preserves_the_target_of_an_explicit_stop() {
    let (mut h, session) = queued_after_handoff("running", true, false);
    assert!(h.agents.inner.lock().unwrap().cancels.is_empty());
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    drain(&mut h, Duration::from_millis(350));
    assert!(h.agents.inner.lock().unwrap().cancels.contains(&session));
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 2);
    assert!(prompt_text(&h, 1).contains("change to green"));
}

#[test]
fn an_adopted_command_yields_at_its_exit_without_waiting_for_idle() {
    let (mut h, session) = queued_after_handoff("running", false, true);
    assert!(h.agents.inner.lock().unwrap().cancels.is_empty());
    h.agents.append_events(
        &session,
        vec![
            update(
                "tool_call_update",
                json!({"toolCallId":"one","status":"completed","rawOutput":{"exit_code":0}}),
            ),
            update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":"still thinking"}}),
            ),
        ],
    );
    let until = Instant::now() + Duration::from_secs(5);
    while h.agents.inner.lock().unwrap().prompts.len() == 1 {
        assert!(Instant::now() < until, "correction waited past the exit");
        if let Some(at) = h.brain.next_timer()
            && at <= Instant::now()
        {
            h.brain.on_timer()
        }
        h.poll_step();
    }
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().cancels.contains(&session));
    assert_eq!(h.log().iter().filter(|(_, t)| t == "PUB-968").count(), 1);
}

#[test]
fn an_adopted_command_does_not_reread_the_entire_log_for_each_correction() {
    let (mut h, session) = queued_after_handoff("running", false, true);
    let through = {
        let mut a = h.agents.inner.lock().unwrap();
        a.history_reads.clear();
        a.events[&session].last().unwrap().seq
    };
    h.say("user_local", "make the logo green too");
    h.say("user_local", "keep the original background");
    drain(&mut h, Duration::from_millis(150));
    let a = h.agents.inner.lock().unwrap();
    let reads: Vec<_> = a
        .history_reads
        .iter()
        .filter(|(s, _)| s == &session)
        .collect();
    assert!(!reads.is_empty(), "no recheck");
    assert!(
        reads.iter().all(|(_, after)| *after >= through),
        "replayed the same prefix: {reads:?}"
    );
    assert!(a.cancels.is_empty());
    assert_eq!(a.prompts.len(), 1);
}

#[test]
fn an_adopted_retained_session_with_a_partial_terminal_does_not_hold_home() {
    for (status, end) in [
        ("closed", None),
        ("closed", Some("turn_error")),
        ("ready", Some("turn_end")),
        ("idle", Some("turn_error")),
    ] {
        let (mut h, session) = queued_after_handoff("running", true, true);
        if let Some(kind) = end {
            h.agents.append_events(&session,vec![json!({"dir":"mux","kind":kind,"msg":{"stopReason":"cancelled","error":"interrupted"}})]);
        }
        h.agents
            .inner
            .lock()
            .unwrap()
            .session_status
            .insert(session.clone(), status.into());
        h.connect();
        drain(&mut h, Duration::from_millis(350));
        {
            let a = h.agents.inner.lock().unwrap();
            assert!(!a.ended.contains(&session));
            assert!(!a.cancels.contains(&session));
            assert_eq!(
                a.prompts.len(),
                2,
                "held the next message for {status} {end:?}"
            );
        }
        assert_eq!(
            h.log()
                .iter()
                .filter(|(_, text)| text == "PUB-968\n[incomplete terminal output, exit unknown]")
                .count(),
            1,
            "{status} {end:?}"
        );
        h.connect();
        h.agents.inner.lock().unwrap().legacy_close = false;
        h.connect();
        h.settle_posts();
        assert_eq!(
            h.log()
                .iter()
                .filter(|(_, text)| text == "PUB-968\n[incomplete terminal output, exit unknown]")
                .count(),
            1,
            "replayed {status} {end:?}"
        );
    }
}

#[test]
fn an_adopted_moved_process_releases_only_a_settled_foreground() {
    for (status, legacy) in [
        ("running", true),
        ("running", false),
        ("idle", false),
        ("ready", true),
    ] {
        let mut h = Harness::new(cut_first_script());
        h.agents.hold(true);
        h.connect();
        h.say("user_local", "keep the server alive");
        h.step_to_prompts(1);
        let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
        h.brain.step(Input::from(AgentEvent::Down));
        h.agents.inner.lock().unwrap().lose = true;
        h.agents.hold(false);
        h.agents.release();
        drain(&mut h, Duration::from_millis(250));
        h.agents.append_events(&session,vec![
            update("tool_call",json!({"toolCallId":"job","title":"Bash","status":"in_progress"})),
            json!({"dir":"mux","kind":"process_update","msg":{"process":{"origin":"user_backgrounded","toolCallId":"job","id":"s1/job","state":"running"}}}),
            update("tool_call_update",json!({"toolCallId":"job","status":"completed"})),
            update("agent_message_chunk",json!({"content":{"type":"text","text":"Checking the port."}})),
        ]);
        let start_next = update(
            "tool_call",
            json!({"toolCallId":"next","title":"Bash","status":"in_progress"}),
        );
        if status != "running" {
            h.agents.append_events(&session, vec![start_next.clone()]);
        }
        {
            let mut a = h.agents.inner.lock().unwrap();
            a.session_status.insert(session.clone(), status.into());
            a.legacy_close = legacy;
            a.conditional_busy = true;
        }
        if status == "ready" {
            let after = h.agents.inner.lock().unwrap().events[&session]
                .last()
                .unwrap()
                .seq;
            h.chat
                .put_state(&[
                    optchat_chief::state::fold_write(&session, after),
                    (
                        format!("fold-moved/{session}"),
                        Some((after - 4).to_string()),
                    ),
                ])
                .unwrap();
        }
        h.connect();
        h.say("user_local", "use the new port");
        drain(&mut h, Duration::from_millis(300));
        assert_eq!(
            h.agents.inner.lock().unwrap().prompts.len(),
            1,
            "released active foreground, status={status} legacy={legacy}"
        );
        if status == "running" {
            h.agents.append_events(&session, vec![start_next]);
        }
        h.agents.append_events(&session,vec![
            update("tool_call_update",json!({"toolCallId":"next","status":"completed","rawOutput":{"output":"new port 2407","exit_code":0}})),
            json!({"dir":"mux","kind":"turn_end","msg":{}}),
        ]);
        h.agents
            .inner
            .lock()
            .unwrap()
            .session_status
            .insert(session.clone(), "ready".into());
        h.connect();
        drain(&mut h, Duration::from_millis(350));
        let a = h.agents.inner.lock().unwrap();
        assert_eq!(a.prompts.len(), 2);
        assert!(!a.ended.contains(&session));
        drop(a);
        assert!(
            h.log().iter().any(|(_, t)| t.contains("new port 2407")),
            "{:?}",
            h.log()
        );
    }
}

#[test]
fn an_adopted_turn_declines_an_unanswerable_ask_without_stopping_its_sibling_command() {
    let (mut h, session) = queued_after_handoff("running", false, true);
    h.agents.append_events(&session,vec![
        json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"old","request":{"toolCall":{"toolCallId":"old"},"options":[]}}}),
        json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"old","outcome":{"outcome":"cancelled"}}}),
        json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"missed","request":{"toolCall":{"toolCallId":"two","title":"Run shell"},"options":[{"kind":"allow_once","optionId":"yes"},{"kind":"reject_once","optionId":"decline"}]}}}),
    ]);
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert(session.clone(), "waiting".into());
    h.connect();
    drain(&mut h, Duration::from_millis(220));
    {
        let a = h.agents.inner.lock().unwrap();
        assert_eq!(
            a.responses,
            vec![(session.clone(), "missed".to_owned(), Some("decline".into()))]
        );
        assert!(a.cancels.is_empty());
        assert_eq!(a.prompts.len(), 1);
    }
    h.agents.append_events(&session,vec![
        json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"missed","outcome":{"outcome":"selected","optionId":"decline"}}}),
        update("tool_call_update",json!({"toolCallId":"one","status":"completed","rawOutput":{"exit_code":0}})),
        json!({"dir":"mux","kind":"turn_end","msg":{}})
    ]);
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert(session.clone(), "ready".into());
    h.connect();
    drain(&mut h, Duration::from_millis(350));
    let a = h.agents.inner.lock().unwrap();
    assert_eq!(a.prompts.len(), 2);
    assert_eq!(a.responses.len(), 1);
    drop(a);
    assert_eq!(
        h.log().iter().filter(|(_, text)| text == "PUB-968").count(),
        1
    );
}

#[test]
fn an_adopted_background_process_with_a_settled_command_only_defers_cleanup() {
    let (mut h, session) = queued_after_handoff("running", false, true);
    h.agents.append_events(
        &session,
        vec![
            update(
                "tool_call_update",
                json!({"toolCallId":"one","status":"completed","rawOutput":{"exit_code":0}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{}}),
        ],
    );
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.conditional_busy = true;
        a.retained_work = true;
        a.session_status.insert(session.clone(), "ready".into());
    }
    h.connect();
    drain(&mut h, Duration::from_millis(400));
    {
        let mut a = h.agents.inner.lock().unwrap();
        assert_eq!(a.prompts.len(), 2);
        assert!(!a.ended.contains(&session));
        assert!(!a.cancels.contains(&session));
        a.conditional_busy = false;
        a.retained_work = false;
    }
    h.connect();
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().ended.contains(&session));
    assert_eq!(h.log().iter().filter(|(_, t)| t == "PUB-968").count(), 1);
}

#[test]
fn a_closed_moved_foreground_releases_home_with_its_only_partial_result() {
    let (mut h, session) = queued_after_handoff("running", true, true);
    h.agents.append_events(&session, vec![
        json!({"dir":"mux","kind":"process_update","msg":{"process":{"origin":"user_backgrounded","toolCallId":"one","id":"s1/one","state":"running"}}}),
        update("tool_call",json!({"toolCallId":"next","title":"Bash","status":"in_progress"})),
        update("tool_call_update",json!({"toolCallId":"next","status":"in_progress","_meta":{"terminal_output":{"terminal_id":"next","data":"CODA-414"}}})),
    ]);
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert(session.clone(), "closed".into());
    h.connect();
    drain(&mut h, Duration::from_millis(400));
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 2);
    assert!(h.brain.state().moved_reports.contains_key(&session));
    h.connect();
    drain(&mut h, Duration::from_millis(200));
    assert_eq!(
        h.log()
            .iter()
            .filter(|(_, t)| t.contains("CODA-414"))
            .count(),
        1
    );
    assert!(h.agents.inner.lock().unwrap().cancels.is_empty());
}

#[test]
fn a_surviving_live_prompt_recovers_only_the_reissued_open_permission() {
    for live_first in [true, false] {
        recover_ask_across_reconnect(live_first);
    }
}

fn recover_ask_across_reconnect(live_first: bool) {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "run once");
    h.step_to_prompts(1);
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.append_events(&session, vec![
        json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"old","request":{"options":[]}}}),
        json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"old","outcome":{"outcome":"cancelled"}}}),
        json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"live","request":{"options":[]}}}),
        json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"live","outcome":{"outcome":"cancelled"}}}),
        json!({"dir":"mux","kind":"permission_reissued","msg":{"permissionId":"live","request":{"options":[{"kind":"allow_once","optionId":"yes"},{"kind":"reject_once","optionId":"no"}]}}}),
    ]);
    let seq = h.agents.inner.lock().unwrap().events[&session]
        .last()
        .unwrap()
        .seq;
    let notice = || {
        Input::from(AgentEvent::Permission {
            session_id: session.clone(),
            seq,
            permission_id: "live".into(),
            request: json!({"options":[{"kind":"allow_once","optionId":"yes"},{"kind":"reject_once","optionId":"no"}]}),
        })
    };
    h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    if live_first {
        h.brain.step(notice());
    }
    drain(&mut h, Duration::from_millis(200));
    assert_eq!(
        h.agents.inner.lock().unwrap().responses.len(),
        1,
        "first delivery"
    );
    h.brain.step(notice());
    h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    drain(&mut h, Duration::from_millis(180));
    assert_eq!(
        h.agents.inner.lock().unwrap().responses,
        vec![(session.clone(), "live".to_string(), Some("no".to_string()))]
    );
    assert!(h.agents.inner.lock().unwrap().cancels.is_empty());
    h.agents.append_events(&session, vec![json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"live","outcome":{"outcome":"cancelled"}}})]);
    h.agents.hold(false);
    h.agents.release();
    drain(&mut h, Duration::from_millis(180));
}

#[test]
fn a_missed_turn_ask_survives_repeated_delivery_failures_until_its_exact_answer() {
    for finish in ["still-open", "decided", "reissued"] {
        let mut h = Harness::new(cut_first_script());
        h.agents.hold(true);
        h.connect();
        h.say("user_local", "run once");
        h.step_to_prompts(1);
        let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
        h.agents.inner.lock().unwrap().reject_answers = 2;
        let request = |kind: &str, option: &str| json!({"dir":"mux","kind":kind,"msg":{"permissionId":"p","request":{"options":[{"kind":"reject_once","optionId":option}]}}});
        h.agents
            .append_events(&session, vec![request("permission_request", "no")]);
        h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
        drain(&mut h, Duration::from_millis(200));
        assert_eq!(h.agents.inner.lock().unwrap().reject_answers, 1);
        // No new notification or disconnect will come. A second delivery
        // fails too. A decision or a reissue races the third attempt.
        let start = u64::MAX / 2;
        h.brain.deny_overdue_permissions_at(start);
        drain(&mut h, Duration::from_millis(100));
        assert_eq!(h.agents.inner.lock().unwrap().reject_answers, 0);
        if finish == "still-open" {
            // acpmux rebuilds display labels while reading the exact same receipt.
            let mut agents = h.agents.inner.lock().unwrap();
            // start_prompt publishes its request before its script has
            // finished appending. Locate the exact receipt under test.
            let mut receipts = agents
                .events
                .get_mut(&session)
                .unwrap()
                .iter_mut()
                .filter(|e| {
                    e.kind == "permission_request"
                        && e.msg.get("permissionId").and_then(Value::as_str) == Some("p")
                });
            let receipt = receipts.next().expect("missing permission p");
            assert!(receipts.next().is_none(), "duplicate permission p");
            receipt.msg["request"]["toolCall"] = json!({"_meta":{"acpmux":{"display":"renamed"}}});
        }
        if finish != "still-open" {
            h.agents.append_events(&session, vec![json!({"dir":"mux","kind":"permission_decision","msg":{"permissionId":"p","outcome":{"outcome":"cancelled"}}})]);
        }
        if finish == "reissued" {
            h.agents
                .append_events(&session, vec![request("permission_reissued", "new-no")]);
        }
        for n in 1..=3 {
            h.brain.deny_overdue_permissions_at(start + n * 180_000);
            drain(&mut h, Duration::from_millis(100));
        }
        let expected = match finish {
            "still-open" => vec![(session.clone(), "p".into(), Some("no".into()))],
            "reissued" => vec![(session.clone(), "p".into(), Some("new-no".into()))],
            _ => vec![],
        };
        assert_eq!(
            h.agents.inner.lock().unwrap().responses,
            expected,
            "{finish}"
        );
        assert!(h.agents.inner.lock().unwrap().cancels.is_empty());
        h.agents.hold(false);
        h.agents.release();
        drain(&mut h, Duration::from_millis(160));
    }
}

#[test]
fn a_stopped_session_may_have_an_unseen_receipt_even_without_a_saved_cursor() {
    use optchat_chief::turn::{Orphan, adopt_orphan};
    let h = Harness::new(default_script());
    let orphan = Orphan {
        session: "pi-7".into(),
        after: 0,
        owner_stopped: true,
    };
    h.agents.append_events(&orphan.session, still_writing());
    h.agents.append_events(
        &orphan.session,
        vec![update(
            "tool_call_update",
            json!({"toolCallId":"one","status":"completed","rawOutput":{"exit_code":0}}),
        )],
    );
    h.agents.inner.lock().unwrap().events_error = Some("first page unavailable".into());
    assert!(adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).is_err());
    assert_eq!(h.agents.inner.lock().unwrap().cancels, ["pi-7"]);
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    h.agents.inner.lock().unwrap().events_error = None;
    adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).unwrap();
    assert_eq!(h.log().iter().filter(|(_, t)| t == "PUB-968").count(), 1);
}

#[test]
fn a_stopped_reply_stays_open_until_its_retirement_is_confirmed() {
    use optchat_chief::turn::{Orphan, adopt_orphan};
    let h = Harness::new(default_script());
    let orphan = Orphan {
        session: "pi-close".into(),
        after: 0,
        owner_stopped: true,
    };
    let chunk = |piece: &str| {
        update(
            "agent_message_chunk",
            json!({"messageId":"same","content":{"type":"text","text":piece}}),
        )
    };
    h.agents.append_events(
        &orphan.session,
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            chunk("ans"),
        ],
    );
    h.agents.inner.lock().unwrap().end_error = Some("link lost".into());
    assert!(adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).is_err());
    h.agents.inner.lock().unwrap().end_error = None;
    h.agents.append_events(
        &orphan.session,
        vec![
            chunk("wer"),
            json!({"dir":"mux","kind":"turn_end","msg":{}}),
        ],
    );
    adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).unwrap();
    let log = h.log();
    assert_eq!(
        log.iter().filter(|(_, s)| s == "answer").count(),
        1,
        "{log:?}"
    );
    assert!(!log.iter().any(|(_, s)| s == "ans" || s == "wer"));
}

#[test]
fn an_acknowledged_stop_waits_for_exit_before_retiring_an_adopted_session() {
    let (mut h, session) = queued_after_handoff("running", false, true);
    h.agents.inner.lock().unwrap().delay_recovered_stop = true;
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    drain(&mut h, Duration::from_millis(250));
    {
        let a = h.agents.inner.lock().unwrap();
        assert!(a.cancels.contains(&session));
        assert!(!a.ended.contains(&session));
        assert_eq!(a.prompts.len(), 1);
    }
    h.agents.append_events(
        &session,
        vec![
            update(
                "tool_call_update",
                json!({"toolCallId":"one","status":"completed","rawOutput":{"exit_code":0}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{}}),
        ],
    );
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert(session.clone(), "idle".into());
    h.connect();
    drain(&mut h, Duration::from_millis(400));
    let a = h.agents.inner.lock().unwrap();
    assert!(a.ended.contains(&session));
    assert_eq!(a.prompts.len(), 2);
    drop(a);
    assert_eq!(h.log().iter().filter(|(_, t)| t == "PUB-968").count(), 1);
}

#[test]
fn a_slow_permission_retry_cannot_be_invalidated_by_its_own_timer() {
    for failed in [false, true] {
        let mut h = Harness::new(cut_first_script());
        h.agents.hold(true);
        h.connect();
        h.say("user_local", "run once");
        h.step_to_prompts(1);
        let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
        h.agents.inner.lock().unwrap().reject_answers = 1;
        h.agents.append_events(&session,vec![json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"slow","request":{"options":[{"kind":"reject_once","optionId":"reject-slow"}]}}})]);
        h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
        drain(&mut h, Duration::from_millis(150));
        let before = {
            let mut a = h.agents.inner.lock().unwrap();
            assert_eq!(a.reject_answers, 0);
            if failed {
                a.events_error = Some("events: host moving".into());
            }
            a.history_reads.len()
        };
        let start = u64::MAX / 2;
        h.brain.deny_overdue_permissions_at(start);
        // An answer waiting in the inbox is still in flight from the
        // timer's perspective. Hold it across a second full backoff.
        let checked = loop {
            let input =
                h.rx.recv_timeout(Duration::from_secs(3))
                    .expect("check did not complete");
            if matches!(input, Input::CheckedDenials { .. }) {
                break input;
            }
            h.brain.step(input);
        };
        h.brain.deny_overdue_permissions_at(start + 180_000);
        h.brain.step(checked);
        if !failed {
            assert_eq!(
                h.agents.inner.lock().unwrap().responses.len(),
                1,
                "timer invalidated a live check"
            );
        } else {
            assert!(h.agents.inner.lock().unwrap().responses.is_empty());
            h.agents.inner.lock().unwrap().events_error = None;
            h.brain.deny_overdue_permissions_at(start + 360_000);
        }
        drain(&mut h, Duration::from_millis(100));
        {
            let a = h.agents.inner.lock().unwrap();
            assert_eq!(
                a.history_reads.len() - before,
                1 + usize::from(failed),
                "duplicate request"
            );
            assert_eq!(
                a.responses,
                vec![(session.clone(), "slow".into(), Some("reject-slow".into()))]
            );
        }
        h.agents.hold(false);
        h.agents.release();
        drain(&mut h, Duration::from_millis(150));
    }
}

#[test]
fn a_stale_idle_ack_cannot_retire_committed_work_while_history_is_down() {
    for prefix in ["fold-active", "fold-terminal"] {
        let (mut h, session) = queued_after_handoff("running", false, true);
        h.chat
            .put_state(&[
                (format!("{prefix}/{session}"), Some("1".into())),
                (format!("observed-work/{session}"), None),
            ])
            .unwrap();
        {
            let mut a = h.agents.inner.lock().unwrap();
            a.delay_recovered_stop = true;
            a.events_error = Some("temporarily unavailable".into());
            a.session_status.insert(session.clone(), "idle".into());
        }
        let (reply, answer) = std::sync::mpsc::channel();
        h.brain.step(Input::Stop { reply });
        assert_eq!(answer.try_recv().unwrap()["stopped"], true);
        h.connect();
        drain(&mut h, Duration::from_millis(350));
        let a = h.agents.inner.lock().unwrap();
        assert_eq!(a.prompts.len(), 1, "{prefix} ignored after stale Idle");
        assert!(!a.ended.contains(&session));
    }
}

#[test]
fn a_running_notice_retries_stop_while_a_journal_page_is_stalled() {
    let (mut h, session) = queued_after_handoff("running", false, true);
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.delay_recovered_stop = true;
        a.ignore_cancels = 1;
        a.events_error = Some("events: waiting for an adoption page".into());
    }
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    let before = h.agents.inner.lock().unwrap().cancels.len();
    assert!(before > 0);
    for _ in 0..4 {
        let live = serde_json::from_value(json!({
            "sessionId": session, "name":"turn", "harness":"claude", "cwd":"/", "status":"running"
        }))
        .unwrap();
        h.brain.step(Input::from(AgentEvent::SessionChanged(live)));
    }
    let a = h.agents.inner.lock().unwrap();
    assert_eq!(
        a.cancels.len(),
        before + 1,
        "one fresh edge, one redelivery"
    );
    assert_eq!(a.prompts.len(), 1);
}

#[test]
fn a_startup_banner_before_the_prompt_is_not_an_adopted_report() {
    for split in [false, true] {
        startup_banner(split);
    }
}

fn startup_banner(split: bool) {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "publish once");
    h.step_to_prompts(1);
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    drain(&mut h, Duration::from_millis(300));
    let mut events = vec![
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"startup"}}),
        update(
            "agent_message_chunk",
            json!({"content":{"type":"text","text":"Startup banner"}}),
        ),
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"startup","reason":"prompt"}}),
        json!({"dir":"mux","kind":"turn_started","msg":{}}),
    ];
    events.extend(still_writing());
    if split {
        // The first read durably checkpoints the open bracket. The
        // next link must distinguish that banner from a later report.
        h.agents.inner.lock().unwrap().before_second_read =
            Some((session.clone(), 0, events.split_off(2)));
    }
    h.agents.append_events(&session, events);
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert(session.clone(), "ready".into());
    h.connect();
    if split {
        assert!(h.agents.inner.lock().unwrap().before_second_read.is_none());
        h.brain.step(Input::from(AgentEvent::Down));
        h.connect();
    }
    assert!(
        h.brain.state().orphans.iter().any(|o| o.session == session),
        "lost the live foreground after a startup banner"
    );
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    assert!(h.agents.inner.lock().unwrap().cancels.contains(&session));
    assert!(!h.log().iter().any(|(_, t)| t.contains("Startup banner")));
}

#[test]
fn a_reconnect_before_turn_ended_must_preserve_the_last_observed_profile() {
    let mut h = Harness::new(cut_first_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "check a long task");
    h.step_to_prompts(1);
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    let ended = loop {
        match h.rx.recv_timeout(WAIT).unwrap() {
            input @ Input::TurnEnded { .. } => break input,
            input => h.brain.step(input),
        }
    };
    h.brain.step(Input::from(AgentEvent::Down));
    h.chat
        .put_state(&[(
            format!("fold-pi-failure/{session}"),
            Some("answer:Published ticket 221".into()),
        )])
        .unwrap();
    {
        let mut agent = h.agents.inner.lock().unwrap();
        agent.lose = false;
        agent.specs.clear();
        agent.events_error = Some(format!("events: no session matches {session}"));
    }
    let info = serde_json::from_value(json!({
        "sessionId":session,"name":"old","harness":"unknown-harness","status":"idle","stateSeq":2
    }))
    .unwrap();
    h.brain.step(Input::from(AgentEvent::Up(vec![info])));
    assert!(h.brain.state().orphans.is_empty());
    h.brain.step(ended);
    h.settle_posts();
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1, "{posts:?}");
    let reason = optchat_chief::harness_gate::admit_profile(&catalog(), "unknown-harness")
        .err()
        .unwrap();
    assert_eq!(posts[0].1, optchat_chief::harness_gate::refusal(&reason));
    assert_eq!(
        h.agents.inner.lock().unwrap().prompt_sessions,
        vec![session]
    );
}
