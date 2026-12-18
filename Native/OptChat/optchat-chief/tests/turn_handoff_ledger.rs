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

fn check(h: &mut Harness) {
    let end = Instant::now() + Duration::from_secs(3);
    while !h.brain.is_idle() && Instant::now() < end {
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
    h.settle_posts();
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert!(
        posts[0].1.contains("confirm") && !posts[0].1.contains("turn failed"),
        "{posts:?}"
    );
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
    check(&mut h);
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
