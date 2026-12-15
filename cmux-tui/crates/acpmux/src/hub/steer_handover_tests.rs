//! Reconciled Antigravity handover regression coverage from #74251.

use super::*;
use std::time::Duration;

const WAIT: Duration = Duration::from_secs(20);

#[test]
fn antigravity_steers_without_an_advertised_capability() {
    assert!(steers(&json!({"agentInfo": {"name": ANTIGRAVITY_AGENT}})));
    for name in ["claude-stdio", "codex-acp"] {
        assert!(steers(&json!({"_meta": {"steering": {"supported": true}}, "agentInfo": {"name": name}})));
    }
    for name in ["gemini-cli", "OpenCode", "cursor-agent"] {
        assert!(!steers(&json!({"agentInfo": {"name": name}})));
    }
    assert!(!steers(&json!({})));
}

#[test]
fn handover_tracks_only_later_requests_in_the_same_turn() {
    let style = Style::default();
    let first = style.written("one");
    let second = style.written("one");
    let other = style.written("two");
    assert!(style.has_later("one", first));
    assert!(!style.has_later("one", second));
    assert!(!style.has_later("two", other));
    style.answered(second);
    assert!(!style.has_later("one", first));
    assert!(style.has_later("two", 0));
    style.answered(first);
    style.answered(other);
    assert!(!style.pending());
}

fn hub_of(style: &str, name: &str) -> Arc<Hub> {
    use crate::config::{Config, StoreMode};
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {
            "argv": ["/usr/bin/env", format!("FAKE_STEER_STYLE={style}"),
                     format!("FAKE_AGENT_NAME={name}"), "python3", fake],
            "env": {"ACPMUX_SESSION_CPU_CLASS": "normal"},
        }},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

/// A started chat with its turn `text` running, and that prompt's task.
async fn running_turn(
    hub: &Arc<Hub>,
    text: &str,
) -> (Arc<Session>, tokio::task::JoinHandle<Result<Value, RpcError>>) {
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..Default::default() })
        .await
        .unwrap();
    let mut events = hub.subscribe();
    let running = {
        let (hub, session, text) = (hub.clone(), session.clone(), text.to_owned());
        tokio::spawn(async move {
            hub.prompt(&session, vec![json!({"type": "text", "text": text})], "test", false).await
        })
    };
    let shown = format!("turn: {text}");
    tokio::time::timeout(WAIT, async {
        loop {
            let event = events.recv().await.unwrap();
            if event.record.msg["params"]["update"]["content"]["text"] == shown.as_str() {
                break;
            }
        }
    })
    .await
    .unwrap();
    // It never said it steers; acpmux knows it does.
    assert!(session.steering.load(Ordering::SeqCst));
    (session, running)
}

fn steer(
    hub: &Arc<Hub>,
    session: &Arc<Session>,
    text: &str,
) -> tokio::task::JoinHandle<Result<Value, RpcError>> {
    let (hub, session, text) = (hub.clone(), session.clone(), text.to_owned());
    tokio::spawn(async move {
        hub.prompt(&session, vec![json!({"type": "text", "text": text})], "test", true).await
    })
}

/// The seq of the agent's out-going `session/prompt` whose words hold `text`, once written.
fn written(hub: &Hub, session: &Session, text: &str) -> Option<u64> {
    hub.events(&session.id, 0, 100_000).unwrap().iter().find_map(|r| {
        (r.dir == "out"
            && r.kind == "session/prompt"
            && r.msg["params"]["prompt"].to_string().contains(text))
        .then_some(r.seq)
    })
}

async fn until_written(hub: &Hub, session: &Session, text: &str) -> u64 {
    tokio::time::timeout(WAIT, async {
        loop {
            if let Some(seq) = written(hub, session, text) {
                return seq;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap()
}

/// Steers "also this" into a running turn, checks the turn runs on, then ends it with a steer
/// "finish": every prompt of the turn answers `end_turn`, in one turn.
async fn steer_runs_on(kind: &str, name: &str) {
    let hub = hub_of(kind, name);
    let (session, running) = running_turn(&hub, "original").await;
    let turn = session.turn().unwrap().turn_id;
    // Send now: the steer is written into the running turn, never queued behind it.
    let first = steer(&hub, &session, "also this");
    until_written(&hub, &session, "also this").await;
    // An agent that hands over answered "original" for it at once: the turn did not end there.
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(!running.is_finished(), "{kind}: an answer the steer took over ended the turn");
    assert!(!first.is_finished(), "{kind}: a steer answered for a later one ended the turn");
    assert_eq!(session.turn().map(|t| t.turn_id), Some(turn));
    assert!(session.queue().is_empty(), "{kind}: the steer queued instead of going in");
    let last = tokio::time::timeout(WAIT, steer(&hub, &session, "finish")).await.unwrap();
    let last = last.unwrap().unwrap();
    assert_eq!(last["stopReason"], "end_turn", "{kind}");
    for prompt in [running, first] {
        let answer = tokio::time::timeout(WAIT, prompt).await.unwrap().unwrap().unwrap();
        assert_eq!(answer["stopReason"], "end_turn", "{kind}: {answer}");
    }
    assert!(session.turn().is_none());
    let records = hub.events(&session.id, 0, 100_000).unwrap();
    let starts = records.iter().filter(|r| r.kind == "turn_started").count();
    assert_eq!(starts, 1, "{kind}: a steer ran as a turn of its own");
    assert!(style(&session).is_none_or(|s| !s.pending()));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_takes_a_steer_into_its_running_turn() {
    steer_runs_on("antigravity", ANTIGRAVITY_AGENT).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_steer_preserves_a_running_tool_call() {
    let hub = hub_of("antigravity", ANTIGRAVITY_AGENT);
    let (session, running) = running_turn(&hub, "tool:1500").await;
    let turn_id = session.turn().unwrap().turn_id;
    tokio::time::timeout(WAIT, async {
        while !session.turn().is_some_and(|t| t.doing.tool_in_flight()) {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let steered = steer(&hub, &session, "also this");
    let steer_seq = until_written(&hub, &session, "also this").await;
    let (end_seq, status) = tokio::time::timeout(WAIT, async {
        loop {
            let records = hub.events(&session.id, 0, 100_000).unwrap();
            if let Some(end) = records.iter().find(|r| {
                r.msg["params"]["update"]["sessionUpdate"] == "tool_call_update"
            }) {
                break (end.seq, end.msg["params"]["update"]["status"].clone());
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert!(steer_seq < end_seq, "steer must be handed over during the running tool");
    assert_eq!(status, "completed");
    assert_eq!(session.turn().map(|t| t.turn_id), Some(turn_id));
    assert!(!running.is_finished());
    assert!(!steered.is_finished());

    let finish = steer(&hub, &session, "finish");
    for prompt in [running, steered, finish] {
        let answer = tokio::time::timeout(WAIT, prompt).await.unwrap().unwrap().unwrap();
        assert_eq!(answer["stopReason"], "end_turn");
    }
    assert!(session.turn().is_none());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn stop_ends_a_turn_a_steer_took_over() {
    for (kind, name) in [("antigravity", ANTIGRAVITY_AGENT)] {
        let hub = hub_of(kind, name);
        let (session, running) = running_turn(&hub, "original").await;
        let steered = steer(&hub, &session, "keep going");
        until_written(&hub, &session, "keep going").await;
        tokio::time::sleep(Duration::from_millis(300)).await;
        assert!(!running.is_finished(), "{kind}");
        let stopped = std::time::Instant::now();
        hub.cancel(&session).await.unwrap();
        let answer = tokio::time::timeout(WAIT, running).await.unwrap().unwrap().unwrap();
        let took = stopped.elapsed();
        let log: Vec<String> = hub
            .events(&session.id, 0, 100_000)
            .unwrap()
            .iter()
            .map(|r| {
                format!(
                    "{} {} {}",
                    r.dir,
                    r.kind,
                    r.msg.to_string().chars().take(160).collect::<String>()
                )
            })
            .collect();
        // Stop ends it at once, never through acpmux's forced end (`cancel.rs` `CANCEL_GRACE`).
        assert!(took < Duration::from_secs(5), "{kind}: Stop took {took:?}\n{}", log.join("\n"));
        assert_eq!(answer["stopReason"], "cancelled", "{kind}: {answer}");
        assert!(answer.pointer("/_meta/acpmux/cancelForced").is_none(), "{kind}: {answer}");
        let _ = tokio::time::timeout(WAIT, steered).await.unwrap().unwrap();
        assert!(session.turn().is_none(), "{kind}");
        assert!(style(&session).is_none_or(|s| !s.pending()), "{kind}");
    }
}
