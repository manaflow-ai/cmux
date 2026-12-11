//! End-to-end tests through the real protocol handler with a fake agent.

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/). `ACPMUX_UPDATE_FIXTURES=1`
// rewrites the pane fixtures the tests check (`adopt.rs`); `LS_LATENCY_SESSIONS` and
// `LS_LATENCY_RUNS` size the ignored `ls_latency` bench (`usage_stats.rs`); `ACPMUX_LIVE_BENCH_*`
// size the live move bench (`transfer_live.rs`).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in().keep(&[
    "ACPMUX_UPDATE_FIXTURES",
    "LS_LATENCY_SESSIONS",
    "LS_LATENCY_RUNS",
    "ACPMUX_LIVE_BENCH_PROMPTS",
    "ACPMUX_LIVE_BENCH_RATE",
]);

use acpmux::config::{Config, HarnessProfile, PermissionPolicy, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::{Message, method};
use acpmux::server::serve_connection;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

#[cfg(unix)]
#[path = "hub_integration/idle_census.rs"]
mod idle_census;

#[path = "hub_integration/acp_schema.rs"]
mod acp_schema;
#[path = "hub_integration/agent_digest.rs"]
mod agent_digest;
#[path = "hub_integration/agent_inbox.rs"]
mod agent_inbox;
#[path = "hub_integration/agent_pairs.rs"]
mod agent_pairs;
#[path = "hub_integration/auto_resume.rs"]
mod auto_resume;
#[path = "hub_integration/away_recap.rs"]
mod away_recap;
#[path = "hub_integration/carried_turns.rs"]
mod carried_turns;
#[cfg(unix)]
#[path = "hub_integration/codex_full_access_pending.rs"]
mod codex_full_access_pending;
#[path = "hub_integration/cursor_requests.rs"]
mod cursor_requests;
#[path = "hub_integration/drafts.rs"]
mod drafts;
#[path = "hub_integration/elicitation_requests.rs"]
mod elicitation_requests;
#[path = "hub_integration/full_access_guards.rs"]
mod full_access_guards;
#[path = "hub_integration/held_queue.rs"]
mod held_queue;
#[path = "hub_integration/held_rows.rs"]
mod held_rows;
#[path = "hub_integration/inbox_digest.rs"]
mod inbox_digest;
#[path = "hub_integration/key_auth.rs"]
mod key_auth;
#[path = "hub_integration/lanes.rs"]
mod lanes;
#[path = "hub_integration/log_retention.rs"]
mod log_retention;
#[path = "hub_integration/mcp_connect.rs"]
mod mcp_connect;
#[path = "hub_integration/outbox_folder_missing.rs"]
mod outbox_folder_missing;
#[cfg(unix)]
#[path = "hub_integration/paused_fs.rs"]
mod paused_fs;
#[path = "hub_integration/permission_display.rs"]
mod permission_display;
#[path = "hub_integration/permission_groups.rs"]
mod permission_groups;
#[path = "hub_integration/person_hold.rs"]
mod person_hold;
#[path = "hub_integration/presence.rs"]
mod presence;
#[path = "hub_integration/prompt_approval.rs"]
mod prompt_approval;
#[path = "hub_integration/prompt_attribution.rs"]
mod prompt_attribution;
#[path = "hub_integration/prompt_class.rs"]
mod prompt_class;
#[path = "hub_integration/prompt_context.rs"]
mod prompt_context;
#[cfg(unix)]
#[path = "hub_integration/prompt_delivery.rs"]
mod prompt_delivery;
#[path = "hub_integration/prompt_ledger.rs"]
mod prompt_ledger;
#[path = "hub_integration/prompt_provenance.rs"]
mod prompt_provenance;
#[path = "hub_integration/prompt_provenance_app_pane.rs"]
mod prompt_provenance_app_pane;
#[path = "hub_integration/prompt_supersede.rs"]
mod prompt_supersede;
#[path = "hub_integration/prompt_withdraw.rs"]
mod prompt_withdraw;
#[path = "hub_integration/protected_resume.rs"]
mod protected_resume;
#[path = "hub_integration/protocol_serve.rs"]
mod protocol_serve;
#[path = "hub_integration/purged_stays_purged.rs"]
mod purged_stays_purged;
#[path = "hub_integration/questions.rs"]
mod questions;
#[path = "hub_integration/queue_admission.rs"]
mod queue_admission;
#[path = "hub_integration/restart.rs"]
mod restart;
#[cfg(unix)]
#[path = "hub_integration/resume_here_ask.rs"]
mod resume_here_ask;
#[path = "hub_integration/run_parent.rs"]
mod run_parent;
#[path = "hub_integration/secrets.rs"]
mod secrets;
#[path = "hub_integration/seen.rs"]
mod seen;
#[path = "hub_integration/send_burst.rs"]
mod send_burst;
#[path = "hub_integration/session_offers.rs"]
mod session_offers;
#[path = "hub_integration/silent_turn.rs"]
mod silent_turn;
#[path = "hub_integration/stalled_turn.rs"]
mod stalled_turn;
#[path = "hub_integration/status_indicator.rs"]
mod status_indicator;
#[path = "hub_integration/steer_now.rs"]
mod steer_now;
#[path = "hub_integration/steer_only.rs"]
mod steer_only;
#[path = "hub_integration/stop.rs"]
mod stop;
#[path = "hub_integration/stop_steer_requeue.rs"]
mod stop_steer_requeue;
#[path = "hub_integration/stuck_liveness.rs"]
mod stuck_liveness;
#[path = "hub_integration/subagent_retry.rs"]
mod subagent_retry;
#[path = "hub_integration/successor_harness.rs"]
mod successor_harness;
#[path = "hub_integration/surfaces.rs"]
mod surfaces;
#[path = "hub_integration/tags_rules.rs"]
mod tags_rules;
#[path = "hub_integration/tasks.rs"]
mod tasks;
#[path = "hub_integration/xai_requests.rs"]
mod xai_requests;

#[path = "hub_integration/fork_own_process.rs"]
mod fork_own_process;
#[path = "hub_integration/turn_attestation.rs"]
mod turn_attestation;
#[path = "hub_integration/turn_cost.rs"]
mod turn_cost;

struct TestClient {
    tx: mpsc::Sender<String>,
    rx: mpsc::Receiver<String>,
    next: i64,
}

impl TestClient {
    async fn request(&mut self, m: &str, params: Value) -> Result<Value, String> {
        self.next += 1;
        let id = self.next;
        self.tx.send(Message::request(id, m, params).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(20), self.rx.recv())
                .await
                .expect("timeout waiting for response")
                .expect("connection closed");
            if let Message::Response { id: rid, result, error } = Message::parse(&line).unwrap()
                && rid == id
            {
                return match error {
                    Some(e) => Err(e.message),
                    None => Ok(result.unwrap_or(Value::Null)),
                };
            }
        }
    }

    /// Wait for a notification whose method matches, returning its params.
    async fn wait_for(&mut self, m: &str, pred: impl Fn(&Value) -> bool) -> Value {
        loop {
            let line = tokio::time::timeout(Duration::from_secs(20), self.rx.recv())
                .await
                .expect("timeout waiting for notification")
                .expect("connection closed");
            if let Message::Notification { method: got, params } = Message::parse(&line).unwrap() {
                let p = params.unwrap_or(Value::Null);
                if got == m && pred(&p) {
                    return p;
                }
            }
        }
    }
}

/// `text` as another chat reads it when session `sender` sent it: the daemon writes its Sent-by
/// line under it (`sent_by.rs`), and the receiver keeps it.
pub(crate) fn signed(hub: &Hub, sender: &str, text: &str) -> String {
    let who = acpmux::sent_by::of_session(hub, sender).expect("the sender's session");
    format!("{text}\n\n{}", acpmux::sent_by::line(&who))
}

async fn setup(policy: PermissionPolicy) -> (Arc<Hub>, TestClient) {
    setup_env(policy, BTreeMap::new()).await
}

/// `setup` with the fake agent's env (FAKE_* switches).
async fn setup_env(
    policy: PermissionPolicy,
    env: BTreeMap<String, String>,
) -> (Arc<Hub>, TestClient) {
    setup_defaults_env(policy, env, BTreeMap::new()).await
}

/// `setup_env` with the fake family's `defaults.env` too.
async fn setup_defaults_env(
    policy: PermissionPolicy,
    env: BTreeMap<String, String>,
    defaults_env: BTreeMap<String, String>,
) -> (Arc<Hub>, TestClient) {
    setup_inbox(policy, env, defaults_env, true).await
}

/// `setup_env` with the fake harness in OpenCode's family.
async fn setup_opencode(env: BTreeMap<String, String>) -> (Arc<Hub>, TestClient) {
    setup_family(PermissionPolicy::ApproveAll, env, BTreeMap::new(), true, Some("opencode")).await
}

/// `setup` with `agentInbox` off: another agent's plain send queues or steers as before the
/// inbox (`hub/inbox.rs`), for the tests of that path (still every non-plain agent message's).
async fn setup_queue(policy: PermissionPolicy) -> (Arc<Hub>, TestClient) {
    setup_inbox(policy, BTreeMap::new(), BTreeMap::new(), false).await
}

async fn setup_inbox(
    policy: PermissionPolicy,
    env: BTreeMap<String, String>,
    defaults_env: BTreeMap<String, String>,
    inbox: bool,
) -> (Arc<Hub>, TestClient) {
    setup_family(policy, env, defaults_env, inbox, None).await
}

/// `setup_inbox` with the fake harness's profile in `family`.
async fn setup_family(
    policy: PermissionPolicy,
    env: BTreeMap<String, String>,
    defaults_env: BTreeMap<String, String>,
    inbox: bool,
    family: Option<&str>,
) -> (Arc<Hub>, TestClient) {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut agents = BTreeMap::new();
    agents.insert(
        "fake".to_owned(),
        HarnessProfile {
            kind: Default::default(),
            argv: vec!["python3".into(), fake.into()],
            env,
            description: None,
            fallback: None,
            family: family.map(str::to_owned),
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
    let mut cfg =
        Config { harnesses: agents, default_harness: Some("fake".into()), ..Default::default() };
    cfg.store.mode = StoreMode::Memory;
    cfg.permission_policy = policy;
    cfg.agent_inbox = Some(inbox);
    if !defaults_env.is_empty() {
        let defaults = acpmux::config::SessionDefaults { env: defaults_env, ..Default::default() };
        cfg.defaults.insert("fake".into(), defaults);
    }
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    // These clients stand for the person at the app (`hub/person.rs`).
    hold_person_key(&hub);
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(hub.clone(), in_rx, out_tx));
    let mut client = TestClient { tx: in_tx, rx: out_rx, next: 0 };
    client.become_person().await;
    (hub, client)
}

/// The person key the in-process daemon of these tests holds.
const PERSON_KEY: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

/// `hub` holds [`PERSON_KEY`], as a daemon the app started does.
fn hold_person_key(hub: &Hub) {
    // A second call on one hub is refused: the hub already has the key.
    let _ = hub.person.install_spawn_key(PERSON_KEY);
    assert!(hub.person.matches(PERSON_KEY));
}

impl TestClient {
    /// The app's handshake: `initialize`, then the proof of [`PERSON_KEY`]
    /// for this connection's challenge (`hub/person.rs`).
    async fn become_person(&mut self) {
        let init = self
            .request(
                method::INITIALIZE,
                json!({"protocolVersion": 1, "clientInfo": {"name": "test"}}),
            )
            .await
            .unwrap();
        let challenge = &init["_meta"]["acpmux"]["personChallenge"];
        let proof = acpmux::hub::person::person_proof(
            PERSON_KEY,
            acpmux::hub::person::TRANSPORT_UNIX,
            challenge["nonce"].as_str().unwrap(),
            challenge["connection"].as_str().unwrap(),
        )
        .unwrap();
        let r = self.request("_acpmux/person_prove", json!({"proof": proof})).await.unwrap();
        assert_eq!(r["person"], json!(true), "{r}");
    }
}

fn cwd() -> String {
    std::env::temp_dir().to_string_lossy().into_owned()
}

#[tokio::test]
async fn prompt_streams_and_records() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "one"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    assert_eq!(s["modes"]["currentModeId"], "normal");
    let r = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "hi"}]}),
        )
        .await
        .unwrap();
    assert_eq!(r["stopReason"], "end_turn");
    let session = hub.resolve("one").unwrap();
    let events = hub.events(&session.id, 0, 1000).unwrap();
    let kinds: Vec<&str> = events.iter().map(|e| e.kind.as_str()).collect();
    assert!(kinds.contains(&"user_message"), "{kinds:?}");
    assert!(kinds.contains(&"agent_message_chunk"), "{kinds:?}");
    assert!(kinds.contains(&"turn_end"), "{kinds:?}");
    let summary = hub.session_summary(&session);
    assert_eq!(summary["status"], "ready");
    assert_eq!(summary["turnCount"], 1);
    assert_eq!(summary["preview"], "echo: hi");
}

#[tokio::test]
async fn permission_is_routed_to_clients_and_answered() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    // Fire the prompt without waiting for its response.
    c.next += 1;
    let prompt_id = c.next;
    c.tx.send(
        Message::request(
            prompt_id,
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "ask: rm -rf /"}]}),
        )
        .to_line(),
    )
    .await
    .unwrap();
    let pending = c.wait_for(method::MUX_PERMISSION_PENDING, |_| true).await;
    let pid = pending["permissionId"].as_str().unwrap().to_owned();
    assert_eq!(pending["request"]["toolCall"]["title"], "rm -rf /");
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["status"], "waiting");
    c.request(
        method::MUX_PERMISSION_RESPOND,
        json!({"sessionId": id, "permissionId": pid, "optionId": "yes"}),
    )
    .await
    .unwrap();
    let done = c.wait_for(method::MUX_EVENT, |p| p["kind"] == "turn_end").await;
    assert_eq!(done["msg"]["stopReason"], "end_turn");
    assert_eq!(hub.session_summary(&session)["preview"], "chose yes");
}

#[tokio::test]
async fn approve_all_policy_answers_without_a_client() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "ask: write"}]}),
    )
    .await
    .unwrap();
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], "chose yes");
    let kinds: Vec<String> =
        hub.events(&id, 0, 1000).unwrap().into_iter().map(|e| e.kind).collect();
    assert!(kinds.iter().any(|k| k == "permission_auto"), "{kinds:?}");
}

#[tokio::test]
async fn cancel_stops_a_turn() {
    let (_hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.next += 1;
    let prompt_id = c.next;
    c.tx.send(
        Message::request(
            prompt_id,
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "slow"}]}),
        )
        .to_line(),
    )
    .await
    .unwrap();
    c.wait_for(method::SESSION_UPDATE, |p| p["update"]["sessionUpdate"] == "agent_message_chunk")
        .await;
    c.tx.send(Message::notification(method::SESSION_CANCEL, json!({"sessionId": id})).to_line())
        .await
        .unwrap();
    let done = c.wait_for(method::MUX_EVENT, |p| p["kind"] == "turn_end").await;
    assert_eq!(done["msg"]["stopReason"], "cancelled");
}

#[tokio::test]
async fn fork_copies_history_and_gets_its_own_agent() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "root"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "first"}]}),
    )
    .await
    .unwrap();
    let f = c
        .request(
            method::SESSION_FORK,
            json!({"sessionId": id, "cwd": cwd(), "_meta": {"acpmux": {"name": "branch"}}}),
        )
        .await
        .unwrap();
    let fid = f["sessionId"].as_str().unwrap().to_owned();
    assert_ne!(fid, id);
    let forked = hub.resolve("branch").unwrap();
    let meta = forked.meta();
    assert_eq!(meta.parent_id.as_deref(), Some(id.as_str()));
    let kinds: Vec<String> =
        hub.events(&fid, 0, 1000).unwrap().into_iter().map(|e| e.kind).collect();
    assert!(kinds.iter().any(|k| k == "user_message"), "{kinds:?}");
    assert!(kinds.iter().any(|k| k == "forked"), "{kinds:?}");
    // The fork can take prompts on its own agent process.
    let r = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": fid, "prompt": [{"type": "text", "text": "second"}]}),
        )
        .await
        .unwrap();
    assert_eq!(r["stopReason"], "end_turn");
}

/// OpenCode answers `session/fork` only after replaying the whole forked conversation under the
/// NEW session's id, from the parent's process (fork-hammer, 2026-11-22, OpenCode 1.19.0). None
/// of it is the parent's: before, the parent's chat showed a second copy of its conversation,
/// as a background turn that never ended. The fork still gets its history, by its own load.
#[tokio::test]
async fn a_forks_replay_from_the_parents_agent_stays_out_of_the_parents_chat() {
    let env = BTreeMap::from([("FAKE_FORK_REPLAY".to_owned(), "1".to_owned())]);
    let (hub, mut c) = setup_env(PermissionPolicy::ApproveAll, env).await;
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "root"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "first"}]}),
    )
    .await
    .unwrap();
    let before = hub.events(&id, 0, 10_000).unwrap().len();
    let summary_before = hub.session_summary(&hub.resolve(&id).unwrap());
    let f = c
        .request(
            method::SESSION_FORK,
            json!({"sessionId": id, "cwd": cwd(), "_meta": {"acpmux": {"name": "branch"}}}),
        )
        .await
        .unwrap();
    let fid = f["sessionId"].as_str().unwrap().to_owned();
    // A barrier for the parent's inbound loop: a prompt after the fork is applied after it.
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "second"}]}),
    )
    .await
    .unwrap();
    let after = hub.events(&id, 0, 10_000).unwrap();
    let foreign: Vec<String> = after[before..]
        .iter()
        .filter(|e| e.msg.to_string().contains("FORK-REPLAY"))
        .map(|e| format!("{} {} {}", e.seq, e.dir, e.kind))
        .collect();
    assert!(foreign.is_empty(), "the fork's replay is in the parent's log: {foreign:?}");
    let background: Vec<Value> =
        after.iter().filter(|e| e.kind == "background_turn").map(|e| e.msg.clone()).collect();
    assert!(background.is_empty(), "the parent shows a background turn: {background:?}");
    let summary = hub.session_summary(&hub.resolve(&id).unwrap());
    assert!(
        !summary.to_string().contains("FORK-REPLAY"),
        "the parent's summary took the fork's words: {summary} (before {summary_before})"
    );
    // The fork has its history, by its own process's load.
    let fork_kinds: Vec<String> =
        hub.events(&fid, 0, 10_000).unwrap().into_iter().map(|e| e.kind).collect();
    assert!(fork_kinds.iter().any(|k| k == "user_message"), "{fork_kinds:?}");
    assert!(fork_kinds.iter().any(|k| k == "forked"), "{fork_kinds:?}");
    let r = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": fid, "prompt": [{"type": "text", "text": "third"}]}),
        )
        .await
        .unwrap();
    assert_eq!(r["stopReason"], "end_turn");
    hub.shutdown_all().await;
}

/// An agent that offers `session/fork` but fails it with a bare error (Claude's ACP
/// adapter on a chat with no turn): the reason names the harness, and that the chat has
/// no turn when it has none; no chat is made.
#[tokio::test]
async fn an_agents_bare_fork_error_names_the_harness() {
    let env = BTreeMap::from([("FAKE_FORK_ERROR".to_owned(), "1".to_owned())]);
    let (_hub, mut c) = setup_env(PermissionPolicy::ApproveAll, env).await;
    let mut chat = async |name: &str, turn: bool| {
        let s = c
            .request(
                method::SESSION_NEW,
                json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": name}}}),
            )
            .await
            .unwrap();
        let id = s["sessionId"].as_str().unwrap().to_owned();
        if turn {
            c.request(
                method::SESSION_PROMPT,
                json!({"sessionId": id, "prompt": [{"type": "text", "text": "first"}]}),
            )
            .await
            .unwrap();
        }
        c.request(method::SESSION_FORK, json!({"sessionId": id, "cwd": cwd()}))
            .await
            .expect_err("the agent fails the fork")
    };
    let err = chat("bare", true).await;
    assert!(
        err.contains("fake could not fork this chat") && err.contains("Internal error"),
        "{err}"
    );
    // A chat with no turn: the reason is that, whatever the agent said.
    let err = chat("empty", false).await;
    assert!(err.contains("fake could not fork this chat") && err.contains("no turn"), "{err}");
    let list = c.request(method::SESSION_LIST, json!({})).await.unwrap();
    assert_eq!(list["sessions"].as_array().map(Vec::len), Some(2), "no chat is made: {list}");
}

/// An agent that fails a fork while the chat's turn runs (OMP answers a bare "Internal
/// error"): the fork is never refused. It is made now from acpmux's copy of the chat, on a
/// new agent session that gets the chat's transcript with its first prompt, and it says so
/// in one line. The chat's turn goes on.
#[tokio::test]
async fn an_agent_that_fails_a_fork_while_the_chat_works_forks_from_the_chats_transcript() {
    let env = BTreeMap::from([("FAKE_FORK_ERROR".to_owned(), "1".to_owned())]);
    let (hub, mut c) = setup_env(PermissionPolicy::ApproveAll, env).await;
    hub.config.write().await.context_overrides.user = Some("GUIDANCE-ON-FORK".into());
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "busy"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "first ZEBRA-7"}]}),
    )
    .await
    .unwrap();
    c.send(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "until-cancel"}]}),
    )
    .await;
    c.wait_for(method::SESSION_UPDATE, |p| p["update"]["content"]["text"] == "running").await;
    let f = c
        .request(method::SESSION_FORK, json!({"sessionId": id, "cwd": cwd()}))
        .await
        .unwrap_or_else(|e| panic!("a working chat forks, whatever its agent says: {e}"));
    let fid = f["sessionId"].as_str().unwrap().to_owned();
    assert!(hub.resolve(&id).unwrap().meta().cmux_context_delivered);
    assert!(
        !hub.resolve(&fid).unwrap().meta().cmux_context_delivered,
        "fresh reconstruction must deliver the hidden guidance to its new harness"
    );
    let forked: Vec<Value> = hub
        .events(&fid, 0, 1000)
        .unwrap()
        .into_iter()
        .filter(|e| e.kind == "forked")
        .map(|e| e.msg)
        .collect();
    assert!(
        forked.iter().any(|m| m["note"].as_str().is_some_and(|n| n.contains("transcript"))),
        "the fork says how it was made: {forked:?}"
    );
    let results: Vec<Value> = hub
        .events(&fid, 0, 1000)
        .unwrap()
        .into_iter()
        .filter(|e| e.kind == "turn_result")
        .map(|e| e.msg)
        .collect();
    assert_eq!(
        results.last().map(|r| r["status"].clone()),
        Some(json!("cancelled")),
        "{results:?}"
    );
    assert_eq!(
        hub.resolve(&id).unwrap().meta().status,
        acpmux::store::SessionStatus::Running,
        "the chat's turn goes on"
    );
    let r = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": fid, "prompt": [{"type": "text", "text": "what word?"}]}),
        )
        .await
        .unwrap();
    assert_eq!(r["stopReason"], "end_turn", "{r}");
    assert!(hub.resolve(&fid).unwrap().meta().cmux_context_delivered);
    let reply: String = hub
        .events(&fid, 0, 1000)
        .unwrap()
        .iter()
        .filter(|e| e.kind == "agent_message_chunk")
        .filter_map(|e| e.msg.pointer("/params/update/content/text").and_then(Value::as_str))
        .collect();
    assert!(
        reply.contains("ZEBRA-7") && reply.contains("what word?"),
        "the fork's agent got the chat's transcript with its first prompt: {reply}"
    );
    c.send(method::SESSION_CANCEL, json!({"sessionId": id})).await;
    hub.shutdown_all().await;
}

/// A fork keeps the chat's model and effort. Codex answers `session/fork` with its
/// defaults; the fork matrix found a chat on gpt-5.6-luna forking into one on the
/// account's default model, which the account cannot run, so the fork's first
/// prompt failed.
#[tokio::test]
async fn a_fork_keeps_the_chats_model_and_effort_when_the_agent_answers_with_its_defaults() {
    let calls = std::env::temp_dir().join(format!("acpmux-fork-model-{}", uuid::Uuid::now_v7()));
    let env = BTreeMap::from([
        ("FAKE_PICKER".to_owned(), "1".to_owned()),
        ("FAKE_PICKER_MODES".to_owned(), "claude".to_owned()),
        ("FAKE_FORK_DEFAULTS".to_owned(), "1".to_owned()),
        ("FAKE_CALLS".to_owned(), calls.to_string_lossy().into_owned()),
    ]);
    let (hub, mut c) = setup_env(PermissionPolicy::ApproveAll, env).await;
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "picked"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(method::SESSION_SET_MODEL, json!({"sessionId": id, "modelId": "claude-haiku-5-5"}))
        .await
        .unwrap();
    c.request(
        method::SESSION_SET_CONFIG_OPTION,
        json!({"sessionId": id, "configId": "effort", "value": "low"}),
    )
    .await
    .unwrap();
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "first"}]}),
    )
    .await
    .unwrap();
    let f = c.request(method::SESSION_FORK, json!({"sessionId": id, "cwd": cwd()})).await.unwrap();
    let fid = f["sessionId"].as_str().unwrap().to_owned();
    let fork = hub.session_summary(&hub.resolve(&fid).unwrap());
    assert_eq!(fork["model"], "claude-haiku-5-5", "the fork runs the chat's model: {fork}");
    // The fork's own agent session was told the chat's model and effort.
    let agent_sid = hub.resolve(&fid).unwrap().meta().agent_session_id.unwrap();
    let sets: Vec<Value> = std::fs::read_to_string(&calls)
        .unwrap_or_default()
        .lines()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .filter(|c| c["params"]["sessionId"] == agent_sid.as_str())
        .collect();
    let set = |id: &str| {
        sets.iter().rev().find_map(|c| {
            (c["params"]["configId"] == id).then(|| c["params"]["value"].clone()).or_else(|| {
                (id == "model" && c["method"] == "session/set_model")
                    .then(|| c["params"]["modelId"].clone())
            })
        })
    };
    assert_eq!(set("model"), Some(json!("claude-haiku-5-5")), "{sets:?}");
    assert_eq!(set("effort"), Some(json!("low")), "{sets:?}");
    // The harness announces its default on set_model and acknowledges restored effort
    // only in the RPC response. The client must still see the restored level.
    let page = c
        .request(method::MUX_EVENTS, json!({"sessionId": fid, "kinds": ["config_option_update"]}))
        .await
        .unwrap();
    let efforts: Vec<_> = page["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|event| {
            event["msg"]["params"]["update"]["configOptions"]
                .as_array()?
                .iter()
                .find(|option| option["id"] == "effort")?["currentValue"]
                .as_str()
        })
        .collect();
    assert_eq!(
        efforts.last(),
        Some(&"low"),
        "the last client update must name the restored effort: {efforts:?}"
    );
    let _ = std::fs::remove_file(&calls);
}

/// A model picked through the `model` option is the one a fork runs, also when the harness
/// reports its model as ACP `models` too (Codex). The report kept the start model, the fork's
/// replay let it win, and a Codex chat on gpt-6-luna forked onto gpt-6.2-sol (Leo's ask
/// c-0e429cbe77: "we ought to really hammer it hard and just test tons of variations of it").
#[tokio::test]
async fn a_fork_keeps_a_model_picked_by_option_when_the_harness_reports_models_too() {
    let calls = std::env::temp_dir().join(format!("acpmux-fork-optmodel-{}", uuid::Uuid::now_v7()));
    let env = BTreeMap::from([
        ("FAKE_PICKER".to_owned(), "1".to_owned()),
        ("FAKE_PICKER_MODES".to_owned(), "claude".to_owned()),
        ("FAKE_FORK_DEFAULTS".to_owned(), "1".to_owned()),
        ("FAKE_MODELS".to_owned(), "default,claude-haiku-5-5".to_owned()),
        ("FAKE_CALLS".to_owned(), calls.to_string_lossy().into_owned()),
    ]);
    let (hub, mut c) = setup_env(PermissionPolicy::ApproveAll, env).await;
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "optmodel"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(
        method::SESSION_SET_CONFIG_OPTION,
        json!({"sessionId": id, "configId": "model", "value": "claude-haiku-5-5"}),
    )
    .await
    .unwrap();
    let chat = hub.resolve(&id).unwrap().meta();
    assert_eq!(
        chat.models.as_ref().and_then(|m| m["currentModelId"].as_str()),
        Some("claude-haiku-5-5"),
        "the chat's model report follows the option: {:?}",
        chat.models
    );
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "first"}]}),
    )
    .await
    .unwrap();
    let f = c.request(method::SESSION_FORK, json!({"sessionId": id, "cwd": cwd()})).await.unwrap();
    let fid = f["sessionId"].as_str().unwrap().to_owned();
    let agent_sid = hub.resolve(&fid).unwrap().meta().agent_session_id.unwrap();
    let last_model = std::fs::read_to_string(&calls)
        .unwrap_or_default()
        .lines()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .filter(|c| c["params"]["sessionId"] == agent_sid.as_str())
        .filter_map(|c| {
            if c["method"] == "session/set_model" {
                Some(c["params"]["modelId"].clone())
            } else {
                (c["params"]["configId"] == "model").then(|| c["params"]["value"].clone())
            }
        })
        .next_back();
    assert_eq!(
        last_model,
        Some(json!("claude-haiku-5-5")),
        "the fork's agent runs the chat's model"
    );
    let _ = std::fs::remove_file(&calls);
}

// An agent that does not offer `session/fork` (pi, Kimi, DeepSeek) forks from the chat's
// transcript, idle or working: `hub_integration/fork_context.rs` (#50089).

#[tokio::test]
async fn set_mode_and_config_and_list() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "cfg"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(method::SESSION_SET_MODE, json!({"sessionId": id, "modeId": "strict"}))
        .await
        .unwrap();
    c.request(method::SESSION_SET_MODEL, json!({"sessionId": id, "modelId": "m2"})).await.unwrap();
    let session = hub.resolve("cfg").unwrap();
    let summary = hub.session_summary(&session);
    assert_eq!(summary["currentModeId"], "strict");
    assert_eq!(summary["model"], "m2");
    let list = c.request(method::SESSION_LIST, json!({})).await.unwrap();
    assert_eq!(list["sessions"].as_array().unwrap().len(), 1);
    let renamed = c
        .request(method::MUX_RENAME, json!({"sessionId": id, "newName": "renamed"}))
        .await
        .unwrap();
    assert_eq!(renamed["name"], "renamed");
    assert!(
        c.request(method::MUX_RENAME, json!({"sessionId": id, "newName": "bad name"}))
            .await
            .is_err()
    );
}

#[tokio::test]
async fn kill_then_prompt_resumes_via_load() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "r"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "a"}]}),
    )
    .await
    .unwrap();
    let session = hub.resolve("r").unwrap();
    hub.detach_child(&session).await;
    assert_eq!(hub.session_summary(&session)["status"], "idle");
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "b"}]}),
    )
    .await
    .unwrap();
    let kinds: Vec<String> =
        hub.events(&id, 0, 1000).unwrap().into_iter().map(|e| e.kind).collect();
    assert!(kinds.iter().any(|k| k == "resumed"), "{kinds:?}");
    // The load's replay of the chat is kept out of the log (`unread_records.rs`): a resume
    // costs the log the same few bytes however long the chat.
    assert!(!kinds.iter().any(|k| k == "user_message_chunk.replay"), "{kinds:?}");
    assert_eq!(hub.session_summary(&session)["turnCount"], 2);
    // The saved mode and options were re-asserted on the respawned agent.
    let replayed = hub
        .events(&id, 0, 1000)
        .unwrap()
        .into_iter()
        .any(|e| e.kind == "config" && e.msg.get("replayed") == Some(&json!(true)));
    assert!(replayed, "{kinds:?}");
}

#[tokio::test]
async fn attach_replays_and_watch_broadcasts() {
    let (_hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "w"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "x"}]}),
    )
    .await
    .unwrap();
    let a = c.request(method::MUX_ATTACH, json!({"session": "w", "limit": 100})).await.unwrap();
    assert!(a["events"].as_array().unwrap().len() > 3);
    assert_eq!(a["session"]["name"], "w");
    c.request(method::MUX_WATCH, json!({})).await.unwrap();
    c.next += 1;
    let pid = c.next;
    c.tx.send(
        Message::request(
            pid,
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "y"}]}),
        )
        .to_line(),
    )
    .await
    .unwrap();
    let changed = c.wait_for(method::MUX_SESSION_CHANGED, |p| p["kind"] == "turn_end").await;
    assert_eq!(changed["session"]["turnCount"], 2);
}

// ------------------------------------------------------- orchestration

#[tokio::test]
async fn wait_resolves_on_permission_then_on_ready() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "w"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let seq0 = hub.session_summary(&hub.resolve(&id).unwrap())["stateSeq"].as_u64().unwrap();
    c.next += 1;
    let prompt_id = c.next;
    c.tx.send(
        Message::request(
            prompt_id,
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "ask: rm -rf /"}]}),
        )
        .to_line(),
    )
    .await
    .unwrap();
    // Wait for the permission with a seq gate so a stale state cannot satisfy it.
    let w = c.request(method::MUX_WAIT, json!({"sessions": ["w"], "until": ["permission"], "afterSeq": {id.clone(): seq0}, "timeoutMs": 10000})).await.unwrap();
    assert_eq!(w["timedOut"], false, "{w}");
    assert_eq!(w["resolved"][0]["pendingPermissions"], 1, "{w}");
    assert_eq!(w["resolved"][0]["matched"][0], "permission");
    // Not ready yet: a short wait for ready times out.
    let w2 = c
        .request(
            method::MUX_WAIT,
            json!({"sessions": [id.clone()], "until": ["ready"], "timeoutMs": 300}),
        )
        .await
        .unwrap();
    assert_eq!(w2["timedOut"], true, "{w2}");
    let pid = hub.resolve(&id).unwrap().pending_permissions()[0].0.clone();
    c.request(
        method::MUX_PERMISSION_RESPOND,
        json!({"sessionId": id, "permissionId": pid, "optionId": "yes"}),
    )
    .await
    .unwrap();
    let w3 = c
        .request(method::MUX_WAIT, json!({"sessions": [id.clone()], "timeoutMs": 10000}))
        .await
        .unwrap();
    assert_eq!(w3["timedOut"], false, "{w3}");
    assert_eq!(w3["resolved"][0]["status"], "ready");
    // No names: nothing in flight resolves at once with an empty list.
    let w4 = c.request(method::MUX_WAIT, json!({"timeoutMs": 500})).await.unwrap();
    assert_eq!(w4["sessions"].as_array().unwrap().len(), 0);
    // Bad state name is a usage error.
    assert!(
        c.request(method::MUX_WAIT, json!({"sessions": [id], "until": ["bogus"]})).await.is_err()
    );
}

/// `_acpmux/session_search` finds a session's prompts and the agent's replies by their words,
/// newest first, by name or id; a bad query and an unknown session are errors.
#[tokio::test]
async fn session_search_finds_prompts_and_replies_newest_first() {
    let (_hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "finder"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    for text in ["the broker quota", "a QUOTA for the broker again"] {
        c.request(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]}),
        )
        .await
        .unwrap();
    }
    let r = c
        .request(
            method::MUX_SESSION_SEARCH,
            json!({"sessionId": "finder", "query": "quota broker"}),
        )
        .await
        .unwrap();
    assert_eq!(r["sessionId"], json!(id), "{r}");
    let hits = r["hits"].as_array().unwrap();
    let got: Vec<(&str, &str)> = hits
        .iter()
        .map(|h| (h["role"].as_str().unwrap(), h["snippet"].as_str().unwrap()))
        .collect();
    assert_eq!(
        got,
        [
            ("assistant", "echo: a QUOTA for the broker again"),
            ("user", "a QUOTA for the broker again"),
            ("assistant", "echo: the broker quota"),
            ("user", "the broker quota"),
        ],
        "{r}"
    );
    assert!(hits[0]["seq"].as_u64() > hits[1]["seq"].as_u64(), "{r}");
    let r = c
        .request(
            method::MUX_SESSION_SEARCH,
            json!({"sessionId": id, "query": "broker", "role": "user", "limit": 1}),
        )
        .await
        .unwrap();
    assert_eq!(r["hits"][0]["snippet"], "a QUOTA for the broker again", "{r}");
    assert_eq!(r["hits"].as_array().unwrap().len(), 1, "{r}");
    let all = c
        .request(
            method::MUX_SESSION_SEARCH,
            json!({
                "allSessions": true, "query": "quota broker", "limit": 2
            }),
        )
        .await
        .unwrap();
    assert_eq!(all["incomplete"], json!([]));
    assert_eq!(all["hits"].as_array().unwrap().len(), 2);
    assert_eq!(all["hits"][0]["session"], "finder");
    assert_eq!(all["hits"][0]["sessionId"], id);
    assert!(all["hits"][0]["host"].as_str().is_some_and(|host| !host.is_empty()));
    assert!(all["hits"][0]["turnTime"].as_str().is_some_and(|time| time.ends_with('Z')));
    assert_eq!(all["hits"][0]["turnTime"], all["hits"][1]["turnTime"]);
    for params in
        [json!({"sessionId": id, "query": " "}), json!({"sessionId": "nobody", "query": "x"})]
    {
        assert!(c.request(method::MUX_SESSION_SEARCH, params).await.is_err());
    }
}

#[tokio::test]
async fn turn_markers_history_and_cursor() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "h"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "first prompt"}]}),
    )
    .await
    .unwrap();
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "ask: write"}]}),
    )
    .await
    .unwrap();
    let events = hub.events(&id, 0, 1000).unwrap();
    let kinds: Vec<&str> = events.iter().map(|e| e.kind.as_str()).collect();
    assert!(kinds.contains(&"turn_started"), "{kinds:?}");
    let results: Vec<&Value> =
        events.iter().filter(|e| e.kind == "turn_result").map(|e| &e.msg).collect();
    assert_eq!(results.len(), 2, "{kinds:?}");
    assert_eq!(results[0]["status"], "completed");
    assert_eq!(results[0]["stopReason"], "end_turn");
    let h = c.request(method::MUX_HISTORY, json!({"sessionId": id, "limit": 10})).await.unwrap();
    let turns = h["turns"].as_array().unwrap();
    assert_eq!(turns.len(), 2, "{h}");
    assert_eq!(turns[0]["prompt"], "first prompt");
    assert_eq!(turns[0]["status"], "completed");
    assert!(turns[0]["wallMs"].is_u64());
    assert_eq!(turns[1]["permissions"], 1);
    // A cursor beyond the log is an error, not a silent empty page.
    let err = c
        .request(method::MUX_EVENTS, json!({"sessionId": id, "afterSeq": 999_999}))
        .await
        .unwrap_err();
    assert!(err.contains("cursor_future"), "{err}");
    let last = hub.session_summary(&hub.resolve(&id).unwrap())["lastSeq"].as_u64().unwrap();
    let page = c
        .request(method::MUX_EVENTS, json!({"sessionId": id, "afterSeq": last - 1}))
        .await
        .unwrap();
    assert_eq!(page["events"].as_array().unwrap().len(), 1);
}

#[tokio::test]
async fn limit_error_stays_on_the_current_profile() {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut agents = BTreeMap::new();
    agents.insert(
        "fake".to_owned(),
        HarnessProfile {
            kind: Default::default(),
            argv: vec!["python3".into(), fake.into()],
            env: BTreeMap::new(),
            description: None,
            fallback: Some("fake-pool".into()),
            family: None,
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
    agents.insert(
        "fake-pool".to_owned(),
        HarnessProfile {
            kind: Default::default(),
            argv: vec!["python3".into(), fake.into()],
            env: BTreeMap::new(),
            description: None,
            fallback: None,
            family: None,
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
    let mut cfg =
        Config { harnesses: agents, default_harness: Some("fake".into()), ..Default::default() };
    cfg.store.mode = StoreMode::Memory;
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    hold_person_key(&hub);
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(hub.clone(), in_rx, out_tx));
    let mut c = TestClient { tx: in_tx, rx: out_rx, next: 0 };
    c.become_person().await;
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "fo"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "hello"}]}),
    )
    .await
    .unwrap();
    // A usage limit stays on the current account even when a fallback is configured.
    let r = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "limit: now"}]}),
        )
        .await;
    let session = hub.resolve(&id).unwrap();
    let kinds: Vec<String> =
        hub.events(&id, 0, 1000).unwrap().into_iter().map(|e| e.kind).collect();
    assert!(!kinds.iter().any(|k| k == "failover"), "{kinds:?} {r:?}");
    assert_eq!(hub.session_summary(&session)["harness"], "fake");
    assert!(r.is_err(), "{r:?}");
    // The limit holds the chat until its reset (`hub/rate_hold.rs`): the next prompt would queue
    // behind the hold. Stop parks it; the person's next prompt goes on on the same profile.
    let row = hub.session_summary(&session);
    assert!(row["rateLimitedUntil"].as_u64().is_some(), "{row}");
    c.request(method::SESSION_CANCEL, json!({"sessionId": id})).await.unwrap();
    let ok = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "after"}]}),
        )
        .await
        .unwrap();
    assert_eq!(ok["stopReason"], "end_turn");
    // Stop parked the rate-limited chat; the person's prompt takes it back and carries the
    // continuation's words (`rate_hold.rs`).
    let preview = hub.session_summary(&session)["preview"].as_str().unwrap_or_default().to_owned();
    assert!(preview.starts_with("echo: after"), "{preview}");
    assert!(preview.contains("rate limit"), "{preview}");
}

#[tokio::test]
async fn family_defaults_presets_and_the_target_grammar() {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut agents = BTreeMap::new();
    agents.insert(
        "fake".to_owned(),
        HarnessProfile {
            kind: Default::default(),
            argv: vec!["python3".into(), fake.into()],
            env: BTreeMap::new(),
            description: None,
            fallback: None,
            family: None,
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
    let mut pool = HarnessProfile {
        kind: Default::default(),
        argv: vec!["python3".into(), fake.into()],
        env: BTreeMap::new(),
        description: None,
        fallback: None,
        family: None,
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    // A declared model the harness does not report, in provider/model form.
    // `-m fake/m3` resolves to this profile through the family's prefer list.
    pool.models = vec![acpmux::config::DeclaredModel::Id("fake/m3".into())];
    agents.insert("fake-pool".to_owned(), pool);
    let mut cfg =
        Config { harnesses: agents, default_harness: Some("fake".into()), ..Default::default() };
    cfg.store.mode = StoreMode::Memory;
    cfg.defaults.insert(
        "fake".into(),
        acpmux::config::SessionDefaults {
            model: Some("m2".into()),
            effort: None,
            policy: Some(PermissionPolicy::ApproveAll),
            prefer: vec!["fake-pool".into()],
            env: BTreeMap::new(),
            permission_mode: None,
        },
    );
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    hold_person_key(&hub);
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(hub.clone(), in_rx, out_tx));
    let mut c = TestClient { tx: in_tx, rx: out_rx, next: 0 };
    c.become_person().await;
    // -m fake: the family's prefer list picks the pool; defaults apply.
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"harness": "fake", "name": "fam"}}})).await.unwrap();
    let sum = &s["_meta"]["acpmux"];
    assert_eq!(sum["harness"], "fake-pool", "{sum}");
    assert_eq!(sum["family"], "fake");
    assert_eq!(sum["policy"], "approve-all");
    assert_eq!(sum["model"], "m2");
    // -m fake-pool/m1 --policy ask: explicit values win.
    let s2 = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"harness": "fake-pool", "name": "fam2", "model": "m1", "policy": "ask"}}})).await.unwrap();
    assert_eq!(s2["_meta"]["acpmux"]["model"], "m1");
    assert_eq!(s2["_meta"]["acpmux"]["policy"], "ask");
    // -m fake/m3 where the catalog lists `fake/m3`, not `m3`: the full id is used.
    let s3 = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"harness": "fake", "name": "fam3", "model": "m3"}}})).await.unwrap();
    assert_eq!(s3["_meta"]["acpmux"]["model"], "fake/m3");
    // A bare model id is refused with the spelling to use.
    let err = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"harness": "m2"}}}),
        )
        .await
        .unwrap_err();
    assert!(
        err.contains("unknown harness \"m2\"") && err.contains("is a model id: write fake-pool/m2"),
        "{err}"
    );
    let err = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"harness": "gpt"}}}),
        )
        .await
        .unwrap_err();
    assert!(err.contains("families: fake") && !err.contains("is a model id"), "{err}");
    // Harness view lists families, defaults and presets; declared models show first.
    let a = c.request(method::MUX_HARNESSES, json!({})).await.unwrap();
    assert_eq!(a["harnesses"]["fake-pool"]["family"], "fake");
    assert_eq!(a["families"]["fake"], json!(["fake", "fake-pool"]));
    let models = c.request("_acpmux/models", json!({})).await.unwrap();
    let fake_models: Vec<&str> = models["harnesses"]
        .as_array()
        .unwrap()
        .iter()
        .find(|h| h["harness"] == "fake-pool")
        .unwrap()["models"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["id"].as_str().unwrap())
        .collect();
    assert_eq!(fake_models[0], "fake/m3", "{fake_models:?}");
    assert!(fake_models.contains(&"m1"));
    // Presets: one harness, bundled model/effort/policy/env; -m still wins.
    let p = c.request(method::MUX_PRESETS, json!({"name": "fast", "set": {"harness": "fake-pool", "model": "m1", "policy": "approve-reads", "env": {"FAKE_MODEL": "${model}"}}})).await.unwrap();
    assert_eq!(p["profile"], "fake-pool");
    let err = c
        .request(method::MUX_PRESETS, json!({"name": "bad", "set": {"harness": "nope"}}))
        .await
        .unwrap_err();
    assert!(err.contains("unknown harness"), "{err}");
    let s4 = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"preset": "fast", "name": "pre"}}})).await.unwrap();
    assert_eq!(s4["_meta"]["acpmux"]["harness"], "fake-pool");
    assert_eq!(s4["_meta"]["acpmux"]["model"], "m1");
    assert_eq!(s4["_meta"]["acpmux"]["policy"], "approve-reads");
    // ${model} in the preset env: the model is a spawn parameter the process sees.
    let id4 = s4["sessionId"].as_str().unwrap().to_owned();
    c.request(method::MUX_SET_POLICY, json!({"sessionId": id4, "policy": "approve-all"}))
        .await
        .unwrap();
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id4, "prompt": [{"type": "text", "text": "env: FAKE_MODEL"}]}),
    )
    .await
    .unwrap();
    assert_eq!(hub.session_summary(&hub.resolve(&id4).unwrap())["preview"], "FAKE_MODEL=m1");
    let s5 = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"preset": "fast", "harness": "fake", "model": "m2", "name": "pre2"}}})).await.unwrap();
    // `fake` is the family: its prefer list still decides the profile.
    assert_eq!(s5["_meta"]["acpmux"]["harness"], "fake-pool");
    assert_eq!(s5["_meta"]["acpmux"]["model"], "m2");
    assert_eq!(s5["_meta"]["acpmux"]["policy"], "approve-reads");
    let err = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"preset": "nope"}}}),
        )
        .await
        .unwrap_err();
    assert!(err.contains("unknown preset"), "{err}");
    // A deny-all preset on a harness that can keep it neither by a gate nor by a mode: the chat
    // does not start (W5-L).
    let locked = json!({"name": "locked", "set": {"harness": "fake-pool", "policy": "deny-all",
        "env": {"FAKE_ASK_CLAIM": "0"}}});
    c.request(method::MUX_PRESETS, locked).await.unwrap();
    let err = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"preset": "locked"}}}),
        )
        .await
        .unwrap_err();
    // Refused at its first start, it names the one fix (the start's flag, or the chat's policy).
    assert!(err.contains("approve-all`") && !err.contains("did not start"), "{err}");
    let list = c.request(method::MUX_PRESETS, json!({})).await.unwrap();
    assert_eq!(list["presets"][0]["name"], "fast");
}

#[tokio::test]
async fn client_fs_writes_go_through_the_permission_policy() {
    let dir = std::env::temp_dir().join(format!("acpmux-fs-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let dir_s = dir.to_string_lossy().into_owned();
    // approve-edits: the write happens without a prompt.
    let (hub, mut c) = setup(PermissionPolicy::ApproveEdits).await;
    let s = c.request(method::SESSION_NEW, json!({"cwd": dir_s, "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "fswrite: a.txt"}]}),
    )
    .await
    .unwrap();
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], "wrote");
    assert_eq!(std::fs::read_to_string(dir.join("a.txt")).unwrap(), "ok\n");
    let kinds: Vec<String> =
        hub.events(&id, 0, 1000).unwrap().into_iter().map(|e| e.kind).collect();
    assert!(kinds.iter().any(|k| k == "permission_auto"), "{kinds:?}");
    // Reads pass, with line/limit windows.
    std::fs::write(dir.join("r.txt"), "one\ntwo\nthree\n").unwrap();
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "fsread: r.txt"}]}),
    )
    .await
    .unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], "read: one two three");
    // ask: the write shows up as a pending permission with kind edit; a rejection reaches the harness.
    c.request(method::MUX_SET_POLICY, json!({"sessionId": id, "policy": "ask"})).await.unwrap();
    c.next += 1;
    let prompt_id = c.next;
    c.tx.send(
        Message::request(
            prompt_id,
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "fswrite: b.txt"}]}),
        )
        .to_line(),
    )
    .await
    .unwrap();
    let pending = c.wait_for(method::MUX_PERMISSION_PENDING, |_| true).await;
    assert_eq!(pending["request"]["toolCall"]["kind"], "edit");
    assert_eq!(pending["request"]["toolCall"]["title"], "Write b.txt");
    let pid = pending["permissionId"].as_str().unwrap().to_owned();
    c.request(
        method::MUX_PERMISSION_RESPOND,
        json!({"sessionId": id, "permissionId": pid, "optionId": "reject_once"}),
    )
    .await
    .unwrap();
    c.wait_for(method::MUX_EVENT, |p| p["kind"] == "turn_end").await;
    assert!(
        hub.session_summary(&session)["preview"].as_str().unwrap().starts_with("rejected:"),
        "{}",
        hub.session_summary(&session)["preview"]
    );
    assert!(!dir.join("b.txt").exists());
    // deny-all refuses reads too.
    c.request(method::MUX_SET_POLICY, json!({"sessionId": id, "policy": "deny-all"}))
        .await
        .unwrap();
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "fsread: r.txt"}]}),
    )
    .await
    .unwrap();
    assert!(hub.session_summary(&session)["preview"].as_str().unwrap().starts_with("rejected:"));
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn directory_browser_resolves_relative_paths_and_lists_folders_only() {
    let root = std::env::temp_dir().join(format!("acpmux-directory-rpc-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(root.join("My Project")).unwrap();
    std::fs::write(root.join("file.txt"), "not a directory").unwrap();
    let (_, mut c) = setup(PermissionPolicy::Ask).await;
    let result = c
        .request("_acpmux/directories", json!({"cwd":root, "path":"My Project/.."}))
        .await
        .unwrap();
    let canonical = std::fs::canonicalize(&root).unwrap();
    assert_eq!(result["path"], canonical.to_string_lossy().as_ref());
    assert_eq!(result["directories"], json!([canonical.join("My Project")]));
    assert!(c.request("_acpmux/directories", json!({"cwd":root,"path":"file.txt"})).await.is_err());
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn catalog_reload_preserves_pending_turn_and_rejects_invalid_config() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let dir = std::env::temp_dir().join(format!("acpmux-reload-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("config.json");
    hub.config.write().await.path = Some(path.clone());
    let original = hub.config.read().await.clone();
    let profile = original.harnesses["fake"].clone();
    let s = c.request(method::SESSION_NEW, json!({"cwd":cwd(),"mcpServers":[]})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    let agent_sid = session.meta().agent_session_id;
    c.next += 1;
    c.tx.send(Message::request(c.next, method::SESSION_PROMPT, json!({"sessionId":id,"prompt":[{"type":"text","text":"ask: keep this pending across reload"}]})).to_line()).await.unwrap();
    let pending = c.wait_for(method::MUX_PERMISSION_PENDING, |_| true).await;

    let mut next = original.clone();
    // Override all ambient discovery with test fixtures: no real provider is launched.
    for name in acpmux::config::discover_harnesses().keys() {
        next.harnesses.insert(name.clone(), profile.clone());
    }
    next.harnesses.remove("fake");
    next.harnesses.insert("deepseek".into(), profile.clone());
    next.default_harness = Some("deepseek".into());
    next.permission_policy = PermissionPolicy::ApproveAll;
    next.websocket = Some(acpmux::config::WebSocketConfig {
        listen: "127.0.0.1:1".into(),
        token: None,
        allowed_origins: Vec::new(),
        allowed_hosts: Vec::new(),
        token_rotated: 0,
        allow_insecure_network: false,
    });
    next.defaults.insert(
        "deepseek".into(),
        acpmux::config::SessionDefaults { model: Some("m2".into()), ..Default::default() },
    );
    next.presets.insert(
        "flash".into(),
        serde_json::from_value::<acpmux::config::Preset>(json!({"harness": "deepseek"})).unwrap(),
    );
    std::fs::write(&path, serde_json::to_vec(&next).unwrap()).unwrap();
    let reload = c.request(method::MUX_RELOAD_CONFIG, json!({})).await.unwrap();
    assert_eq!(reload["reloaded"], true);
    assert_eq!(reload["retainedProfiles"], json!(["fake"]));
    assert_eq!(session.meta().agent_session_id, agent_sid);
    assert_eq!(hub.session_summary(&session)["status"], "waiting");
    assert_eq!(session.pending_permissions()[0].0, pending["permissionId"]);
    {
        let cfg = hub.config.read().await;
        assert!(cfg.harnesses.contains_key("deepseek"));
        assert_eq!(cfg.permission_policy, PermissionPolicy::Ask);
        assert_eq!(cfg.websocket, original.websocket);
        assert_eq!(cfg.defaults["deepseek"].model.as_deref(), Some("m2"));
        assert_eq!(cfg.presets["flash"].harness, "deepseek");
    }
    c.request(
        method::MUX_PERMISSION_RESPOND,
        json!({"sessionId":id,"permissionId":pending["permissionId"],"optionId":"yes"}),
    )
    .await
    .unwrap();
    c.wait_for(method::MUX_EVENT, |p| p["kind"] == "turn_end").await;
    assert_eq!(hub.session_summary(&session)["preview"], "chose yes");
    let events = hub.events(&id, 0, 1000).unwrap();
    assert_eq!(events.iter().filter(|e| e.dir == "out" && e.kind == "initialize").count(), 1);
    let new = c
        .request(
            method::SESSION_NEW,
            json!({"cwd":cwd(),"mcpServers":[],"_meta":{"acpmux":{"preset":"flash"}}}),
        )
        .await
        .unwrap();
    assert_eq!(new["configOptions"][0]["currentValue"], "m2");

    std::fs::write(&path, "{invalid").unwrap();
    assert!(
        c.request(method::MUX_RELOAD_CONFIG, json!({}))
            .await
            .unwrap_err()
            .contains("reload config")
    );
    assert!(hub.config.read().await.harnesses.contains_key("deepseek"));
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId":id,"prompt":[{"type":"text","text":"still here"}]}),
    )
    .await
    .unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], "echo: still here");
    hub.shutdown_all().await;
    std::fs::remove_dir_all(dir).unwrap();
}

// ------------------------------------------------- chat client protocol

impl TestClient {
    /// Send a request without waiting for its response.
    async fn send(&mut self, m: &str, params: Value) -> i64 {
        self.next += 1;
        self.tx.send(Message::request(self.next, m, params).to_line()).await.unwrap();
        self.next
    }

    /// Collect notifications up to and including the first that matches.
    async fn collect_until(&mut self, pred: impl Fn(&str, &Value) -> bool) -> Vec<(String, Value)> {
        let mut seen = Vec::new();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(20), self.rx.recv())
                .await
                .expect("timeout waiting for notification")
                .expect("connection closed");
            if let Message::Notification { method, params } = Message::parse(&line).unwrap() {
                let p = params.unwrap_or(Value::Null);
                let done = pred(&method, &p);
                seen.push((method, p));
                if done {
                    return seen;
                }
            }
        }
    }

    /// Wait for the response to `id`, returning it and every notification
    /// seen before it.
    async fn response(&mut self, id: i64) -> (Result<Value, String>, Vec<(String, Value)>) {
        let mut seen = Vec::new();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(20), self.rx.recv())
                .await
                .expect("timeout waiting for response")
                .expect("connection closed");
            match Message::parse(&line).unwrap() {
                Message::Response { id: rid, result, error } if rid == json!(id) => {
                    let r = match error {
                        Some(e) => Err(e.message),
                        None => Ok(result.unwrap_or(Value::Null)),
                    };
                    return (r, seen);
                }
                Message::Notification { method, params } => {
                    seen.push((method, params.unwrap_or(Value::Null)))
                }
                _ => {}
            }
        }
    }
}

/// A second connection to the same hub.
async fn connect(hub: &Arc<Hub>) -> TestClient {
    hold_person_key(hub);
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(hub.clone(), in_rx, out_tx));
    let mut client = TestClient { tx: in_tx, rx: out_rx, next: 0 };
    client.become_person().await;
    client
}

async fn new_session(c: &mut TestClient, name: &str) -> String {
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": name}}}),
        )
        .await
        .unwrap();
    s["sessionId"].as_str().unwrap().to_owned()
}

fn prompt(id: &str, text: &str, prompt_id: Option<&str>) -> Value {
    let mut p = json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]});
    if let Some(pid) = prompt_id {
        p["_meta"] = json!({"acpmux": {"promptId": pid}});
    }
    p
}

fn find<'a>(
    events: &'a [acpmux::store::EventRecord],
    kind: &str,
) -> Vec<&'a acpmux::store::EventRecord> {
    events.iter().filter(|e| e.kind == kind).collect()
}

#[tokio::test]
async fn prompt_ids_and_turn_ids_are_echoed_and_accepted_early() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let id = new_session(&mut c, "ids").await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "hi", Some("p-1"))).await;
    let (r, seen) = c.response(rid).await;
    let r = r.unwrap();
    // The acknowledgement arrives before the turn's response.
    let accepted = seen
        .iter()
        .find(|(m, _)| m == method::MUX_PROMPT_ACCEPTED)
        .map(|(_, p)| p.clone())
        .expect("prompt_accepted before the response");
    assert_eq!(accepted["sessionId"], id);
    assert_eq!(accepted["promptId"], "p-1");
    assert_eq!(accepted["queued"], false);
    let turn_id = accepted["turnId"].as_str().unwrap().to_owned();
    // The ACP response keeps its stopReason and gains the ids.
    assert_eq!(r["stopReason"], "end_turn");
    assert_eq!(r["_meta"]["acpmux"]["promptId"], "p-1");
    assert_eq!(r["_meta"]["acpmux"]["turnId"], turn_id);
    let session = hub.resolve("ids").unwrap();
    let events = hub.events(&session.id, 0, 1000).unwrap();
    let user = find(&events, "user_message")[0];
    assert_eq!(user.msg["promptId"], "p-1");
    assert_eq!(user.msg["turnId"], turn_id);
    let started = find(&events, "turn_started")[0];
    assert_eq!(started.msg["promptId"], "p-1");
    assert_eq!(started.msg["turnId"], turn_id);
    assert_eq!(r["_meta"]["acpmux"]["turnSeq"], started.seq);
    for kind in ["turn_end", "turn_result"] {
        let e = find(&events, kind)[0];
        assert_eq!(e.msg["turnId"], turn_id, "{kind}");
        assert_eq!(e.msg["turnSeq"], started.seq, "{kind}");
    }
    assert_eq!(find(&events, "turn_result")[0].msg["promptId"], "p-1");

    // A prompt without a promptId gets a generated one.
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "again", None)).await;
    let (r, seen) = c.response(rid).await;
    let generated = r.unwrap()["_meta"]["acpmux"]["promptId"].as_str().unwrap().to_owned();
    assert!(!generated.is_empty());
    assert!(
        seen.iter().any(|(m, p)| m == method::MUX_PROMPT_ACCEPTED && p["promptId"] == generated)
    );
}

#[tokio::test]
async fn queued_prompts_are_accepted_queued_and_watchers_see_the_queue() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let id = new_session(&mut c, "q").await;
    let mut w = connect(&hub).await;
    let snap = w.request(method::MUX_WATCH, json!({"enabled": true})).await.unwrap();
    // The watch result is the session list.
    assert!(snap["sessions"].as_array().unwrap().iter().any(|s| s["sessionId"] == id));

    let first = c.send(method::SESSION_PROMPT, prompt(&id, "slow", Some("p-slow"))).await;
    c.wait_for(method::MUX_PROMPT_ACCEPTED, |p| p["promptId"] == "p-slow").await;
    let second = c.send(method::SESSION_PROMPT, prompt(&id, "after", Some("p-after"))).await;
    let acc = c.wait_for(method::MUX_PROMPT_ACCEPTED, |p| p["promptId"] == "p-after").await;
    assert_eq!(acc["queued"], true);
    assert_eq!(acc["position"], 1);
    let queue = hub.session_summary(&hub.resolve("q").unwrap())["queue"].clone();
    assert_eq!(queue[0]["promptId"], "p-after");

    // Watchers learn about the queue on enqueue and on dequeue, with the
    // session id at the top level.
    let enq = w
        .wait_for(method::MUX_SESSION_CHANGED, |p| {
            p["kind"] == "queue" && p["recordKind"] == "queued"
        })
        .await;
    assert_eq!(enq["sessionId"], id);
    assert_eq!(enq["session"]["queued"], 1);
    let deq = w
        .wait_for(method::MUX_SESSION_CHANGED, |p| {
            p["kind"] == "queue" && p["recordKind"] == "dequeued"
        })
        .await;
    assert_eq!(deq["sessionId"], id);
    assert_eq!(deq["session"]["queued"], 0);

    assert!(c.response(first).await.0.is_ok());
    let r = c.response(second).await.0.unwrap();
    assert_eq!(r["_meta"]["acpmux"]["turnId"], acc["turnId"]);
    let events = hub.events(&id, 0, 1000).unwrap();
    let queued = find(&events, "queued")[0];
    assert_eq!(queued.msg["promptId"], "p-after");
    assert_eq!(queued.msg["turnId"], acc["turnId"]);
    assert_eq!(find(&events, "dequeued")[0].msg["turnId"], acc["turnId"]);
}

#[tokio::test]
async fn watchers_get_permission_pending_and_auto_approvals() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "perm").await;
    let mut w = connect(&hub).await;
    w.request(method::MUX_WATCH, json!({"enabled": true})).await.unwrap();

    // Asked: a watcher that is not attached still gets permission_pending.
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "ask: rm x", None)).await;
    let pending = w.wait_for(method::MUX_PERMISSION_PENDING, |_| true).await;
    assert_eq!(pending["sessionId"], id);
    assert_eq!(pending["via"], "watch");
    let attached = c.wait_for(method::MUX_PERMISSION_PENDING, |_| true).await;
    assert_eq!(attached["via"], "attach");
    w.request(
        method::MUX_PERMISSION_RESPOND,
        json!({"sessionId": id, "permissionId": pending["permissionId"], "optionId": "yes"}),
    )
    .await
    .unwrap();
    assert!(c.response(rid).await.0.is_ok());

    // Auto-approved by policy: watchers see permission_resolved.
    c.request(method::MUX_SET_POLICY, json!({"sessionId": id, "policy": "approve-all"}))
        .await
        .unwrap();
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "ask: ls", None)).await;
    let resolved =
        w.wait_for(method::MUX_SESSION_CHANGED, |p| p["kind"] == "permission_resolved").await;
    assert_eq!(resolved["sessionId"], id);
    assert_eq!(resolved["recordKind"], "permission_auto");
    assert!(c.response(rid).await.0.is_ok());
}

#[path = "hub_integration/event_log_fds.rs"]
mod event_log_fds;
#[path = "hub_integration/handoff.rs"]
mod handoff;
#[path = "hub_integration/transcript_events.rs"]
mod transcript_events;

fn prompt_with_id(id: &str, text: &str, prompt_id: &str, resend: bool) -> Value {
    json!({
        "sessionId": id,
        "prompt": [{"type": "text", "text": text}],
        "_meta": {"acpmux": {"promptId": prompt_id, "resend": resend}},
    })
}

fn user_messages(hub: &Arc<Hub>, id: &str) -> usize {
    hub.events(id, 0, 10_000).unwrap().iter().filter(|e| e.kind == "user_message").count()
}

#[tokio::test]
async fn a_resent_prompt_id_runs_once_and_answers_with_the_first_outcome() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let first = c
        .request(method::SESSION_PROMPT, prompt_with_id(&id, "hi", "p-once", false))
        .await
        .unwrap();
    assert_eq!(first["stopReason"], "end_turn");
    assert!(first["_meta"]["acpmux"]["duplicate"].is_null(), "{first}");
    let again = c
        .request(method::SESSION_PROMPT, prompt_with_id(&id, "hi", "p-once", false))
        .await
        .unwrap();
    assert_eq!(again["stopReason"], "end_turn");
    assert_eq!(again["_meta"]["acpmux"]["duplicate"], true);
    assert_eq!(user_messages(&hub, &id), 1);

    // A resend while the first run is still going waits for it.
    c.next += 1;
    let running = c.next;
    c.tx.send(
        Message::request(
            running,
            method::SESSION_PROMPT,
            prompt_with_id(&id, "slow", "p-slow", false),
        )
        .to_line(),
    )
    .await
    .unwrap();
    c.wait_for(method::MUX_PROMPT_ACCEPTED, |p| p["promptId"] == "p-slow").await;
    let resent = c
        .request(method::SESSION_PROMPT, prompt_with_id(&id, "slow", "p-slow", false))
        .await
        .unwrap();
    assert_eq!(resent["_meta"]["acpmux"]["duplicate"], true);
    assert_eq!(user_messages(&hub, &id), 2);
}

#[tokio::test]
async fn a_resend_after_a_restart_is_answered_from_the_log() {
    let dir = std::env::temp_dir().join(format!("acpmux-resend-{}", uuid::Uuid::now_v7()));
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut agents = BTreeMap::new();
    agents.insert(
        "fake".to_owned(),
        HarnessProfile {
            kind: Default::default(),
            argv: vec!["python3".into(), fake.into()],
            env: BTreeMap::new(),
            description: None,
            fallback: None,
            family: None,
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
    let mut cfg =
        Config { harnesses: agents, default_harness: Some("fake".into()), ..Default::default() };
    cfg.store.mode = StoreMode::Local;
    let hub = Hub::new(cfg.clone(), acpmux::store::open(&cfg.store, &dir).unwrap());
    let mut c = connect(&hub).await;
    let id = new_session(&mut c, "resend").await;
    c.send(method::SESSION_PROMPT, prompt_with_id(&id, "hi", "p-restart", false)).await;
    c.collect_until(|m, p| m == method::MUX_EVENT && p["kind"] == "turn_end").await;
    hub.shutdown_all().await;
    drop(hub);

    let store2 = acpmux::store::open(&cfg.store, &dir).unwrap();
    let hub2 = Hub::new(cfg, store2);
    let mut c2 = connect(&hub2).await;
    let n = c2.send(method::SESSION_PROMPT, prompt_with_id(&id, "hi", "p-restart", true)).await;
    let (reply, _) = c2.response(n).await;
    let reply = reply.unwrap();
    assert_eq!(reply["_meta"]["acpmux"]["duplicate"], true, "{reply}");
    assert_eq!(reply["stopReason"], "end_turn");
    assert_eq!(user_messages(&hub2, &id), 1);
    let _ = std::fs::remove_dir_all(&dir);
}

#[path = "hub_integration/adopt.rs"]
mod adopt;
#[path = "hub_integration/adopt_profile.rs"]
mod adopt_profile;
#[path = "hub_integration/preset_args.rs"]
#[cfg(unix)]
mod preset_args;

#[path = "hub_integration/bg_tasks.rs"]
mod bg_tasks;
#[path = "hub_integration/claude_failover.rs"]
mod claude_failover;
#[path = "hub_integration/failover_unstartable.rs"]
mod failover_unstartable;
#[path = "hub_integration/lifecycle_fixes.rs"]
mod lifecycle_fixes;
#[path = "hub_integration/quit_spawn.rs"]
mod quit_spawn;
#[path = "hub_integration/session_hibernate.rs"]
mod session_hibernate;
#[path = "hub_integration/session_pause.rs"]
mod session_pause;
#[path = "hub_integration/start_retry.rs"]
mod start_retry;

#[path = "hub_integration/fork_hammer.rs"]
mod fork_hammer;
#[path = "hub_integration/fork_restart.rs"]
mod fork_restart;
#[path = "hub_integration/fork_through.rs"]
mod fork_through;
// A fork's agent sees what the fork shows, for every kind of fork.
#[path = "hub_integration/fork_context.rs"]
mod fork_context;
#[path = "hub_integration/last_message.rs"]
mod last_message;
#[path = "hub_integration/moved_forward_key.rs"]
mod moved_forward_key;
#[path = "hub_integration/session_git_state.rs"]
mod session_git_state;
#[cfg(unix)]
#[path = "hub_integration/session_list_order.rs"]
mod session_list_order;
#[path = "hub_integration/session_pull_requests.rs"]
mod session_pull_requests;
#[path = "hub_integration/transfer.rs"]
mod transfer;
#[path = "hub_integration/transfer_guard.rs"]
mod transfer_guard;
#[path = "hub_integration/transfer_hub.rs"]
mod transfer_hub;
#[path = "hub_integration/watch.rs"]
#[cfg(unix)]
mod watch;
