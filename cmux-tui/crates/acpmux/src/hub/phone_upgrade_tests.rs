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
    // Review of #77642 at d126dfa5, F4: the pause says why, so no client reads it as an error's.
    let pauses = |hub: &Hub| {
        let events = hub.events(&s.id, 0, 10_000).unwrap();
        events.into_iter().filter(|e| e.kind == "queue_paused").map(|e| e.msg).collect::<Vec<_>>()
    };
    let why = json!({"held": ["person"], "reason": "sender_unknown"});
    assert_eq!(pauses(&hub), [why]);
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

/// Whether `s` logged a record that names `reason`, within ten seconds.
async fn names(hub: &Hub, s: &Session, reason: &str) -> bool {
    for _ in 0..500 {
        let events = hub.events(&s.id, 0, 10_000).unwrap();
        if events.iter().any(|e| e.msg.to_string().contains(reason)) {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    false
}

/// A pre-update log of a failed turn `t-cut` that held the person's queued prompt `person`
/// (`queue_paused`), with its continuation scheduled at `next_at`; then the restart into the
/// update.
async fn held_at_the_update(hub: &Arc<Hub>, s: &Arc<Session>, next_at: u64) {
    hub.append(s, "mux", "user_message", old_record("cut", false, json!({})));
    let started =
        json!({"turnId": "t-cut", "promptId": "cut", "control": "local", "trustGate": false});
    hub.append(s, "mux", "turn_started", started);
    hub.append_unknown_outcome(
        s,
        json!({"turnId": "t-cut", "promptId": "cut", "status": "failed",
            "errorText": "stream disconnected"}),
    );
    hub.append(s, "mux", "queued", old_record("person", false, json!({})));
    let paused = json!({"turnId": "t-cut", "held": ["person"], "retrying": []});
    hub.append(s, "mux", "queue_paused", paused);
    let scheduled = json!({"turnId": "t-cut", "promptId": "cut", "attempt": 1, "of": 4,
        "reason": "transport", "nextAt": next_at});
    hub.append(s, "mux", "auto_resume_scheduled", scheduled);
    hub.restore_queue(s);
    let _ = hub.hold_policies_again().await;
    hub.restore_auto_resume(s);
    hub.resume_restored(std::slice::from_ref(s));
}

/// Whether `id` waits held in `s`'s queue.
fn held(s: &Session, id: &str) -> bool {
    s.queue().iter().any(|q| q.prompt_id == id && q.held)
}

/// Waits for the end of a turn other than the cut one (a continuation's or a Retry's), and for
/// what runs after it.
async fn another_turn_ended(hub: &Hub, s: &Session) {
    for _ in 0..500 {
        let events = hub.events(&s.id, 0, 10_000).unwrap();
        let done = |e: &crate::store::EventRecord| {
            e.kind == "turn_result" && e.msg["promptId"].as_str().is_some_and(|p| p != "cut")
        };
        if events.iter().any(done) {
            tokio::time::sleep(Duration::from_millis(300)).await;
            return;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    panic!("no continuation or Retry turn ended");
}

/// Review of #77642 at d126dfa5, F1: what a failed turn held at the update. Its every release
/// lets go of the person's prompt, which nothing tells apart from the phone's, so it stays held
/// and none refuses it: the rate limit's reset (`rate_hold_due`, what the cut turn held), the
/// restored continuation that ends well, and a Retry of the cut turn. The person's own Resume
/// then runs it.
#[tokio::test]
async fn what_a_failed_turn_held_at_the_update_waits_for_the_person() {
    for release in ["reset", "continuation", "retry"] {
        let (hub, s) = chat().await;
        let now = crate::hub::now_ms();
        let next_at = if release == "continuation" { now } else { now + 600_000 };
        held_at_the_update(&hub, &s, next_at).await;
        assert!(held(&s, "person"), "{release}: restored held");
        let cut = hub.held_by(&s, "cut", "t-cut");
        assert_eq!(cut, ["person"], "{release}");
        match release {
            // The reset folds what the cut turn held into the chat's next turn.
            "reset" => assert!(hub.rate_hold_due(&s, &cut, "go on".to_owned())),
            // The continuation's attempt runs at its deadline and ends well.
            "continuation" => another_turn_ended(&hub, &s).await,
            _ => {
                let by = crate::hub::auto_resume::retry_turn::RetryBy {
                    control: Control::Local,
                    trust_gate: false,
                    full_access_device: None,
                    from: None,
                    person: true,
                };
                hub.retry(&s, None, by).await.unwrap();
                another_turn_ended(&hub, &s).await;
            }
        }
        assert!(held(&s, "person"), "{release}: it let the person's prompt go");
        assert_eq!(refusals(&hub, &s), Vec::<Value>::new(), "{release}");
        let resume = json!({"sessionId": s.id, "op": "resume"});
        hub.queue_edit(&s, &resume, Control::Local, false, None).await.unwrap();
        assert!(ran(&hub, &s, "person").await, "{release}: the person's Resume runs it");
        assert_eq!(refusals(&hub, &s), Vec::<Value>::new(), "{release}");
        hub.shutdown_all().await;
    }
}

/// Review of #77642 at d126dfa5, F2: an agent's Resume or Send now over the unix socket (no
/// person: `person` false) leaves a prompt whose sender is unknown held, the Send now refused;
/// the person's own Send now runs it as theirs.
#[tokio::test]
async fn an_agents_resume_or_send_now_leaves_it_held() {
    for op in ["resume", "send_now"] {
        let (hub, s) = chat().await;
        hub.append(&s, "mux", "queued", old_record("person", false, json!({})));
        hub.restore_queue(&s);
        let _ = hub.hold_policies_again().await;
        hub.resume_restored(std::slice::from_ref(&s));
        assert!(held(&s, "person"), "{op}: restored held");
        let edit = json!({"sessionId": s.id, "promptId": "person", "op": op});
        let by = (Control::Local, false, None);
        let sent = hub.queue_edit_by(&s, &edit, by, false).await;
        if op == "send_now" {
            let reason = sent.as_ref().err().and_then(|e| e.data.clone()).unwrap_or_default();
            assert_eq!(reason["reason"], "queue.sender_unknown", "{sent:?}");
        }
        assert!(held(&s, "person"), "{op}: an agent's let it go");
        let events = hub.events(&s.id, 0, 10_000).unwrap();
        let echo = format!("echo: {}", words("person"));
        assert!(!events.iter().any(|e| e.msg.to_string().contains(&echo)), "{op}: it ran");
        assert_eq!(refusals(&hub, &s), Vec::<Value>::new(), "{op}");
        hub.queue_edit_by(&s, &edit, by, true).await.unwrap();
        assert!(ran(&hub, &s, "person").await, "{op}: the person's runs it");
        hub.shutdown_all().await;
    }
}

/// A release that lets go of the rest of what a failed turn held at the update (here an agent's
/// Resume) logs the pause again for the prompt it leaves held: a client still shows it waits for
/// the person, not that the queue runs.
#[tokio::test]
async fn a_release_that_leaves_it_held_still_shows_it_waits_for_the_person() {
    let (hub, s) = chat().await;
    hub.append(&s, "mux", "user_message", old_record("cut", false, json!({})));
    let started =
        json!({"turnId": "t-cut", "promptId": "cut", "control": "local", "trustGate": false});
    hub.append(&s, "mux", "turn_started", started);
    let failed = json!({"turnId": "t-cut", "promptId": "cut", "status": "failed",
        "errorText": "stream disconnected"});
    hub.append_unknown_outcome(&s, failed);
    hub.append(&s, "mux", "queued", old_record("person", false, json!({})));
    // The Mac app's own, as the update records it (`phoneAsApp` null).
    hub.append(&s, "mux", "queued", old_record("mac", false, json!({"phoneAsApp": null})));
    let paused = json!({"turnId": "t-cut", "held": ["person", "mac"], "retrying": []});
    hub.append(&s, "mux", "queue_paused", paused);
    hub.restore_queue(&s);
    let _ = hub.hold_policies_again().await;
    hub.resume_restored(std::slice::from_ref(&s));
    assert!(held(&s, "person") && held(&s, "mac"), "restored held");
    let resume = json!({"sessionId": s.id, "op": "resume"});
    hub.queue_edit_by(&s, &resume, (Control::Local, false, None), false).await.unwrap();
    assert!(ran(&hub, &s, "mac").await, "the agent's Resume ran the Mac's prompt");
    assert!(held(&s, "person"), "it let the person's prompt go");
    let events = hub.events(&s.id, 0, 10_000).unwrap();
    let pause =
        |e: &&crate::store::EventRecord| matches!(&*e.kind, "queue_paused" | "queue_resumed");
    let last = events.iter().rev().find(pause).map(|e| (e.kind.clone(), e.msg.clone()));
    let why = json!({"held": ["person"], "reason": "sender_unknown"});
    assert_eq!(last, Some(("queue_paused".to_owned(), why)), "the queue shows it runs");
    hub.shutdown_all().await;
}

/// Review of #77642 at d126dfa5, F3: the phone's own Retry that waited at the update (its record
/// names the phone's device, as the daemon before the update wrote it) runs for that phone, as
/// it did before: refused once the phone's Full access is off, run as the app while it holds.
#[tokio::test]
async fn the_phones_retry_waiting_at_the_update_runs_only_while_its_full_access_holds() {
    for on in [true, false] {
        let (hub, s) = chat().await;
        let phone = hub.pairing.live_phone_id("phone").expect("the paired phone");
        if !on {
            drop(hub.pairing.set_full_access(&phone, false).unwrap());
        }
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
            "control": "local", "trustGate": false, "person": true, "fullAccessDevice": phone});
        hub.append(&s, "mux", "auto_resume_manual", manual);
        hub.restore_auto_resume(&s);
        if on {
            assert!(ran(&hub, &s, "retry").await, "the phone's Retry did not run");
            assert_eq!(refusals(&hub, &s), Vec::<Value>::new());
        } else {
            assert!(names(&hub, &s, "remote.full_access_ended").await, "the Retry was not refused");
            let events = hub.events(&s.id, 0, 10_000).unwrap();
            let echo = format!("echo: {}", words("retry"));
            assert!(!events.iter().any(|e| e.msg.to_string().contains(&echo)), "it ran as the Mac");
        }
        hub.shutdown_all().await;
    }
}
