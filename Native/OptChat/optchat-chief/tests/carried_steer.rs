//! A message steered into a Chief turn after Claude Code's last answer is
//! read by Claude Code in a turn of its own (acpmux carried_turn.rs: the
//! prompt's answer carries `_meta.claude.carried`, the turn_result names
//! `carriedTo`). The Chief turn follows that carried turn, so its answer to
//! the message is posted. Before 2026-11-19 the turn ended at the first
//! `turn_end`: the late message was logged as read, closed by the first
//! answer, and its real answer was never posted (burst2 probe, round 1:
//! a correction 4 s after the ask got no reply).

mod common;

use std::time::Duration;

use common::*;
use serde_json::json;

fn carried_events() -> Vec<serde_json::Value> {
    vec![
        json!({"dir": "mux", "kind": "turn_result", "msg": {"status": "completed", "carriedTo": {"turnId": "t2"}}}),
        json!({"dir": "mux", "kind": "turn_started", "msg": {"carried": ["optchat-steer:x:1"]}}),
        update(
            "agent_message_chunk",
            json!({"content": {"type": "text", "text": "Corrected: 418."}}),
        ),
        json!({"dir": "mux", "kind": "turn_end", "msg": {}}),
        // acpmux writes every turn's result after its end; with no carriedTo
        // the carried turn is the last (no wait for a later one).
        json!({"dir": "mux", "kind": "turn_result", "msg": {"status": "completed"}}),
    ]
}

fn posts(h: &Harness) -> Vec<String> {
    h.owner
        .lock()
        .unwrap()
        .sends()
        .into_iter()
        .map(|(_, text)| text)
        .collect()
}

fn run_carried(answer_meta: bool, result_event: bool) -> Harness {
    let mut h = Harness::new(default_script());
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.hold = true;
        if answer_meta {
            inner.answer = Some(json!({"stopReason": "end_turn",
                "_meta": {"claude": {"carried": {"seq": 7, "promptIds": ["optchat-steer:x:1"]}}}}));
        }
    }
    h.connect();
    h.say("user_local", "what is 19 times 21?");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    // The fake records the prompt before it appends the turn's own events:
    // the carried turn comes after them, as in acpmux.
    while !h
        .agents
        .inner
        .lock()
        .unwrap()
        .events
        .get("s1")
        .is_some_and(|e| e.iter().any(|e| e.kind == "turn_end"))
    {
        std::thread::yield_now();
    }
    let mut events = carried_events();
    if !result_event {
        events.remove(0);
    }
    h.agents.append_events("s1", events);
    h.agents.hold(false);
    h.settle_posts();
    h
}

#[test]
fn the_turn_follows_a_carried_turn_named_by_its_turn_result_and_the_answer() {
    let h = run_carried(true, true);
    let all = posts(&h).join("\n---\n");
    assert!(all.contains("answer 0"), "the first answer: {all}");
    assert!(all.contains("Corrected: 418."), "the carried answer: {all}");
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1, "one turn");
}

#[test]
fn the_turn_follows_a_carried_turn_started_with_no_turn_result_read() {
    let h = run_carried(true, false);
    let all = posts(&h).join("\n---\n");
    assert!(all.contains("Corrected: 418."), "the carried answer: {all}");
}

#[test]
fn the_turn_follows_a_carried_turn_that_carries_again() {
    let mut h = Harness::new(default_script());
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.hold = true;
        inner.answer = Some(json!({"stopReason": "end_turn",
            "_meta": {"claude": {"carried": {"seq": 7, "promptIds": ["optchat-steer:x:1"]}}}}));
    }
    h.connect();
    h.say("user_local", "what is 19 times 21?");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    // The fake records the prompt before it appends the turn's own events:
    // the carried turn comes after them, as in acpmux.
    while !h
        .agents
        .inner
        .lock()
        .unwrap()
        .events
        .get("s1")
        .is_some_and(|e| e.iter().any(|e| e.kind == "turn_end"))
    {
        std::thread::yield_now();
    }
    let mut events = carried_events();
    // This carried turn carries again: its result names the next one.
    events.pop();
    events.push(json!({"dir": "mux", "kind": "turn_result", "msg": {"status": "completed", "carriedTo": {"turnId": "t3"}}}));
    events.push(
        json!({"dir": "mux", "kind": "turn_started", "msg": {"carried": ["optchat-steer:x:2"]}}),
    );
    events.push(update(
        "agent_message_chunk",
        json!({"content": {"type": "text", "text": "And the ttl is 600."}}),
    ));
    events.push(json!({"dir": "mux", "kind": "turn_end", "msg": {}}));
    events.push(json!({"dir": "mux", "kind": "turn_result", "msg": {"status": "completed"}}));
    h.agents.append_events("s1", events);
    h.agents.hold(false);
    h.settle_posts();
    let all = posts(&h).join("\n---\n");
    assert!(
        all.contains("Corrected: 418."),
        "the first carried answer: {all}"
    );
    assert!(
        all.contains("And the ttl is 600."),
        "the second carried answer: {all}"
    );
}

#[test]
fn a_turn_with_no_carry_ends_at_its_turn_end_as_before() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "hello");
    h.settle_posts();
    let all = posts(&h).join("\n---\n");
    assert!(all.contains("answer 0"), "{all}");
    let _ = Duration::from_millis(0);
}

fn pending_carry(restart_first: bool) -> (Harness, Vec<serde_json::Value>) {
    pending_carry_with_gap(restart_first, None)
}

fn pending_carry_with_gap(
    restart_first: bool,
    gap: Option<std::sync::mpsc::Sender<()>>,
) -> (Harness, Vec<serde_json::Value>) {
    use std::sync::{Arc, Mutex};
    let dir = tempfile::tempdir().unwrap();
    let cfg = settings(dir.path());
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    // Wait for the original answer to be processed, not merely queued.
    let (tx, rx) = std::sync::mpsc::channel();
    let mut h = Harness::configured(
        dir,
        default_script(),
        owner,
        cfg,
        Arc::new(move |s| {
            if s.contains("following it") {
                let _ = tx.send(());
            }
            if let Some(tx) = gap.as_ref().filter(|_| s.contains("disconnected")) {
                let _ = tx.send(());
            }
        }),
    );
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "what is 19 times 21?");
    while !h
        .agents
        .inner
        .lock()
        .unwrap()
        .events
        .get("s1")
        .is_some_and(|v| v.iter().any(|e| e.kind == "turn_end"))
    {
        h.poll_step();
    }
    let mut events = carried_events();
    let later = events.split_off(2);
    if restart_first {
        // acpmux settles a turn it could not restore with a turn_result
        // alone. Its first prompt's successful receipt still exists.
        events.push(json!({"dir":"mux","kind":"turn_result","msg":{"status":"failed","detail":"outcome_unknown","turnId":"t2"}}));
        h.agents.inner.lock().unwrap().signals["s1"]
            .send(optchat_chief::acpmux::TurnSignal::Handoff)
            .unwrap();
    }
    h.agents.append_events("s1", events);
    h.agents.hold(false);
    while rx.try_recv().is_err() {
        h.poll_step();
        assert!(
            !h.brain.is_idle(),
            "the original receipt lost a pending carry"
        );
    }
    (h, later)
}

/// A saved promptOutcome can omit the live answer's Claude metadata. The
/// event log still proves there is a second reply in progress.
#[test]
fn a_saved_receipt_waits_for_an_already_started_carried_turn() {
    use optchat_chief::acpmux::TurnSignal;
    let (mut h, later) = pending_carry(false);
    let tx = h.agents.inner.lock().unwrap().signals["s1"].clone();
    tx.send(TurnSignal::Handoff).unwrap();
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert("s1".into(), "running".into());
    tx.send(TurnSignal::Noted).unwrap();
    // A healthy stream outlives the missing-session grace period.
    let end = std::time::Instant::now() + Duration::from_millis(2250);
    while std::time::Instant::now() < end && !h.brain.is_idle() {
        h.poll_step();
    }
    assert!(!h.brain.is_idle());
    h.agents.push_events("s1", later);
    h.settle_posts();
    let all = posts(&h).join(" ");
    assert!(all.contains("Corrected: 418."), "{all}");
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
}

#[test]
fn a_missing_carried_session_cannot_hold_stop_or_restart_the_work() {
    for stop in [false, true] {
        missing_carry(false, stop);
    }
}

#[test]
fn a_restart_before_the_first_receipt_cannot_leave_a_carry_open() {
    for stop in [false, true] {
        missing_carry(true, stop);
    }
}

fn missing_carry(restart_first: bool, stop: bool) {
    use optchat_chief::acpmux::TurnSignal;
    use optchat_chief::brain::Input;
    let (mut h, _) = pending_carry(restart_first);
    let tx = h.agents.inner.lock().unwrap().signals["s1"].clone();
    {
        let mut agent = h.agents.inner.lock().unwrap();
        agent.ignore_cancels = usize::MAX;
        if !restart_first {
            agent.events_error = Some("unknown session".into());
        }
    }
    if !restart_first {
        tx.send(TurnSignal::Handoff).unwrap();
    }
    if stop {
        let (reply, rx) = std::sync::mpsc::channel();
        h.brain.step(Input::Stop { reply });
        assert_eq!(rx.try_recv().unwrap()["stopped"], true);
    }
    if !restart_first {
        let _ = tx.send(TurnSignal::Noted);
    }
    let end = std::time::Instant::now() + Duration::from_secs(4);
    while !h.brain.is_idle() && std::time::Instant::now() < end {
        h.poll_step();
    }
    assert!(h.brain.is_idle(), "missing carried reply blocked Chief");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    let all = posts(&h);
    if stop {
        assert!(all.is_empty(), "{all:?}");
    } else {
        assert_eq!(all.len(), 1);
        assert!(all[0].contains("confirm"), "{all:?}");
    }
}

#[test]
fn a_live_carry_survives_missing_history_after_the_receipt() {
    let (h, later) = pending_carry(false);
    live_during_gap(h, later, "waiting");
}

#[test]
fn a_live_carry_hidden_by_a_receipt_gap_survives_handoff() {
    hidden_carry(true);
}

#[test]
fn a_live_carry_can_start_after_a_readable_old_turn_end() {
    hidden_carry(false);
}

fn hidden_carry(gap: bool) {
    let mut h = Harness::new(default_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "what is 19 times 21?");
    let first_end = loop {
        h.poll_step();
        let inner = h.agents.inner.lock().unwrap();
        if let Some(e) = inner
            .events
            .get("s1")
            .and_then(|v| v.iter().find(|e| e.kind == "turn_end"))
        {
            break e.seq;
        }
    };
    h.agents.push_events("s1", vec![]);
    while optchat_chief::state::folded(&h.chat, "s1") < first_end {
        h.poll_step();
    }
    // The saved answer is for T1. Neither the carry flag nor the
    // start of T2 has reached Chief when the daemon changes.
    h.agents.inner.lock().unwrap().answer =
        Some(json!({"stopReason":"end_turn","_meta":{"acpmux":{"duplicate":true}}}));
    if gap {
        live_during_gap(h, carried_events(), "running");
    } else {
        use optchat_chief::acpmux::TurnSignal;
        {
            let mut a = h.agents.inner.lock().unwrap();
            a.session_status.insert("s1".into(), "running".into());
            a.signals["s1"].send(TurnSignal::Handoff).unwrap();
        }
        h.agents.hold(false);
        let until = std::time::Instant::now() + Duration::from_millis(1250);
        while std::time::Instant::now() < until && !h.brain.is_idle() {
            h.poll_step();
        }
        assert!(
            !h.brain.is_idle(),
            "retired the first turn despite the running successor"
        );
        h.agents.push_events("s1", carried_events());
        h.settle_posts();
        assert!(posts(&h).join(" ").contains("Corrected: 418."));
    }
}

fn live_during_gap(mut h: Harness, later: Vec<serde_json::Value>, status: &str) {
    use optchat_chief::acpmux::TurnSignal;
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.session_status.insert("s1".into(), status.into());
        a.events_error = Some("history temporarily unavailable".into());
        a.signals["s1"].send(TurnSignal::Handoff).unwrap();
        a.signals["s1"].send(TurnSignal::Noted).unwrap();
    }
    h.agents.hold(false);
    let end = std::time::Instant::now() + Duration::from_secs(5);
    while std::time::Instant::now() < end && !h.brain.is_idle() {
        h.poll_step();
    }
    assert!(
        !h.brain.is_idle(),
        "lost a {status} carry with inaccessible history"
    );
    {
        let mut a = h.agents.inner.lock().unwrap();
        assert!(a.ended.is_empty());
        a.events_error = None;
    }
    // The first readable response may still stop at T1's turn_end.
    // While T2 is running, an empty tail is no proof of completion.
    h.agents.push_events("s1", vec![]);
    let end = std::time::Instant::now() + Duration::from_millis(1250);
    while std::time::Instant::now() < end && !h.brain.is_idle() {
        h.poll_step();
    }
    assert!(!h.brain.is_idle(), "an empty page retired the live carry");
    {
        let mut a = h.agents.inner.lock().unwrap();
        // An unrelated background approval can leave a completed
        // session Waiting even after the authoritative final result.
        a.session_status.insert("s1".into(), "waiting".into());
    }
    h.agents.push_events("s1", later);
    let end = std::time::Instant::now() + Duration::from_secs(2);
    while std::time::Instant::now() < end && !h.brain.is_idle() {
        h.poll_step();
    }
    assert!(
        h.brain.is_idle(),
        "a final turn_result must win over a background wait"
    );
    h.settle_posts();
    let text = posts(&h).join(" ");
    assert_eq!(text.matches("Corrected: 418.").count(), 1, "{text}");
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
}

#[test]
fn an_idle_carried_session_is_bounded_even_without_a_socket_restart() {
    let (mut h, _) = pending_carry(false);
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.session_status.insert("s1".into(), "idle".into());
        a.events_error = Some("lost the end of the carried command".into());
    }
    h.agents.push_events("s1", vec![]);
    let end = std::time::Instant::now() + Duration::from_secs(5);
    while std::time::Instant::now() < end && !h.brain.is_idle() {
        h.poll_step();
    }
    assert!(
        h.brain.is_idle(),
        "waiting for a receipt the finished carry will never send"
    );
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    assert!(posts(&h).join(" ").contains("confirm"));
}

#[test]
fn explicit_stop_survives_failed_retirement_during_a_carry_disconnect() {
    use optchat_chief::acpmux::{AgentEvent, TurnSignal};
    use optchat_chief::brain::Input;
    let (observed, gap) = std::sync::mpsc::channel();
    let (mut h, _) = pending_carry_with_gap(false, Some(observed));
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.events_error = Some("disconnected".into());
        a.cancel_errors_once
            .extend((0..12).map(|_| "disconnected".to_owned()));
        a.end_error = Some("disconnected".into());
        a.signals["s1"].send(TurnSignal::Handoff).unwrap();
        a.signals["s1"].send(TurnSignal::Noted).unwrap();
    }
    gap.recv_timeout(Duration::from_secs(5))
        .expect("the reader observed the disconnect");
    let (reply, rx) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    assert_eq!(rx.try_recv().unwrap()["stopped"], true);
    let end = std::time::Instant::now() + Duration::from_secs(5);
    while h.brain.state().turn.is_some() && std::time::Instant::now() < end {
        h.poll_step();
    }
    assert!(h.brain.state().turn.is_none());
    assert!(
        h.brain
            .state()
            .orphans
            .iter()
            .any(|o| o.session == "s1" && o.owner_stopped),
        "forgot the undelivered Stop"
    );
    h.brain.step(Input::from(AgentEvent::Down));
    let cancelled = {
        let mut a = h.agents.inner.lock().unwrap();
        a.end_error = None;
        a.events_error = None;
        a.cancel_errors_once.clear();
        a.session_status.insert("s1".into(), "running".into());
        a.cancels.len()
    };
    h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    let end = std::time::Instant::now() + Duration::from_secs(3);
    while !h.brain.state().orphans.is_empty() && std::time::Instant::now() < end {
        h.poll_step();
    }
    assert!(h.brain.state().orphans.is_empty());
    let a = h.agents.inner.lock().unwrap();
    assert!(a.cancels.len() > cancelled);
    assert!(a.ended.iter().any(|id| id == "s1"));
    assert_eq!(a.prompts.len(), 1);
}

#[test]
fn the_last_carry_read_honors_a_complete_result_without_a_wake() {
    carry_at_expiry(None);
}

#[test]
fn the_last_carry_read_follows_a_successor_without_a_wake() {
    carry_at_expiry(Some(Probe::Running));
}

#[test]
fn a_failed_status_probe_cannot_expire_a_newly_observed_carry() {
    carry_at_expiry(Some(Probe::Timeout));
}

#[test]
fn a_stale_idle_probe_cannot_expire_a_newly_observed_carry() {
    carry_at_expiry(Some(Probe::Idle));
}

#[test]
fn a_carry_observed_at_the_deadline_waits_for_its_own_result() {
    carry_at_expiry(Some(Probe::Result));
}

#[test]
fn a_carry_observed_at_the_deadline_waits_for_its_own_successor() {
    carry_at_expiry(Some(Probe::Successor));
}

enum Probe {
    Result,
    Successor,
    Running,
    Timeout,
    Idle,
}

fn carry_at_expiry(probe: Option<Probe>) {
    use std::sync::{Arc, Mutex};
    let dir = tempfile::tempdir().unwrap();
    let cfg = settings(dir.path());
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    let (tx, rx) = std::sync::mpsc::channel();
    let first_ended = matches!(probe, Some(Probe::Result | Probe::Successor));
    let mut h = Harness::configured(
        dir,
        Box::new(move |_, _| {
            let mut page = vec![json!({"dir":"mux","kind":"turn_started","msg":{}})];
            if first_ended {
                page.push(json!({"dir":"mux","kind":"turn_end","msg":{}}));
            }
            page
        }),
        owner,
        cfg,
        Arc::new(move |s| {
            if s.contains("following it") {
                let _ = tx.send(());
            }
        }),
    );
    {
        let mut a = h.agents.inner.lock().unwrap();
        a.session_status.insert("s1".into(), "running".into());
        a.answer = Some(json!({
            "stopReason":"end_turn",
            "_meta":{"claude":{"carried":{"seq":7,"promptIds":["optchat-steer:x:1"]}}}
        }));
    }
    h.connect();
    h.say("user_local", "what is 19 times 22?");
    let start = std::time::Instant::now();
    while rx.try_recv().is_err() {
        assert!(start.elapsed() < WAIT, "no live receipt");
        h.poll_step();
    }
    let first = h.agents.inner.lock().unwrap().events["s1"].len() as u64;
    let mut events = carried_events();
    let later = match probe {
        Some(Probe::Successor) => {
            events.pop();
            events.push(json!({"dir":"mux","kind":"turn_result","msg":{"status":"completed","carriedTo":{"turnId":"t3"}}}));
            Some(vec![
                json!({"dir":"mux","kind":"turn_started","msg":{"carried":["optchat-steer:x:2"]}}),
                update(
                    "agent_message_chunk",
                    json!({"content":{"type":"text","text":"Third answer."}}),
                ),
                json!({"dir":"mux","kind":"turn_end","msg":{}}),
                json!({"dir":"mux","kind":"turn_result","msg":{"status":"completed"}}),
            ])
        }
        Some(Probe::Result) => Some(events.split_off(4)),
        Some(_) => Some(events.split_off(2)),
        None => None,
    };
    {
        let mut a = h.agents.inner.lock().unwrap();
        if matches!(probe, Some(Probe::Idle)) {
            a.session_status.insert("s1".into(), "idle".into());
        }
        a.fail_status_once = matches!(probe, Some(Probe::Timeout));
    }
    if !first_ended {
        events.insert(0, json!({"dir":"mux","kind":"turn_end","msg":{}}));
    }
    let through = first + events.len() as u64;
    // No notification. Only the worker's deadline read can see T2.
    h.agents.append_events("s1", events);
    if let Some(later) = later {
        let start = std::time::Instant::now();
        // Only release the tail after the runner has folded the new
        // start. Seeing a history request alone can precede its read.
        while h
            .brain
            .state()
            .turn
            .as_ref()
            .is_some_and(|t| t.after < through)
        {
            assert!(start.elapsed() < WAIT + Duration::from_secs(4));
            h.poll_step();
        }
        if !matches!(probe, Some(Probe::Running)) {
            // Give the worker a chance to retire this very prompt if it
            // accidentally inherited the expired deadline of its parent.
            std::thread::sleep(Duration::from_millis(300));
            h.agents
                .inner
                .lock()
                .unwrap()
                .session_status
                .insert("s1".into(), "running".into());
            if matches!(probe, Some(Probe::Idle)) {
                // No wake accompanies the status change.
                std::thread::sleep(Duration::from_secs(2));
            }
        }
        h.agents.push_events("s1", later);
    }
    let start = std::time::Instant::now();
    while h.brain.state().turn.is_some() {
        assert!(start.elapsed() < WAIT + Duration::from_secs(4));
        h.poll_step();
    }
    assert!(h.brain.state().orphans.is_empty(), "lost a running carry");
    h.settle_posts();
    if matches!(probe, Some(Probe::Successor)) {
        let replies = posts(&h);
        assert_eq!(replies.len(), 1, "{replies:?}");
        assert!(replies[0].ends_with("Third answer."), "{replies:?}");
    } else {
        assert_eq!(posts(&h), ["Corrected: 418."]);
    }
    let agent = h.agents.inner.lock().unwrap();
    assert!(agent.cancels.is_empty(), "{:?}", agent.cancels);
    assert_eq!(agent.prompts.len(), 1);
}
