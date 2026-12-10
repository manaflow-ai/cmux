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

#[path = "owner_phone_is_the_app/owner_phone_deferred.rs"]
mod owner_phone_deferred;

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

pub(crate) fn dir(tag: &str) -> PathBuf {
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
pub(crate) struct Client(mpsc::Sender<String>, mpsc::Receiver<String>, i64, HashMap<i64, Value>);

impl Client {
    fn new(hub: &Arc<Hub>, origin: Origin, auth: ConnAuth) -> Self {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_authed(hub.clone(), in_rx, out_tx, origin, auth));
        Client(in_tx, out_rx, 0, HashMap::new())
    }

    /// A connection that presented the paired credential `token`, as the Mac's mobile host
    /// connects for a phone: served as its Full-access setting says now (`pairing.rs` `origin_of`).
    pub(crate) fn device(hub: &Arc<Hub>, token: &str) -> Self {
        let proof = hub.pairing.device_for(token).expect("a live credential");
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_device(hub.clone(), in_rx, out_tx, proof));
        Client(in_tx, out_rx, 0, HashMap::new())
    }

    /// The unix socket, proven as the person at this machine's app (`hub/person.rs`).
    pub(crate) async fn person(hub: &Arc<Hub>) -> Self {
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

    pub(crate) async fn send(&mut self, m: &str, params: Value) -> i64 {
        self.2 += 1;
        self.0.send(Message::request(self.2, m, params).to_line()).await.unwrap();
        self.2
    }

    pub(crate) async fn reply(&mut self, id: i64) -> Value {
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

    pub(crate) async fn call(&mut self, m: &str, params: Value) -> Value {
        let id = self.send(m, params).await;
        self.reply(id).await
    }

    /// A new chat on `harness` in the Web root; its id.
    pub(crate) async fn started(&mut self, d: &Path, harness: &str) -> String {
        let r = self.call(method::SESSION_NEW, start(d, harness)).await;
        r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{harness}: {r}")).to_owned()
    }

    pub(crate) async fn prompt(&mut self, s: &str, text: &str) -> Value {
        self.call(method::SESSION_PROMPT, prompt(s, text)).await
    }
}

fn start(d: &Path, harness: &str) -> Value {
    json!({"cwd": d.join("work"), "mcpServers": [], "_meta": {"acpmux": {"harness": harness}}})
}

pub(crate) fn prompt(s: &str, text: &str) -> Value {
    json!({"sessionId": s, "prompt": [{"type": "text", "text": text}]})
}

pub(crate) fn reason(v: &Value) -> &str {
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
pub(crate) struct Fixture {
    pub(crate) d: PathBuf,
    pub(crate) hub: Arc<Hub>,
    pub(crate) person: Client,
    pub(crate) phone: Client,
    pub(crate) phone_id: String,
    pub(crate) phone_token: String,
    pub(crate) web: Client,
    pub(crate) off: Client,
    pub(crate) off_id: String,
}

pub(crate) async fn fixture(tag: &str) -> Fixture {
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
    Fixture {
        d,
        hub,
        person,
        phone,
        phone_id: device.id,
        phone_token: token,
        web,
        off,
        off_id: held.id,
    }
}

/// Whether `r` is refused for `refusal`: its `data.reason`, or a phrase of its message where the
/// refusal carries no reason.
fn refused_for(r: &Value, refusal: &str) -> bool {
    reason(r) == refusal || message(r).contains(refusal)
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
    // The same chat, the same switches: still refused to the dashboard token (a Claude chat this
    // Mac started, D13) and to a phone whose Full access is off (the chat's mode does not ask,
    // and the refusal names the phone's switch), and so is a prompt there.
    let held = [
        ("the dashboard token", &mut f.web, "remote.local_claude_session"),
        ("Full access off", &mut f.off, "remote.mode_not_asking"),
    ];
    for (who, c, refusal) in held {
        for mode in MODES {
            let r = c.call(method::SESSION_SET_MODE, json!({"sessionId": s, "modeId": mode})).await;
            assert_eq!(reason(&r), refusal, "{who}, {mode}: {r}");
        }
        assert_eq!(mode_now(&f.hub, &s), "bypassPermissions");
        let r = c.prompt(&s, "hi").await;
        assert_eq!(reason(&r), refusal, "{who} prompts a chat in bypassPermissions: {r}");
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

/// The phone as #75573 serves it, the app's pane (`Origin::LocalApp`) on its own credential, is
/// the owner's phone as the app (`owner_phone_app::is`) and names itself to the guard
/// (`remote_guard::sending_device`): it switches a chat into a mode that does not ask, sends
/// what its mobile host marks as needing Full access, and names an export's folder.
#[tokio::test]
async fn the_phone_served_as_the_apps_pane_is_the_owners_phone_as_the_app() {
    let mut f = fixture("served-as-app").await;
    let init = f.phone.call("initialize", json!({"protocolVersion": 1})).await;
    assert_eq!(init["result"]["_meta"]["acpmux"]["origin"], "local", "{init}");
    let s = f.phone.started(&f.d, "claude").await;
    for mode in MODES {
        let r =
            f.phone.call(method::SESSION_SET_MODE, json!({"sessionId": s, "modeId": mode})).await;
        assert!(r.get("error").is_none(), "{mode}: {r}");
    }
    let mut marked = prompt(&s, "hi");
    marked["_meta"] = json!({"acpmux": {"requireFullAccess": true}});
    let r = f.phone.call(method::SESSION_PROMPT, marked).await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "a marked prompt: {r}");
    let export = json!({"sessionId": s, "dest": f.d.join("out")});
    let r = f.phone.call(method::MUX_EXPORT, export).await;
    assert!(!message(&r).contains("an export dest is accepted only"), "{r}");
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
    // On a harness the Web may start (a reviewed asking mode), so the folder is what refuses it.
    let mut outside = start(&d, "claude");
    outside["cwd"] = json!(d.join("outside"));
    let tools = json!([{"name": "tools", "command": "true", "args": [], "env": []}]);
    let mut servers = start(&d, "fagent");
    servers["mcpServers"] = tools.clone();
    let workspace = "0d3e7c4a-1f2b-4c5d-8e9f-a0b1c2d3e4f5";
    // Each start, and what refuses it to every other remote client.
    let cases = [
        (
            "a mode that does not ask",
            with_meta("claude", "mode", json!("bypassPermissions")),
            "remote.mode_refused",
        ),
        (
            "an approve-all policy",
            with_meta("fagent", "policy", json!("approve-all")),
            "remote.policy_refused",
        ),
        ("a folder outside the roots", outside, "remote.cwd_outside_roots"),
        ("MCP servers", servers, "mcpServers is accepted only over the local unix socket"),
        (
            "MCP servers in _meta",
            with_meta("fagent", "mcpServers", tools),
            "mcpServers is accepted only over the local unix socket",
        ),
        (
            "a session env",
            with_meta("fagent", "env", json!({"CMUX_WORKSPACE_ID": workspace})),
            "env.origin_refused",
        ),
        ("the codex-acp adapter", start(&d, "adapter"), "remote.mode_not_asking"),
    ];
    // A route and an adopted conversation pass the guard for the phone (the handler answers the
    // made-up ones it names).
    let adopt = json!({"agentSessionId": "0d3e7c4a-0000-4c5d-8e9f-a0b1c2d3e4f5"});
    let guarded = [
        (
            "a route",
            with_meta("fagent", "route", json!({"routeId": "t45-route"})),
            "route.origin_refused",
        ),
        ("an adopted conversation", with_meta("fagent", "adopt", adopt), "remote.adopt_refused"),
    ];
    // The others first: a folder a live chat runs in counts as a Web root (`web_roots`), so the
    // phone's start outside the roots would let them in after it.
    let count = f.hub.sessions().len();
    for (who, c) in [("the dashboard token", &mut f.web), ("Full access off", &mut f.off)] {
        for (what, params, refusal) in cases.iter().chain(&guarded) {
            let r = c.call(method::SESSION_NEW, params.clone()).await;
            assert!(refused_for(&r, refusal), "{who}, {what}: {refusal}: {r}");
        }
    }
    assert_eq!(f.hub.sessions().len(), count, "no refused start made a chat");
    for (what, params, _) in &cases {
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
    for (what, params, refusal) in &guarded {
        let r = f.phone.call(method::SESSION_NEW, params.clone()).await;
        assert!(!refused_for(&r, refusal), "the phone, {what}: {r}");
    }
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
        (
            method::MUX_MEDIA_RANGE,
            json!({"sessionId": s, "handle": "h1", "offset": 0, "length": 1}),
            "mediaRead.remote",
        ),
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
        (method::MUX_UPLOADS_KEEP, json!({"sessionId": s, "uploadIds": ["u1"]}), "filePut.remote"),
    ];
    // Refused to the Web by message (no reason).
    let defaults = json!({"family": "fagent", "set": {"env": {"T45_PHONE": "1"}}});
    let preset =
        json!({"name": "t45-phone", "set": {"harness": "fagent", "env": {"T45_PHONE": "1"}}});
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
        (method::MUX_PRESETS, preset, "a spawn env is accepted only"),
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
    // A staged upload (`file_put_begin` .. `_status`) not begun for a prompt (`forPrompt`), or
    // without its owner token: refused to every other remote client; the phone stages one as
    // the app does, start to finish, and cancels another.
    let staged = [
        (method::MUX_FILE_PUT_BEGIN, json!({"sessionId": s, "fileName": "a.txt", "size": 2})),
        (method::MUX_FILE_PUT_CHUNK, json!({"sessionId": s, "uploadId": "u1"})),
        (method::MUX_FILE_PUT_FINISH, json!({"sessionId": s, "uploadId": "u1"})),
        (method::MUX_FILE_PUT_CANCEL, json!({"sessionId": s, "uploadId": "u1"})),
        (method::MUX_FILE_PUT_STATUS, json!({"sessionId": s, "uploadId": "u1"})),
    ];
    for (m, params) in &staged {
        for c in [&mut f.web, &mut f.off] {
            let r = c.call(m, params.clone()).await;
            assert!(message(&r).contains("a file is saved for a chat only"), "{m}: {r}");
        }
    }
    let upload =
        |r: &Value| r["result"]["uploadId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    let u = upload(&f.phone.call(method::MUX_FILE_PUT_BEGIN, staged[0].1.clone()).await);
    let chunk = json!({"sessionId": s, "uploadId": u, "offset": 0, "data": "aGk="});
    let r = f.phone.call(method::MUX_FILE_PUT_CHUNK, chunk).await;
    assert_eq!(r["result"]["offset"], json!(2), "the phone's chunk: {r}");
    let r = f.phone.call(method::MUX_FILE_PUT_STATUS, json!({"sessionId": s, "uploadId": u})).await;
    assert_eq!(r["result"]["offset"], json!(2), "the phone's status: {r}");
    let done = json!({"sessionId": s, "uploadId": u, "fileName": "a.txt", "size": 2});
    let r = f.phone.call(method::MUX_FILE_PUT_FINISH, done).await;
    assert!(r.get("error").is_none(), "the phone's finish: {r}");
    let u = upload(&f.phone.call(method::MUX_FILE_PUT_BEGIN, staged[0].1.clone()).await);
    let r = f.phone.call(method::MUX_FILE_PUT_CANCEL, json!({"sessionId": s, "uploadId": u})).await;
    assert!(r.get("error").is_none(), "the phone's cancel: {r}");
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

pub(crate) async fn wait_events(c: &mut Client, s: &str, needle: &str) {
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

/// The person's phone's approver key, enrolled by the person (`_acpmux/approvers_set`), and an
/// expiry for what it signs.
async fn enrolled_approver(person: &mut Client) -> (ring::signature::EcdsaKeyPair, u64) {
    use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair, KeyPair};
    let rng = ring::rand::SystemRandom::new();
    let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng).unwrap();
    let key =
        EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, pkcs8.as_ref(), &rng).unwrap();
    let public: String = key.public_key().as_ref().iter().map(|b| format!("{b:02x}")).collect();
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
    let enroll = json!({"macDevice": "mac-1",
                        "approvers": [{"id": "phone-1", "publicKey": public, "name": "iPhone"}]});
    let r = person.call(method::MUX_APPROVERS_SET, enroll).await;
    assert!(r.get("error").is_none(), "{r}");
    (key, now + 120)
}

#[tokio::test]
async fn the_owners_phone_gives_a_lasting_grant_with_its_signed_answer() {
    let mut f = fixture("lasting").await;
    let (key, exp) = enrolled_approver(&mut f.person).await;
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

/// The folder-trust card an agent's sub-session start raises (`hub/trust_wait.rs`, "Do you trust
/// this folder?"): the owner's phone answers Trust with its signed decision, as the Mac app does.
/// The dashboard token and a phone whose Full access is off, with the same signature, are refused
/// `trust.web_cannot_answer` (`hub/permissions.rs`), and the card stays up for the phone.
#[tokio::test]
async fn the_owners_phone_answers_the_folder_trust_card() {
    let mut f = fixture("trust-card").await;
    let (key, exp) = enrolled_approver(&mut f.person).await;
    let home = f.d.join("home");
    std::fs::create_dir_all(&home).unwrap();
    f.hub.set_trust_gate(Some(acpmux::trust::Paths {
        claude_json: home.join(".claude.json"),
        codex_config: home.join("config.toml"),
        record: home.join("trust.json"),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    }));
    let parent = f.person.started(&f.d, "fagent").await;
    // The parent's agent, through its tools' connection, starts a sub-session in a folder nobody
    // answered for.
    let mut agent = Client::new(&f.hub, Origin::Local, ConnAuth::LocalSocket);
    let token = acpmux::hub::person::caller_token(&parent);
    let caller = json!({"sessionId": parent, "token": token});
    let init = json!({"protocolVersion": 1, "_meta": {"acpmux": {"callerSession": caller}}});
    let r = agent.call("initialize", init).await;
    assert!(r.get("error").is_none(), "{r}");
    let kid = json!({"prompt": "echo hi", "name": "kid", "cwd": f.d.join("outside")});
    let start = agent.send("_acpmux/subsession/start", kid).await;
    let (card, nonce, instance) = pending_ask(&mut f.person, &parent, 0).await;
    let trust = signed(&key, (&instance, &parent, &card, &nonce), "trust", exp);
    for (who, c) in [("the dashboard token", &mut f.web), ("Full access off", &mut f.off)] {
        let r = c.call(method::MUX_PERMISSION_RESPOND, trust.clone()).await;
        assert!(refused_for(&r, "trust.web_cannot_answer"), "{who}: {r}");
    }
    let r = f.phone.call(method::MUX_PERMISSION_RESPOND, trust).await;
    assert!(r.get("error").is_none(), "the phone trusts the folder: {r}");
    let started = agent.reply(start).await;
    assert!(started.get("error").is_none(), "the start goes on: {started}");
    f.hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&f.d);
}

/// The person turns the phone's Full access off on the Mac (`_acpmux/pair_set`) while it is
/// connected: its very next request is refused (`server/pairing.rs` `gate`; the listener closes
/// the connection, `Pairing::ended`), and the connection it opens again is held to the Web's
/// rules. On again, its next connection is the app's.
#[tokio::test]
async fn turning_full_access_off_holds_the_connected_phones_next_request() {
    let mut f = fixture("live-off").await;
    let s = f.phone.started(&f.d, "claude").await;
    let bypass = json!({"sessionId": s, "modeId": "bypassPermissions"});
    let r = f.phone.call(method::SESSION_SET_MODE, bypass.clone()).await;
    assert!(r.get("error").is_none(), "{r}");
    let r = f.phone.call(method::MUX_WORKFLOWS, json!({})).await;
    assert!(r.get("error").is_none(), "{r}");
    let set = |on: bool| json!({"id": f.phone_id, "fullAccess": on});
    let r = f.person.call(method::MUX_PAIR_SET, set(false)).await;
    assert!(r.get("error").is_none(), "{r}");
    let r = f.phone.call(method::MUX_WORKFLOWS, json!({})).await;
    assert_eq!(reason(&r), "device.full_access_changed", "its open connection: {r}");
    let mut again = Client::device(&f.hub, &f.phone_token);
    let r = again.call(method::MUX_WORKFLOWS, json!({})).await;
    assert_eq!(reason(&r), "workflows.remote", "{r}");
    let r = again.prompt(&s, "hi").await;
    assert_eq!(reason(&r), "remote.mode_not_asking", "{r}");
    assert!(message(&r).contains("Full access is off for this phone"), "{r}");
    let r = again.call(method::SESSION_SET_MODE, bypass).await;
    assert_eq!(reason(&r), "remote.mode_not_asking", "{r}");
    let r = f.person.call(method::MUX_PAIR_SET, set(true)).await;
    assert!(r.get("error").is_none(), "{r}");
    let r = Client::device(&f.hub, &f.phone_token).prompt(&s, "hi").await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "on again: {r}");
    f.hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&f.d);
}

/// A turn the phone started with Full access on, in a mode that does not ask, ends when the person
/// turns its Full access off or removes the phone, as the phone's Web turn did before #75573: its
/// Local turn carries the phone (`TurnInfo::device`), which `Hub::hold_policies_again` reads.
#[tokio::test]
async fn turning_full_access_off_or_removing_the_phone_ends_its_running_turn() {
    for (tag, removed) in [("turn-off", false), ("turn-removed", true)] {
        let mut f = fixture(tag).await;
        let s = f.phone.started(&f.d, "claude").await;
        let bypass = json!({"sessionId": s, "modeId": "bypassPermissions"});
        let r = f.phone.call(method::SESSION_SET_MODE, bypass).await;
        assert!(r.get("error").is_none(), "{tag}: {r}");
        let turn = f.phone.send(method::SESSION_PROMPT, prompt(&s, "long-step")).await;
        while f.person.call(method::MUX_INFO, json!({"sessionId": s})).await["result"]["turn"]
            .is_null()
        {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let r = if removed {
            f.person.call(method::MUX_PAIR_REVOKE, json!({"id": f.phone_id})).await
        } else {
            f.person
                .call(method::MUX_PAIR_SET, json!({"id": f.phone_id, "fullAccess": false}))
                .await
        };
        assert!(r.get("error").is_none(), "{tag}: {r}");
        let r = tokio::time::timeout(Duration::from_secs(10), f.phone.reply(turn))
            .await
            .unwrap_or_else(|_| panic!("{tag}: the phone's turn still runs"));
        assert_eq!(r["result"]["stopReason"], "cancelled", "{tag}: {r}");
        f.hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&f.d);
    }
}

/// A prompt the phone queued while served as the app runs as the app only while its Full access
/// holds: turned off, or the phone removed, before its turn comes, it is refused at its dispatch
/// (`Hub::phone_as_app_ended`) and its agent never reads it. Nothing changed, it runs.
#[tokio::test]
async fn a_prompt_the_phone_queued_runs_as_the_app_only_while_its_full_access_holds() {
    for (tag, change) in
        [("queue-kept", None), ("queue-off", Some(false)), ("queue-gone", Some(true))]
    {
        let mut f = fixture(tag).await;
        let s = f.phone.started(&f.d, "fagent").await;
        let fifo = f.d.join("gate");
        assert!(std::process::Command::new("mkfifo").arg(&fifo).status().unwrap().success());
        let gate = format!("gate: {}", fifo.display());
        let busy = f.person.send(method::SESSION_PROMPT, prompt(&s, &gate)).await;
        wait_events(&mut f.person, &s, "before-gate").await;
        let queued = f.phone.send(method::SESSION_PROMPT, prompt(&s, "queued-from-phone")).await;
        wait_events(&mut f.person, &s, "queued-from-phone").await;
        let r = match change {
            None => json!({}),
            Some(true) => f.person.call(method::MUX_PAIR_REVOKE, json!({"id": f.phone_id})).await,
            Some(false) => {
                let off = json!({"id": f.phone_id, "fullAccess": false});
                f.person.call(method::MUX_PAIR_SET, off).await
            }
        };
        assert!(r.get("error").is_none(), "{tag}: {r}");
        tokio::task::spawn_blocking(move || std::fs::write(fifo, "go")).await.unwrap().unwrap();
        assert!(f.person.reply(busy).await.get("error").is_none(), "{tag}");
        let r = f.phone.reply(queued).await;
        let events = f.person.call("_acpmux/events", json!({"sessionId": s, "limit": 500})).await;
        let read = events.to_string().contains("echo: queued-from-phone");
        if change.is_none() {
            assert_eq!(r["result"]["stopReason"], "end_turn", "{tag}: {r}");
            assert!(read, "{tag}: its agent read it: {events}");
        } else {
            assert_eq!(reason(&r), "remote.full_access_ended", "{tag}: {r}");
            assert!(!read, "{tag}: its agent read it: {events}");
        }
        f.hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&f.d);
    }
}

/// The Mac app issues the phone a new credential at each launch and sync reconnect: a new record
/// replaces the old one and keeps its Full access. A prompt the phone queued under the old one is
/// still that phone's (`Pairing::current_phone`): it runs while Full access stays on, and is
/// refused once the phone is removed after the reissue, also when it is paired again.
#[tokio::test]
async fn a_prompt_the_phone_queued_outlives_its_credential_being_reissued() {
    for (tag, removed) in [("reissue-kept", false), ("reissue-gone", true)] {
        let mut f = fixture(tag).await;
        let s = f.phone.started(&f.d, "fagent").await;
        let fifo = f.d.join("gate");
        assert!(std::process::Command::new("mkfifo").arg(&fifo).status().unwrap().success());
        let gate = format!("gate: {}", fifo.display());
        let busy = f.person.send(method::SESSION_PROMPT, prompt(&s, &gate)).await;
        wait_events(&mut f.person, &s, "before-gate").await;
        let _queued = f.phone.send(method::SESSION_PROMPT, prompt(&s, "queued-from-phone")).await;
        wait_events(&mut f.person, &s, "queued-from-phone").await;
        let (again, _) = f.hub.pairing.issue_phone("phone-iphone").unwrap();
        assert_ne!(again.id, f.phone_id, "{tag}: a new record");
        let now = f.hub.pairing.current_phone(&f.phone_id);
        assert_eq!(now.as_deref(), Some(again.id.as_str()), "{tag}: the old id reads as the new");
        assert!(f.hub.pairing.full_access(&again.id), "{tag}: the new record keeps Full access");
        if removed {
            let r = f.person.call(method::MUX_PAIR_REVOKE, json!({"id": again.id})).await;
            assert!(r.get("error").is_none(), "{tag}: {r}");
            drop(f.hub.pairing.issue_phone("phone-iphone").unwrap());
        }
        tokio::task::spawn_blocking(move || std::fs::write(fifo, "go")).await.unwrap().unwrap();
        assert!(f.person.reply(busy).await.get("error").is_none(), "{tag}");
        let ended = if removed { "remote.full_access_ended" } else { "echo: queued-from-phone" };
        wait_events(&mut f.person, &s, ended).await;
        let events = f.person.call("_acpmux/events", json!({"sessionId": s, "limit": 500})).await;
        let read = events.to_string().contains("echo: queued-from-phone");
        assert_eq!(read, !removed, "{tag}: whether its agent read it: {events}");
        f.hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&f.d);
    }
}

/// A turn the phone runs as the app, in a mode that does not ask, goes on when the Mac app issues
/// the phone a new credential and then another device's Full access goes off: the policies held
/// again (`Hub::hold_policies_again`) read the phone's replaced id as its record now.
#[tokio::test]
async fn a_phones_running_turn_outlives_its_credential_being_reissued() {
    let mut f = fixture("reissue-turn").await;
    let s = f.phone.started(&f.d, "claude").await;
    let bypass = json!({"sessionId": s, "modeId": "bypassPermissions"});
    let r = f.phone.call(method::SESSION_SET_MODE, bypass).await;
    assert!(r.get("error").is_none(), "{r}");
    let _turn = f.phone.send(method::SESSION_PROMPT, prompt(&s, "long-step")).await;
    let running = |r: &Value| !r["result"]["turn"].is_null();
    while !running(&f.person.call(method::MUX_INFO, json!({"sessionId": s})).await) {
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    drop(f.hub.pairing.issue_phone("phone-iphone").unwrap());
    let r = f.person.call(method::MUX_PAIR_REVOKE, json!({"id": f.off_id})).await;
    assert!(r.get("error").is_none(), "{r}");
    for _ in 0..50 {
        let r = f.person.call(method::MUX_INFO, json!({"sessionId": s})).await;
        assert!(running(&r), "the phone's turn ended: {}", r["result"]["lastTurn"]);
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    f.hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&f.d);
}

/// A steer the phone sent as the app that Claude Code reads only after the person's turn it went
/// into ended starts the agent's own next turn, the phone's (`Hub::carried_turn`). The phone's Full
/// access went off before that turn starts, so it is cancelled at its start (`start_carried`), as a
/// prompt the phone queued is refused; the person's own turn ends as it would.
#[tokio::test]
async fn a_carried_turn_on_the_phones_steer_ends_once_its_full_access_went_off() {
    let mut f = fixture("carried-off").await;
    let s = f.person.started(&f.d, "claude").await;
    let gates = f.d.join("gates");
    let gated = format!("gated: {}", gates.display());
    let turn = f.person.send(method::SESSION_PROMPT, prompt(&s, &gated)).await;
    wait_events(&mut f.person, &s, "gated turn 1").await;
    let steer = json!({"sessionId": s, "prompt": [{"type": "text", "text": "PHONE-STEER"}],
                       "_meta": {"acpmux": {"promptId": "p-phone", "steer": true}}});
    let _steer = f.phone.send(method::SESSION_PROMPT, steer).await;
    // Written to Claude Code's stdin, where it waits for the gate (`fake_claude.py` "gated").
    let written = |e: &acpmux::store::EventRecord| {
        e.kind == "claude.stdin" && e.msg.to_string().contains("PHONE-STEER")
    };
    let mut on_stdin = false;
    for _ in 0..400 {
        on_stdin = f.hub.events(&s, 0, 10_000).unwrap().iter().any(written);
        if on_stdin {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert!(on_stdin, "the phone's steer never reached Claude Code");
    tokio::time::sleep(Duration::from_millis(200)).await;
    let off = json!({"id": f.phone_id, "fullAccess": false});
    let r = f.person.call(method::MUX_PAIR_SET, off).await;
    assert!(r.get("error").is_none(), "{r}");
    let open = |n: u32, how: &str| {
        let tmp = gates.with_extension(format!("{n}.tmp"));
        std::fs::write(&tmp, how).unwrap();
        std::fs::rename(&tmp, format!("{}.{n}", gates.display())).unwrap();
    };
    open(1, "end");
    let r = f.person.reply(turn).await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "the person's turn: {r}");
    wait_events(&mut f.person, &s, "remote_floor_cancel").await;
    let events = f.person.call("_acpmux/events", json!({"sessionId": s, "limit": 500})).await;
    let mux = |kind: &str| -> Vec<Value> {
        let all = events["result"]["events"].as_array().cloned().unwrap_or_default();
        all.into_iter().filter(|e| e["kind"] == kind).map(|e| e["msg"].clone()).collect()
    };
    let started = mux("turn_started");
    let carried = started.iter().find(|t| !t["carried"].is_null()).expect("a carried turn");
    let cancels = mux("remote_floor_cancel");
    assert_eq!(cancels.len(), 1, "{cancels:?}");
    assert_eq!(cancels[0]["reason"], "remote.full_access_ended", "{cancels:?}");
    assert_eq!(cancels[0]["turnId"], carried["turnId"], "the carried turn: {started:?}");
    open(2, "end");
    f.hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&f.d);
}

/// A Stop sent on a phone's connection that runs nothing more is refused, never run, as its
/// requests are (`requests.rs` `handle_notification`, `pairing.rs` `device_refusal`): one on a
/// credential the Mac app replaced since (a newer one issued), where the phone's bypass turn, still
/// its own, goes on; one after the person turned its Full access off (the policy hold ends its
/// turn on this unsandboxed agent by itself, `remote.unsandboxed_agent`); and one on the
/// connection of a phone the person removed. Without the refusal the Stop runs as the app's and
/// no `_acpmux/cancel_refused` comes.
#[tokio::test]
async fn a_stop_on_a_replaced_or_removed_phones_connection_is_refused() {
    let cases = [
        ("stop-replaced", "device.replaced", true),
        ("stop-off", "device.full_access_changed", false),
        ("stop-removed", "device.revoked", false),
    ];
    for (tag, refusal, goes_on) in cases {
        let mut f = fixture(tag).await;
        let s = f.phone.started(&f.d, "claude").await;
        if tag != "stop-off" {
            let bypass = json!({"sessionId": s, "modeId": "bypassPermissions"});
            let r = f.phone.call(method::SESSION_SET_MODE, bypass).await;
            assert!(r.get("error").is_none(), "{tag}: {r}");
        }
        let _turn = f.phone.send(method::SESSION_PROMPT, prompt(&s, "long-step")).await;
        let running = |r: &Value| !r["result"]["turn"].is_null();
        while !running(&f.person.call(method::MUX_INFO, json!({"sessionId": s})).await) {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let r = match tag {
            "stop-replaced" => {
                drop(f.hub.pairing.issue_phone("phone-iphone").unwrap());
                json!({})
            }
            "stop-off" => {
                let off = json!({"id": f.phone_id, "fullAccess": false});
                f.person.call(method::MUX_PAIR_SET, off).await
            }
            _ => f.person.call(method::MUX_PAIR_REVOKE, json!({"id": f.phone_id})).await,
        };
        assert!(r.get("error").is_none(), "{tag}: {r}");
        let stop = Message::notification(method::SESSION_CANCEL, json!({"sessionId": s}));
        f.phone.0.send(stop.to_line()).await.unwrap();
        let refused = loop {
            let line = tokio::time::timeout(Duration::from_secs(30), f.phone.1.recv())
                .await
                .unwrap_or_else(|_| panic!("{tag}: no refusal of the Stop"))
                .expect("the connection stays open");
            let v: Value = serde_json::from_str(&line).unwrap();
            if v["method"] == "_acpmux/cancel_refused" {
                break v;
            }
        };
        assert_eq!(refused["params"]["reason"], refusal, "{tag}: {refused}");
        if goes_on {
            for _ in 0..25 {
                let r = f.person.call(method::MUX_INFO, json!({"sessionId": s})).await;
                assert!(running(&r), "{tag}: the Stop ran: {}", r["result"]["lastTurn"]);
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        }
        f.hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&f.d);
    }
}

/// MDM (or the team policy) turning `sessions.allowFullAccess` off holds the owner's phone as it
/// holds the Mac app: no switch into a mode that skips approvals, no approve-all start.
#[tokio::test]
async fn mdm_turning_full_access_off_still_holds_the_owners_phone() {
    let mut f = fixture("mdm").await;
    let s = f.phone.started(&f.d, "claude").await;
    f.hub.apply_full_access_push(Some(false)).await;
    let bypass = json!({"sessionId": s, "modeId": "bypassPermissions"});
    let r = f.phone.call(method::SESSION_SET_MODE, bypass).await;
    assert_eq!(reason(&r), "full_access_off", "{r}");
    let mut approve_all = start(&f.d, "fagent");
    approve_all["_meta"]["acpmux"]["policy"] = json!("approve-all");
    let r = f.phone.call(method::SESSION_NEW, approve_all).await;
    assert_eq!(reason(&r), "full_access_off", "{r}");
    f.hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&f.d);
}

/// No other paired device gets the Mac app's rules, its Full access on or not: a client machine
/// with Full access on, through a peer for its Web client (`via: web`), and a read-only machine
/// are held to the Web's rules; a removed phone's connection closes and its credential is dead.
/// Neither the phone nor any of them turns a device's Full access on or issues a phone credential.
#[tokio::test]
async fn no_other_paired_device_gets_the_apps_rules() {
    let mut f = fixture("others").await;
    let (machine, machine_token) =
        f.hub.pairing.issue("mac-mini", acpmux::pairing::Role::Client).unwrap();
    f.hub.pairing.set_full_access(&machine.id, true).unwrap();
    let mut machine = Client::device(&f.hub, &machine_token);
    let (_, viewer_token) = f.hub.pairing.issue("viewer", acpmux::pairing::Role::ReadOnly).unwrap();
    let mut viewer = Client::device(&f.hub, &viewer_token);
    let via_web = json!({"_meta": {"acpmux": {"via": "web"}}});
    let r = machine.call(method::MUX_WORKFLOWS, via_web).await;
    assert_eq!(reason(&r), "workflows.remote", "a client machine for its Web client: {r}");
    let r = viewer.call(method::MUX_WORKFLOWS, json!({})).await;
    assert_eq!(reason(&r), "read_only", "a read-only machine: {r}");
    // The person's own acts stay the person's, on this Mac's socket.
    let on = json!({"id": f.off_id, "fullAccess": true});
    let r = f.phone.call(method::MUX_PAIR_SET, on).await;
    assert!(message(&r).contains("local socket only"), "{r}");
    assert!(!f.hub.pairing.full_access(&f.off_id), "the phone turned Full access on");
    let issue = json!({"name": "another-phone", "role": "phone"});
    let r = f.phone.call(method::MUX_PAIR_ISSUE, issue).await;
    assert!(message(&r).contains("local socket only"), "{r}");
    // Removed: its credential opens no connection, its open one gets the Web rules at its next
    // request, and the listener's watcher that closes that connection (`server/mod.rs`) wakes.
    let (removed, removed_token) = f.hub.pairing.issue_phone("phone-removed").unwrap();
    let mut gone = Client::device(&f.hub, &removed_token);
    let r = gone.call(method::MUX_WORKFLOWS, json!({})).await;
    assert!(r.get("error").is_none(), "{r}");
    f.hub.pairing.revoke(&removed.id).unwrap();
    assert!(f.hub.pairing.device_for(&removed_token).is_none(), "a removed phone's credential");
    let r = gone.call(method::MUX_WORKFLOWS, json!({})).await;
    assert!(r.get("error").is_some(), "a removed phone's open connection: {r}");
    let closes = f.hub.pairing.ended(&removed.id, true);
    assert!(
        tokio::time::timeout(Duration::from_secs(10), closes).await.is_ok(),
        "the close watcher of a removed phone's connection never woke"
    );
    f.hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&f.d);
}

/// A one-tap answer (`choiceId`, `hub/ask_choices.rs`) carries its device only from the owner's
/// phone as the app (`requests/permission_respond.rs`): a phone the owner's peer daemon vouches
/// for, with Full access, stays held to the whole Web check at the answer, as before T45. Here
/// that is D13: a Claude chat this Mac started takes no remote device's answer.
#[tokio::test]
async fn a_vouched_phones_one_tap_answer_keeps_the_whole_web_check() {
    let mut f = fixture("vouched-tap").await;
    // In a mode that asks, so the turn's ask waits for an answer.
    let mut asking = start(&f.d, "claude");
    asking["_meta"]["acpmux"]["mode"] = json!("default");
    let r = f.person.call(method::SESSION_NEW, asking).await;
    let s = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    let mut turns = Client::new(&f.hub, Origin::Local, ConnAuth::LocalSocket);
    let _turn = turns.send(method::SESSION_PROMPT, prompt(&s, "always-ask")).await;
    let (pid, _, _) = pending_ask(&mut f.person, &s, 0).await;
    let mut peer = Client::new(&f.hub, Origin::Peer, ConnAuth::PeerToken);
    let owner_phone = json!({"device": "dv_phone", "fullAccess": true, "epoch": 1});
    let tap = json!({"sessionId": s, "permissionId": pid, "choiceId": "allow_once",
                     "_meta": {"acpmux": {"via": "web", "ownerPhone": owner_phone}}});
    let r = peer.call(method::MUX_PERMISSION_RESPOND, tap).await;
    assert_eq!(reason(&r), "remote.local_claude_session", "{r}");
    f.hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&f.d);
}
