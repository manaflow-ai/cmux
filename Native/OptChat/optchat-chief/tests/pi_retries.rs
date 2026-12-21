//! The stock pi-acp adapter sends retry notices on the same channel
//! as the answer and can finish with end_turn after the last failure.
mod common;

use common::*;
use optchat_chief::acpmux::Family;
use serde_json::{json, value::Value};
use std::sync::{Arc, Mutex};

const START: &str = "Retrying (attempt 1/3, waiting 2s)...";
const END: &str = "Retry finished, resuming.";

fn chunk(text: &str) -> Value {
    update(
        "agent_message_chunk",
        json!({"content":{"type":"text","text":text}}),
    )
}

fn drive(exe: &str, events: Vec<Value>) -> (String, String) {
    resolved(exe, exe, events)
}

#[test]
fn pi_retries_follow_the_session_profile_in_both_directions() {
    let (failure, memory) = resolved("other", "/opt/bin/pi-acp", exhausted());
    assert!(
        failure.contains("Pi") && failure.contains("no answer"),
        "{failure}"
    );
    assert!(!memory.contains(START));
    let (literal, memory) = resolved("pi-acp", "other", exhausted());
    assert!(literal.contains(START) && memory.contains(END), "{literal}");
}

fn resolved(exe: &str, actual: &str, events: Vec<Value>) -> (String, String) {
    let mut h = ready(exe, actual, events);
    h.say("user_local", "Check the report.");
    h.step_to_prompts(1);
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1, "{posts:?}");
    let memory = h
        .log()
        .into_iter()
        .map(|(_, t)| t)
        .collect::<Vec<_>>()
        .join("\n");
    (posts[0].1.clone(), memory)
}

fn ready(exe: &str, actual: &str, events: Vec<Value>) -> Harness {
    ready_with_receipt(exe, actual, events, true)
}

fn ready_with_receipt(exe: &str, actual: &str, events: Vec<Value>, sealed: bool) -> Harness {
    let dir = tempfile::tempdir().unwrap();
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Default::default()
    }));
    let mut cfg = settings(dir.path());
    cfg.harness = "personal-pi".into();
    cfg.effort = None;
    cfg.families.insert("personal-pi".into(), Family::Other);
    cfg.other_preset = Some("optchat-chief-other-1a2b3c4d".into());
    let mut h = Harness::configured(
        dir,
        Box::new(move |_, _| {
            let mut out = vec![json!({"dir":"mux","kind":"turn_started","msg":{}})];
            out.extend(events.clone());
            if sealed {
                out.push(json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}));
            }
            out
        }),
        owner,
        cfg,
        Arc::new(|_| {}),
    );
    let mut profiles = catalog();
    profiles["harnesses"]["personal-pi"] = json!({"kind":"acp","argv":[exe],"family":"pi"});
    profiles["harnesses"]["preferred"] = json!({"kind":"acp","argv":[actual],"family":"pi"});
    profiles["harnesses"]["replacement"] = json!({"kind":"acp","argv":["pi-acp"],"family":"pi"});
    profiles["harnesses"]["ordinary"] = json!({"kind":"acp","argv":["other"],"family":"pi"});
    h.agents.inner.lock().unwrap().catalog = Some(profiles);
    h.agents.inner.lock().unwrap().session_harness = Some("preferred".into());
    h.connect();
    h
}

fn exhausted() -> Vec<Value> {
    vec![
        chunk(START),
        chunk("Retrying (attempt 2/3, waiting 4s)..."),
        chunk("Retrying (attempt 3/3, waiting 8s)..."),
        chunk(END),
    ]
}

#[test]
fn an_exhausted_pi_retry_is_a_visible_failure_not_a_fake_success() {
    let (post, memory) = drive("/opt/bin/pi-acp", exhausted());
    assert!(post.contains("Pi") && post.contains("no answer"), "{post}");
    assert!(
        !post.contains("429"),
        "the adapter never identified the cause"
    );
    assert!(!memory.contains(START) && !memory.contains(END), "{memory}");
}

#[test]
fn a_pi_retry_that_succeeds_keeps_the_actual_answer() {
    for middle in [true, false] {
        let mut events = vec![chunk(START)];
        if middle {
            events.push(chunk("IVY-704"));
        }
        events.push(chunk(END));
        if !middle {
            events.push(chunk("IVY-704"));
        }
        let (post, memory) = drive("pi-acp", events);
        assert_eq!(post, "IVY-704");
        assert!(
            memory.contains("IVY-704") && !memory.contains(START) && !memory.contains(END),
            "{memory}"
        );
    }
}

#[test]
fn an_exhausted_retry_after_a_tool_cannot_promote_earlier_progress() {
    let mut events = vec![
        chunk("Checking now."),
        update(
            "tool_call",
            json!({"toolCallId":"x","status":"in_progress","title":"Bash","rawInput":{"command":"date"}}),
        ),
        update(
            "tool_call_update",
            json!({"toolCallId":"x","status":"completed","rawOutput":{"exit_code":0}}),
        ),
    ];
    events.extend(exhausted());
    let (post, memory) = drive("pi-acp", events);
    assert!(
        post.contains("no answer") && !post.contains("Checking now."),
        "{post}"
    );
    assert!(memory.contains("date") && !memory.contains(END), "{memory}");
}

#[test]
fn other_adapters_quoted_notices_and_identified_messages_remain_text() {
    assert!(drive("/alt/pi", exhausted()).0.contains(END));
    assert_eq!(
        drive(
            "pi-acp",
            vec![chunk("The text was: Retry finished, resuming.")]
        )
        .0,
        "The text was: Retry finished, resuming."
    );
    assert_eq!(drive("pi-acp", vec![chunk(END)]).0, END);
    let mut literal = chunk(START);
    literal["msg"]["params"]["update"]["messageId"] = json!("m-1");
    assert_eq!(drive("pi-acp", vec![literal]).0, START);
}

#[test]
fn adopting_a_pi_retry_skips_progress_even_when_the_profile_changed_during_restart() {
    use optchat_chief::turn;
    for before in [1, 2, 3] {
        for text in [false, true] {
            let h = Harness::new(default_script());
            let orphan = turn::Orphan {
                session: "orphan-pi".into(),
                after: before,
                owner_stopped: true,
            };
            let mut events = vec![
                json!({"dir":"mux","kind":"turn_started","msg":{}}),
                chunk(START),
                chunk(END),
            ];
            if text {
                events.push(chunk("real answer"));
            }
            events.push(json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}));
            h.agents.append_events(&orphan.session, events);
            let key = "fold-pi/orphan-pi";
            let mut writes = vec![(key.into(), Some("1".to_owned()))];
            if before > 1 {
                writes.push(("fold-reply/orphan-pi".into(), Some("1".into())));
            }
            h.chat.put_state(&writes).unwrap();
            h.agents.inner.lock().unwrap().events_error = Some("lost page".into());
            assert!(turn::adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).is_err());
            assert!(h.chat.state(key).unwrap().is_some());
            h.agents.inner.lock().unwrap().events_error = None;
            turn::adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).unwrap();
            let log = h.log();
            assert!(
                !log.iter()
                    .any(|(_, line)| line.contains(START) || line.contains(END)),
                "{before}: {log:?}"
            );
            assert_eq!(
                log.iter().filter(|(_, line)| line == "real answer").count(),
                usize::from(text)
            );
            assert!(h.chat.state(key).unwrap().is_none());
        }
    }
}

fn switched(to: &str) -> Vec<Value> {
    let mut events =
        vec![json!({"dir":"mux","kind":"failover","msg":{"from":"preferred","to":to}})];
    events.extend(exhausted());
    events
}

#[test]
fn pi_retries_follow_an_auth_failover_in_either_direction() {
    let (post, memory) = drive("other", switched("replacement"));
    assert!(post.contains("Pi") && post.contains("no answer"), "{post}");
    assert!(!memory.contains(START));
    let (literal, memory) = drive("pi-acp", switched("ordinary"));
    assert!(literal.contains(START) && memory.contains(END), "{literal}");
}

#[test]
fn a_pi_failover_uses_the_original_profile_set_on_restart() {
    use optchat_chief::turn;
    for (to, initial) in [("replacement", false), ("ordinary", true)] {
        for after in [0, 1, 2] {
            let h = Harness::new(default_script());
            let orphan = turn::Orphan {
                session: "recover".into(),
                after,
                owner_stopped: true,
            };
            let mut events = switched(to);
            events.push(pi_notification());
            events.push(json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}));
            h.agents.append_events(&orphan.session, events);
            let mut writes = vec![(
                "fold-pi/recover".into(),
                Some(
                    json!({
                        "profiles":["replacement"],"initial":initial,
                        "changes": if after==0 {json!([])} else {json!([[1,!initial]])}
                    })
                    .to_string(),
                ),
            )];
            if after > 1 {
                writes.push(("fold-reply/recover".into(), Some("1".into())));
            }
            h.chat.put_state(&writes).unwrap();
            turn::adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).unwrap();
            let log = h.log();
            assert_eq!(
                log.iter()
                    .any(|(_, t)| t.contains("extension notification")),
                initial
            );
            assert_eq!(
                log.iter().any(|(_, t)| t.contains(START)),
                initial,
                "{to}, {after}: {log:?}"
            );
        }
    }
}

fn pi_notification() -> Value {
    let mut tagged = chunk("QA extension notification");
    tagged["msg"]["params"]["update"]["_meta"] = json!({"piAcp":{"notify":{"level":"info"}}});
    tagged
}

#[test]
fn an_extension_notification_is_not_a_pi_answer_or_proof_of_recovery() {
    for answer in [false, true] {
        let mut events = switched("replacement");
        if answer {
            events.push(chunk("real response"));
        }
        events.push(pi_notification());
        let (post, memory) = drive("other", events);
        if answer {
            assert_eq!(post, "real response");
        } else {
            assert!(post.contains("no answer"), "{post}");
        }
        assert!(!memory.contains("extension notification"), "{memory}");
    }
    let (literal, _) = drive("other", vec![pi_notification()]);
    assert!(literal.contains("extension notification"));
}

#[test]
fn pi_compaction_progress_is_not_an_answer_after_retry_exhaustion() {
    let mut events = exhausted();
    events.push(chunk(
        "Context nearing limit, running automatic compaction...",
    ));
    events.push(chunk(
        "Automatic compaction finished; context was summarized to continue the session.",
    ));
    let (post, memory) = drive("pi-acp", events);
    assert!(post.contains("no answer"), "{post}");
    assert!(!memory.contains("automatic compaction"), "{memory}");
}

#[test]
fn pi_queue_and_ui_progress_cannot_hide_retry_exhaustion() {
    let mut events = exhausted();
    events.push(chunk("Starting queued message. (0 remaining)"));
    events.push(chunk(
        "Pi editor UI request is not supported in ACP yet; cancelling it.",
    ));
    let (post, memory) = drive("pi-acp", events);
    assert!(post.contains("no answer"), "{post}");
    assert!(!memory.contains("Starting queued message"), "{memory}");
}

#[test]
fn a_refused_live_pi_failure_after_a_tool_cannot_launch_another_prompt() {
    refused_after_a_tool(exhausted(), "no answer");
}

#[test]
fn a_refused_live_pi_answer_after_a_tool_cannot_launch_another_prompt() {
    refused_after_a_tool(
        vec![chunk(START), chunk(END), chunk("Published ticket IVY-704")],
        "Published ticket IVY-704",
    );
}

#[test]
fn a_pi_final_refused_after_a_live_send_retries_delivery_only() {
    after_a_tool(
        vec![chunk("Published ticket IVY-704")],
        "Published ticket IVY-704",
        true,
    );
}

fn refused_after_a_tool(tail: Vec<Value>, expected: &str) {
    after_a_tool(tail, expected, false);
}

fn after_a_tool(tail: Vec<Value>, expected: &str, send: bool) {
    let mut events = vec![
        update(
            "tool_call",
            json!({"toolCallId":"x","status":"in_progress","title":"Bash","rawInput":{"command":"publish-ticket"}}),
        ),
        update(
            "tool_call_update",
            json!({"toolCallId":"x","status":"completed","rawOutput":{"exit_code":0}}),
        ),
    ];
    events.extend(tail);
    let mut h = ready("pi-acp", "pi-acp", events);
    h.agents.hold(send);
    h.say("user_local", "Publish ticket once.");
    h.step_to_prompts(1);
    if send {
        let (reply, result) = std::sync::mpsc::channel();
        h.brain.step(optchat_chief::brain::Input::Send {
            call: optchat_chief::tools::SendCall {
                text: Some("Looking now".into()),
                ..Default::default()
            },
            reply,
        });
        result.recv().unwrap().unwrap();
        assert_eq!(h.owner.lock().unwrap().messages.len(), 2);
        assert!(h.brain.awaiting_replies().is_empty());
    }
    h.owner
        .lock()
        .unwrap()
        .rejects
        .push_back(Some("agent_budget".into()));
    if send {
        h.agents.hold(false);
        h.agents.release();
    }
    h.settle_posts();
    h.brain.fire_reply_checks_at(u64::MAX / 2);
    h.settle_posts();
    assert_eq!(
        h.agents.inner.lock().unwrap().prompts.len(),
        1,
        "replayed live Pi work"
    );
    let owner = h.owner.lock().unwrap();
    assert_eq!(
        owner.messages.len(),
        2 + usize::from(send),
        "{:?}",
        owner.sends()
    );
    assert!(owner.sends().last().unwrap().1.contains(expected));
    assert!(h.brain.awaiting_replies().is_empty());
}

#[test]
fn a_new_explicit_retry_gets_its_own_diagnostic_delivery_key() {
    let mut h = ready("pi-acp", "pi-acp", exhausted());
    h.owner.lock().unwrap().ledger = Some(Default::default());
    for n in 1..=2 {
        h.owner
            .lock()
            .unwrap()
            .rejects
            .push_back(Some("agent_budget".into()));
        if n == 1 {
            h.say("user_local", "Retry when I ask.");
        } else {
            let (reply, answer) = std::sync::mpsc::channel();
            h.brain.step(optchat_chief::brain::Input::Retry {
                message: "msg_1".into(),
                reply,
            });
            assert_eq!(answer.try_recv().unwrap()["retried"], true);
        }
        h.step_to_prompts(n);
        h.settle_posts();
        h.brain.fire_reply_checks_at(u64::MAX / 2);
        h.settle_posts();
        let owner = h.owner.lock().unwrap();
        assert_eq!(owner.messages.len(), n + 1, "{:?}", owner.sends());
        assert!(h.brain.awaiting_replies().is_empty());
    }
}

#[test]
fn a_pi_delayed_threaded_progress_ack_preserves_the_live_final_post() {
    let events = vec![
        update(
            "tool_call",
            json!({"toolCallId":"x","status":"in_progress","title":"Bash","rawInput":{"command":"publish-ticket"}}),
        ),
        update(
            "tool_call_update",
            json!({"toolCallId":"x","status":"completed","rawOutput":{"exit_code":0}}),
        ),
        chunk("Published ticket 217"),
    ];
    let mut h = ready("pi-acp", "pi-acp", events);
    h.agents.hold(true);
    h.say("user_local", "Publish the ticket once.");
    h.step_to_prompts(1);
    h.owner.lock().unwrap().rejects.extend([
        Some("agent_rate".into()),
        None,
        Some("agent_budget".into()),
    ]);
    let (reply, result) = std::sync::mpsc::channel();
    h.brain.step(optchat_chief::brain::Input::Send {
        call: optchat_chief::tools::SendCall {
            text: Some("Looking now".into()),
            reply_to: Some(h.chat.logged_id(&format!("{CONV}#1")).unwrap()),
            ..Default::default()
        },
        reply,
    });
    let receipt = result.recv().unwrap().unwrap();
    assert!(receipt.starts_with("outcome: queued"), "{receipt}");
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
    let pending = h.brain.awaiting_replies();
    assert_eq!(pending.len(), 1, "{pending:?}");
    assert_eq!(
        pending[0].final_notice.as_deref(),
        Some("Published ticket 217")
    );
    h.brain.fire_reply_checks_at(u64::MAX / 2);
    h.settle_posts();
    let owner = h.owner.lock().unwrap();
    assert_eq!(owner.messages.len(), 3, "{:?}", owner.sends());
    assert_eq!(owner.sends().last().unwrap().1, "Published ticket 217");
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    assert!(h.brain.awaiting_replies().is_empty());
}

#[test]
fn a_pi_sealed_live_final_is_not_duplicated_by_recovery() {
    let mut h = ready("pi-acp", "pi-acp", vec![chunk("Completed IX")]);
    h.agents.inner.lock().unwrap().answer_error = Some(optchat_chief::acpmux::UNCONFIRMED.into());
    h.say("user_local", "Run IX");
    h.step_to_prompts(1);
    h.settle_posts();
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(
        posts
            .iter()
            .filter(|p| p.1.contains("Completed IX"))
            .count(),
        1,
        "{posts:?}"
    );
    assert!(h.brain.awaiting_replies().is_empty());
}

#[test]
fn a_pi_sealed_live_final_survives_a_refusal_then_a_watchdog_retry() {
    let mut h = ready("pi-acp", "pi-acp", vec![chunk("Completed IX")]);
    h.agents.inner.lock().unwrap().answer_error = Some(optchat_chief::acpmux::UNCONFIRMED.into());
    h.owner
        .lock()
        .unwrap()
        .rejects
        .push_back(Some("agent_budget".into()));
    h.say("user_local", "Run IX");
    h.step_to_prompts(1);
    h.settle_posts();
    h.brain.fire_reply_checks_at(u64::MAX / 2);
    h.settle_posts();
    let record = h.owner.lock().unwrap();
    let accepted = serde_json::to_string(&record.messages).unwrap();
    assert_eq!(accepted.matches("Completed IX").count(), 1, "{accepted}");
    assert_eq!(record.messages.len(), 2);
    assert!(accepted.contains(optchat_chief::acpmux::UNCONFIRMED));
    assert!(h.brain.awaiting_replies().is_empty());
}

#[test]
fn a_pi_retry_detaches_its_old_orphan_before_the_history_arrives() {
    use optchat_chief::acpmux::AgentEvent;
    use optchat_chief::brain::Input;
    let mut h = ready("pi-acp", "pi-acp", vec![chunk("Completed XII")]);
    h.agents.inner.lock().unwrap().events_error =
        Some("events: waiting for an adoption page".into());
    h.say("user_local", "Run XII");
    h.step_to_prompts(1);
    let end = std::time::Instant::now() + std::time::Duration::from_secs(6);
    while (h.brain.state().orphan_replies.is_empty() || !h.brain.is_idle())
        && std::time::Instant::now() < end
    {
        h.poll_step();
        h.brain.on_timer();
    }
    let mut outstanding = h.brain.state().orphan_replies.values();
    let tracked = outstanding.any(|a| a.answers.contains(&"msg_1".into()));
    assert!(tracked);
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(Input::Retry {
        message: "msg_1".into(),
        reply,
    });
    assert_eq!(answer.try_recv().unwrap()["retried"], true);
    assert!(h.brain.state().carry_answers.contains(&"msg_1".into()));
    let mut outstanding = h.brain.state().orphan_replies.values();
    let tracked = outstanding.any(|a| a.answers.contains(&"msg_1".into()));
    assert!(!tracked);
    h.agents.inner.lock().unwrap().events_error = None;
    h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    h.step_to_prompts(2);
    h.settle_posts();
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(
        posts
            .iter()
            .filter(|p| p.1.contains("Completed XII"))
            .count(),
        1,
        "{posts:?}"
    );
    assert!(h.brain.awaiting_replies().is_empty());
}

#[test]
fn a_pi_warning_after_tools_must_not_publish_pre_tool_progress_as_an_answer() {
    unsealed_switch(None);
}

#[test]
fn a_pi_warning_checks_late_profile_changes_on_adoption() {
    unsealed_switch(Some("unknown-harness"));
}

fn unsealed_switch(replacement: Option<&str>) {
    use optchat_chief::acpmux::AgentEvent;
    use optchat_chief::brain::Input;
    let events = vec![
        chunk("Checking now."),
        update(
            "tool_call",
            json!({"toolCallId":"x","status":"in_progress","title":"Bash","rawInput":{"command":"publish-ticket"}}),
        ),
        update(
            "tool_call_update",
            json!({"toolCallId":"x","status":"completed","rawOutput":{"exit_code":0}}),
        ),
    ];
    let mut h = ready_with_receipt("pi-acp", "pi-acp", events.clone(), false);
    {
        let mut agent = h.agents.inner.lock().unwrap();
        agent.conditional_busy = true;
        agent.answer_error = Some(optchat_chief::acpmux::UNCONFIRMED.into());
    }
    h.say("user_local", "Publish ticket 302 once.");
    h.step_to_prompts(1);
    let end = std::time::Instant::now() + std::time::Duration::from_secs(6);
    while (h.brain.state().orphan_replies.is_empty() || h.owner.lock().unwrap().sends().is_empty())
        && std::time::Instant::now() < end
    {
        h.poll_step();
        h.brain.on_timer();
    }
    let before = h.owner.lock().unwrap().sends();
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    assert!(
        h.brain.state().orphan_replies.contains_key(&session),
        "{before:?}"
    );
    let mut all = vec![json!({"dir":"mux","kind":"turn_started","msg":{}})];
    all.extend(events);
    all.push(chunk("Published ticket 302"));
    all.push(json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}));
    h.agents.set_events(&session, all);
    if let Some(profile) = replacement {
        h.agents.inner.lock().unwrap().session_harness = Some(profile.to_owned());
    }
    h.agents.inner.lock().unwrap().conditional_busy = false;
    h.brain.step(Input::from(AgentEvent::Down));
    h.connect();
    h.settle_posts();
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(
        posts
            .iter()
            .filter(|p| p.1.contains("Published ticket 302"))
            .count(),
        usize::from(replacement.is_none()),
        "{posts:?}"
    );
    assert_eq!(before.len(), 1, "{before:?}");
    assert_eq!(before[0].1, optchat_chief::acpmux::UNCONFIRMED);
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    assert!(h.brain.awaiting_replies().is_empty());
}

#[test]
fn a_pi_warning_after_a_refused_harness_switch_never_releases_the_hidden_answer() {
    refused_live_switch(true)
}

#[test]
fn a_pi_warning_confirmed_response_must_also_respect_harness_refusal() {
    refused_live_switch(false)
}

fn refused_live_switch(unconfirmed: bool) {
    let mut h = ready("pi-acp", "pi-acp", vec![chunk("From unverified harness")]);
    h.agents.hold(true);
    if unconfirmed {
        h.agents.inner.lock().unwrap().answer_error =
            Some(optchat_chief::acpmux::UNCONFIRMED.into());
    }
    h.say("user_local", "Report the result.");
    h.step_to_prompts(1);
    h.agents.inner.lock().unwrap().session_harness = Some("unknown-harness".into());
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
    let posts = h.owner.lock().unwrap().sends();
    assert!(!posts.is_empty());
    assert!(
        !posts
            .iter()
            .any(|p| p.1.contains("From unverified harness")),
        "{posts:?}"
    );
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
}

#[test]
fn a_pi_warning_crash_before_the_brain_commits_cannot_recover_a_refused_live_final() {
    use optchat_chief::brain::Input;
    let mut h = ready("pi-acp", "pi-acp", vec![chunk("From unverified harness")]);
    h.agents.hold(true);
    h.say("user_local", "Report the result.");
    h.step_to_prompts(1);
    h.agents.inner.lock().unwrap().session_harness = Some("unknown-harness".into());
    h.agents.hold(false);
    h.agents.release();
    loop {
        match h
            .rx
            .recv_timeout(std::time::Duration::from_secs(10))
            .unwrap()
        {
            Input::TurnEnded { .. } => break,
            next => h.brain.step(next),
        }
    }
    let session = h.agents.inner.lock().unwrap().prompt_sessions[0].clone();
    let durable = h.chat.state(&format!("fold-pi-failure/{session}")).unwrap();
    assert!(
        durable.as_ref().is_some_and(
            |text| !text.contains("From unverified harness") && text.starts_with("refused: ")
        ),
        "the refusal must survive purge: {durable:?}"
    );
}

fn pi_handoff_before_answer(tail: Vec<Value>) -> (String, String) {
    let mut events = vec![
        chunk("Checking now."),
        update(
            "tool_call",
            json!({"toolCallId":"check","status":"in_progress","title":"Bash","rawInput":{"command":"date"}}),
        ),
        update(
            "tool_call_update",
            json!({"toolCallId":"check","status":"completed","rawOutput":{"exit_code":0}}),
        ),
        json!({"dir":"mux","kind":"failover","msg":{"from":"preferred","to":"replacement"}}),
    ];
    events.extend(tail);
    drive("pi-acp", events)
}

#[test]
fn a_pi_to_pi_failover_does_not_promote_pre_tool_text() {
    let (post, memory) = pi_handoff_before_answer(vec![]);
    assert!(
        post.contains("without an answer") && !post.contains("Checking now."),
        "{post}"
    );
    assert_eq!(memory.matches("date").count(), 1, "{memory}");
}

#[test]
fn a_pi_to_pi_failover_accepts_the_replacement_answer() {
    let (post, _) = pi_handoff_before_answer(vec![chunk("The report was filed.")]);
    assert_eq!(post, "The report was filed.");
}

#[test]
fn a_pi_to_pi_failover_does_not_forget_an_unanswered_retry() {
    let mut events = exhausted();
    events
        .push(json!({"dir":"mux","kind":"failover","msg":{"from":"preferred","to":"replacement"}}));
    let (post, memory) = drive("pi-acp", events);
    assert!(post.contains("Pi") && post.contains("no answer"), "{post}");
    assert!(!memory.contains(START));
}
