//! Who stopped a turn reaches its `turn_result` and the agent's next prompt (`stop_origin.rs`).
//! Leo, 2026-12-01: "what stop? i never told you to stop. wtf?"

use super::*;
use std::time::Duration;

const WAIT: Duration = Duration::from_secs(20);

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
    (hub, session)
}

fn prompt(
    hub: &Arc<Hub>,
    s: &Arc<Session>,
    text: &str,
) -> tokio::task::JoinHandle<Result<Value, RpcError>> {
    let (hub, s) = (hub.clone(), s.clone());
    let blocks = vec![json!({"type": "text", "text": text})];
    tokio::spawn(async move { hub.prompt(&s, blocks, "test", false).await })
}

async fn running(hub: &Hub, s: &Session) {
    let find = async {
        loop {
            let events = hub.events(&s.id, 0, 100_000).unwrap();
            if events.iter().any(|e| {
                e.kind == "agent_message_chunk"
                    && e.msg["params"]["update"]["content"]["text"] == "running"
            }) {
                return;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    };
    tokio::time::timeout(WAIT, find).await.expect("the turn runs");
}

fn results(hub: &Hub, s: &Session) -> Vec<Value> {
    let events = hub.events(&s.id, 0, 100_000).unwrap();
    events.into_iter().filter(|e| e.kind == "turn_result").map(|e| e.msg).collect()
}

/// Every `session/prompt` written to the agent, as text.
fn prompts(hub: &Hub, s: &Session) -> Vec<String> {
    let events = hub.events(&s.id, 0, 100_000).unwrap();
    let out = events.iter().filter(|r| r.dir == "out" && r.kind == "session/prompt");
    out.map(|r| r.msg["params"]["prompt"].to_string()).collect()
}

/// Stops a running turn with `origin`, waits for its end, and returns its `turn_result`.
async fn stopped_by(hub: &Arc<Hub>, s: &Arc<Session>, origin: StopOrigin) -> Value {
    let run = prompt(hub, s, "until-cancel");
    running(hub, s).await;
    hub.cancel(s, origin).await.unwrap();
    tokio::time::timeout(WAIT, run).await.expect("the prompt answers").unwrap().ok();
    results(hub, s).pop().expect("a turn_result")
}

/// The 06:18Z row: another agent's message sent to interrupt ended the turn. It reads as stopped
/// by acpmux with its reason, not "You stopped", and the agent's next prompt says so first.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stop_the_person_did_not_make_is_named_in_the_turn_result_and_the_next_prompt() {
    let (hub, s) = chat().await;
    let result = stopped_by(&hub, &s, StopOrigin::AgentMessage).await;
    assert_eq!(result["status"], "cancelled", "{result:?}");
    assert_eq!(result["stoppedBy"]["kind"], "agent_message", "{result:?}");
    assert_eq!(result["stoppedBy"]["label"], "another agent's message sent to interrupt");

    tokio::time::timeout(WAIT, prompt(&hub, &s, "hello")).await.unwrap().unwrap().unwrap();
    let last = prompts(&hub, &s).pop().unwrap();
    assert!(last.contains("not by the person"), "{last}");
    assert!(last.contains("another agent's message sent to interrupt"), "{last}");
    assert!(last.find("not by the person") < last.find("hello"), "the note is not first: {last}");

    // Said once: the prompt after that has no note, and its turn has no stoppedBy.
    tokio::time::timeout(WAIT, prompt(&hub, &s, "again")).await.unwrap().unwrap().unwrap();
    assert!(!prompts(&hub, &s).pop().unwrap().contains("not by the person"));
    let last = results(&hub, &s).pop().unwrap();
    assert_eq!(last["status"], "completed");
    assert!(last.get("stoppedBy").is_none(), "{last:?}");
}

/// The person's Stop still reads as theirs, and owes the agent no note.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_persons_stop_reads_as_theirs_and_owes_no_note() {
    let (hub, s) = chat().await;
    let result = stopped_by(&hub, &s, StopOrigin::Person).await;
    assert_eq!(result["stoppedBy"]["kind"], "person", "{result:?}");
    tokio::time::timeout(WAIT, prompt(&hub, &s, "hello")).await.unwrap().unwrap().unwrap();
    assert!(!prompts(&hub, &s).pop().unwrap().contains("not by the person"));
}

/// Each origin the hub stops with, other than the person, gives its own kind and the note.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn every_origin_other_than_the_person_names_itself() {
    let (hub, s) = chat().await;
    for origin in [
        StopOrigin::RouteSwitch,
        StopOrigin::Policy,
        StopOrigin::FreeFiller,
        StopOrigin::HandedOn,
        StopOrigin::PlanBuilt,
        StopOrigin::AgentStop,
        StopOrigin::OtherCaller,
    ] {
        let result = stopped_by(&hub, &s, origin).await;
        assert_eq!(result["stoppedBy"]["kind"], origin.kind(), "{result:?}");
        assert!(!origin.is_person());
    }
}

/// The person's Stop after another stop of the same turn: the person stopped it. One recorded for
/// an earlier turn says nothing about this one.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_persons_stop_wins_and_an_old_origin_does_not_leak() {
    let (_hub, s) = chat().await;
    record_for(&s, "t1", StopOrigin::Stalled);
    record_for(&s, "t1", StopOrigin::Person);
    record_for(&s, "t1", StopOrigin::AgentMessage);
    assert_eq!(of(&s, "t1"), Some(StopOrigin::Person));
    assert_eq!(ended(&s, "t1", true), Some(StopOrigin::Person));
    assert!(s.stop_note_owed.lock().unwrap().is_none());

    record_for(&s, "t1", StopOrigin::AgentMessage);
    assert_eq!(ended(&s, "t2", true), None, "t1's origin was read for t2");
    assert_eq!(of(&s, "t1"), Some(StopOrigin::AgentMessage));
    record_for(&s, "t2", StopOrigin::Policy);
    assert_eq!(of(&s, "t2"), Some(StopOrigin::Policy));
}

/// A turn its agent finished before the stop reached it was not stopped: no stoppedBy, no note.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_turn_that_completed_anyway_owes_no_note() {
    let (_hub, s) = chat().await;
    record_for(&s, "t1", StopOrigin::RouteSwitch);
    assert_eq!(ended(&s, "t1", false), None);
    assert!(s.stop_note_owed.lock().unwrap().is_none());
    assert_eq!(of(&s, "t1"), None, "the slot outlived its turn");
}

/// The forced ends acpmux makes itself (the stall watchdog, retries cut short): failed turns name
/// them too, and the agent's next prompt says it was not the person.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_forced_end_owes_the_note() {
    let (_hub, s) = chat().await;
    for origin in [StopOrigin::Stalled, StopOrigin::SignInRefused, StopOrigin::RouteUnanswered] {
        record_for(&s, "t", origin);
        assert_eq!(ended(&s, "t", true), Some(origin));
        let mut blocks = vec![json!({"type": "text", "text": "next"})];
        prepend_owed(&s, &mut blocks);
        assert_eq!(blocks.len(), 2);
        assert!(blocks[0]["text"].as_str().unwrap().contains(origin.label()));
        prepend_owed(&s, &mut blocks);
        assert_eq!(blocks.len(), 2, "the note was said twice");
    }
    // The person's Stop clears an owed note: it is the person's stop now.
    record_for(&s, "t", StopOrigin::Stalled);
    ended(&s, "t", true);
    clear_owed(&s);
    let mut blocks = Vec::new();
    prepend_owed(&s, &mut blocks);
    assert!(blocks.is_empty());
}
