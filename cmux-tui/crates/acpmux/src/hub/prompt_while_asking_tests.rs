#![cfg(acpmux_tests_hub)]
//! A prompt that comes while the agent waits on an answer (`prompt_while_asking.rs`): the
//! person's words answer a pending question; any other new turn waits until the ask is answered,
//! instead of writing a prompt the agent refuses (Leo, 2026-12-13: "this is really annoying in
//! antigravity to hae an error").

use super::*;
use std::time::Duration;

const WAIT: Duration = Duration::from_secs(20);

async fn chat() -> (Arc<Hub>, Arc<Session>) {
    use crate::config::{Config, StoreMode};
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let cfg = json!({"harnesses": {"fake": {
        "argv": ["python3", fake],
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

/// A pending ask on `session` with `request`, as an agent's left open past its turn.
fn pending(
    session: &Session,
    mut request: Value,
) -> (String, tokio::sync::oneshot::Receiver<Value>) {
    super::questions::normalize(&mut request, super::questions::PreviewFormat::Monospace);
    let (reply, rx) = tokio::sync::oneshot::channel();
    let id = uuid::Uuid::now_v7().to_string();
    let entry = PendingPermission {
        request,
        reply,
        decision_nonce: super::person::new_nonce(),
        ancestor_may_answer: false,
        prev_status: SessionStatus::Waiting,
        agent_request: None,
        agent_host_incarnation: None,
    };
    session.permissions.lock().unwrap().pending.insert(id.clone(), entry);
    (id, rx)
}

fn send(
    hub: &Arc<Hub>,
    s: &Arc<Session>,
    text: &str,
    person: bool,
) -> tokio::task::JoinHandle<Result<Value, RpcError>> {
    let opts = PromptOptions { human_authenticated: person, ..PromptOptions::default() };
    let blocks = vec![json!({"type": "text", "text": text})];
    let (hub, s) = (hub.clone(), s.clone());
    tokio::spawn(async move { hub.prompt_with(&s, blocks, "test", false, opts).await })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_new_turn_waits_for_a_pending_permission_then_runs_without_error() {
    let (hub, s) = chat().await;
    let ask = json!({
        "toolCall": {"toolCallId": "t1", "title": "rm -rf build", "kind": "execute", "status": "pending"},
        "options": [
            {"optionId": "yes", "name": "Allow", "kind": "allow_once"},
            {"optionId": "no", "name": "Reject", "kind": "reject_once"},
        ],
    });
    let (id, rx) = pending(&s, ask);
    let prompt = send(&hub, &s, "hello", false);
    tokio::time::sleep(Duration::from_millis(800)).await;
    assert!(!prompt.is_finished(), "the prompt waits while the permission is pending");
    hub.respond_permission(
        &s,
        &id,
        Some("yes".into()),
        None,
        None,
        super::person::Answerer { person: true, ..Default::default() },
        Control::Local,
    )
    .await
    .unwrap();
    assert!(rx.await.is_ok());
    let answer = tokio::time::timeout(WAIT, prompt).await.unwrap().unwrap().unwrap();
    assert_eq!(answer["stopReason"], "end_turn", "{answer}");
    let records = hub.events(&s.id, 0, 100_000).unwrap();
    assert!(
        !records.iter().any(|r| r.kind == "turn_result" && r.msg["status"] == "error"),
        "no turn error"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_persons_prompt_answers_a_pending_question() {
    let (hub, s) = chat().await;
    let question = json!({
        "toolCall": {"toolCallId": "t1", "kind": "execute", "status": "pending",
                     "rawInput": {"command": "deploy",
                                  "questions": [{"question": "ok?", "options": [{"label": "yes"}, {"label": "no"}]}]}},
        "options": [
            {"optionId": "go", "name": "Go", "kind": "allow_once"},
            {"optionId": "stop", "name": "Stop", "kind": "reject_once"},
        ],
    });
    let (_id, rx) = pending(&s, question);
    let answer =
        tokio::time::timeout(WAIT, send(&hub, &s, "Yes", true)).await.unwrap().unwrap().unwrap();
    assert_eq!(answer["_meta"]["acpmux"]["state"], "answered", "{answer}");
    let outcome = tokio::time::timeout(WAIT, rx).await.unwrap().unwrap();
    assert!(outcome.to_string().contains("\"yes\""), "{outcome}");
    assert!(outcome.to_string().contains("go"), "{outcome}");
    assert!(!s.has_pending_permissions());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_persons_new_prompt_is_not_an_async_answer() -> Result<(), Box<dyn std::error::Error>> {
    let (hub, s) = chat().await;
    let ask = json!({
        "toolCall": {"toolCallId": "season", "kind": "other", "status": "pending",
            "rawInput": {"questions": [{"id": "q0", "question": "Which season?", "isOther": true,
                                        "options": [{"label": "Summer"}]}]},
            "_meta": {"codexAppServer": {"question": true, "delivery": "async", "itemId": "season"}}},
        "options": [
            {"optionId": "answer", "name": "Answer", "kind": "allow_once"},
            {"optionId": "skip", "name": "Skip", "kind": "reject_once"},
        ],
    });
    let (_id, mut rx) = pending(&s, ask);
    let result = tokio::time::timeout(WAIT, send(&hub, &s, "Run the tests", true)).await???;
    assert_eq!(result["stopReason"], "end_turn", "{result}");
    assert_ne!(result["_meta"]["acpmux"]["state"], "answered", "{result}");
    assert!(s.has_pending_permissions());
    assert!(matches!(rx.try_recv(), Err(tokio::sync::oneshot::error::TryRecvError::Empty)));
    Ok(())
}

/// Codex's async question (cmux-codex-acp `async_questions.rs`): the agent never waits on it, so a
/// new turn's prompt is not held behind it (cmux#86578). Two questions, so the person's words do
/// not answer it; the agent expires it when the turn starts.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_new_turn_is_not_held_behind_an_async_question() -> Result<(), Box<dyn std::error::Error>>
{
    let (hub, s) = chat().await;
    let ask = json!({
        "toolCall": {"toolCallId": "call_season", "kind": "other", "status": "pending",
                     "title": "Questions: Which season? / Why?",
                     "rawInput": {"questions": [
                         {"id": "q0", "question": "Which season?", "isOther": true, "options": [{"label": "Summer"}]},
                         {"id": "q1", "question": "Why?", "isOther": true, "options": null}]},
                     "_meta": {"codexAppServer": {"question": true, "delivery": "async", "itemId": "call_season"}}},
        "options": [
            {"optionId": "answer", "name": "Answer", "kind": "allow_once"},
            {"optionId": "skip", "name": "Skip", "kind": "reject_once"},
        ],
    });
    let (_id, _rx) = pending(&s, ask);
    assert!(s.has_pending_permissions() && !s.has_blocking_permissions());
    let answer = tokio::time::timeout(WAIT, send(&hub, &s, "hi", false)).await???;
    assert_eq!(answer["stopReason"], "end_turn", "{answer}");
    Ok(())
}
