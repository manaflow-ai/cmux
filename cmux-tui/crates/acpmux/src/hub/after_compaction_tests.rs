//! The person's prompt sent while a `/compact` compacts waits for the compaction's end, and its
//! `queued` record says so (`queue.rs` `afterCompaction`): a client keeps its bubble in the
//! transcript under the compaction, never a composer queue row that mounts and leaves a moment
//! later and moves the composer (Leo, 2026-11-29: "when you press enter, the stuff should just
//! start playing").

use super::*;
use std::sync::atomic::Ordering;
use std::time::Duration;

const WAIT: Duration = Duration::from_secs(20);

/// A hub with one open chat on the stand-in agent, whose `/compact` runs until it is stopped.
async fn chat() -> (Arc<Hub>, Arc<Session>) {
    use crate::config::{Config, StoreMode};
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let argv = ["/usr/bin/env", "FAKE_COMPACT=hold", "python3", fake];
    let cfg = json!({"harnesses": {"fake": {
        "argv": argv,
        "env": {"ACPMUX_SESSION_CPU_CLASS": "normal"},
    }}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    (hub, session)
}

fn send(
    hub: &Arc<Hub>,
    s: &Arc<Session>,
    prompt_id: &str,
    text: &str,
) -> tokio::task::JoinHandle<Result<Value, RpcError>> {
    let opts = PromptOptions { prompt_id: Some(prompt_id.to_owned()), ..PromptOptions::default() };
    let blocks = vec![json!({"type": "text", "text": text})];
    let (hub, s) = (hub.clone(), s.clone());
    tokio::spawn(async move { hub.prompt_with(&s, blocks, "test", false, opts).await })
}

/// The `queued` record of `prompt_id`, once it is written.
async fn queued(hub: &Hub, s: &Session, prompt_id: &str) -> Value {
    for _ in 0..400 {
        let events = hub.events(&s.id, 0, 100_000).unwrap();
        if let Some(r) =
            events.iter().find(|r| r.kind == "queued" && r.msg["promptId"] == prompt_id)
        {
            return r.msg.clone();
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("no queued record for {prompt_id}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_prompt_sent_while_compact_compacts_is_queued_after_the_compaction() {
    let (hub, s) = chat().await;
    let compact = send(&hub, &s, "ac-compact", "/compact");
    for _ in 0..400 {
        if s.compacting.load(Ordering::SeqCst) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(s.compacting.load(Ordering::SeqCst), "the /compact turn compacts");

    let next = send(&hub, &s, "ac-next", "go on");
    let first = queued(&hub, &s, "ac-next").await;
    assert_eq!(first["afterCompaction"], json!(true), "{first}");
    // Only the prompt next in line starts with the compaction's end.
    let after = send(&hub, &s, "ac-after", "and then");
    let second = queued(&hub, &s, "ac-after").await;
    assert_eq!(second.get("afterCompaction"), None, "{second}");

    let _ = hub.cancel(&s, crate::hub::stop_origin::StopOrigin::Person).await;
    for task in [compact, next, after] {
        let _ = tokio::time::timeout(WAIT, task).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_prompt_behind_an_ordinary_turn_is_not_after_a_compaction() {
    let (hub, s) = chat().await;
    let first = send(&hub, &s, "ac-run", "until-cancel");
    for _ in 0..400 {
        if s.turn().is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    s.compacting.store(true, Ordering::SeqCst);
    let next = send(&hub, &s, "ac-behind", "go on");
    let record = queued(&hub, &s, "ac-behind").await;
    assert_eq!(record.get("afterCompaction"), None, "{record}");
    s.compacting.store(false, Ordering::SeqCst);
    let _ = hub.cancel(&s, crate::hub::stop_origin::StopOrigin::Person).await;
    for task in [first, next] {
        let _ = tokio::time::timeout(WAIT, task).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_prompt_sent_before_compact_announces_its_compaction_is_after_it_too() {
    let (hub, s) = chat().await;
    let compact = send(&hub, &s, "ac-early-compact", "/compact");
    for _ in 0..400 {
        if s.compacting.load(Ordering::SeqCst) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    // The gap between the `/compact` turn opening and the agent's `compaction: running`.
    s.compacting.store(false, Ordering::SeqCst);
    let next = send(&hub, &s, "ac-early-next", "go on");
    let record = queued(&hub, &s, "ac-early-next").await;
    assert_eq!(record["afterCompaction"], json!(true), "{record}");
    let _ = hub.cancel(&s, crate::hub::stop_origin::StopOrigin::Person).await;
    for task in [compact, next] {
        let _ = tokio::time::timeout(WAIT, task).await;
    }
}
