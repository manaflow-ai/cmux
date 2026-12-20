//! A missing receipt is never an invitation to repeat actions on another
//! model, or on the next start of this Chief.
mod common;

use common::*;
use optchat_chief::acpmux::{AgentEvent, Family};
use optchat_chief::brain::Input;
use optchat_chief::brain_home::{BrainTurn, brain};
use serde_json::json;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

fn open_turn() -> Script {
    Box::new(|_, _| vec![json!({"dir":"mux","kind":"turn_started","msg":{}})])
}

fn wait_for_outcome(h: &mut Harness) {
    let end = Instant::now() + WAIT;
    while !h.brain.is_idle() && h.brain.state().resumes.is_empty() {
        assert!(Instant::now() < end, "the turn did not finish");
        assert!(h.agents.inner.lock().unwrap().prompts.len() <= 1);
        h.poll_step();
        if h.brain.next_timer().is_some_and(|t| t <= Instant::now()) {
            h.brain.on_timer();
        }
    }
    assert!(
        h.brain.state().resumes.is_empty(),
        "an unconfirmed action would be retried"
    );
    assert!(h.brain.state().turn.is_none());
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
}

fn check(h: &mut Harness) {
    wait_for_outcome(h);
    h.settle_posts();
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert!(
        posts[0].1.contains("confirm") && !posts[0].1.contains("turn failed"),
        "{posts:?}"
    );
}

#[test]
fn an_idle_deadline_during_an_outage_never_starts_a_capacity_retry() {
    for failed_cancel in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let mut cfg = settings(dir.path());
        cfg.turn_idle_limit = Some(Duration::from_millis(60));
        let owner = Arc::new(Mutex::new(Owner {
            summary: Some(summary()),
            ..Owner::default()
        }));
        let mut h = Harness::configured(dir, open_turn(), owner, cfg, Arc::new(|_| {}));
        h.connect();
        {
            let mut agents = h.agents.inner.lock().unwrap();
            agents.answer_never = true;
            if failed_cancel {
                agents
                    .cancel_errors_once
                    .push_back("connection closed".into());
            } else {
                agents.events_error = Some("connection closed".into());
            }
        }
        h.say("user_local", "do the command once");
        if !failed_cancel {
            // An unread first page may contain a running command. The
            // recovery timer keeps trying until the daemon returns.
            // Observe a whole retry while it is still unreachable before
            // restoring the link and waiting for all timers to drain.
            wait_for_outcome(&mut h);
            assert_eq!(h.brain.state().orphans.len(), 1);
            assert_eq!(h.owner.lock().unwrap().sends().len(), 1);
            // First the session is still running. It then goes idle
            // while the history reader is still disconnected.
            h.agents.inner.lock().unwrap().turn_over.insert("s1".into());
            h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
            let retry = h.brain.next_timer().expect("awaiting the missed page");
            assert!(retry < Instant::now() + WAIT);
            std::thread::sleep(retry.saturating_duration_since(Instant::now()));
            h.brain.on_timer();
            assert_eq!(h.brain.state().orphans.len(), 1);
            let mut agents = h.agents.inner.lock().unwrap();
            assert!(agents.cancels.is_empty());
            assert!(agents.ended.is_empty());
            assert_eq!(agents.prompts.len(), 1);
            agents.events_error = None;
            drop(agents);
            h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
        }
        check(&mut h);
        assert!(h.brain.state().orphans.is_empty());
        assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    }
}

#[test]
fn the_receipt_can_outlive_the_idle_deadline() {
    let dir = tempfile::tempdir().unwrap();
    let mut cfg = settings(dir.path());
    cfg.turn_idle_limit = Some(Duration::from_millis(180));
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    let mut h = Harness::configured(dir, open_turn(), owner, cfg, Arc::new(|_| {}));
    h.connect();
    h.agents.hold(true);
    h.say("user_local", "do the command once");
    h.step_to_prompts(1);
    h.agents.inner.lock().unwrap().signals["s1"]
        .send(optchat_chief::acpmux::TurnSignal::Handoff)
        .unwrap();
    std::thread::sleep(Duration::from_millis(300));
    h.agents.append_events(
        "s1",
        vec![
            update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":"done once"}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{}}),
        ],
    );
    h.agents.hold(false);
    h.settle_posts();
    let agents = h.agents.inner.lock().unwrap();
    assert!(agents.cancels.is_empty());
    assert_eq!(agents.prompts.len(), 1);
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1);
    assert_eq!(posts[0].1, "done once");
}

#[test]
fn a_retryable_event_without_a_receipt_cannot_replay_at_the_answer_deadline() {
    let mut h = Harness::new(open_turn());
    h.connect();
    h.agents.inner.lock().unwrap().answer_never = true;
    h.say("user_local", "do the command once");
    h.step_to_prompts(1);
    h.agents.push_events(
        "s1",
        vec![json!({"dir":"mux","kind":"turn_error","msg":{"error":"connection closed"}})],
    );
    check(&mut h);
}

#[test]
fn no_automatic_fallback_after_an_unconfirmed_action() {
    let dir = tempfile::tempdir().unwrap();
    let mut cfg = settings(dir.path());
    cfg.harness = "hermes".to_owned();
    cfg.families.insert("hermes".into(), Family::Other);
    cfg.families.insert("claude-sr".into(), Family::Claude);
    cfg.brains.by_harness.insert(
        "hermes".into(),
        BrainTurn {
            brain: brain("hermes").unwrap(),
            ready: Ok(()),
            preset: Some("hermes-preset".into()),
            ran: 0,
            retry_at: None,
        },
    );
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    let mut h = Harness::configured(dir, open_turn(), owner, cfg, Arc::new(|_| {}));
    h.brain
        .set_upstream_resume_backoff(vec![Duration::from_millis(1)]);
    {
        let mut agents = h.agents.inner.lock().unwrap();
        let mut data = catalog();
        data["harnesses"]["hermes"] = json!({"argv":["hermes","acp"],"family":"hermes"});
        agents.catalog = Some(data);
        agents.answer_error = Some(optchat_chief::acpmux::UNCONFIRMED.to_owned());
    }
    h.connect();
    h.say("user_local", "do the command once");
    check(&mut h);
}

#[test]
fn response_followed_by_a_lost_final_event_read_never_replays() {
    let mut h = Harness::new(open_turn());
    h.connect();
    h.agents.inner.lock().unwrap().events_error = Some("connection closed".into());
    h.say("user_local", "do the command once");
    wait_for_outcome(&mut h);
    assert_eq!(h.brain.state().orphans.len(), 1);
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    h.agents.inner.lock().unwrap().events_error = None;
    h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    check(&mut h);
    assert!(h.brain.state().orphans.is_empty());
}

#[test]
fn a_retryable_event_error_does_not_override_a_missing_receipt() {
    let mut h = Harness::new(Box::new(|_, _| {
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            json!({"dir":"mux","kind":"turn_error","msg":{"error":"connection closed"}}),
        ]
    }));
    h.connect();
    h.agents.inner.lock().unwrap().answer_error = Some(optchat_chief::acpmux::UNCONFIRMED.into());
    h.say("user_local", "do the command once");
    check(&mut h);
}

#[test]
fn a_failed_harness_check_keeps_the_notice_and_hides_the_untrusted_partial() {
    let mut h = Harness::new(Box::new(|_, _| {
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":"untrusted"}}),
            ),
        ]
    }));
    h.agents.hold(true);
    h.connect();
    h.agents.inner.lock().unwrap().answer_error = Some(optchat_chief::acpmux::UNCONFIRMED.into());
    h.say("user_local", "do the command once");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    h.agents.inner.lock().unwrap().session_harness = Some("unknown-harness".into());
    h.agents.hold(false);
    check(&mut h);
    assert!(!h.owner.lock().unwrap().sends()[0].1.contains("untrusted"));
}

#[test]
fn ending_the_service_does_not_leave_actions_for_the_next_chief() {
    let mut h = Harness::new(open_turn());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "do the command once");
    while h.agents.inner.lock().unwrap().prompts.is_empty()
        || h.brain
            .state()
            .turn
            .as_ref()
            .is_none_or(|t| t.session_id.is_none())
    {
        h.poll_step();
    }
    h.brain.step(Input::from(AgentEvent::Down));
    h.brain.step(Input::from(AgentEvent::Ended));
    h.agents.hold(false);
    assert!(h.brain.fatal().is_some());
    assert!(h.brain.state().turn.is_none());
    assert!(h.brain.state().resumes.is_empty());
    // The host exits without stepping the obsolete worker's result.
    while !matches!(h.rx.recv_timeout(WAIT).unwrap(), Input::TurnEnded { .. }) {}
    drop(h.brain);
    h.chat.shutdown();
    drop(h.chat);
    let mut reopened = Harness::in_dir(h.dir, default_script(), h.owner);
    reopened.connect();
    reopened.settle_posts();
    assert!(reopened.agents.inner.lock().unwrap().prompts.is_empty());
    let posts = reopened.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert!(posts[0].1.contains("confirm"));
}

#[test]
fn ending_the_service_recovers_only_the_unfinished_receipt() {
    recover_unfinished_receipt(false);
}

#[test]
fn ending_the_service_before_progress_still_recovers_the_receipt() {
    recover_unfinished_receipt(true);
}

fn recover_unfinished_receipt(hold_progress: bool) {
    let mut h = Harness::new(open_turn());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "run the command one time");
    if hold_progress {
        // A daemon event and a worker's progress use separate senders.
        // The worker may have recorded the session before the brain
        // processes any of its progress.
        loop {
            let input = h.rx.recv_timeout(WAIT).unwrap();
            if matches!(input, Input::TurnProgress { .. }) {
                break;
            }
            h.brain.step(input);
        }
        h.agents.wait_prompts(1);
    } else {
        h.step_to_prompts(1);
    }
    h.agents.push_events("s1",vec![
        update("tool_call",json!({"toolCallId":"one","title":"Bash","status":"in_progress","rawInput":{"command":"deploy"}})),
        update("tool_call_update",json!({"toolCallId":"one","status":"in_progress","_meta":{"terminal_output":{"terminal_id":"one","data":"receipt 832"}}})),
    ]);
    let deadline = Instant::now() + WAIT;
    while h.chat.state("fold-terminal/s1").unwrap().is_none() {
        assert!(Instant::now() < deadline);
        if hold_progress {
            let _ = h.rx.recv_timeout(std::time::Duration::from_millis(10));
        } else {
            h.poll_step();
        }
    }
    if hold_progress {
        assert!(h.brain.state().turn.as_ref().unwrap().session_id.is_none());
    }
    // The daemon link expires before the waiter answers. The session
    // lives on another host and its final event arrives after handoff.
    h.brain.step(Input::from(AgentEvent::Down));
    h.brain.step(Input::from(AgentEvent::Ended));
    assert!(h.brain.fatal().is_some());
    assert!(h.brain.state().turn.is_none());
    assert!(h.brain.state().resumes.is_empty());
    h.agents.inner.lock().unwrap().events_error = Some("connection closed".into());
    h.agents.inner.lock().unwrap().end_error = Some("connection closed".into());
    h.agents.hold(false);
    while !matches!(h.rx.recv_timeout(WAIT).unwrap(), Input::TurnEnded { .. }) {}
    h.agents.append_events(
        "s1",
        vec![
            update(
                "tool_call_update",
                json!({"toolCallId":"one","status":"completed","rawOutput":{"exit_code":0}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{}}),
            json!({"dir":"mux","kind":"turn_result","msg":{"status":"completed"}}),
        ],
    );
    let events = h.agents.inner.lock().unwrap().events.clone();
    drop(h.brain);
    h.chat.shutdown();
    drop(h.chat);
    let mut reopened = Harness::in_dir(h.dir, default_script(), h.owner);
    reopened.agents.inner.lock().unwrap().events = events;
    reopened.connect();
    reopened.settle_posts();
    assert!(reopened.agents.inner.lock().unwrap().prompts.is_empty());
    let log = reopened.log();
    assert_eq!(
        log.iter()
            .filter(|(_, t)| t.contains("receipt 832") && !t.contains("incomplete"))
            .count(),
        1,
        "lost the completed output"
    );
    assert!(reopened.brain.state().orphans.is_empty());
    let posts = reopened.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1);
    assert!(posts[0].1.contains("confirm"));
}

#[test]
fn a_missing_idle_receipt_cannot_block_delivery_of_the_diagnostic() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.agents.inner.lock().unwrap().events_error = Some("daemon has not loaded the receipt".into());
    h.owner
        .lock()
        .unwrap()
        .rejects
        .push_back(Some("agent_budget".into()));
    h.say("user_local", "use the command once");
    wait_for_outcome(&mut h);
    let deadline = Instant::now() + Duration::from_secs(5);
    while let Some(at) = h.brain.next_timer() {
        assert!(at <= deadline, "an idle receipt cannot pin Home");
        std::thread::sleep(at.saturating_duration_since(Instant::now()));
        h.brain.on_timer();
    }
    assert_eq!(h.brain.state().orphans.len(), 1);
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    h.brain.fire_reply_checks_at(u64::MAX / 2);
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    let owner = h.owner.lock().unwrap();
    assert_eq!(owner.messages.len(), 2, "{:?}", owner.sends());
    assert!(owner.sends().last().unwrap().1.contains("confirm"));
    assert!(h.brain.awaiting_replies().is_empty());
}

#[test]
fn an_idle_receipt_can_be_recovered_after_a_new_owner_question() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.agents.inner.lock().unwrap().events_error = Some("daemon has not loaded the receipt".into());
    h.say("user_local", "use the command once");
    wait_for_outcome(&mut h);
    let deadline = Instant::now() + Duration::from_secs(5);
    while let Some(at) = h.brain.next_timer() {
        assert!(at <= deadline, "an idle receipt cannot pin Home");
        std::thread::sleep(at.saturating_duration_since(Instant::now()));
        h.brain.on_timer();
    }
    assert_eq!(h.brain.state().orphans.len(), 1);
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    h.say("user_local", "new unrelated question");
    h.step_to_prompts(2);
    let first = h.brain.state().orphans[0].session.clone();
    h.agents.inner.lock().unwrap().events_error = None;
    h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    h.settle_posts();
    assert!(h.brain.state().orphans.is_empty());
    let a = h.agents.inner.lock().unwrap();
    assert_eq!(a.prompts.len(), 2);
    assert_ne!(a.prompt_sessions[0], a.prompt_sessions[1]);
    assert_eq!(a.ended.iter().filter(|s| **s == first).count(), 1);
}

#[test]
fn a_stale_idle_status_and_missing_pages_do_not_release_a_command() {
    check_unconfirmed_command(true);
}

#[test]
fn an_open_command_without_output_survives_a_stale_idle_status() {
    check_unconfirmed_command(false);
}

fn check_unconfirmed_command(output: bool) {
    let mut h = Harness::new(Box::new(|turn, blocks| {
        if turn == 0 {
            open_turn()(turn, blocks)
        } else {
            default_script()(turn, blocks)
        }
    }));
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "Run the command once");
    h.step_to_prompts(1);
    let mut command = vec![update(
        "tool_call",
        json!({"toolCallId":"one","title":"Bash","status":"in_progress","rawInput":{"command":"deploy"}}),
    )];
    if output {
        command.push(update("tool_call_update",json!({"toolCallId":"one","status":"in_progress","_meta":{"terminal_output":{"terminal_id":"one","data":"receipt 832"}}})));
    }
    h.agents.push_events("s1", command);
    let deadline = Instant::now() + WAIT;
    while if output {
        h.chat.state("fold-terminal/s1").unwrap().is_none()
    } else {
        !h.log().iter().any(|(_, text)| text.contains("deploy"))
    } {
        assert!(Instant::now() < deadline);
        h.poll_step();
    }
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.session_status.insert("s1".into(), "idle".into());
        a.conditional_busy = true;
        a.events_error = Some("still adopting the command".into());
        a.answer_error = Some(optchat_chief::acpmux::UNCONFIRMED.into());
    }
    h.agents.hold(false);
    wait_for_outcome(&mut h);
    assert_eq!(h.brain.state().orphans.len(), 1);
    h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    let before = h.agents.inner.lock().unwrap().failed_event_reads;
    while h.agents.inner.lock().unwrap().failed_event_reads == before {
        assert!(Instant::now() < deadline);
        h.poll_step();
        h.brain.on_timer();
    }
    h.say("user_local", "Check the command before continuing");
    let until = Instant::now() + Duration::from_millis(200);
    while Instant::now() < until {
        h.poll_step();
        h.brain.on_timer();
        assert_eq!(
            h.agents.inner.lock().unwrap().prompts.len(),
            1,
            "replaced a live command"
        );
    }
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.conditional_busy = false;
        a.events_error = None;
    }
    h.agents.append_events(
        "s1",
        vec![
            update(
                "tool_call_update",
                json!({"toolCallId":"one","status":"completed","rawOutput":{"exit_code":0}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{}}),
        ],
    );
    h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    h.step_to_prompts(2);
    h.settle_posts();
    assert!(h.brain.state().orphans.is_empty());
    assert_eq!(h.agents.inner.lock().unwrap().prompt_sessions, ["s1", "s2"]);
}

#[test]
fn a_command_first_seen_by_adoption_holds_the_queue_across_restart() {
    check_after_restart(false, false);
}

#[test]
fn stop_still_reaches_a_command_first_seen_by_adoption_before_restart() {
    check_after_restart(true, false);
}

#[test]
fn an_unconfirmed_stop_does_not_replace_a_command_behind_an_unreadable_journal() {
    check_after_restart(true, true);
}

fn check_after_restart(stop: bool, cancel_fails: bool) {
    let mut h = Harness::new(open_turn());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "Run the command once");
    h.step_to_prompts(1);
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.session_status.insert("s1".into(), "running".into());
        a.conditional_busy = true;
        a.answer_error = Some(optchat_chief::acpmux::UNCONFIRMED.into());
    }
    h.agents.hold(false);
    wait_for_outcome(&mut h);
    assert_eq!(h.brain.state().orphans.len(), 1);
    h.agents.append_events("s1",vec![update("tool_call",json!({"toolCallId":"one","title":"Bash","status":"in_progress","rawInput":{"command":"deploy"}}))]);
    h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    h.say("user_local", "Check the command before continuing");
    for _ in 0..3 {
        h.poll_step();
        h.brain.on_timer();
    }
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    let events = h.agents.inner.lock().unwrap().events.clone();
    drop(h.brain);
    h.chat.shutdown();
    drop(h.chat);
    let mut reopened = Harness::in_dir(h.dir, default_script(), h.owner);
    {
        let mut a = reopened.agents.inner.lock().unwrap();
        a.events = events;
        a.session_status.insert("s1".into(), "idle".into());
        a.events_error = Some("journal still coming online".into());
        if cancel_fails {
            a.cancel_errors_once
                .extend((0..32).map(|_| "host reconnecting".into()));
        }
        a.conditional_busy = true;
    }
    reopened.connect();
    // A reconnect clears misses. Wait for a second read on this link.
    let deadline = Instant::now() + WAIT;
    while reopened.agents.inner.lock().unwrap().failed_event_reads < 2 {
        assert!(Instant::now() < deadline);
        reopened.poll_step();
        reopened.brain.on_timer();
    }
    if stop {
        let (reply, answer) = std::sync::mpsc::channel();
        reopened.brain.step(Input::Stop { reply });
        let stopped = answer.try_recv().unwrap();
        assert_eq!(stopped["stopped"], true, "{stopped}");
        assert!(
            reopened
                .agents
                .inner
                .lock()
                .unwrap()
                .cancels
                .iter()
                .any(|s| s == "s1")
        );
        assert!(reopened.agents.inner.lock().unwrap().ended.is_empty());
        if cancel_fails {
            reopened.say("user_local", "Run again after the stop");
            let until = Instant::now() + Duration::from_millis(350);
            while Instant::now() < until {
                reopened.poll_step();
                reopened.brain.on_timer();
            }
            let a = reopened.agents.inner.lock().unwrap();
            assert!(a.prompts.is_empty(), "replaced an unconfirmed Stop");
            assert!(a.ended.is_empty());
        }
        return;
    }
    reopened.say("user_local", "Do not run a second command");
    let until = Instant::now() + Duration::from_millis(200);
    while Instant::now() < until {
        reopened.poll_step();
        reopened.brain.on_timer();
    }
    {
        let mut a = reopened.agents.inner.lock().unwrap();
        assert!(a.failed_event_reads >= 2);
        assert!(a.prompts.is_empty(), "replaced the still-running command");
        a.events_error = None;
        a.conditional_busy = false;
    }
    reopened.agents.append_events(
        "s1",
        vec![
            update(
                "tool_call_update",
                json!({"toolCallId":"one","status":"completed","rawOutput":{"exit_code":0}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{}}),
        ],
    );
    reopened.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    reopened.step_to_prompts(1);
    reopened.settle_posts();
    assert!(reopened.brain.state().orphans.is_empty());
}

#[test]
fn pending_idle_history_reads_are_not_failed_receipts() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.agents.inner.lock().unwrap().events_error =
        Some("events: waiting for an adoption page".into());
    h.say("user_local", "Do this once");
    wait_for_outcome(&mut h);
    // Drive two complete retry rounds, regardless of how many direct
    // attempts the live turn made before handing off its session.
    let end = Instant::now() + Duration::from_millis(4400);
    while Instant::now() < end {
        h.poll_step();
        h.brain.on_timer();
    }
    h.say("user_local", "Hold this until the journal arrives");
    let until = Instant::now() + Duration::from_millis(300);
    while Instant::now() < until {
        h.poll_step();
        h.brain.on_timer();
    }
    assert_eq!(
        h.agents.inner.lock().unwrap().prompts.len(),
        1,
        "replaced a session while the first page was pending"
    );
    h.agents.inner.lock().unwrap().events_error = None;
    h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    h.step_to_prompts(2);
    h.settle_posts();
}

#[test]
fn slow_page_polls_do_not_erase_the_first_idle_failure() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.agents.inner.lock().unwrap().events_error =
        Some("events: waiting for an adoption page".into());
    h.say("user_local", "Missing receipt");
    wait_for_outcome(&mut h);
    assert_eq!(h.brain.state().orphans.len(), 1);
    for e in [
        "events: adoption page timed out",
        "events: waiting for an adoption page",
        "events: adoption page timed out",
    ] {
        h.agents.inner.lock().unwrap().events_error = Some(e.into());
        // A new Up reconnects and intentionally resets the misses.
        // Exercise subsequent dispatches of the original connection.
        let attempts = h.agents.inner.lock().unwrap().failed_event_reads;
        let end = Instant::now() + Duration::from_secs(4);
        while h.agents.inner.lock().unwrap().failed_event_reads == attempts {
            let next = h.brain.next_timer().expect("missing retry");
            assert!(next < end, "no check within one retry period");
            std::thread::sleep(next.saturating_duration_since(Instant::now()));
            h.brain.on_timer();
        }
    }
    assert!(
        h.brain.next_timer().is_none(),
        "two actual failures did not release the idle session"
    );
    h.agents.inner.lock().unwrap().events_error = None;
    h.say("user_local", "An unrelated question");
    h.step_to_prompts(2);
    h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    h.settle_posts();
}

#[test]
fn an_older_cleanup_session_cannot_steal_stop_from_the_newest_reply() {
    repeat_stop(false);
}

#[test]
fn an_older_cleanup_session_cannot_be_stopped_after_the_new_reply_retires() {
    repeat_stop(true);
}

fn repeat_stop(close: bool) {
    let mut h = Harness::new(default_script());
    h.connect();
    h.agents.inner.lock().unwrap().events_error = Some("daemon has not loaded the receipt".into());
    h.say("user_local", "use the command once");
    wait_for_outcome(&mut h);
    let deadline = Instant::now() + Duration::from_secs(5);
    while let Some(at) = h.brain.next_timer() {
        assert!(at <= deadline, "an idle receipt cannot pin Home");
        std::thread::sleep(at.saturating_duration_since(Instant::now()));
        h.brain.on_timer();
    }
    assert_eq!(h.brain.state().orphans.len(), 1);
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());

    let old = h.brain.state().orphans[0].session.clone();
    h.agents.hold(true);
    h.say("user_local", "new command");
    h.step_to_prompts(2);
    let new = h.agents.inner.lock().unwrap().prompt_sessions[1].clone();
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().lose = true;
    h.agents.hold(false);
    h.agents.release();
    while let Ok(input) = h.rx.recv_timeout(Duration::from_millis(300)) {
        h.brain.step(input);
    }
    {
        let mut agents = h.agents.inner.lock().unwrap();
        agents.session_status.insert(old.clone(), "running".into());
        agents.session_status.insert(new.clone(), "ready".into());
        agents.events_error = Some("journal unavailable".into());
    }
    h.connect();
    assert_eq!(h.brain.state().orphans.len(), 2);
    if close {
        h.agents.inner.lock().unwrap().events_error = None;
    }
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    let saved = h
        .brain
        .state()
        .stopped_reply
        .as_ref()
        .unwrap()
        .messages
        .len();
    assert!(saved > 0);
    let (again, second) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply: again });
    let _ = second.try_recv().unwrap();
    assert_eq!(
        h.brain
            .state()
            .stopped_reply
            .as_ref()
            .unwrap()
            .messages
            .len(),
        saved
    );
    let agents = h.agents.inner.lock().unwrap();
    assert_eq!(
        agents.cancels,
        [new],
        "stopped the older cleanup session {old}"
    );
    assert!(
        h.brain.awaiting_replies().is_empty(),
        "the command watchdog survived Stop"
    );
}
