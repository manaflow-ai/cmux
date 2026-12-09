//! The daemon's start resumes the queues without waiting on a chat whose log is being read: that
//! read holds the chat's `log_load` lock for the whole read, and the ready line sat behind it
//! (`resume_queues`: 224 ms of the 232 ms log pass at 50 chats, ~1.8 s at 500). The chat's
//! queue still goes on, once, when the read lets go.

use super::*;
use std::time::{Duration, Instant};

fn resume_pending(session: &Session) -> bool {
    session.queue.lock().unwrap().iter().any(|q| q.resume)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn resuming_the_queues_never_waits_on_a_chat_whose_log_is_being_read() {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let meta = json!({"schema": crate::store::META_SCHEMA, "id": "busy", "name": "busy",
        "harness": "claude", "cwd": "/tmp", "status": "idle", "turnCount": 3,
        "createdAt": 1, "updatedAt": 2});
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let hub = Hub::new(cfg, store);
    let session = hub.resolve("busy").unwrap();
    // A prompt waiting for its owner, as a restart restores it: marked to resume.
    let blocks = [json!({"type": "text", "text": "waiting"})];
    let guest = json!({"kind": "person_message", "from": "guest:web", "fromName": "Cy",
        "approval": "owner"});
    let replaced = std::sync::OnceLock::new();
    let slot = Slot {
        text: "waiting",
        blocks: &blocks,
        display_parts: None,
        client: "resume-test",
        prompt_id: "p-1",
        control: Control::Local,
        cloud_mobile: false,
        trust_gate: false,
        interrupt: false,
        interrupt_turn: None,
        provenance: Some(&guest),
        agent: None,
        class: None,
        supersede: None,
        full_access_device: None,
        replaced: &replaced,
        no_queue: false,
        admitted: false,
        after_turn: false,
        steer_on_start: false,
        agent_steer: false,
        answer_due: None,
    };
    session.queued.fetch_add(1, Ordering::SeqCst);
    let limits = super::super::queue_admission::QueueLimits { prompts: None, bytes: None };
    let _ = hub.enqueue_or_refuse(&session, &slot, "p-1", limits);
    for q in session.queue.lock().unwrap().iter_mut() {
        q.resume = true;
    }
    assert!(resume_pending(&session), "the prompt waits to resume");

    // Its log is being read: the lock is held, the log not read yet by the end of it.
    let reading = session.log_load.lock().unwrap();
    let at = Instant::now();
    hub.resume_queues();
    assert!(at.elapsed() < Duration::from_secs(2), "resume_queues waited on the log read");
    assert!(resume_pending(&session), "a chat in the middle of its read resumed too early");
    // The read ends with the log read: the pass that waited for it resumes the queue, once.
    let mut reading = reading;
    *reading = true;
    drop(reading);
    let end = Instant::now() + Duration::from_secs(10);
    while resume_pending(&session) && Instant::now() < end {
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert!(!resume_pending(&session), "the chat's queue never resumed after its read");
    // A second pass finds nothing left to run: each chat resumes once.
    hub.resume_queues();
    assert!(!resume_pending(&session));
}
