//! T45 (Aziz, 2026-12-06: "remove every single thing that blocks the phone from doing something
//! on the mac"): the phone the person paired with this Mac, presenting its own credential with its
//! Full-access setting on (a phone's default), does what the Mac app does. It switches a chat into
//! any mode, starts a chat as this machine's own (in any mode or policy, in any folder, with MCP
//! servers or a session env, on any harness), answers folder trust, turns a chat's tools on, opens
//! a side session, reads media, transcripts and workflows, and gives a lasting grant.
//!
//! Who answers is still proved: an allow carries the phone's signed approver decision, and who may
//! sign one stays the person's to change. Every other remote client keeps the Web's rules: the
//! shared dashboard token, and a phone whose Full access the person turned off.
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::{Message, method};
use acpmux::server::{ConnAuth, Origin, serve_connection_authed, serve_connection_device};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const FAKE_AGENT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
const FAKE_CLAUDE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");
const FAKE_APP_SERVER: &str =
    concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_codex_app_server.py");
const PERSON_KEY: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

fn dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("aopa-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    for sub in ["work", "outside", "out"] {
        std::fs::create_dir_all(d.join(sub)).unwrap();
    }
    std::fs::canonicalize(&d).unwrap()
}

/// `claude`: Claude Code over stdio (the stand-in). `bridge`: a program named `codex` run as
/// `codex app-server`, which acpmux bridges in process. `adapter`: the codex-acp adapter, which the
/// Web never starts. `fagent`: an ACP agent that asks before its tools. The default policy asks;
/// only `work` is a Web root.
fn hub(d: &Path) -> Arc<Hub> {
    let codex = d.join("bin").join("codex");
    std::fs::create_dir_all(codex.parent().unwrap()).unwrap();
    std::fs::write(
        &codex,
        format!("#!/bin/sh\nexec python3 {} \"$@\"\n", daemon_env::sh_quote(FAKE_APP_SERVER)),
    )
    .unwrap();
    std::fs::set_permissions(&codex, std::fs::Permissions::from_mode(0o755)).unwrap();
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {
            // IS_SANDBOX: Claude Code takes its bypass flag as root too (`bypass_allowed`).
            "claude": {"argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio",
                       "env": {"IS_SANDBOX": "1"}},
            "bridge": {"argv": [codex, "app-server"]},
            "adapter": {"argv": ["python3", FAKE_AGENT, "codex-acp"], "family": "codex"},
            "fagent": {"argv": ["python3", FAKE_AGENT], "family": "other"},
        },
        "defaultHarness": "fagent",
        "permissionPolicy": "ask",
        "webRoots": [d.join("work")],
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

/// A connection; replies that came in while another was awaited wait for their own `reply`.
struct Client(mpsc::Sender<String>, mpsc::Receiver<String>, i64, HashMap<i64, Value>);

impl Client {
    fn new(hub: &Arc<Hub>, origin: Origin, auth: ConnAuth) -> Self {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_authed(hub.clone(), in_rx, out_tx, origin, auth));
        Client(in_tx, out_rx, 0, HashMap::new())
    }

    /// A connection that presented the paired credential `token`: a phone's is served as the Web
    /// under its own id, as the Mac's mobile host connects for it.
    fn device(hub: &Arc<Hub>, token: &str) -> Self {
        let proof = hub.pairing.device_for(token).expect("a live credential");
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_device(hub.clone(), in_rx, out_tx, proof));
        Client(in_tx, out_rx, 0, HashMap::new())
    }

    /// The unix socket, proven as the person at this machine's app (`hub/person.rs`).
    async fn person(hub: &Arc<Hub>) -> Self {
        let _ = hub.person.install_spawn_key(PERSON_KEY);
        let mut c = Client::new(hub, Origin::Local, ConnAuth::LocalSocket);
        let init = c.call("initialize", json!({"protocolVersion": 1})).await;
        let challenge = &init["result"]["_meta"]["acpmux"]["personChallenge"];
        let proof = acpmux::hub::person::person_proof(
            PERSON_KEY,
            acpmux::hub::person::TRANSPORT_UNIX,
            challenge["nonce"].as_str().unwrap(),
            challenge["connection"].as_str().unwrap(),
        )
        .unwrap();
        let r = c.call("_acpmux/person_prove", json!({"proof": proof})).await;
        assert!(r.get("error").is_none(), "{r}");
        c
    }

    async fn send(&mut self, m: &str, params: Value) -> i64 {
        self.2 += 1;
        self.0.send(Message::request(self.2, m, params).to_line()).await.unwrap();
        self.2
    }

    async fn reply(&mut self, id: i64) -> Value {
        if let Some(v) = self.3.remove(&id) {
            return v;
        }
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.1.recv())
                .await
                .expect("an answer in time")
                .expect("the connection stays open");
            let v: Value = serde_json::from_str(&line).unwrap();
            match v.get("id").and_then(Value::as_i64) {
                Some(got) if got == id => return v,
                Some(got) if v.get("method").is_none() => {
                    self.3.insert(got, v);
                }
                _ => {}
            }
        }
    }

    async fn call(&mut self, m: &str, params: Value) -> Value {
        let id = self.send(m, params).await;
        self.reply(id).await
    }

    /// A new chat on `harness` in the Web root; its id.
    async fn started(&mut self, d: &Path, harness: &str) -> String {
        let r = self.call(method::SESSION_NEW, start(d, harness)).await;
        r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{harness}: {r}")).to_owned()
    }

    async fn prompt(&mut self, s: &str, text: &str) -> Value {
        self.call(method::SESSION_PROMPT, prompt(s, text)).await
    }
}

fn start(d: &Path, harness: &str) -> Value {
    json!({"cwd": d.join("work"), "mcpServers": [], "_meta": {"acpmux": {"harness": harness}}})
}

fn prompt(s: &str, text: &str) -> Value {
    json!({"sessionId": s, "prompt": [{"type": "text", "text": text}]})
}

fn reason(v: &Value) -> &str {
    v["error"]["data"]["reason"].as_str().unwrap_or_default()
}

fn message(v: &Value) -> &str {
    v["error"]["message"].as_str().unwrap_or_default()
}

fn mode_now(hub: &Hub, s: &str) -> Value {
    hub.resolve(s).unwrap().meta().modes.unwrap_or_default()["currentModeId"].clone()
}

/// The person; their phone (Full access on, the default); the shared dashboard token; a phone
/// whose Full access the person turned off.
struct Fixture {
    d: PathBuf,
    hub: Arc<Hub>,
    person: Client,
    phone: Client,
    web: Client,
    off: Client,
}

async fn fixture(tag: &str) -> Fixture {
    let d = dir(tag);
    let hub = hub(&d);
    let person = Client::person(&hub).await;
    let (device, token) = hub.pairing.issue_phone("phone-iphone").unwrap();
    assert!(hub.pairing.full_access(&device.id), "a phone's Full access is on by default");
    let phone = Client::device(&hub, &token);
    let (held, held_token) = hub.pairing.issue_phone("phone-held").unwrap();
    hub.pairing.set_full_access(&held.id, false).unwrap();
    let off = Client::device(&hub, &held_token);
    let web = Client::new(&hub, Origin::Web, ConnAuth::ListenerToken);
    Fixture { d, hub, person, phone, web, off }
}

const MODES: [&str; 4] = ["acceptEdits", "auto", "dontAsk", "bypassPermissions"];

#[tokio::test]
async fn the_owners_phone_switches_a_claude_chat_into_any_mode() {
    let mut f = fixture("claude-modes").await;
    let s = f.phone.started(&f.d, "claude").await;
    assert!(!f.hub.resolve(&s).unwrap().meta().remote_origin, "this Mac's own chat");
    for mode in MODES {
        let r =
            f.phone.call(method::SESSION_SET_MODE, json!({"sessionId": s, "modeId": mode})).await;
        assert!(r.get("error").is_none(), "{mode}: {r}");
        assert_eq!(mode_now(&f.hub, &s), mode, "{r}");
    }
    let r = f.phone.prompt(&s, "hi").await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "a prompt in bypassPermissions: {r}");
    // The same chat, the same switches: still refused to the dashboard token and to a phone
    // whose Full access is off, and so is a prompt there.
    for (who, c) in [("the dashboard token", &mut f.web), ("Full access off", &mut f.off)] {
        for mode in MODES {
            let r = c.call(method::SESSION_SET_MODE, json!({"sessionId": s, "modeId": mode})).await;
            assert!(r.get("error").is_some(), "{who}, {mode}: {r}");
        }
        assert_eq!(mode_now(&f.hub, &s), "bypassPermissions");
        let r = c.prompt(&s, "hi").await;
        assert!(r.get("error").is_some(), "{who} prompts a chat in bypassPermissions: {r}");
    }
    f.hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&f.d);
}

#[tokio::test]
async fn the_owners_phone_sets_a_codex_chats_mode_option() {
    let mut f = fixture("codex-mode").await;
    let full = |s: &str| json!({"sessionId": s, "configId": "mode", "value": "agent-full-access"});
    let s = f.phone.started(&f.d, "bridge").await;
    let r = f.phone.call(method::SESSION_SET_CONFIG_OPTION, full(&s)).await;
    assert!(r.get("error").is_none(), "{r}");
    assert_eq!(mode_now(&f.hub, &s), "agent-full-access");
    for (who, c) in [("the dashboard token", &mut f.web), ("Full access off", &mut f.off)] {
        let theirs = c.started(&f.d, "bridge").await;
        let r = c.call(method::SESSION_SET_CONFIG_OPTION, full(&theirs)).await;
        assert_eq!(reason(&r), "policy_mode", "{who}: the chat's own policy holds it: {r}");
        assert_ne!(mode_now(&f.hub, &theirs), "agent-full-access", "{who}");
    }
    f.hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&f.d);
}

#[tokio::test]
async fn the_owners_phone_starts_a_chat_as_the_mac_app_does() {
    let mut f = fixture("starts").await;
    let d = f.d.clone();
    let with_meta = |harness: &str, key: &str, value: Value| {
        let mut p = start(&d, harness);
        p["_meta"]["acpmux"][key] = value;
        p
    };
    let mut outside = start(&d, "fagent");
    outside["cwd"] = json!(d.join("outside"));
    let mut servers = start(&d, "fagent");
    servers["mcpServers"] = json!([{"name": "tools", "command": "true", "args": [], "env": []}]);
    let workspace = "0d3e7c4a-1f2b-4c5d-8e9f-a0b1c2d3e4f5";
    let cases = [
        ("a mode that does not ask", with_meta("claude", "mode", json!("bypassPermissions"))),
        ("an approve-all policy", with_meta("fagent", "policy", json!("approve-all"))),
        ("a folder outside the roots", outside),
        ("MCP servers", servers),
        ("a session env", with_meta("fagent", "env", json!({"CMUX_WORKSPACE_ID": workspace}))),
        ("the codex-acp adapter", start(&d, "adapter")),
    ];
    for (what, params) in &cases {
        let r = f.phone.call(method::SESSION_NEW, params.clone()).await;
        let s = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{what}: {r}"));
        let meta = f.hub.resolve(s).unwrap().meta();
        assert!(!meta.remote_origin, "{what}: this Mac's own chat, not a remote chain");
        match *what {
            "a mode that does not ask" => assert_eq!(mode_now(&f.hub, s), "bypassPermissions"),
            "an approve-all policy" => {
                assert_eq!(meta.permission_policy.as_deref(), Some("approve-all"));
            }
            "a session env" => {
                assert_eq!(
                    meta.session_env.get("CMUX_WORKSPACE_ID").map(String::as_str),
                    Some(workspace)
                );
            }
            _ => {}
        }
    }
    let count = f.hub.sessions().len();
    for (who, c) in [("the dashboard token", &mut f.web), ("Full access off", &mut f.off)] {
        for (what, params) in &cases {
            let r = c.call(method::SESSION_NEW, params.clone()).await;
            assert!(r.get("error").is_some(), "{who}, {what}: {r}");
        }
    }
    assert_eq!(f.hub.sessions().len(), count, "no refused start made a chat");
    f.hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&f.d);
}

#[tokio::test]
async fn the_owners_phone_uses_what_the_app_uses() {
    let mut f = fixture("app-surface").await;
    let s = f.phone.started(&f.d, "fagent").await;
    let work = f.d.join("work");
    // Refused to the Web with `data.reason`.
    let by_reason = [
        (method::ACP_TRUST_SET, json!({"cwd": work, "level": "trusted"}), "trust.remote"),
        (
            method::MUX_SET_TOOLS,
            json!({"sessionId": s, "id": "tools", "enabled": true}),
            "tools.remote",
        ),
        (method::MUX_MCP_RECONNECT, json!({"sessionId": s, "server": "tools"}), "tools.remote"),
        (method::MUX_BTW, json!({"sessionId": s, "text": "a side question"}), "btw.remote"),
        (method::MUX_MEDIA_OPEN, json!({"sessionId": s, "path": "shot.png"}), "mediaRead.remote"),
        (method::MUX_NATIVE_HISTORY, json!({"sessionId": s}), "transcriptRead.remote"),
        (
            method::MUX_SUBAGENT_TRANSCRIPT,
            json!({"sessionId": s, "agentId": "helper"}),
            "transcriptRead.remote",
        ),
        (method::MUX_WORKFLOWS, json!({}), "workflows.remote"),
        (
            method::MUX_FILE_PUT,
            json!({"sessionId": s, "name": "note.txt", "data": "aGk="}),
            "filePut.remote",
        ),
        (
            method::MUX_RELEASE_TO_WATCH,
            json!({"sessionId": "no-such-chat"}),
            "watch.origin_refused",
        ),
        (method::MUX_WATCH_TAKE_OVER, json!({"sessionId": "no-such-chat"}), "watch.origin_refused"),
    ];
    // Refused to the Web by message (no reason).
    let defaults = json!({"family": "fagent", "set": {"env": {"T45_PHONE": "1"}}});
    let by_message = [
        (
            method::MUX_AGENT_PAIR_RESUME,
            json!({"sessionId": s}),
            "resuming agent pairs is accepted only",
        ),
        (
            method::MUX_EXPORT,
            json!({"sessionId": s, "dest": f.d.join("out")}),
            "an export dest is accepted only",
        ),
        (
            method::MUX_IMPORT,
            json!({"path": f.d.join("outside").join("bundle.json")}),
            "an import from outside acpmux's bundle directory is accepted only",
        ),
        (method::MUX_DEFAULTS, defaults, "a spawn env is accepted only"),
    ];
    for (m, params, refused) in &by_reason {
        let r = f.phone.call(m, params.clone()).await;
        assert_ne!(reason(&r), *refused, "the phone, {m}: {r}");
    }
    let r = f.phone.call(method::ACP_TRUST_SET, by_reason[0].1.clone()).await;
    assert!(r.get("error").is_none(), "the phone answers folder trust: {r}");
    let r = f.phone.call(method::MUX_WORKFLOWS, json!({})).await;
    assert!(r.get("error").is_none(), "the phone lists the workflows: {r}");
    for (m, params, refused) in &by_message {
        let r = f.phone.call(m, params.clone()).await;
        assert!(!message(&r).contains(refused), "the phone, {m}: {r}");
    }
    // Past the guard, the handler counts the phone as the person too (`agent_messages.rs`).
    let r = f.phone.call(method::MUX_AGENT_PAIR_RESUME, json!({"sessionId": s})).await;
    assert!(!message(&r).contains("only the person resumes"), "{r}");
    for (who, c) in [("the dashboard token", &mut f.web), ("Full access off", &mut f.off)] {
        for (m, params, refused) in &by_reason {
            let r = c.call(m, params.clone()).await;
            assert_eq!(reason(&r), *refused, "{who}, {m}: {r}");
        }
        for (m, params, refused) in &by_message {
            let r = c.call(m, params.clone()).await;
            assert!(message(&r).contains(refused), "{who}, {m}: {r}");
        }
    }
    // Kept for the phone too: who may sign an allow and the Web roots are the person's (identity),
    // and what the app itself is refused (the GitHub broker, the listener's token).
    let enroll = json!({"macDevice": "mac-1", "approvers": []});
    let r = f.phone.call(method::MUX_APPROVERS_SET, enroll).await;
    assert_eq!(reason(&r), "permission.person_required", "{r}");
    let roots = json!({"roots": [f.d.join("outside")]});
    let r = f.phone.call(method::MUX_WORKSPACE_ROOTS_SET, roots).await;
    assert_eq!(reason(&r), "permission.person_required", "{r}");
    for m in [method::MUX_GITHUB_REST, method::MUX_WEB_TOKEN_ROTATE] {
        let r = f.phone.call(m, json!({})).await;
        assert!(message(&r).contains("accepted only over the local unix socket"), "{m}: {r}");
    }
    f.hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&f.d);
}

/// The latest ask of `s` past `after`: its id, decision nonce and daemon run.
async fn pending_ask(c: &mut Client, s: &str, after: usize) -> (String, String, String) {
    for _ in 0..500 {
        let r = c.call("_acpmux/events", json!({"sessionId": s, "limit": 500})).await;
        let asks: Vec<Value> = r["result"]["events"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|e| e["kind"] == "permission_request")
            .cloned()
            .collect();
        if let Some(ask) = asks.get(after) {
            let text = |k: &str| ask["msg"][k].as_str().unwrap_or_default().to_owned();
            return (text("permissionId"), text("decisionNonce"), text("personInstance"));
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    panic!("no permission request {after} in the events of {s}");
}

async fn wait_events(c: &mut Client, s: &str, needle: &str) {
    for _ in 0..500 {
        let r = c.call("_acpmux/events", json!({"sessionId": s, "limit": 500})).await;
        if r.to_string().contains(needle) {
            return;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    panic!("{needle:?} not in the events of {s}");
}

/// What the person's phone signs for one ask (`hub/approvers.rs`), as hex of the raw P-256
/// signature.
fn signed(
    key: &ring::signature::EcdsaKeyPair,
    ask: (&str, &str, &str, &str),
    option: &str,
    expires_at: u64,
) -> Value {
    let (instance, session, permission, nonce) = ask;
    let message = acpmux::hub::approvers::message(&acpmux::hub::approvers::Parts {
        instance,
        mac: "mac-1",
        approver: "phone-1",
        session,
        permission,
        option,
        nonce,
        expires_at,
        answers: "",
    });
    let sig = key.sign(&ring::rand::SystemRandom::new(), &message).unwrap();
    let sig: String = sig.as_ref().iter().map(|b| format!("{b:02x}")).collect();
    json!({"sessionId": session, "permissionId": permission, "optionId": option,
           "_meta": {"acpmux": {"decisionNonce": nonce,
               "approverDecision": {"approver": "phone-1", "expiresAt": expires_at, "signature": sig}}}})
}

#[tokio::test]
async fn the_owners_phone_gives_a_lasting_grant_with_its_signed_answer() {
    use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair, KeyPair};
    let rng = ring::rand::SystemRandom::new();
    let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng).unwrap();
    let key =
        EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, pkcs8.as_ref(), &rng).unwrap();
    let public: String = key.public_key().as_ref().iter().map(|b| format!("{b:02x}")).collect();
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
    let exp = now + 120;
    let mut f = fixture("lasting").await;
    let enroll = json!({"macDevice": "mac-1",
                        "approvers": [{"id": "phone-1", "publicKey": public, "name": "iPhone"}]});
    let r = f.person.call(method::MUX_APPROVERS_SET, enroll).await;
    assert!(r.get("error").is_none(), "{r}");
    let s = f.person.started(&f.d, "fagent").await;
    let mut turns = Client::new(&f.hub, Origin::Local, ConnAuth::LocalSocket);
    let turn = turns.send(method::SESSION_PROMPT, prompt(&s, "ask-always: rm -rf build")).await;
    let (pid, nonce, instance) = pending_ask(&mut f.person, &s, 0).await;
    let always = signed(&key, (&instance, &s, &pid, &nonce), "always", exp);
    for (who, c) in [("the dashboard token", &mut f.web), ("Full access off", &mut f.off)] {
        let r = c.call(method::MUX_PERMISSION_RESPOND, always.clone()).await;
        assert_eq!(reason(&r), "remote.lasting_grant_refused", "{who}: {r}");
    }
    // Who answers is still proved: an allow without the phone's signature is refused.
    let unsigned = json!({"sessionId": s, "permissionId": pid, "optionId": "always"});
    let r = f.phone.call(method::MUX_PERMISSION_RESPOND, unsigned).await;
    assert_eq!(reason(&r), "permission.person_required", "{r}");
    let r = f.phone.call(method::MUX_PERMISSION_RESPOND, always).await;
    assert!(r.get("error").is_none(), "the phone's signed allow always: {r}");
    assert!(turns.reply(turn).await.get("error").is_none());
    wait_events(&mut f.person, &s, "chose always").await;
    f.hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&f.d);
}
