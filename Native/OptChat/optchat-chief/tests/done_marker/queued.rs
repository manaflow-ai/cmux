use super::*;
use optchat_chief::{acpmux::AgentEvent, brain::Input, tools::ControlCall};
use std::sync::mpsc::channel;
const SIDE: &str = "conv_side";

pub(super) fn wait_for_registration(h: &mut Harness) {
    while h
        .brain
        .state()
        .turn
        .as_ref()
        .and_then(|t| t.session_id.as_ref())
        .is_none()
    {
        h.poll_step();
    }
}

fn session(status: &str) -> cmux_chief::acp::SessionSummary {
    serde_json::from_value(
        json!({"sessionId":"child","name":"a1","harness":"claude","status":status}),
    )
    .unwrap()
}

fn deliver(h: &mut Harness, text: &str) {
    let (tx, rx) = channel();
    h.brain.step(Input::Tell {
        id: "a1".into(),
        message: text.into(),
        key: None,
        queue: true,
        reply: tx,
    });
    let reply = rx.try_recv().unwrap().unwrap();
    assert!(reply.starts_with("outcome: queued"), "{reply}");
}

fn release(h: &mut Harness) {
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
}

fn resume(h: &mut Harness) {
    run_control(h, "resume");
}

fn run_control(h: &mut Harness, action: &str) {
    control_with_message(h, action, None)
}
fn control_with_message(h: &mut Harness, action: &str, message: Option<String>) {
    let (reply, rx) = channel();
    h.brain.step(Input::Control {
        request: ControlCall {
            action: action.into(),
            message,
            id: Some("a1".into()),
            ..Default::default()
        },
        reply,
    });
    loop {
        if let Ok(response) = rx.try_recv() {
            let answer = response.unwrap();
            assert!(
                answer.starts_with("outcome: done") || answer.starts_with("outcome: queued"),
                "{answer}"
            );
            return;
        }
        h.poll_step();
    }
}

fn append_completion(h: &mut Harness, reason: &str, words: &str) {
    h.agents.append_events(
        "child",
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":words}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":reason}}),
        ],
    );
}

fn complete(h: &mut Harness, reason: &str) {
    append_completion(h, reason, "only the side should see this result");
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
}

#[test]
fn a_late_completion_before_resume_still_belongs_to_its_first_chat() {
    late("end_turn");
}

#[test]
fn a_late_cancellation_leaves_the_new_assignment_pending() {
    late("cancelled");
}

fn late(reason: &str) {
    let (mut h, side, old) = assignment(true, true);
    h.agents.hold(true);
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("running")])));
    h.connect_home();
    let id = report(&mut h, "agent~Basil~fyi~~while-pausing");
    h.step_to_prompts(1);
    wait_for_registration(&mut h);
    deliver(&mut h, "Home wants to check another build");
    complete(&mut h, reason);
    release(&mut h);
    let state = h.brain.state();
    assert_eq!(state.relay_waiters.get(&id).map(String::as_str), Some(CONV));
    assert!(state.spawns["batch"].working_for(&id));
    assert!(state.open_answers.contains(&id));
    let owner = h.owner.lock().unwrap();
    assert!(!owner.run_steps.iter().any(|(chat, _, step)| {
        chat == CONV
            && serde_json::to_string(step)
                .unwrap()
                .contains("only the side")
    }));
    if reason == "end_turn" {
        assert!(owner.stores[side].ops.iter().any(
            |(_, op)| matches!(op,Op::MessageSend{answers,answers_pending,..}
            if *answers==old && answers_pending.is_empty())
        ));
    }
}

#[test]
fn a_paused_inbox_survives_the_finished_spawn_retention_limit() {
    let mut h = paused_assignment(false);
    let id = hold_report(&mut h);
    deliver(&mut h, "Home work");
    release(&mut h);
    let mut state = h.brain.state().clone();
    for i in 1..=256 {
        state.spawns.insert(
            format!("finished-{i}"),
            optchat_chief::state::SpawnRecord {
                started_ms: i,
                ..Default::default()
            },
        );
    }
    assert_eq!(state.prune_spawns(), 1);
    assert!(state.spawns.contains_key("batch"));
    assert!(state.spawns["batch"].working_for(&id));
}

#[test]
fn two_chats_telling_a_paused_child_must_receive_distinct_completions() {
    two(false);
}

#[test]
fn two_chats_telling_a_paused_child_before_restart_keep_both_assignments() {
    two(true);
}

fn queued_pair(script: Script) -> (Harness, String, String) {
    let mut h = paused_with(false, script);
    let first = hold_report(&mut h);
    deliver(&mut h, "build ALDER for Home");
    release(&mut h);
    h.agents.hold(true);
    let other = h.post_side(SIDE, "user_local", "[inbox] Elm assigned another task");
    h.owner
        .lock()
        .unwrap()
        .stores
        .get_mut(SIDE)
        .unwrap()
        .messages
        .last_mut()
        .unwrap()
        .client_msg_id = "agent~Elm~question~~side".into();
    h.wake(&[(SIDE, other.seq)]);
    h.step_to_prompts(2);
    wait_for_registration(&mut h);
    deliver(&mut h, "check BASALT for the other chat");
    release(&mut h);
    (h, first, other.id)
}

fn two(restart: bool) {
    let (mut h, first, second) = queued_pair(no_reply());
    if restart {
        h = restart_child_harness(h);
        assert!(h.owner.lock().unwrap().stores.contains_key(SIDE));
        h.brain
            .step(Input::from(AgentEvent::Up(vec![session("idle")])));
        h.connect_home();
    }
    let state = h.brain.state();
    for (id, conversation) in [(&first, CONV), (&second, SIDE)] {
        assert_eq!(
            state.relay_waiters.get(id).map(String::as_str),
            Some(conversation)
        );
        assert!(state.spawns["batch"].working_for(id), "{id}");
    }
    h.agents.hold(true);
    resume(&mut h);
    {
        let a = h.agents.inner.lock().unwrap();
        let task = serde_json::to_string(a.prompts.last().unwrap()).unwrap();
        assert!(task.contains("ALDER") && !task.contains("BASALT"), "{task}");
    }
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert_eq!(sub.answers, vec![first.clone()]);
    assert_eq!(sub.report_run.as_ref().unwrap().0, CONV);
    h.agents.hold(false);
    h.agents.release();
    // The turn response accounts for usage. The watch carries the
    // idle notifications that actually drive delivery of both results.
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert_eq!(sub.report_run.as_ref().unwrap().0, SIDE);
    assert_eq!(sub.answers, vec![second.clone()]);
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(6);
    while !h.brain.state().relay_waiters.is_empty() && std::time::Instant::now() < deadline {
        h.settle_posts();
        if let Ok(i) = h.rx.recv_timeout(std::time::Duration::from_millis(10)) {
            h.brain.step(i);
        }
    }
    h.settle_posts();
    let a = h.agents.inner.lock().unwrap();
    let tasks: Vec<_> = a
        .prompts
        .iter()
        .zip(&a.prompt_sessions)
        .filter(|(_, session)| session.as_str() == "child")
        .map(|(prompt, _)| serde_json::to_string(prompt).unwrap())
        .collect();
    assert_eq!(tasks.len(), 2, "{tasks:?}");
    assert!(
        tasks[1].contains("BASALT") && !tasks[1].contains("ALDER"),
        "{tasks:?}"
    );
    drop(a);
    let owner = h.owner.lock().unwrap();
    for (id, ops) in [(&first, &owner.ops), (&second, &owner.stores[SIDE].ops)] {
        assert_eq!(ops.iter().filter(|(_,op)|matches!(op,Op::MessageSend{answers,answers_pending,..} if answers.contains(id)&&answers_pending.is_empty())).count(),1,"{id}");
    }
    assert!(h.brain.state().relay_waiters.is_empty());
}

#[test]
fn an_uncertain_receipt_during_the_assigning_turn_keeps_the_real_reply() {
    receipt(false);
}

#[test]
fn an_uncertain_receipt_during_the_assigning_turn_tracks_a_pending_sibling() {
    receipt(true);
}

fn receipt(sibling: bool) {
    let mut h = paused_with(
        false,
        if sibling {
            no_reply()
        } else {
            default_script()
        },
    );
    h.agents.inner.lock().unwrap().steer_at_end = true;
    let id = hold_report(&mut h);
    let (reply, rx) = channel();
    h.brain.step(Input::Tell {
        id: "a2".into(),
        message: "observe a single result".into(),
        key: None,
        queue: true,
        reply,
    });
    let sent = rx.try_recv().unwrap().unwrap();
    assert!(sent.starts_with("outcome: done"), "{sent}");
    if sibling {
        deliver(&mut h, "remaining work for this report");
    }
    h.brain.step(Input::from(AgentEvent::SessionChanged(
        serde_json::from_value(
            json!({"sessionId":"peer","name":"a2","harness":"claude","status":"idle"}),
        )
        .unwrap(),
    )));
    h.agents.wait_steers(1);
    h.brain.step(Input::Steered {
        id: 1,
        result: Err("steer.receipt_unknown".into()),
    });
    release(&mut h);
    let state = h.brain.state();
    let owner = h.owner.lock().unwrap();
    let received: Vec<_> = owner
        .ops
        .iter()
        .filter_map(|(_, op)| match op {
            Op::MessageSend {
                answers,
                answers_pending,
                parts,
                ..
            } if answers.contains(&id) => Some((answers_pending, parts)),
            _ => None,
        })
        .collect();
    assert_eq!(received.len(), 1, "{received:?}");
    if sibling {
        assert!(state.open_answers.contains(&id));
        assert_eq!(state.relay_waiters.get(&id).map(String::as_str), Some(CONV));
        assert_eq!(received[0].0, &vec![id]);
    } else {
        assert!(!state.open_answers.contains(&id));
        assert!(!state.relay_waiters.contains_key(&id));
        assert!(received[0].0.is_empty());
        assert!(
            matches!(&received[0].1[..],[Part::Text{text,..}] if !text.contains("confirm")),
            "{received:?}"
        );
    }
}

fn prompts(h: &Harness) -> Vec<String> {
    let agent = h.agents.inner.lock().unwrap();
    agent
        .prompt_sessions
        .iter()
        .zip(&agent.prompts)
        .filter(|(s, _)| s.as_str() == "child")
        .map(|(_, p)| serde_json::to_string(p).unwrap())
        .collect()
}

#[test]
fn an_explicit_restart_of_a_paused_inbox_delivers_the_first_assignment() {
    let (mut h, first, _) = queued_pair(no_reply());
    h.agents.hold(true);
    run_control(&mut h, "restart");
    let got = prompts(&h);
    assert_eq!(got.len(), 1);
    assert!(got[0].contains("ALDER") && !got[0].contains("BASALT"));
    assert_eq!(h.brain.state().sub("a1").unwrap().1.answers, vec![first]);
    h.agents.hold(false);
}

#[test]
fn an_unstarted_batch_after_a_failed_prompt_is_dispatched_on_reconnect() {
    retry_batch(true);
}
#[test]
fn an_unstarted_batch_after_a_failed_prompt_is_dispatched_on_the_next_tick() {
    retry_batch(false);
}

fn retry_batch(reconnect: bool) {
    let (mut h, _, second) = queued_pair(no_reply());
    resume(&mut h);
    h.agents
        .inner
        .lock()
        .unwrap()
        .prompt_errors_once
        .push_back("offline before sending".into());
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    release(&mut h);
    assert_eq!(prompts(&h).len(), 1);
    assert!(h.brain.state().spawns["batch"].working_for(&second));
    if reconnect {
        h = restart_child_harness(h);
        h.brain
            .step(Input::from(AgentEvent::Up(vec![session("idle")])));
        h.connect_home();
        assert_eq!(prompts(&h).len(), 1);
    } else {
        h.brain.step(Input::SubTick);
        assert_eq!(prompts(&h).len(), 2);
    }
    let task = prompts(&h).pop().unwrap();
    assert!(task.contains("BASALT") && !task.contains("ALDER"), "{task}");
    assert_eq!(h.brain.state().sub("a1").unwrap().1.answers, vec![second]);
}

fn extra_run(waiting: bool) -> Script {
    Box::new(move |turn, blocks| {
        if turn != 2 {
            return no_reply()(turn, blocks);
        }
        let mut events = vec![json!({"dir":"mux","kind":"turn_started","msg":{}})];
        let text = if waiting {
            events.push(process("running"));
            "Red and green are still running on the fleet; I report when they end."
        } else {
            "My implementation is unpushed."
        };
        events.push(update(
            "agent_message_chunk",
            json!({"content":{"type":"text","text":text}}),
        ));
        events.push(json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}));
        events
    })
}

fn process(status: &str) -> serde_json::Value {
    json!({"dir":"mux","kind":"process_update","msg":{"process":{
        "id":"child/bwait1","state":status,"origin":"background",
        "description":"wait for the red and green fleet steps"}}})
}

#[test]
fn a_required_followup_belongs_to_the_first_batch_until_completed() {
    automatic_followup("marker");
}
#[test]
fn a_required_followup_with_an_empty_reply_still_closes_the_original_assignment() {
    automatic_followup("empty");
}
#[test]
fn a_required_followup_with_a_quiet_ack_still_closes_the_original_assignment() {
    automatic_followup("ack");
}

fn automatic_followup(kind: &'static str) {
    let script: Script = Box::new(move |turn, blocks| {
        if serde_json::to_string(blocks)
            .unwrap()
            .contains("[follow-up]")
        {
            if kind == "empty" {
                return silent()(turn, blocks);
            }
            if kind == "ack" {
                return vec![
                    json!({"dir":"mux","kind":"user_message","msg":{"promptId":"optchat-fyi:a1:12"}}),
                    json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"optchat-fyi:a1:12"}}),
                    update(
                        "agent_message_chunk",
                        json!({"content":{"type":"text","text":"Got it."}}),
                    ),
                    json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
                ];
            }
        }
        extra_run(false)(turn, blocks)
    });
    let (mut h, first, second) = queued_pair(script);
    resume(&mut h);
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    let tasks = prompts(&h);
    assert_eq!(tasks.len(), 2, "{tasks:?}");
    assert!(
        tasks[1].contains("[follow-up]") && !tasks[1].contains("BASALT"),
        "{tasks:?}"
    );
    assert_eq!(
        h.brain.state().sub("a1").unwrap().1.answers,
        vec![first.clone()]
    );
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    assert_eq!(prompts(&h).len(), 3);
    assert_eq!(
        h.brain.state().sub("a1").unwrap().1.answers,
        vec![second.clone()]
    );
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    release(&mut h);
    let owner = h.owner.lock().unwrap();
    for (id, ops) in [(&first, &owner.ops), (&second, &owner.stores[SIDE].ops)] {
        assert_eq!(ops.iter().filter(|(_,op)|matches!(op,Op::MessageSend{answers,answers_pending,..} if answers.contains(id)&&answers_pending.is_empty())).count(),1,"{id}");
    }
    assert!(
        owner.run_steps.iter().any(|(chat, _, steps)| chat == CONV
            && serde_json::to_string(steps)
                .unwrap()
                .contains("My implementation is unpushed.")),
        "{:?}",
        owner.run_steps
    );
}

#[test]
fn a_background_wait_cannot_release_its_assignment_to_the_next_chat() {
    let (mut h, first, second) = queued_pair(extra_run(true));
    let time = std::sync::Arc::new(std::sync::Mutex::new(1_800_000_000_000u64));
    let t = time.clone();
    h.brain
        .set_clock(std::sync::Arc::new(move || *t.lock().unwrap()));
    resume(&mut h);
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert_eq!(prompts(&h).len(), 1);
    assert!(sub.waiting());
    assert_eq!(sub.answers, vec![first]);
    h.agents.append_events("child", vec![process("lost")]);
    *time.lock().unwrap() += 11 * 60 * 1000;
    h.brain.step(Input::SubTick);
    assert_eq!(prompts(&h).len(), 2);
    assert_eq!(h.brain.state().sub("a1").unwrap().1.answers, vec![second]);
}

#[test]
fn failed_continuation_survives_explicit_restart_before_a_second_chat() {
    let (mut h, first, second) = queued_pair(extra_run(false));
    resume(&mut h);
    h.agents
        .inner
        .lock()
        .unwrap()
        .prompt_errors_once
        .push_back("offline before sending".into());
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    assert_eq!(prompts(&h).len(), 1);
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert!(sub.inbox.first().unwrap().continuation);
    run_control(&mut h, "restart");
    let tasks = prompts(&h);
    assert_eq!(tasks.len(), 2);
    assert!(tasks[1].contains("[follow-up]") && !tasks[1].contains("BASALT"));
    assert_eq!(
        h.brain.state().sub("a1").unwrap().1.answers,
        vec![first.clone()]
    );
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    let tasks = prompts(&h);
    assert_eq!(tasks.len(), 3);
    assert!(tasks[2].contains("BASALT") && !tasks[2].contains("[follow-up]"));
    assert_eq!(
        h.brain.state().sub("a1").unwrap().1.answers,
        vec![second.clone()]
    );
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    release(&mut h);
    let owner = h.owner.lock().unwrap();
    for (id, ops) in [(&first, &owner.ops), (&second, &owner.stores[SIDE].ops)] {
        assert_eq!(ops.iter().filter(|(_,op)|matches!(op,Op::MessageSend{answers,answers_pending,..} if answers.contains(id)&&answers_pending.is_empty())).count(),1,"{id}");
    }
}
#[test]
fn logging_a_quiet_wait_after_reopening_keeps_the_assignment() {
    let (mut h, first, second) = queued_pair(extra_run(true));
    resume(&mut h);
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("running"))));
    let mut state = h.brain.state().clone();
    let sub = state.sub("a1").unwrap().1;
    assert!(sub.reopened && sub.waiting_ms != 0 && sub.report.is_some());
    let floor = sub.report_floor.unwrap_or(sub.floor.max(sub.next_receipt));
    state.spawn_logged(&optchat_chief::state::SpawnRef {
        spawn: "batch".into(),
        subs: vec![("a1".into(), floor)],
        quiet: true,
        requires_approval: true,
    });
    let sub = state.sub("a1").unwrap().1;
    assert!(sub.report.is_none());
    assert_eq!(
        sub.report_run.as_ref().map(|run| run.0.as_str()),
        Some(CONV)
    );
    assert!(state.spawns["batch"].working_for(&first));
    assert!(state.spawns["batch"].working_for(&second));
}

#[test]
fn a_lost_process_after_a_long_wait_releases_the_second_chat() {
    waiting_release(true, false, false);
}
#[test]
fn restart_text_during_a_wait_belongs_to_home() {
    waiting_release(false, true, false);
}
#[test]
fn a_queued_restart_during_a_wait_survives_a_host_reload() {
    waiting_release(false, true, true);
}

#[test]
fn a_long_wait_then_a_queued_restart_finishes_both_chats() {
    waiting_release(true, true, true);
}

fn waiting_release(long: bool, custom: bool, reload: bool) {
    let (mut h, first, second) = queued_pair(extra_run(true));
    let time = std::sync::Arc::new(std::sync::Mutex::new(1_800_000_000_000u64));
    let clock = || {
        let t = time.clone();
        std::sync::Arc::new(move || *t.lock().unwrap())
    };
    h.brain.set_clock(clock());
    resume(&mut h);
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    assert!(h.brain.state().sub("a1").unwrap().1.waiting());
    if long {
        *time.lock().unwrap() += 4 * 60 * 60 * 1000;
        h.brain.step(Input::SubTick);
        assert!(!h.brain.state().sub("a1").unwrap().1.stopped);
        assert_eq!(prompts(&h).len(), 1);
        *time.lock().unwrap() += 11 * 60 * 1000;
        h.brain.step(Input::SubTick);
        assert_eq!(prompts(&h).len(), 1);
    }
    if custom {
        control_with_message(&mut h, "restart", Some("IVY belongs to Home".into()));
        assert_eq!(prompts(&h).len(), 1);
        if reload {
            // Reopen the same acpmux log, including the sequence
            // already consumed by the child before the host restarted.
            let history = h
                .agents
                .inner
                .lock()
                .unwrap()
                .events
                .get("child")
                .unwrap()
                .clone();
            h = restart_child_harness(h);
            h.agents
                .inner
                .lock()
                .unwrap()
                .events
                .insert("child".into(), history);
            h.brain.set_clock(clock());
            assert!(
                h.brain.state().sub("a1").unwrap().1.inbox[0]
                    .text
                    .contains("IVY")
            );
            h.brain
                .step(Input::from(AgentEvent::Up(vec![session("idle")])));
            h.connect_home();
        }
    }
    let n = prompts(&h).len();
    h.agents.append_events("child", vec![process("lost")]);
    *time.lock().unwrap() += 11 * 60 * 1000;
    h.brain.step(Input::SubTick);
    let tasks = prompts(&h);
    assert_eq!(tasks.len(), n + 1, "{tasks:?}");
    if custom {
        assert!(
            tasks[n].contains("IVY") && !tasks[n].contains("BASALT"),
            "{tasks:?}"
        );
        let sub = h.brain.state().sub("a1").unwrap().1;
        assert_eq!(sub.answers, vec![first.clone()]);
        assert_eq!(sub.report_run.as_ref().map(|r| r.0.as_str()), Some(CONV));
        assert!(h.brain.state().spawns["batch"].working_for(&first));
        h.brain
            .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    }
    let tasks = prompts(&h);
    let last = tasks.last().unwrap();
    assert!(
        last.contains("BASALT") && !last.contains("IVY"),
        "{tasks:?}"
    );
    assert_eq!(
        h.brain.state().sub("a1").unwrap().1.answers,
        vec![second.clone()]
    );
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    release(&mut h);
    let owner = h.owner.lock().unwrap();
    for (id, ops) in [(&first, &owner.ops), (&second, &owner.stores[SIDE].ops)] {
        assert_eq!(ops.iter().filter(|(_,op)|matches!(op,Op::MessageSend{answers,answers_pending,..} if answers.contains(id)&&answers_pending.is_empty())).count(),1,"{id}");
    }
}

#[test]
fn a_natural_wake_keeps_the_resumed_result_in_the_side_conversation() {
    natural_wake("substantive");
}
#[test]
fn a_natural_wake_then_an_empty_continuation_still_completes_the_side_result() {
    natural_wake("empty");
}
#[test]
fn a_natural_wake_then_a_quiet_ack_still_completes_the_side_result() {
    natural_wake("ack");
}
#[test]
fn a_natural_wake_then_a_host_restart_before_the_quiet_reply_retains_the_result() {
    natural_wake("reload");
}
#[test]
fn a_natural_wake_while_disconnected_keeps_the_side_reply() {
    natural_wake("disconnected");
}

#[test]
fn a_natural_wake_missed_until_the_wait_tick_keeps_the_side_reply() {
    natural_wake("missed");
}

#[test]
fn a_continuation_ending_with_no_reply_keeps_the_real_answer() {
    natural_wake("no_reply");
}

fn reload_after_wake(mut h: Harness) -> Harness {
    let history = h
        .agents
        .inner
        .lock()
        .unwrap()
        .events
        .get("child")
        .unwrap()
        .clone();
    h = restart_child_harness(h);
    h.agents
        .inner
        .lock()
        .unwrap()
        .events
        .insert("child".into(), history);
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("idle")])));
    h.connect_home();
    h
}

#[test]
fn a_reconnected_wake_does_not_take_the_next_standalone_answer() {
    natural_wake("standalone");
}
#[test]
fn a_missed_wake_does_not_take_the_next_standalone_answer() {
    natural_wake("standalone_tick");
}
#[test]
fn a_claude_background_result_during_disconnect_reaches_the_original_assignment() {
    natural_wake("claude");
}
#[test]
fn a_claude_background_result_on_the_wait_tick_reaches_the_original_assignment() {
    natural_wake("claude_tick");
}

#[test]
fn a_disconnected_private_turn_before_the_real_wake_is_isolated() {
    natural_wake("before");
}
#[test]
fn an_early_standalone_prompt_cannot_hide_the_active_turn_end() {
    natural_wake("prompt_early");
}
#[test]
fn a_skipped_private_turn_without_a_wake_cannot_feed_a_silent_continuation() {
    natural_wake("no_wake");
}
#[test]
fn an_interrupted_background_bracket_cannot_report_partial_text() {
    natural_wake("interrupted");
}
#[test]
fn a_nested_subagent_is_not_the_author_of_a_claude_final() {
    natural_wake("nested");
}

#[test]
fn a_carry_after_private_turn_is_not_the_waiting_assignments_report() {
    natural_wake("private_carry");
}
#[test]
fn a_private_process_notice_is_not_an_assignment_result() {
    natural_wake("private_process");
}
#[test]
fn an_inbox_digest_for_a_private_process_is_not_an_assignment_result() {
    natural_wake("private_digest");
}
#[test]
fn an_inbox_wake_mixing_private_and_assigned_commands_stays_private() {
    natural_wake("private_inbox");
}
#[test]
fn an_owned_notice_can_still_complete_after_a_private_process() {
    natural_wake("private_then_owned");
}

fn private_followup(h: &mut Harness, mode: &str) {
    direct_prompt(h);
    let carried = mode == "private_carry";
    h.agents.append_events("child",vec![
        json!({"dir":"mux","kind":"turn_started","msg":{"turnId":"private-turn","promptId":"standalone"}}),
        if carried {
            json!({"dir":"mux","kind":"user_message","msg":{"turnId":"private-turn","steer":true,"promptId":"private-extra","text":"one more question"}})
        } else {
            json!({"dir":"mux","kind":"process_update","msg":{"process":{"id":"child/p2","taskId":"p2","state":"running","toolCallId":"tool_p2"}}})
        },
        json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"private-turn","stopReason":"end_turn"}})
    ]);
    if carried {
        h.agents.append_events("child",vec![json!({"dir":"mux","kind":"turn_started","msg":{
            "turnId":"second","promptId":"private-extra","carried":{"fromTurnId":"private-turn","promptIds":["private-extra"]}}})]);
    } else {
        let notice = json!({"kind":"notice","processId":"child/p2"});
        let token = if mode == "private_inbox" {
            "inbox-notice-417"
        } else {
            "bg-done-codex-p2"
        };
        let source = if mode == "private_inbox" {
            json!({"kind":"inbox_notice","threads":[{"promptIds":["bg-done-codex-bwait1","bg-done-codex-p2"],"messages":[
                {"notice":{"sender":"acpmux"},"promptId":"bg-done-codex-bwait1"},
                {"notice":{"sender":"acpmux"},"promptId":"bg-done-codex-p2"}]}]})
        } else if mode == "private_digest" {
            json!({"kind":"agent_digest","messages":[{"promptId":"bg-done-codex-p2","provenance":notice}]})
        } else {
            notice
        };
        h.agents.append_events("child",vec![
            json!({"dir":"mux","kind":"process_update","msg":{"process":{"id":"child/p2","state":"exited","taskId":"p2","toolCallId":"tool_p2"}}}),
            json!({"dir":"mux","kind":"user_message","msg":{"promptId":token,"_meta":{"provenance":source}}}),
            json!({"dir":"mux","kind":"turn_started","msg":{"turnId":"second","promptId":token}})
        ]);
    }
    h.agents.append_events("child",vec![
        update("agent_message_chunk",json!({"content":{"type":"text","text":"private answer for the standalone request"}})),
        json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"second","stopReason":"end_turn"}})
    ]);
    if mode == "private_then_owned" {
        h.agents.append_events("child",vec![json!({"dir":"mux","kind":"user_message","msg":{"promptId":"bg-done-codex-bwait1","_meta":{"provenance":{"kind":"notice","processId":"child/bwait1"}}}})]);
        append_completion(h, "end_turn", "only the side should see this result");
    }
}

fn direct_prompt(h: &mut Harness) {
    h.agents.append_events("child",vec![json!({"dir":"mux","kind":"user_message","msg":{"turnId":"private-turn","promptId":"standalone","text":"Private question"}})]);
}
fn direct_answer(h: &mut Harness) {
    append_completion(h, "end_turn", "private answer for the standalone request");
}
fn natural_wake(followup: &'static str) {
    let script: Script = Box::new(move |turn, blocks| {
        if serde_json::to_string(blocks)
            .unwrap()
            .contains("CEDAR followup for Elm")
        {
            if followup == "no_reply" {
                return no_reply()(turn, blocks);
            }
            if matches!(
                followup,
                "empty"
                    | "reload"
                    | "no_wake"
                    | "interrupted"
                    | "nested"
                    | "before"
                    | "prompt_early"
            ) || followup.starts_with("private_")
            {
                return silent()(turn, blocks);
            }
            if matches!(followup, "ack" | "disconnected" | "missed") {
                return vec![
                    json!({"dir":"mux","kind":"user_message","msg":{"promptId":"optchat-fyi:a1:12"}}),
                    json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"optchat-fyi:a1:12"}}),
                    update(
                        "agent_message_chunk",
                        json!({"content":{"type":"text","text":"Got it."}}),
                    ),
                    json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
                ];
            }
        }
        extra_run(true)(turn, blocks)
    });
    let mut h = paused_with(false, script);
    let time = std::sync::Arc::new(std::sync::Mutex::new(1_800_000_000_000u64));
    let clock = time.clone();
    h.brain
        .set_clock(std::sync::Arc::new(move || *clock.lock().unwrap()));
    h.agents.inner.lock().unwrap().steering = true;
    h.agents.hold(true);
    h.connect();
    let other = h.post_side(SIDE, "user_local", "[inbox] Elm wants a status");
    h.owner
        .lock()
        .unwrap()
        .stores
        .get_mut(SIDE)
        .unwrap()
        .messages
        .last_mut()
        .unwrap()
        .client_msg_id = "agent~Elm~question~~start".into();
    h.wake(&[(SIDE, other.seq)]);
    h.step_to_prompts(1);
    wait_for_registration(&mut h);
    deliver(&mut h, "check for Elm");
    release(&mut h);
    h.agents.hold(true);
    let home = report(&mut h, "agent~Basil~fyi~~second");
    h.step_to_prompts(2);
    wait_for_registration(&mut h);
    deliver(&mut h, "BASALT for Home");
    release(&mut h);
    resume(&mut h);
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert!(sub.waiting(), "{sub:?}");
    assert_eq!(sub.report_run.as_ref().unwrap().0, SIDE);
    control_with_message(&mut h, "restart", Some("CEDAR followup for Elm".into()));
    h.agents.append_events("child", vec![process("exited")]);
    let disconnected = matches!(followup, "disconnected" | "standalone" | "claude");
    if disconnected
        || followup.starts_with("private_")
        || matches!(
            followup,
            "missed"
                | "standalone_tick"
                | "claude_tick"
                | "before"
                | "no_wake"
                | "interrupted"
                | "nested"
                | "prompt_early"
        )
    {
        if followup == "before" {
            direct_prompt(&mut h);
            direct_answer(&mut h);
            h.agents.append_events("child",vec![json!({"dir":"mux","kind":"user_message","msg":{"promptId":"wake","_meta":{"provenance":{"kind":"notice"}}}})]);
        }
        if followup.starts_with("private_") {
            private_followup(&mut h, followup);
        } else if followup == "prompt_early" {
            h.agents.append_events("child",vec![
                json!({"dir":"mux","kind":"turn_started","msg":{"turnId":"owned"}}),
                update("agent_message_chunk",json!({"content":{"type":"text","text":"only the side should see this result"}}))
            ]);
            direct_prompt(&mut h);
            h.agents.append_events("child",vec![json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"owned","stopReason":"end_turn"}})]);
            direct_answer(&mut h);
        } else if matches!(followup, "interrupted" | "nested") {
            let mut words = update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":"private answer for the standalone request"}}),
            );
            if followup == "nested" {
                words["msg"]["params"]["_meta"]["acpmux"]["subagent"] = json!({"id":"nested"});
            }
            h.agents.append_events("child",vec![
                json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"bg-15","trigger":"task_notification"}}),
                update("agent_message_chunk",json!({"content":{"type":"text","text":"only the side should see this result"}})),
                words,
                json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"bg-15","trigger":"task_notification","reason":if followup=="nested" {"result"}else{"prompt"}}})
            ]);
            if followup == "interrupted" {
                direct_prompt(&mut h);
                direct_answer(&mut h);
            }
        } else if followup == "no_wake" {
            direct_prompt(&mut h);
            direct_answer(&mut h);
        } else if followup.starts_with("claude") {
            h.agents.append_events("child",vec![
                json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"bg-15","trigger":"task_notification","cause":{"kind":"shell","status":"completed"}}}),
                update("agent_message_chunk",json!({"content":{"type":"text","text":"only the side should see this result"}})),
                json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"bg-15","trigger":"task_notification"}})
            ]);
        } else {
            append_completion(&mut h, "end_turn", "only the side should see this result");
        }
        if followup.starts_with("standalone") {
            h.agents.append_events("child",vec![json!({"dir":"mux","kind":"user_message","msg":{"promptId":"standalone","text":"Private question"}})]);
            append_completion(
                &mut h,
                "end_turn",
                "private answer for the standalone request",
            );
        }
        if disconnected {
            h = reload_after_wake(h);
        } else {
            *time.lock().unwrap() += 11 * 60 * 1000;
            h.brain.step(Input::SubTick);
        }
    } else {
        h.brain
            .step(Input::from(AgentEvent::SessionChanged(session("running"))));
        complete(&mut h, "end_turn");
    }
    let tasks = prompts(&h);
    assert_eq!(tasks.len(), if disconnected { 1 } else { 2 }, "{tasks:?}");
    assert!(tasks.last().unwrap().contains("CEDAR") && !tasks.last().unwrap().contains("BASALT"));
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert_eq!(sub.report_run.as_ref().map(|r| r.0.as_str()), Some(SIDE));
    assert_eq!(sub.answers, vec![other.id.clone()]);
    if followup == "substantive" {
        append_completion(&mut h, "end_turn", "only the side gets fresh completion");
        h.brain
            .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    } else if followup == "reload" {
        h = reload_after_wake(h);
    } else {
        h.brain
            .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    }
    assert!(prompts(&h).last().unwrap().contains("BASALT"));
    assert_eq!(
        h.brain.state().sub("a1").unwrap().1.answers,
        vec![home.clone()]
    );
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    release(&mut h);
    let owner = h.owner.lock().unwrap();
    assert!(
        !serde_json::to_string(&owner.run_steps)
            .unwrap()
            .contains("private answer for the standalone request")
    );
    if matches!(
        followup,
        "no_wake"
            | "interrupted"
            | "private_carry"
            | "private_process"
            | "private_digest"
            | "private_inbox"
    ) {
        assert!(
            !serde_json::to_string(&owner.run_steps)
                .unwrap()
                .contains("only the side")
        );
        assert!(
            serde_json::to_string(&owner.run_steps)
                .unwrap()
                .contains("nothing woke it"),
            "{:?}",
            owner.run_steps
        );
    } else {
        assert!(!owner.run_steps.iter().any(|(chat, _, step)| {
            chat == CONV
                && serde_json::to_string(step)
                    .unwrap()
                    .contains("only the side")
        }));
        assert!(
            owner.run_steps.iter().any(|(chat, _, step)| chat == SIDE
                && serde_json::to_string(step)
                    .unwrap()
                    .contains(if followup == "substantive" {
                        "fresh completion"
                    } else {
                        "only the side should see this result"
                    })),
            "{:?}",
            owner.run_steps
        );
    }
    for (id, ops) in [(&other.id, &owner.stores[SIDE].ops), (&home, &owner.ops)] {
        assert_eq!(ops.iter().filter(|(_,op)|matches!(op,Op::MessageSend{answers,answers_pending,..} if answers.contains(id)&&answers_pending.is_empty())).count(),1,"{id}");
    }
}

#[test]
fn a_new_assignment_cannot_take_a_running_childs_unobserved_completion() {
    let (mut h, side, first) = assignment(true, false);
    h.agents.hold(true);
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("running")])));
    h.connect_home();
    let second = report(&mut h, "agent~Basil~fyi~~new-chat");
    h.step_to_prompts(1);
    wait_for_registration(&mut h);
    append_completion(&mut h, "end_turn", "only the side should see this result");
    deliver(&mut h, "second answer only in Home");
    assert!(prompts(&h).is_empty());
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert_eq!(sub.answers, first);
    assert_eq!(sub.inbox.len(), 1);
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    let tasks = prompts(&h);
    assert_eq!(tasks.len(), 1);
    assert!(tasks[0].contains("second answer only in Home"));
    assert_eq!(
        h.brain.state().sub("a1").unwrap().1.answers,
        vec![second.clone()]
    );
    release(&mut h);
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    release(&mut h);
    let owner = h.owner.lock().unwrap();
    for (chat, words, excluded) in [
        (side, "only the side", "Completed the Home"),
        (CONV, "Completed the Home", "only the side"),
    ] {
        let mut found = false;
        for (_, _, step) in owner.run_steps.iter().filter(|(conv, _, _)| conv == chat) {
            let text = serde_json::to_string(step).unwrap();
            assert!(!text.contains(excluded), "{text}");
            found |= text.contains(words);
        }
        assert!(found, "{chat} missing {words}: {:?}", owner.run_steps);
    }
    for (id, ops) in [(&first[0], &owner.stores[side].ops), (&second, &owner.ops)] {
        assert_eq!(ops.iter().filter(|(_,op)|matches!(op,Op::MessageSend{answers,answers_pending,..} if answers.contains(id)&&answers_pending.is_empty())).count(),1,"{id}");
    }
}

#[test]
fn a_running_assignment_keeps_its_result_across_a_second_independent_turn() {
    let (mut h, side, _) = assignment(true, false);
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("running")])));
    h.connect_home();
    append_completion(&mut h, "end_turn", "only the side should see this result");
    direct_prompt(&mut h);
    direct_answer(&mut h);
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    release(&mut h);
    let owner = h.owner.lock().unwrap();
    let text = serde_json::to_string(&owner.run_steps).unwrap();
    assert!(
        !text.contains("private answer for the standalone request"),
        "{text}"
    );
    assert!(
        owner.run_steps.iter().any(|(chat, _, step)| chat == side
            && serde_json::to_string(step)
                .unwrap()
                .contains("only the side")),
        "{text}"
    );
}

#[test]
fn a_wait_and_claude_notification_in_the_same_snapshot_use_the_final_result() {
    let (mut h, side, _) = assignment(true, false);
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("running")])));
    h.connect_home();
    h.agents.append_events("child",vec![
        json!({"dir":"mux","kind":"turn_started","msg":{}}),process("running"),
        update("agent_message_chunk",json!({"content":{"type":"text","text":"The steps are still running; I report when they end."}})),
        json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
        process("exited"),
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"bg-15","trigger":"task_notification"}}),
        update("agent_message_chunk",json!({"content":{"type":"text","text":"only the side should see this result"}})),
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"bg-15","trigger":"task_notification","reason":"result"}})
    ]);
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    release(&mut h);
    let owner = h.owner.lock().unwrap();
    assert!(
        owner.run_steps.iter().any(|(chat, _, step)| chat == side
            && serde_json::to_string(step)
                .unwrap()
                .contains("only the side")),
        "{:?}",
        owner.run_steps
    );
}

#[test]
fn the_chiefs_own_direct_restart_can_answer_a_waiting_chat() {
    let script: Script = Box::new(|_, blocks| {
        if serde_json::to_string(blocks).unwrap().contains("ALDER") {
            return extra_run(true)(2, blocks);
        }
        if serde_json::to_string(blocks).unwrap().contains("SAGE") {
            return vec![
                json!({"dir":"mux","kind":"user_message","msg":{"promptId":"optchat-tell:a1:12"}}),
                json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"optchat-tell:a1:12"}}),
                update(
                    "agent_message_chunk",
                    json!({"content":{"type":"text","text":"SAGE result for Home"}}),
                ),
                json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
            ];
        }
        no_reply()(0, blocks)
    });
    let mut h = paused_with(false, script);
    let first = hold_report(&mut h);
    deliver(&mut h, "build ALDER for Home");
    release(&mut h);
    resume(&mut h);
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    assert!(h.brain.state().sub("a1").unwrap().1.waiting());
    control_with_message(&mut h, "restart", Some("SAGE".into()));
    assert_eq!(prompts(&h).len(), 2);
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    release(&mut h);
    let owner = h.owner.lock().unwrap();
    assert!(
        owner.run_steps.iter().any(|(chat, _, step)| chat == CONV
            && serde_json::to_string(step)
                .unwrap()
                .contains("SAGE result for Home")),
        "{:?}",
        owner.run_steps
    );
    assert!(owner.ops.iter().any(|(_,op)|matches!(op,Op::MessageSend{answers,answers_pending,..} if answers.contains(&first)&&answers_pending.is_empty())));
}

fn started_waiting(on_daemon: bool) -> Harness {
    let (mut h, _, _) = assignment(true, false);
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("running")])));
    h.connect_home();
    let work = if on_daemon {
        update(
            "tool_call_update",
            json!({"toolCallId":"t1","status":"completed",
        "content":[{"type":"text","text":"acpmux_bg_start bg-0123456789ab"}]}),
        )
    } else {
        let mut p = process("running");
        p["msg"]["process"]["toolCallId"] = json!("callA");
        p
    };
    h.agents.append_events("child",vec![
        json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"optchat-sub:a1:1"}}),
        work,
        update("agent_message_chunk",json!({"content":{"type":"text","text":"Red and green are still running on the fleet; I report when they end."}})),
        json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}})
    ]);
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert!(sub.waiting(), "{sub:?}");
    h
}

#[test]
fn a_mixed_inbox_wake_still_retires_the_owned_daemon_task() {
    let mut h = started_waiting(true);
    h.agents.append_events("child",vec![
        json!({"dir":"mux","kind":"user_message","msg":{"promptId":"inbox-notice-1","_meta":{"provenance":{
            "kind":"inbox_notice","threads":[{"promptIds":["bg-done-bg-0123456789ab","bg-done-codex-private"],
            "messages":[{"promptId":"bg-done-bg-0123456789ab","notice":{}},{"promptId":"bg-done-codex-private","notice":{}}]}]}}}}),
    ]);
    direct_answer(&mut h);
    h = reload_after_wake(h);
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert!(sub.background.is_empty(), "{sub:?}");
    assert!(
        !serde_json::to_string(&h.owner.lock().unwrap().run_steps)
            .unwrap()
            .contains("private answer")
    );
}

fn anonymous_wake(private: bool) {
    let mut h = started_waiting(false);
    let task = if private { "secret" } else { "bwait1" };
    if private {
        direct_prompt(&mut h);
        h.agents.append_events("child",vec![
            json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"standalone"}}),
            json!({"dir":"mux","kind":"process_update","msg":{"process":{"id":"child/secret","taskId":"secret","toolCallId":"callB","state":"running"}}}),
            json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}})
        ]);
    }
    h.agents.append_events("child",vec![
        json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":task,"status":"completed"}}),
        json!({"dir":"mux","kind":"process_update","msg":{"process":{"id":format!("child/{task}"),"taskId":task,"state":"exited"}}}),
        json!({"dir":"mux","kind":"background_turn","msg":{"id":"bg-8","trigger":"task_notification","state":"started","cause":{"kind":"shell","status":"completed"}}}),
        update("agent_message_chunk",json!({"content":{"type":"text","text":"task only report"}})),
        json!({"dir":"mux","kind":"background_turn","msg":{"id":"bg-8","state":"ended","reason":"result"}}),
    ]);
    h = reload_after_wake(h);
    release(&mut h);
    let text = serde_json::to_string(&h.owner.lock().unwrap().run_steps).unwrap();
    assert_eq!(text.contains("task only report"), !private, "{text}");
}
#[test]
fn a_private_task_only_notification_does_not_wake_the_parent() {
    anonymous_wake(true)
}
#[test]
fn an_owned_task_only_notification_still_wakes_the_parent() {
    anonymous_wake(false)
}

#[test]
fn an_owned_claude_wake_can_launch_the_next_pending_process() {
    let mut h = started_waiting(false);
    h.agents.append_events("child",vec![
        process("exited"),
        json!({"dir":"mux","kind":"background_turn","msg":{"id":"bg-8","trigger":"task_notification","state":"started","cause":{"kind":"shell","origin":"callA","status":"completed"}}}),
        json!({"dir":"mux","kind":"process_update","msg":{"process":{"id":"child/next","taskId":"next","toolCallId":"callB","state":"running"}}}),
        update("agent_message_chunk",json!({"content":{"type":"text","text":"Red and green are still running on the fleet; I report when they end."}})),
        json!({"dir":"mux","kind":"background_turn","msg":{"id":"bg-8","state":"ended","reason":"result"}}),
    ]);
    h = reload_after_wake(h);
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert!(sub.waiting(), "{sub:?}");
    assert_eq!(sub.background, ["child/next"]);
    h.agents.append_events("child",vec![
        json!({"dir":"mux","kind":"process_update","msg":{"process":{"id":"child/next","taskId":"next","toolCallId":"callB","state":"exited"}}}),
        json!({"dir":"mux","kind":"background_turn","msg":{"id":"bg-9","trigger":"task_notification","state":"started","cause":{"kind":"shell","origin":"callB","status":"completed"}}}),
        update("agent_message_chunk",json!({"content":{"type":"text","text":"final second process result"}})),
        json!({"dir":"mux","kind":"background_turn","msg":{"id":"bg-9","state":"ended","reason":"result"}}),
    ]);
    h = reload_after_wake(h);
    release(&mut h);
    let text = serde_json::to_string(&h.owner.lock().unwrap().run_steps).unwrap();
    assert!(text.contains("final second process result"), "{text}");
}

#[test]
fn private_scheduled_tasks_do_not_inherit_a_waiting_assignment() {
    for trigger in ["scheduled", "system"] {
        let mut h = started_waiting(false);
        h.agents.append_events("child",vec![
            json!({"dir":"mux","kind":"background_turn","msg":{"id":"bg-1","trigger":trigger,"state":"started"}}),
            json!({"dir":"mux","kind":"process_update","msg":{"process":{"id":"child/other","taskId":"other","toolCallId":"callB","state":"running"}}}),
            json!({"dir":"mux","kind":"background_turn","msg":{"id":"bg-1","state":"ended","reason":"result"}}),
            json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":"other","status":"completed","tool_use_id":"callB"}}),
            json!({"dir":"mux","kind":"process_update","msg":{"process":{"id":"child/other","taskId":"other","toolCallId":"callB","state":"exited"}}}),
            json!({"dir":"mux","kind":"background_turn","msg":{"id":"bg-2","trigger":"task_notification","state":"started","cause":{"kind":"shell","origin":"callB","status":"completed"}}}),
            update("agent_message_chunk",json!({"content":{"type":"text","text":"private scheduled report"}})),
            json!({"dir":"mux","kind":"background_turn","msg":{"id":"bg-2","state":"ended","reason":"result"}}),
        ]);
        h = reload_after_wake(h);
        release(&mut h);
        let text = serde_json::to_string(&h.owner.lock().unwrap().run_steps).unwrap();
        assert!(
            !text.contains("private scheduled report"),
            "{trigger}: {text}"
        );
        let sub = h.brain.state().sub("a1").unwrap().1;
        assert!(sub.waiting(), "{trigger}: {sub:?}");
        assert_eq!(sub.background, ["child/bwait1"]);
    }
}

#[test]
fn a_private_foreground_notification_is_outside_the_next_own_completion_group() {
    for end in ["turn_end", "turn_error"] {
        let mut h = started_waiting(false);
        h.agents.append_events("child",vec![
            json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"standalone"}}),
            json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":"other","status":"completed","tool_use_id":"callB"}}),
            json!({"dir":"mux","kind":end,"msg":{"stopReason":"end_turn"}}),
            json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":"bwait1","status":"completed","tool_use_id":"callA"}}),
            process("exited"),
            json!({"dir":"mux","kind":"background_turn","msg":{"id":"bg-2","trigger":"task_notification","state":"started","cause":{"kind":"shell","origin":"callA","status":"completed"}}}),
            update("agent_message_chunk",json!({"content":{"type":"text","text":"reported own completion for A"}})),
            json!({"dir":"mux","kind":"background_turn","msg":{"id":"bg-2","state":"ended","reason":"result"}}),
        ]);
        h = reload_after_wake(h);
        release(&mut h);
        let text = serde_json::to_string(&h.owner.lock().unwrap().run_steps).unwrap();
        assert!(
            text.contains("reported own completion for A"),
            "{end}: {text}"
        );
    }
}

#[path = "queued/boundaries.rs"]
mod boundaries;
