//! The update that has records name their sender (`phone_sender.rs`) loses nothing a Mac that
//! paired a phone kept from before it. After the restart into it, and the startup policy hold
//! that sweeps what an ended phone sent (`phone_sweep.rs`): an agent's message and its direct
//! prompt run as the Mac's, and so does a Retry that waited; the person's prompt and steer,
//! which nothing tells apart from the phone's, wait for the person's Send now or Resume, which
//! run them as theirs. None is refused.

use super::*;
use std::time::Duration;

async fn chat() -> (Arc<Hub>, Arc<Session>) {
    use crate::config::{Config, StoreMode};
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let cfg = json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    // A Mac that paired a phone: what it kept before the update may be that phone's.
    drop(hub.pairing.issue_phone("phone").unwrap());
    (hub, session)
}

fn words(id: &str) -> String {
    format!("words-{id}")
}

/// A prompt's record as the daemon before the update wrote it: no `phoneAsApp`. An agent's came
/// over the unix socket, as its provenance says (`transport`, which the daemon stamps).
fn old_record(id: &str, agent: bool, extra: Value) -> Value {
    let text = words(id);
    let mut record = json!({"text": text, "client": "test", "promptId": id,
        "turnId": format!("t-{id}"), "prompt": [{"type": "text", "text": text}],
        "control": "local", "trustGate": false});
    if let (Some(fields), Some(more)) = (record.as_object_mut(), extra.as_object()) {
        fields.extend(more.clone());
    }
    if !agent {
        return record;
    }
    record["fromAgent"] = json!("lane");
    let named = crate::prompt_provenance::named_sender("lane", "chat");
    let provenance = crate::prompt_provenance::observed(named, "unix");
    crate::prompt_provenance::marked(record, Some(&provenance))
}

/// What refused or took a prompt out of the queue since the restart.
fn refusals(hub: &Hub, s: &Session) -> Vec<Value> {
    let events = hub.events(&s.id, 0, 10_000).unwrap();
    let refused = |e: &&crate::store::EventRecord| {
        e.kind == "prompt_refused" || (e.kind == "queue_removed" && !e.msg["reason"].is_null())
    };
    events.iter().filter(refused).map(|e| e.msg.clone()).collect()
}

/// Whether `id`'s words reached the agent within ten seconds.
async fn ran(hub: &Hub, s: &Session, id: &str) -> bool {
    let echo = format!("echo: {}", words(id));
    for _ in 0..500 {
        let events = hub.events(&s.id, 0, 10_000).unwrap();
        if events.iter().any(|e| e.msg.to_string().contains(&echo)) {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    false
}

#[tokio::test]
async fn an_update_loses_nothing_a_mac_that_paired_a_phone_queued_before_it() {
    let (hub, s) = chat().await;
    hub.append(&s, "mux", "queued", old_record("person", false, json!({})));
    hub.append(&s, "mux", "queued", old_record("agent", true, json!({})));
    // An agent's direct prompt whose turn had not started (`unstarted_prompt.rs`), and the
    // person's steer the agent had not read (`unread_steer.rs`): both go back as copies.
    hub.append(&s, "mux", "user_message", old_record("unstarted", true, json!({})));
    hub.append(&s, "mux", "user_message", old_record("steer", false, json!({"steer": true})));
    // The restart: the queue comes back, the startup policy hold sweeps, the queue runs.
    hub.restore_queue(&s);
    let _ = hub.hold_policies_again().await;
    assert_eq!(refusals(&hub, &s), Vec::<Value>::new(), "the startup sweep refused");
    hub.resume_restored(std::slice::from_ref(&s));
    assert!(ran(&hub, &s, "unstarted").await, "the agent's prompt runs as the Mac's");
    assert!(ran(&hub, &s, "agent").await, "the agent's message runs as the Mac's");
    let unread = json!({"error": {"message": crate::claude_stdio::STEER_NO_TURN}});
    hub.steer_answered_unread(&s, Some("steer"), &unread);
    let held = |id: &str| s.queue().iter().any(|q| q.prompt_id == id && q.held);
    assert!(held("person") && held("steer"), "the person's wait for the person");
    assert!(s.queue_paused(), "and say so: Resume runs them");
    assert!(!ran(&hub, &s, "person").await, "the person's prompt ran by itself");
    // The person's Send now from the Mac app runs their prompt; their Resume, the steer.
    let now = json!({"sessionId": s.id, "promptId": "person", "op": "send_now"});
    hub.queue_edit(&s, &now, Control::Local, false, None).await.unwrap();
    assert!(ran(&hub, &s, "person").await, "Send now runs it as the person's");
    let resume = json!({"sessionId": s.id, "op": "resume"});
    hub.queue_edit(&s, &resume, Control::Local, false, None).await.unwrap();
    assert!(ran(&hub, &s, "steer").await, "Resume runs it as the person's");
    assert_eq!(refusals(&hub, &s), Vec::<Value>::new());
    hub.shutdown_all().await;
}

/// A Retry of a failed turn that waited at the update (`auto_resume_manual`): the person's own
/// and an agent's run after it as the Mac app's, not refused for naming no sender.
#[tokio::test]
async fn a_retry_waiting_at_the_update_runs_after_it() {
    for person in [true, false] {
        let (hub, s) = chat().await;
        hub.append(&s, "mux", "user_message", old_record("retry", false, json!({})));
        let started = json!({"turnId": "t-retry", "promptId": "retry", "control": "local",
            "trustGate": false});
        hub.append(&s, "mux", "turn_started", started);
        hub.append_unknown_outcome(
            &s,
            json!({"turnId": "t-retry", "promptId": "retry", "status": "failed",
                "errorText": "stream disconnected"}),
        );
        let manual = json!({"turnId": "t-retry", "promptId": "retry",
            "manualPromptId": "retry~resume-1", "error": "stream disconnected",
            "control": "local", "trustGate": false, "person": person});
        hub.append(&s, "mux", "auto_resume_manual", manual);
        hub.restore_auto_resume(&s);
        assert!(ran(&hub, &s, "retry").await, "person {person}: the Retry ran");
        assert_eq!(refusals(&hub, &s), Vec::<Value>::new(), "person {person}");
        hub.shutdown_all().await;
    }
}
