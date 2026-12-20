//! A Pi turn whose tools were already run when Chief restarted.
use super::*;

#[test]
fn a_pi_progress_line_before_a_tool_cannot_become_its_answer_or_replay_the_tool() {
    let h = pi_tool_recovery(false);
    let owner = h.owner.lock().unwrap();
    let sends = owner.sends();
    assert_eq!(sends.len(), 1, "{sends:?}");
    assert!(
        sends[0].1.contains("Check any work already done"),
        "{sends:?}"
    );
    assert!(!sends[0].1.contains("Checking now."));
}

#[test]
fn a_pi_tool_on_a_previous_page_cannot_be_replayed_after_an_empty_clean_end() {
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("pi_prior_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    let mut h = restart(&home, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
    }
    let mut events = pi_receipts();
    events.drain(3..5);
    h.agents.set_events("s1", events);
    h.connect();
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().prompt_sessions.is_empty());
    let sends = h.owner.lock().unwrap().sends();
    assert_eq!(sends.len(), 1, "{sends:?}");
    assert!(
        sends[0].1.contains("Check any work already done"),
        "{sends:?}"
    );
    assert!(h.brain.state().resumes.is_empty());
}

#[test]
fn a_pi_answer_after_a_sent_progress_report_reaches_the_person_once() {
    let h = pi_tool_recovery(true);
    let owner = h.owner.lock().unwrap();
    let sends = owner.sends();
    assert_eq!(sends.len(), 1, "{sends:?}");
    assert_eq!(sends[0].1, "Published ticket 216");
}

#[test]
fn a_pi_post_tool_error_without_retry_is_a_final_failure() {
    let h = pi_failure_events(true, 0, false);
    let posts = h.owner.lock().unwrap().sends();
    assert!(
        h.agents.inner.lock().unwrap().prompt_sessions.is_empty(),
        "{posts:?}"
    );
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert!(posts[0].1.contains("quota exhausted"), "{posts:?}");
}

#[test]
fn a_pi_final_after_progress_retries_only_a_refused_delivery() {
    let h = pi_post_send(true, "refused");
    let owner = h.owner.lock().unwrap();
    let sends = owner.sends();
    assert_eq!(sends.len(), 2, "{sends:?}");
    assert_eq!(sends[1].1, "Published ticket 216");
    assert_eq!(owner.messages.len(), 2, "{sends:?}");
    assert_eq!(owner.messages.last().unwrap().client_msg_id, sends[1].0);
}

#[test]
fn a_pi_final_after_progress_never_moves_to_a_replacement_home() {
    let h = pi_post_send(true, "changed");
    assert!(h.owner.lock().unwrap().sends().is_empty());
}

#[test]
fn a_pi_final_after_progress_respects_a_retracted_request() {
    let h = pi_post_send(true, "retracted");
    assert!(h.owner.lock().unwrap().sends().is_empty());
}

#[test]
fn a_pi_send_flushed_while_the_orphan_is_busy_keeps_the_later_answer() {
    let h = pi_post_send(true, "queued");
    let owner = h.owner.lock().unwrap();
    let sends = owner.sends();
    assert_eq!(owner.messages.len(), 3, "{sends:?}");
    assert_eq!(sends[0].1, "Looking now");
    assert_eq!(sends[1].1, "Published ticket 216");
}

fn pi_tool_recovery(sent: bool) -> Harness {
    pi_post_send(sent, "same")
}

fn pi_post_send(sent: bool, route: &str) -> Harness {
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("pi_start_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    if sent {
        // A separate send during the turn has settled the watchdog.
        let file = StateFile::new(&home.join("host.json")).attach(open_chat(&home.join("chat")));
        let mut state = file.load();
        assert_eq!(state.turn.as_ref().unwrap().answers, ["msg_1"]);
        if route == "queued" {
            let id = format!(
                "send-{}-{}-0000000000000001",
                state.conversation.as_ref().unwrap(),
                state.turn.as_ref().unwrap().key
            );
            state.outbox.push(serde_json::from_value(json!({
                "conversation":state.conversation, "idempotency_key":id,
                "op":{"kind":"message.send","client_msg_id":id,"parts":[{"type":"text","text":"Looking now"}]}
            })).unwrap());
        } else {
            state
                .turn
                .as_mut()
                .unwrap()
                .sent_progress
                .push("msg_1".into());
            state.awaiting.clear();
        }
        assert!(state.open_answers.is_empty());
        file.save(&state).unwrap();
    }
    let mut h = restart(&home, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
    }
    let mut events = pi_receipts();
    let talk = |text: &str| {
        update(
            "agent_message_chunk",
            json!({"content":{"type":"text","text":text}}),
        )
    };
    events.drain(3..5);
    events.insert(1, talk("Checking now."));
    if sent {
        events.insert(4, talk("Published ticket 216"));
    }
    if route == "refused" {
        h.owner
            .lock()
            .unwrap()
            .rejects
            .push_back(Some("agent_budget".into()));
    }
    if matches!(route, "changed" | "retracted" | "queued") {
        {
            let mut o = h.owner.lock().unwrap();
            if route == "changed" {
                o.summary.as_mut().unwrap().id = "conv_replacement".into();
                o.messages.clear();
            } else if route == "retracted" {
                o.messages[0].retracted_at = Some("now".into());
            }
        }
        h.agents.inner.lock().unwrap().conditional_busy = true;
        h.agents.set_events("s1", events[..4].to_vec());
        h.connect();
        h.agents.inner.lock().unwrap().conditional_busy = false;
        h.brain.step(optchat_chief::brain::Input::from(
            optchat_chief::acpmux::AgentEvent::Down,
        ));
    }
    h.agents.set_events("s1", events);
    h.connect();
    if route == "refused" {
        h.settle();
        h.brain.fire_reply_checks_at(u64::MAX / 2);
    }
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().prompt_sessions.is_empty());
    assert!(h.brain.state().resumes.is_empty());
    assert!(h.brain.awaiting_replies().is_empty());
    h
}
