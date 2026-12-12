//! A question one session sends another without waiting for the reply (`acpmux send --no-wait
//! --class question`), to a session it did not start. From W5-S (2026-11-08) acpmux sent the
//! answering turn's text back to the asker, so the notice told the receiver to end its turn with
//! its answer, and that answer drew in the receiver's chat as if said to the person reading it.
//! Leo, 2026-12-09: "idk why you're sending this in the thing to me tho instead of just purely as
//! the acpmux send".
//!
//! - The notice tells the receiver to answer with `inbox_reply` or the send tool and to end its
//!   turn silently; it never says acpmux sends this turn's reply.
//! - No turn's text goes back to an asker that did not wait for it.
//! - A sender that waits on its send still reads the reply there, and its notice says so.

#![cfg(unix)]

// This process runs stand-in agents (the fake agents under tests/).

use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::Message;
use acpmux::server::{Origin, serve_connection_with};
use serde_json::{Value, json};
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
const WAIT: Duration = Duration::from_secs(20);

fn hub() -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {
            "fake": {"argv": ["python3", FAKE]},
        },
        "defaultHarness": "fake",
        "permissionPolicy": "approve-all",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    // The inbox (the default): another session's message goes in as a notice.
    cfg.agent_inbox = Some(true);
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

struct Client(mpsc::Sender<String>, mpsc::Receiver<String>, i64);

impl Client {
    fn new(hub: &Arc<Hub>) -> Self {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_with(hub.clone(), in_rx, out_tx, Origin::Local));
        Client(in_tx, out_rx, 0)
    }

    /// The connection an agent's tools open from inside session `id`.
    async fn as_session(hub: &Arc<Hub>, id: &str) -> Self {
        let mut c = Self::new(hub);
        let token = acpmux::hub::person::caller_token(id);
        c.ok(
            "initialize",
            json!({"protocolVersion": 1,
                   "_meta": {"acpmux": {"callerSession": {"sessionId": id, "token": token}}}}),
        )
        .await;
        c
    }

    async fn send(&mut self, m: &str, params: Value) {
        self.2 += 1;
        self.0.send(Message::request(self.2, m, params).to_line()).await.unwrap();
    }

    async fn ok(&mut self, m: &str, params: Value) -> Value {
        self.2 += 1;
        let id = self.2;
        self.0.send(Message::request(id, m, params).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(WAIT, self.1.recv()).await.expect("no answer").unwrap();
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                assert!(v.get("error").is_none(), "{m}: {v}");
                return v["result"].clone();
            }
        }
    }

    async fn new_session(&mut self, name: &str) -> String {
        self.new_session_on(name, "fake").await
    }

    /// A session named `name` on `harness`.
    async fn new_session_on(&mut self, name: &str, harness: &str) -> String {
        let r = self
            .ok(
                "session/new",
                json!({"cwd": std::env::temp_dir(), "mcpServers": [],
                       "_meta": {"acpmux": {"name": name, "harness": harness}}}),
            )
            .await;
        r["sessionId"].as_str().unwrap().to_owned()
    }

    async fn events(&mut self, id: &str) -> Vec<Value> {
        let page = self.ok("_acpmux/events", json!({"sessionId": id, "limit": 5000})).await;
        page["events"].as_array().cloned().unwrap_or_default()
    }

    /// The prompts session `id`'s agent was sent, as text.
    async fn agent_prompts(&mut self, id: &str) -> Vec<String> {
        self.events(id)
            .await
            .iter()
            .filter(|e| e["dir"] == "out" && e["kind"] == "session/prompt")
            .map(|e| e["msg"]["params"]["prompt"].to_string())
            .collect()
    }

    /// What session `id` took from other sessions, queued or run, as text: its `lane_report`
    /// records, the agent-message turns that carry one (`digest.rs`), and its agent's prompts
    /// (with the inbox on, a report goes in as an inbox notice).
    async fn reports(&mut self, id: &str) -> Vec<String> {
        let events = self.events(id).await;
        let taken = events
            .iter()
            .filter(|e| e["kind"] == "user_message" || e["kind"] == "queued")
            .filter(|e| {
                let kind = &e["msg"]["_meta"]["provenance"]["kind"];
                *kind == "lane_report" || *kind == "agent_digest"
            })
            .map(|e| e["msg"].to_string());
        let prompts = events
            .iter()
            .filter(|e| e["dir"] == "out" && e["kind"] == "session/prompt")
            .map(|e| e["msg"]["params"]["prompt"].to_string());
        taken.chain(prompts).collect()
    }
}

/// `from`'s message to `to` as its agent's `acpmux send --no-wait --class question` makes it.
fn question(to: &str, text: &str) -> Value {
    json!({"sessionId": to, "prompt": [{"type": "text", "text": text}],
           "_meta": {"acpmux": {"class": "question"}}})
}

/// Waits until `check` finds something, checking every 50 ms; None after [`WAIT`].
async fn within<T>(mut check: impl AsyncFnMut() -> Option<T>) -> Option<T> {
    let deadline = Instant::now() + WAIT;
    loop {
        if let Some(found) = check().await {
            return Some(found);
        }
        if Instant::now() >= deadline {
            return None;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// Waits until `check` finds something, checking every 50 ms.
async fn until<T>(what: &str, check: impl AsyncFnMut() -> Option<T>) -> T {
    within(check).await.unwrap_or_else(|| panic!("{what} within {WAIT:?}"))
}

#[tokio::test]
async fn a_no_wait_question_is_answered_with_the_send_tool_not_the_turns_text() {
    let hub = hub();
    let mut person = Client::new(&hub);
    let alpha = person.new_session("ask-alpha").await;
    let beta = person.new_session("ask-beta").await;
    // beta ran a turn of its own: alpha's message goes to its inbox, not as its first work.
    let hi = json!({"sessionId": beta, "prompt": [{"type": "text", "text": "hi"}]});
    person.ok("session/prompt", hi).await;
    let mut alpha_cli = Client::as_session(&hub, &alpha).await;
    alpha_cli.send("session/prompt", question(&beta, "QUESTION-ONE What is 9*9?")).await;

    let prompts = until("beta's agent got the question", async || {
        let p = person.agent_prompts(&beta).await;
        p.iter().any(|t| t.contains("QUESTION-ONE")).then_some(p)
    })
    .await;
    let notice = prompts.iter().find(|t| t.contains("QUESTION-ONE")).unwrap();
    assert!(!notice.contains("waiting for it"), "nobody waits for a --no-wait send: {notice}");
    assert!(
        !notice.contains("End your turn with your answer")
            && !notice.contains("sends this turn's reply"),
        "the notice never asks for the answer as the turn's text: {notice}"
    );
    assert!(notice.contains("the send tool (to: \\\"ask-alpha\\\")"), "{notice}");
    assert!(notice.contains("end your turn silently"), "{notice}");

    // beta's turn ends; its text goes to no one but beta's own chat.
    let b = hub.resolve(&beta).unwrap();
    until("beta's chat is idle", async || b.turn().is_none().then_some(())).await;
    let a = hub.resolve(&alpha).unwrap();
    until("alpha's chat is idle", async || a.turn().is_none().then_some(())).await;
    let back = person.reports(&alpha).await;
    let back: Vec<_> = back.iter().filter(|r| r.contains("QUESTION-ONE")).collect();
    assert!(back.is_empty(), "beta's turn text went back to alpha: {back:?}");
}

/// A question whose caller waits for the reply (`send --wait`) gets it on its call, its notice
/// says "waiting for it", and no report of it comes to the asker's chat.
#[tokio::test]
async fn a_waited_question_gets_its_reply_on_the_call_and_no_report() {
    let hub = hub();
    let mut person = Client::new(&hub);
    let alpha = person.new_session("ask-waits").await;
    let beta = person.new_session("ask-answers-the-call").await;
    let hi = json!({"sessionId": beta, "prompt": [{"type": "text", "text": "hi"}]});
    person.ok("session/prompt", hi).await;
    let mut alpha_cli = Client::as_session(&hub, &alpha).await;
    let mut waited = question(&beta, "WAITED-Q What is 4*4?");
    waited["_meta"]["acpmux"]["readsReply"] = json!(true);
    alpha_cli.ok("session/prompt", waited).await;
    let prompts = person.agent_prompts(&beta).await;
    let notice = prompts.iter().find(|t| t.contains("WAITED-Q")).expect("beta got the question");
    assert!(notice.contains("waiting for it"), "its caller waits: {notice}");
    let reports = person.reports(&alpha).await;
    let again: Vec<_> = reports.iter().filter(|r| r.contains("WAITED-Q")).collect();
    assert!(again.is_empty(), "the waited reply came back as a report too: {again:?}");
}
