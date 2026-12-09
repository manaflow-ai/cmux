//! The daemon's start resumes the queues without waiting on a chat whose log is being read: that
//! read holds the chat's `log_load` lock for the whole read, and the ready line sat behind it
//! (`resume_queues`: 224 ms of the 232 ms log pass at 50 chats, ~1.8 s at 500). The chat's
//! queue still goes on, once, when the read lets go.

use super::*;
use std::time::{Duration, Instant};

fn resume_pending(session: &Session) -> bool {
    session.queue.lock().unwrap().iter().any(|q| q.resume)
}

/// A hub of `n` chats, each holding one restored prompt marked to resume, as a restart leaves them.
fn hub_with_restored(n: usize) -> (Arc<Hub>, Vec<Arc<Session>>) {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    for i in 0..n {
        let id = format!("c{i:03}");
        let meta = json!({"schema": crate::store::META_SCHEMA, "id": id, "name": id,
            "harness": "claude", "cwd": "/tmp", "status": "idle", "turnCount": 3,
            "createdAt": 1, "updatedAt": 2});
        store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    }
    let hub = Hub::new(cfg, store);
    let blocks = [json!({"type": "text", "text": "waiting"})];
    let guest = json!({"kind": "person_message", "from": "guest:web", "fromName": "Cy",
        "approval": "owner"});
    let mut sessions = Vec::new();
    for i in 0..n {
        let session = hub.resolve(&format!("c{i:03}")).unwrap();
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
        // Its log read, as after the startup's log pass.
        *session.log_load.lock().unwrap() = true;
        assert!(resume_pending(&session));
        sessions.push(session);
    }
    (hub, sessions)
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

/// 200 chats whose logs are read: the daemon start's resume (`resume_queues_after_ready`) runs
/// none of their restores before it returns. One chat's queue
/// is held, so a restore run inline would block `resume_queues` on it; the background pass
/// resumes every chat once the queue is let go.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_start_resumes_no_chat_before_it_returns() {
    let (hub, sessions) = hub_with_restored(200);
    let held = sessions[0].clone();
    let queue = held.queue.lock().unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    let handle = tokio::runtime::Handle::current();
    let resuming = hub.clone();
    std::thread::spawn(move || {
        let _rt = handle.enter();
        let at = Instant::now();
        resuming.resume_queues_after_ready();
        let _ = tx.send(at.elapsed());
    });
    let took = rx.recv_timeout(Duration::from_secs(5));
    assert!(took.is_ok(), "resume_queues ran a chat's restore before it returned");
    assert!(took.unwrap() < Duration::from_secs(2));
    drop(queue);
    let end = Instant::now() + Duration::from_secs(20);
    while sessions.iter().any(|s| resume_pending(s)) && Instant::now() < end {
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let left = sessions.iter().filter(|s| resume_pending(s)).count();
    assert_eq!(left, 0, "{left} chats never resumed after the ready line");
}

/// A prompt to a chat the background pass has not reached yet starts that chat's restored
/// prompt first (`prompt_with` calls `resume_pending_restored` before it goes on).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_new_prompt_starts_the_restored_prompts_the_pass_has_not_reached() {
    let (hub, sessions) = hub_with_restored(1);
    let session = sessions[0].clone();
    // Before the queues resume, a prompt does not start them: the startup pass will.
    hub.resume_pending_restored(&session);
    assert!(resume_pending(&session));
    // The pass has begun but not reached this chat: its log read holds it back.
    let reading = session.log_load.lock().unwrap();
    hub.resume_queues_after_ready();
    assert!(resume_pending(&session));
    drop(reading);
    // Whichever comes first, the pass or the prompt, the restored prompt starts once.
    hub.resume_pending_restored(&session);
    assert!(!resume_pending(&session), "the restored prompt did not start ahead of the new one");
    hub.resume_pending_restored(&session);
    assert!(!resume_pending(&session));
}
