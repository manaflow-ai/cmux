//! Lawrence, 2026-10-13: "remote connection must be authed, and should be
//! able to pretty much use yolo mode". An authenticated remote (Web)
//! connection drives Codex through the in-process bridge (`codex
//! app-server`, `codex_app_server.rs`). A chat it starts has its own `ask`
//! policy, which holds the chat in a mode that asks (#23572): only a paired
//! machine the person let run chats in Full access moves it out (Leo: "#2
//! seems reasonable i think... it's a gate that you can enable for your
//! phone, which is an attack vector you opt in to"; `crate::remote_guard_codex_bridge::pairing`). The
//! codex-acp adapter stays refused on the Web, and a connection that proved
//! nothing gets no session at all.
#![cfg(unix)]

use crate::daemon_env;
// This process runs stand-in agents (the fake agents under tests/).

use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::pairing::Role;
use acpmux::rpc::Message;
use acpmux::server::{ConnAuth, Origin, serve_connection_authed, serve_connection_device};
use serde_json::{Value, json};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const FAKE_APP_SERVER: &str =
    concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_codex_app_server.py");
const FAKE_AGENT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");

fn dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("acb-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(d.join("work")).unwrap();
    std::fs::canonicalize(&d).unwrap()
}

/// `bridge`: a program named `codex` run as `codex app-server` (the fake
/// app-server), so acpmux bridges it in process. `adapter`: the fake ACP
/// agent as the codex-acp adapter (family codex).
fn hub(d: &Path) -> Arc<Hub> {
    hub_with(d, json!({}))
}

/// [`hub`] with `extra` merged into its config.
fn hub_with(d: &Path, extra: Value) -> Arc<Hub> {
    let codex = d.join("bin").join("codex");
    std::fs::create_dir_all(codex.parent().unwrap()).unwrap();
    std::fs::write(
        &codex,
        format!("#!/bin/sh\nexec python3 {} \"$@\"\n", daemon_env::sh_quote(FAKE_APP_SERVER)),
    )
    .unwrap();
    std::fs::set_permissions(&codex, std::fs::Permissions::from_mode(0o755)).unwrap();
    let mut config = json!({
        "harnesses": {
            "bridge": {"argv": [codex.clone(), "app-server"]},
            "bridge-held": {"argv": [codex.clone(), "app-server"],
                            "env": {"FAKE_CODEX_HOLD_SUGGESTIONS": "1"}},
            "bridge-asks": {"argv": [codex.clone(), "app-server"],
                            "env": {"FAKE_CODEX_APPROVALS": "1"}},
            "bridge-placeholder": {"argv": [d.join("missing/codex"), "app-server"]},
            "adapter": {"argv": ["python3", FAKE_AGENT, "codex-acp"], "family": "codex"},
        },
        "defaults": {
            "bridge-placeholder": {"env": {"CODEX_PATH": codex}}
        },
        "defaultHarness": "bridge",
        "permissionPolicy": "ask",
        "webRoots": [d.join("work")],
    });
    for (k, v) in extra.as_object().unwrap() {
        config[k] = v.clone();
    }
    let mut cfg: Config = serde_json::from_value(config).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

const PERSON_KEY: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

/// A connection, and the `_meta.acpmux.via` its requests carry (a paired
/// machine forwarding for its own Web client says `web`).
struct Client(mpsc::Sender<String>, mpsc::Receiver<String>, i64, Option<&'static str>);

impl Client {
    /// A connection with the proof `auth` (a WebSocket's listener token is
    /// `ConnAuth::ListenerToken`).
    fn new(hub: &Arc<Hub>, origin: Origin, auth: ConnAuth) -> Self {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_authed(hub.clone(), in_rx, out_tx, origin, auth));
        Client(in_tx, out_rx, 0, None)
    }

    /// A newly paired `client` machine named `name` (its Full-access setting
    /// off) and a connection that presented its credential, forwarding for
    /// its Web client when `via_web`.
    fn paired(hub: &Arc<Hub>, name: &str, via_web: bool) -> (String, Self) {
        let (device, token) = hub.pairing.issue(name, Role::Client).unwrap();
        (device.id, Self::device(hub, &token, via_web))
    }

    /// Another connection with the credential `token`.
    fn device(hub: &Arc<Hub>, token: &str, via_web: bool) -> Self {
        let proof = hub.pairing.device_for(token).expect("a live credential");
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_device(hub.clone(), in_rx, out_tx, proof));
        Client(in_tx, out_rx, 0, via_web.then_some("web"))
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

    async fn call(&mut self, m: &str, mut params: Value) -> Value {
        self.2 += 1;
        let id = self.2;
        if let Some(via) = self.3 {
            let meta = params.as_object_mut().unwrap().entry("_meta").or_insert(json!({}));
            let mux = meta.as_object_mut().unwrap().entry("acpmux").or_insert(json!({}));
            mux["via"] = json!(via);
        }
        self.0.send(Message::request(id, m, params).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.1.recv())
                .await
                .expect("an answer in time")
                .expect("the connection stays open");
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                return v;
            }
        }
    }

    async fn new_on(&mut self, d: &Path, harness: &str) -> Value {
        self.call(
            "session/new",
            json!({"cwd": d.join("work"), "mcpServers": [], "_meta": {"acpmux": {"harness": harness}}}),
        )
        .await
    }
}

fn err(v: &Value) -> String {
    v["error"]["message"].as_str().unwrap_or_default().to_owned()
}

/// A new bridge chat on `c`; its id.
async fn bridge_chat(c: &mut Client, d: &Path) -> String {
    let created = c.new_on(d, "bridge").await;
    created["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{created}")).to_owned()
}

/// A bridge chat on `harness` whose log a test compares before and after a step: its prompt
/// suggestions off. The bridge asks the app-server for a suggestion once each turn completes
/// (`codex_app_server.rs` `translator`), and that answer lands in the chat's log whenever the
/// app-server sends it, after the prompt's own answer on a loaded machine (CI 43016464077: a
/// `thread/fork`'s answer between the snapshot and its compare). Off, nothing the chat asked is
/// still in flight once its prompt answers. Settings that turn suggestions off answer so. `c`
/// starts the chat; the person turns them off (a chat's option is the person's to change).
async fn compared_bridge_chat(
    c: &mut Client,
    person: &mut Client,
    d: &Path,
    harness: &str,
) -> String {
    let created = c.new_on(d, harness).await;
    let id = created["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{created}"));
    let off = json!({"sessionId": id, "configId": "prompt-suggestions", "value": "off"});
    let r = person.call("session/set_config_option", off).await;
    assert!(r.get("error").is_none() || err(&r).contains("off in settings"), "{r}");
    id.to_owned()
}

/// What `id`'s chat asked its app-server that the app-server has not answered: the ids of its
/// requests (`codex.stdin` lines with a method and an id) without a `codex.response`.
fn unanswered(hub: &Hub, id: &str) -> Vec<Value> {
    let log = hub.events(id, 0, 10_000).unwrap();
    let mut asked = Vec::new();
    let mut answered = Vec::new();
    for event in &log {
        let line = &event.msg["params"];
        match event.kind.as_str() {
            "codex.stdin" if line.get("method").is_some() && line.get("id").is_some() => {
                asked.push(line["id"].clone())
            }
            "codex.response" => answered.push(line["id"].clone()),
            _ => {}
        }
    }
    asked.retain(|id| !answered.contains(id));
    asked
}

fn prompt(s: &str) -> Value {
    json!({"sessionId": s, "prompt": [{"type": "text", "text": "hi"}]})
}

fn full_access(s: &str) -> Value {
    json!({"sessionId": s, "modeId": "agent-full-access"})
}

/// The chat's own `ask` policy held its mode (`hub/policy_mode.rs`).
fn held(r: &Value) -> bool {
    r["error"]["data"]["reason"] == "policy_mode"
}

fn mode_now(hub: &Hub, s: &str) -> Value {
    hub.resolve(s).unwrap().meta().modes.unwrap_or_default()["currentModeId"].clone()
}

async fn set_full_access(c: &mut Client, id: &str, on: bool) -> Value {
    c.call("_acpmux/pair_set", json!({"id": id, "fullAccess": on})).await
}

/// The person issues a phone's own credential (`_acpmux/pair_issue` role
/// `phone`), as the Mac app does for a phone paired with its mobile host.
async fn issue_phone(person: &mut Client, name: &str) -> (String, String) {
    let r = person.call("_acpmux/pair_issue", json!({"name": name, "role": "phone"})).await;
    let id = r["result"]["deviceId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    (id, r["result"]["token"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned())
}

/// What the Mac's mobile host sends for a phone's request its own phone
/// filter refuses (cmux-mobile-host `acpmux_policy.rs`): run it only when a
/// paired device's Full-access setting covers it.
fn marked(mut params: Value) -> Value {
    params["_meta"] = json!({"acpmux": {"requireFullAccess": true}});
    params
}

/// The shared dashboard token names no machine, so no setting covers it: the
/// chat it starts stays in a mode that asks. A paired machine with the
/// setting off is held the same way; once the person turns it on, that
/// machine's next request drives the bridge in every mode, Full access too.
#[tokio::test]
async fn a_paired_device_drives_the_codex_bridge_in_full_access_only_with_its_setting() {
    let d = dir("full");
    let hub = hub(&d);
    let mut web = Client::new(&hub, Origin::Web, ConnAuth::ListenerToken);
    let s = bridge_chat(&mut web, &d).await;
    let r = web.call("session/set_mode", full_access(&s)).await;
    assert!(held(&r), "the shared token: {r}");
    let (id, mut phone) = Client::paired(&hub, "phone", true);
    let s = bridge_chat(&mut phone, &d).await;
    let r = phone.call("session/set_mode", full_access(&s)).await;
    assert!(held(&r), "setting off: {r}");
    let r = phone
        .call(
            "session/set_config_option",
            json!({"sessionId": s, "configId": "mode", "value": "agent-full-access"}),
        )
        .await;
    assert!(held(&r), "setting off, as a config option: {r}");
    let mut person = Client::person(&hub).await;
    let on = set_full_access(&mut person, &id, true).await;
    assert_eq!(on["result"]["device"]["full_access"], true, "{on}");
    let allows = on["result"]["allows"].as_str().unwrap_or_default();
    assert!(allows.contains("phone") && allows.contains("without asking"), "{on}");
    let list = person.call("_acpmux/pair_list", json!({})).await;
    assert_eq!(list["result"]["devices"][0]["full_access"], true, "{list}");
    for mode in ["agent-full-access", "agent", "read-only", "ask"] {
        let r = phone.call("session/set_mode", json!({"sessionId": s, "modeId": mode})).await;
        assert!(r.get("error").is_none(), "{mode}: {r}");
        let r = phone
            .call(
                "session/prompt",
                json!({"sessionId": s, "prompt": [{"type": "text", "text": "hi"}]}),
            )
            .await;
        assert_eq!(r["result"]["stopReason"], "end_turn", "{mode}: {r}");
    }
    // A model or mode set through a config option passes too.
    let r = phone
        .call(
            "session/set_config_option",
            json!({"sessionId": s, "configId": "mode", "value": "agent-full-access"}),
        )
        .await;
    assert!(r.get("error").is_none(), "{r}");
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn a_remote_codex_bridge_validates_the_effective_codex_path() {
    let d = dir("effective-path");
    let hub = hub(&d);
    let mut web = Client::new(&hub, Origin::Web, ConnAuth::ListenerToken);
    let created = web.new_on(&d, "bridge-placeholder").await;
    let session = created["result"]["sessionId"]
        .as_str()
        .unwrap_or_else(|| panic!("valid CODEX_PATH was refused: {created}"));
    let reply = web
        .call(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]}),
        )
        .await;
    assert_eq!(reply["result"]["stopReason"], "end_turn", "{reply}");
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn the_codex_acp_adapter_stays_refused_on_the_web() {
    let d = dir("adapter");
    let hub = hub(&d);
    let mut web = Client::new(&hub, Origin::Web, ConnAuth::ListenerToken);
    let r = web.new_on(&d, "adapter").await;
    assert!(err(&r).contains("no reviewed asking mode"), "{r}");
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn an_unauthenticated_connection_gets_no_bridge_session() {
    let d = dir("none");
    let hub = hub(&d);
    let mut none = Client::new(&hub, Origin::Web, ConnAuth::None);
    let r = none.new_on(&d, "bridge").await;
    assert_eq!(r["error"]["code"], json!(acpmux::server::conn_auth::UNAUTHENTICATED), "{r}");
    let _ = std::fs::remove_dir_all(&d);
}

/// The unix socket (the CLI, scripts, agents) and a peer forwarding its own
/// unix socket client still need the person key for a mode that does not
/// ask, the setting or not. A peer forwarding for its own Web client is held
/// to the Web's rules: refused on a peer token, which names no machine, and
/// on a paired machine with the setting off; allowed once it is on.
#[tokio::test]
async fn the_unix_socket_and_a_peers_local_client_still_need_the_person() {
    let d = dir("person");
    let hub = hub(&d);
    let mut web = Client::new(&hub, Origin::Web, ConnAuth::ListenerToken);
    let s = bridge_chat(&mut web, &d).await;
    let widen = full_access(&s);
    let mut local = Client::new(&hub, Origin::Local, ConnAuth::LocalSocket);
    let r = local.call("session/set_mode", widen.clone()).await;
    assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "unix socket: {r}");
    let mut peer = Client::new(&hub, Origin::Peer, ConnAuth::PeerToken);
    let r = peer.call("session/set_mode", widen.clone()).await;
    assert_eq!(
        r["error"]["data"]["reason"], "permission.person_required",
        "peer without via web: {r}"
    );
    let mut via_web = widen.clone();
    via_web["_meta"] = json!({"acpmux": {"via": "web"}});
    let r = peer.call("session/set_mode", via_web).await;
    assert!(held(&r), "a peer token via web: {r}");
    let (id, mut laptop) = Client::paired(&hub, "laptop", true);
    let r = laptop.call("session/set_mode", widen.clone()).await;
    assert!(held(&r), "a paired machine via web, setting off: {r}");
    let mut person = Client::person(&hub).await;
    let on = set_full_access(&mut person, &id, true).await;
    assert!(on.get("error").is_none(), "{on}");
    let token = hub.pairing.issue("laptop-cli", Role::Client).unwrap().1;
    let laptop_cli_id = hub.pairing.device_for(&token).unwrap().id;
    let on = set_full_access(&mut person, &laptop_cli_id, true).await;
    assert!(on.get("error").is_none(), "{on}");
    let mut own = Client::device(&hub, &token, false);
    let r = own.call("session/set_mode", widen.clone()).await;
    assert_eq!(
        r["error"]["data"]["reason"], "permission.person_required",
        "a paired machine with the setting, for its own unix socket client: {r}"
    );
    let r = laptop.call("session/set_mode", widen).await;
    assert!(r.get("error").is_none(), "a paired machine via web, setting on: {r}");
    assert_eq!(mode_now(&hub, &s), "agent-full-access");
    let _ = std::fs::remove_dir_all(&d);
}

/// The setting is per machine: one paired machine with it on moves its chat
/// out of the asking modes; another, without it, is refused on its own chat
/// and on the first machine's.
#[tokio::test]
async fn a_paired_device_without_the_setting_stays_refused_while_one_with_it_is_allowed() {
    let d = dir("two");
    let hub = hub(&d);
    let (with_id, mut with) = Client::paired(&hub, "with", true);
    let (_, mut without) = Client::paired(&hub, "without", true);
    let mut person = Client::person(&hub).await;
    let on = set_full_access(&mut person, &with_id, true).await;
    assert!(on.get("error").is_none(), "{on}");
    let mine = bridge_chat(&mut without, &d).await;
    let r = without.call("session/set_mode", full_access(&mine)).await;
    assert!(held(&r), "without, its own chat: {r}");
    let theirs = bridge_chat(&mut with, &d).await;
    let r = without.call("session/set_mode", full_access(&theirs)).await;
    assert!(held(&r), "without, the other machine's chat: {r}");
    let r = with.call("session/set_mode", full_access(&theirs)).await;
    assert!(r.get("error").is_none(), "with: {r}");
    let r = with.call("session/set_mode", full_access(&mine)).await;
    assert!(r.get("error").is_none(), "with, the other machine's chat: {r}");
    // A chat in Full access by the setting is driven only by a request it covers: not the
    // shared token, not the machine without it.
    let mut web = Client::new(&hub, Origin::Web, ConnAuth::ListenerToken);
    for (who, c) in [("the shared token", &mut web), ("without", &mut without)] {
        let r = c.call("session/prompt", prompt(&mine)).await;
        assert_eq!(r["error"]["data"]["reason"], "remote.full_access_device", "{who}: {r}");
    }
    let r = with.call("session/prompt", prompt(&mine)).await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "with: {r}");
    // Nor do they change its turn or queue.
    for (m, params) in [
        ("session/cancel", json!({"sessionId": mine})),
        (
            "_acpmux/queue_edit",
            json!({"sessionId": mine, "promptId": "p", "op": "move", "index": 0}),
        ),
        ("_acpmux/queue_edit", json!({"sessionId": mine, "promptId": "p", "op": "resume"})),
        ("_acpmux/queue_remove", json!({"sessionId": mine, "promptId": "p"})),
    ] {
        let r = web.call(m, params.clone()).await;
        assert_eq!(r["error"]["data"]["reason"], "remote.full_access_device", "{m}: {r}");
        let r = with.call(m, params).await;
        assert_ne!(r["error"]["data"]["reason"], "remote.full_access_device", "with, {m}: {r}");
    }
    // Nothing else: deny-all still holds a chat, and a chat started on this
    // machine keeps the mode its own policy holds.
    let locked = with
        .call(
            "session/new",
            json!({"cwd": d.join("work"), "mcpServers": [], "policy": "deny-all", "_meta": {"acpmux": {"harness": "bridge"}}}),
        )
        .await;
    let locked = locked["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{locked}"));
    let r = with.call("session/set_mode", full_access(locked)).await;
    assert!(held(&r), "deny-all: {r}");
    let mut local = Client::new(&hub, Origin::Local, ConnAuth::LocalSocket);
    let own = local
        .call(
            "session/new",
            json!({"cwd": d.join("work"), "mcpServers": [], "policy": "ask", "_meta": {"acpmux": {"harness": "bridge"}}}),
        )
        .await;
    let own = own["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{own}"));
    let r = with.call("session/set_mode", full_access(own)).await;
    assert!(held(&r), "a chat started on this machine: {r}");
    let _ = std::fs::remove_dir_all(&d);
}

/// Turning the setting off, or revoking the machine, counts for the same
/// connection's next request, with no reconnect: the switch is refused, and
/// the chat it had moved is back in its policy's mode before the Mac's
/// request is answered.
#[tokio::test]
async fn turning_the_setting_off_or_revoking_the_machine_counts_for_its_next_request() {
    let d = dir("revoke");
    let hub = hub(&d);
    let (id, mut phone) = Client::paired(&hub, "phone", true);
    let s = bridge_chat(&mut phone, &d).await;
    let mut person = Client::person(&hub).await;
    assert!(set_full_access(&mut person, &id, true).await.get("error").is_none());
    let r = phone.call("session/set_mode", full_access(&s)).await;
    assert!(r.get("error").is_none(), "{r}");
    // Off narrows: any unix socket client may turn it off.
    let mut local = Client::new(&hub, Origin::Local, ConnAuth::LocalSocket);
    let off = set_full_access(&mut local, &id, false).await;
    assert_eq!(off["result"]["device"]["full_access"], false, "{off}");
    assert_eq!(off["result"]["held_again"], 1, "{off}");
    assert_eq!(mode_now(&hub, &s), "ask", "the chat is back in its policy's mode");
    let r = phone.call("session/set_mode", full_access(&s)).await;
    assert!(held(&r), "after off: {r}");
    // The chat asks again, so the machine still drives it there.
    let r = phone.call("session/prompt", prompt(&s)).await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "after off, in ask: {r}");
    assert!(set_full_access(&mut person, &id, true).await.get("error").is_none());
    let r = phone.call("session/set_mode", full_access(&s)).await;
    assert!(r.get("error").is_none(), "on again: {r}");
    let revoked = local.call("_acpmux/pair_revoke", json!({"id": id})).await;
    assert!(revoked.get("error").is_none(), "{revoked}");
    assert_eq!(mode_now(&hub, &s), "ask", "revoked: the chat is back in its policy's mode");
    let r = phone.call("session/set_mode", full_access(&s)).await;
    assert!(held(&r), "after revoke: {r}");
    let _ = std::fs::remove_dir_all(&d);
}

/// Only the person turns the setting on, on this machine's unix socket, and
/// only for a live `client` machine: not an agent on the socket, not a Web
/// or peer connection, not a read-only machine.
#[tokio::test]
async fn only_the_person_turns_the_setting_on_for_a_client_machine() {
    let d = dir("set");
    let hub = hub(&d);
    let (id, mut phone) = Client::paired(&hub, "phone", true);
    let mut local = Client::new(&hub, Origin::Local, ConnAuth::LocalSocket);
    let r = set_full_access(&mut local, &id, true).await;
    assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "{r}");
    let r = set_full_access(&mut phone, &id, true).await;
    assert!(err(&r).contains("local socket only"), "{r}");
    let mut web = Client::new(&hub, Origin::Web, ConnAuth::ListenerToken);
    let r = set_full_access(&mut web, &id, true).await;
    assert!(err(&r).contains("local socket only"), "{r}");
    let mut person = Client::person(&hub).await;
    let watcher = hub.pairing.issue("watcher", Role::ReadOnly).unwrap().0;
    let r = set_full_access(&mut person, &watcher.id, true).await;
    assert_eq!(r["error"]["data"]["reason"], "full_access_role", "{r}");
    let r = set_full_access(&mut person, "nobody", true).await;
    assert_eq!(r["error"]["data"]["reason"], "not_found", "{r}");
    assert!(!hub.pairing.full_access(&id) && !hub.pairing.full_access(&watcher.id));
    let _ = std::fs::remove_dir_all(&d);
}

/// A phone pairs with the Mac app, whose mobile host (cmux-mobile-host)
/// splices the phone's `acpmux` channel to this daemon. With the phone's own
/// `phone` credential in place of the shared dashboard token, the connection
/// names that phone, so the per-device setting covers it. A new phone starts
/// with it on, and then it is held to the Mac app's rules (T45); once the
/// person turns it off, the phone is held to every Web rule and refused Full
/// access; on again, it is allowed. A request the mobile host marks (what its
/// phone filter refused before) runs only when the setting covers it,
/// whatever the chat.
#[tokio::test]
async fn a_paired_phone_is_refused_full_access_without_its_setting_and_allowed_with_it() {
    let d = dir("phone");
    let hub = hub(&d);
    let mut person = Client::person(&hub).await;
    let (id, token) = issue_phone(&mut person, "phone-a").await;
    let (other_id, other_token) = issue_phone(&mut person, "phone-b").await;
    let mut phone = Client::device(&hub, &token, false);
    // A phone the person paired is on by default.
    let init = phone.call("initialize", json!({"protocolVersion": 1})).await;
    assert_eq!(init["result"]["_meta"]["acpmux"]["fullAccess"], true, "on by default: {init}");
    assert!(hub.pairing.full_access(&id) && hub.pairing.full_access(&other_id));
    for phone_id in [&id, &other_id] {
        assert!(set_full_access(&mut person, phone_id, false).await.get("error").is_none());
    }
    // The change ended the open connection (`server/pairing.rs` `gate`); the phone connects again.
    let init = phone.call("initialize", json!({"protocolVersion": 1})).await;
    assert_eq!(init["error"]["data"]["reason"], "device.full_access_changed", "{init}");
    let mut phone = Client::device(&hub, &token, false);
    let mut other = Client::device(&hub, &other_token, false);
    let init = phone.call("initialize", json!({"protocolVersion": 1})).await;
    let meta = &init["result"]["_meta"]["acpmux"];
    assert_eq!(meta["origin"], "remote", "served as the Web, not as a peer: {init}");
    assert_eq!((&meta["auth"], &meta["fullAccess"]), (&json!("device"), &json!(false)), "{init}");
    let s = bridge_chat(&mut phone, &d).await;
    let r = phone.call("session/set_mode", full_access(&s)).await;
    assert!(held(&r), "setting off: {r}");
    // A chat started on the Mac, out of the asking modes: the shared token may
    // prompt it, but not with the mark, and neither may a phone without the setting.
    let mut local = Client::new(&hub, Origin::Local, ConnAuth::LocalSocket);
    let mac = bridge_chat(&mut local, &d).await;
    assert_ne!(mode_now(&hub, &mac), "ask");
    let mut web = Client::new(&hub, Origin::Web, ConnAuth::ListenerToken);
    let r = web.call("session/prompt", prompt(&mac)).await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "the shared token, unmarked: {r}");
    // A brief steer (the mobile host cannot see its chat's mode, so it always marks one).
    let steer = json!({"briefId": "b-none", "text": "go"});
    for (who, c) in [("the shared token", &mut web), ("setting off", &mut phone)] {
        let r = c.call("session/prompt", marked(prompt(&mac))).await;
        assert_eq!(r["error"]["data"]["reason"], "remote.full_access_required", "{who}: {r}");
        let r = c.call("session/set_mode", marked(full_access(&s))).await;
        assert_eq!(r["error"]["data"]["reason"], "remote.full_access_required", "{who}: {r}");
        let r = c.call("_acpmux/steer", marked(steer.clone())).await;
        assert_eq!(r["error"]["data"]["reason"], "remote.full_access_required", "{who}: {r}");
    }
    assert!(set_full_access(&mut person, &id, true).await.get("error").is_none());
    let mut phone = Client::device(&hub, &token, false);
    let init = phone.call("initialize", json!({"protocolVersion": 1})).await;
    assert_eq!(init["result"]["_meta"]["acpmux"]["fullAccess"], true, "{init}");
    let r = phone.call("session/set_mode", marked(full_access(&s))).await;
    assert!(r.get("error").is_none(), "setting on: {r}");
    assert_eq!(mode_now(&hub, &s), "agent-full-access");
    for chat in [&s, &mac] {
        let r = phone.call("session/prompt", marked(prompt(chat))).await;
        assert_eq!(r["result"]["stopReason"], "end_turn", "setting on, {chat}: {r}");
    }
    let r = phone.call("_acpmux/steer", marked(steer.clone())).await;
    assert!(err(&r).contains("no brief"), "setting on, the steer passes the gate: {r}");
    // The phone's pick widened the chat's own `ask` policy first, as the person's pick does
    // (T45, `Hub::person_widens_policy_for`).
    assert_eq!(hub.resolve(&s).unwrap().meta().permission_policy.as_deref(), Some("approve-all"));
    // The other phone, without the setting, is still refused.
    let theirs = bridge_chat(&mut other, &d).await;
    let r = other.call("session/set_mode", full_access(&theirs)).await;
    assert!(held(&r), "the other phone: {r}");
    let r = other.call("session/prompt", marked(prompt(&mac))).await;
    assert_eq!(r["error"]["data"]["reason"], "remote.full_access_required", "the other phone: {r}");
    let r = other.call("session/prompt", prompt(&s)).await;
    assert_eq!(r["error"]["data"]["reason"], "remote.policy_not_asking", "the other phone: {r}");
    let _ = std::fs::remove_dir_all(&d);
}

/// Canonical fork normalization must keep the mobile host's narrowing mark,
/// whichever boundary it resolves, until the real remote guard checks it.
#[tokio::test]
async fn canonical_fork_boundaries_keep_the_phones_full_access_requirement() {
    let d = dir("phone-fork-boundaries");
    let hub = hub(&d);
    let mut person = Client::person(&hub).await;
    let (device, token) = issue_phone(&mut person, "fork-phone").await;
    assert!(set_full_access(&mut person, &device, false).await.get("error").is_none());
    assert!(!hub.pairing.full_access(&device));
    let mut phone = Client::device(&hub, &token, false);
    let mut local = Client::new(&hub, Origin::Local, ConnAuth::LocalSocket);
    let source = compared_bridge_chat(&mut local, &mut person, &d, "bridge").await;
    assert_ne!(mode_now(&hub, &source), "ask");
    for id in ["first", "second"] {
        let mut params = prompt(&source);
        params["_meta"] = json!({"acpmux": {"promptId": id}});
        let reply = local.call("session/prompt", params).await;
        assert_eq!(reply["result"]["stopReason"], "end_turn", "{reply}");
    }
    let original = hub.events(&source, 0, 10_000).unwrap();
    let through = original.iter().find(|event| event.kind == "turn_result").unwrap().seq;
    let count = hub.sessions().len();
    for boundary in [
        json!({"live": true}),
        json!({"throughSeq": through}),
        json!({"beforePromptId": "first", "requestId": "phone-before-first"}),
        json!({"beforePromptId": "second", "requestId": "phone-before-second"}),
    ] {
        let mut params = boundary.clone();
        params["sessionId"] = json!(source);
        let reply = phone.call("acp.session.fork", marked(params)).await;
        assert_eq!(
            reply["error"]["data"]["reason"], "remote.full_access_required",
            "{boundary}: {reply}"
        );
        assert_eq!(hub.sessions().len(), count, "refusal creates no child: {boundary}");
        assert_eq!(hub.events(&source, 0, 10_000).unwrap(), original);
    }
    hub.shutdown_all().await;
    std::fs::remove_dir_all(d).unwrap();
}

/// The race behind CI 43016464077, forced: the app-server holds every suggestion's answer, as a
/// loaded machine delays one past the prompt's. A chat a test compares asks nothing the
/// app-server still owes it once its prompts answered, so its log is final.
#[tokio::test]
async fn a_compared_bridge_chat_owes_no_answer_once_its_prompts_answer() {
    let d = dir("held-suggestions");
    let hub = hub(&d);
    let mut person = Client::person(&hub).await;
    let mut local = Client::new(&hub, Origin::Local, ConnAuth::LocalSocket);
    let source = compared_bridge_chat(&mut local, &mut person, &d, "bridge-held").await;
    for id in ["first", "second"] {
        let mut params = prompt(&source);
        params["_meta"] = json!({"acpmux": {"promptId": id}});
        let reply = local.call("session/prompt", params).await;
        assert_eq!(reply["result"]["stopReason"], "end_turn", "{reply}");
    }
    // Checked where the compare snapshots, after the last prompt: the title the first turn asks
    // for is answered before the app-server takes the next turn, a suggestion never is.
    let open = unanswered(&hub, &source);
    assert!(open.is_empty(), "still in flight once the prompts answered: {open:?}");
    hub.shutdown_all().await;
    std::fs::remove_dir_all(d).unwrap();
}

/// Only the person issues a phone's credential, and never through a ticket:
/// it names the device the setting covers, so an agent on this Mac must not
/// hold one. Issuing it again for the same phone (the Mac app does at each
/// launch, holding it in memory only) ends the old credential and keeps the
/// setting.
#[tokio::test]
async fn only_the_person_issues_a_phone_credential_and_a_new_one_ends_the_old() {
    let d = dir("phone-issue");
    let hub = hub(&d);
    let mut local = Client::new(&hub, Origin::Local, ConnAuth::LocalSocket);
    let r = local.call("_acpmux/pair_issue", json!({"name": "phone-a", "role": "phone"})).await;
    assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "{r}");
    let r = local
        .call("_acpmux/pair_ticket_new", json!({"role": "phone", "url": "ws://127.0.0.1:9/"}))
        .await;
    assert!(err(&r).contains("phone"), "no ticket for a phone: {r}");
    let mut person = Client::person(&hub).await;
    let (old_id, old_token) = issue_phone(&mut person, "phone-a").await;
    let mut old = Client::device(&hub, &old_token, false);
    let s = bridge_chat(&mut old, &d).await;
    assert!(set_full_access(&mut person, &old_id, true).await.get("error").is_none());
    let r = old.call("session/set_mode", full_access(&s)).await;
    assert!(r.get("error").is_none(), "{r}");
    let (new_id, new_token) = issue_phone(&mut person, "phone-a").await;
    assert_ne!(new_id, old_id);
    assert!(hub.pairing.device_for(&old_token).is_none(), "the old credential ended");
    assert!(hub.pairing.full_access(&new_id), "the setting moved to the new credential");
    // The old id is no live credential of its own, though what the phone sent under it reads as
    // the phone's record now (`Pairing::current_phone`).
    assert_eq!(hub.pairing.phone_credential(&old_id), None);
    assert!(hub.pairing.replaced_phone(&old_id));
    assert!(hub.pairing.full_access(&old_id), "what it sent is the phone's");
    // The old credential ended: its open connection runs nothing more (`server/pairing.rs`
    // `gate`), where the new one runs.
    let r = old.call("session/prompt", marked(prompt(&s))).await;
    assert_eq!(r["error"]["data"]["reason"], "device.replaced", "the old one: {r}");
    let r = old.call("_acpmux/workflows", json!({})).await;
    assert_eq!(r["error"]["data"]["reason"], "device.replaced", "the old one: {r}");
    // Its notifications too: a Stop sent on it is refused, never run (`requests.rs`).
    let stop = Message::notification("session/cancel", json!({"sessionId": s}));
    old.0.send(stop.to_line()).await.unwrap();
    let refused = loop {
        let line = tokio::time::timeout(Duration::from_secs(30), old.1.recv())
            .await
            .expect("a notice in time")
            .expect("the connection stays open");
        let v: Value = serde_json::from_str(&line).unwrap();
        if v["method"] == "_acpmux/cancel_refused" {
            break v;
        }
    };
    assert_eq!(refused["params"]["reason"], "device.replaced", "the old one's Stop: {refused}");
    let mut phone = Client::device(&hub, &new_token, false);
    let r = phone.call("session/prompt", marked(prompt(&s))).await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "the new one: {r}");
    let r = phone.call("_acpmux/workflows", json!({})).await;
    assert!(r.get("error").is_none(), "the new one: {r}");
    // A machine's name is not a phone's: issuing a phone credential never replaces it.
    let laptop = hub.pairing.issue("laptop", Role::Client).unwrap().0;
    let r = person.call("_acpmux/pair_issue", json!({"name": "laptop", "role": "phone"})).await;
    assert_eq!(r["error"]["data"]["reason"], "name_taken", "{r}");
    let list = person.call("_acpmux/pair_list", json!({})).await;
    let rows = list["result"]["devices"].as_array().cloned().unwrap_or_default();
    let row = rows.iter().find(|r| r["id"] == json!(laptop.id)).unwrap_or_else(|| panic!("{list}"));
    assert!(row["revoked_at"].is_null(), "{row}");
    let _ = std::fs::remove_dir_all(&d);
}

/// A session a remote device STARTS on the bridge begins in its `ask` mode
/// (approval `untrusted`: Codex asks before every change), never in the
/// bridge's default `agent`, and the catalog tells the device so: the
/// bridge is startable in `ask`, the adapter is not (cnx-ios parity round 2).
#[tokio::test]
async fn a_remote_device_starts_the_codex_bridge_in_its_asking_mode() {
    let d = dir("ask");
    let hub = hub(&d);
    let mut web = Client::new(&hub, Origin::Web, ConnAuth::ListenerToken);
    let created = web.new_on(&d, "bridge").await;
    assert_eq!(created["result"]["modes"]["currentModeId"], "ask", "{created}");
    let catalog = web.call("_acpmux/harnesses", json!({})).await;
    let rows = &catalog["result"]["harnesses"];
    assert_eq!(rows["bridge"]["remote"], json!({"startable": true, "modes": ["ask"]}), "{catalog}");
    assert_eq!(rows["adapter"]["remote"]["startable"], json!(false), "{catalog}");
    // The unix socket's own new session keeps the bridge's default.
    let mut local = Client::new(&hub, Origin::Local, ConnAuth::LocalSocket);
    let own = local.new_on(&d, "bridge").await;
    assert_ne!(own["result"]["modes"]["currentModeId"], "ask", "{own}");
    let _ = std::fs::remove_dir_all(&d);
}

/// claude-sr2, 2026-10-25 (item L): a session an enrolled peer started on the bridge with policy
/// deny-all (a reviewer that only reads) was settled in `ask`, where deny-all refuses every
/// command Codex asks about, so it could not even read. Deny-all's own mode is the bridge's
/// `read-only` (`hub/policy_mode.rs`): its sandbox refuses every write and the network, and
/// deny-all refuses every escalation out of it. Only a peer's start settles there; the Web, a
/// peer forwarding for a Web client and a paired device stay in `ask`, as before. A peer's start
/// with no policy starts as this machine's own does (cmux#52008).
#[tokio::test]
async fn a_peer_deny_all_bridge_start_settles_in_read_only_and_the_web_in_ask() {
    let d = dir("deny-all");
    let hub = hub(&d);
    let deny_all = json!({"cwd": d.join("work"), "mcpServers": [], "policy": "deny-all",
        "_meta": {"acpmux": {"harness": "bridge"}}});
    let mut peer = Client::new(&hub, Origin::Peer, ConnAuth::PeerToken);
    let created = peer.call("session/new", deny_all.clone()).await;
    let s = created["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{created}"));
    let s = s.to_owned();
    assert_eq!(created["result"]["modes"]["currentModeId"], "read-only", "{created}");
    assert_eq!(mode_now(&hub, &s), "read-only");
    let r = peer.call("session/prompt", prompt(&s)).await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "{r}");
    let s = bridge_chat(&mut peer, &d).await;
    let mut local = Client::new(&hub, Origin::Local, ConnAuth::LocalSocket);
    let own = bridge_chat(&mut local, &d).await;
    assert_eq!(mode_now(&hub, &s), mode_now(&hub, &own), "peer, no policy");
    let web = Client::new(&hub, Origin::Web, ConnAuth::ListenerToken);
    let mut for_web = Client::new(&hub, Origin::Peer, ConnAuth::PeerToken);
    for_web.3 = Some("web");
    let (_, device) = Client::paired(&hub, "laptop", false);
    for (who, mut c) in [("web", web), ("peer via web", for_web), ("device", device)] {
        let created = c.call("session/new", deny_all.clone()).await;
        let s = created["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{created}"));
        assert_eq!(mode_now(&hub, s), "ask", "{who}: {created}");
    }
    let _ = std::fs::remove_dir_all(&d);
}

/// A Codex lane the owner's peer daemon starts on one of its own lane VMs, at the VM boundary
/// with approve-all, settles in full access on a Linux machine that takes the boundary: in `ask`,
/// Codex's workspace-write sandbox kept the host's wt mirrors, `~/.local/state` and the daemon's
/// socket out of reach, so the lane could not run `wt new` or `acpmux send`. Naming approve-all
/// asks for the boundary by itself (cmux#44541). A narrower policy still settles in `ask`, and so
/// does a start a peer forwards for a Web client.
#[tokio::test]
async fn the_owners_peer_at_its_vm_boundary_starts_the_codex_bridge_in_full_access() {
    let d = dir("vm-boundary");
    let hub = hub(&d);
    let start = |policy: &str, vm: bool| {
        let mut meta = json!({"harness": "bridge"});
        if vm {
            meta["vmBoundary"] = json!(true);
        }
        json!({"cwd": d.join("work"), "mcpServers": [], "policy": policy,
            "_meta": {"acpmux": meta}})
    };
    let mut peer = Client::new(&hub, Origin::Peer, ConnAuth::PeerToken);
    let created = peer.call("session/new", start("approve-all", true)).await;
    let s = created["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{created}"));
    let want = if cfg!(target_os = "linux") { "agent-full-access" } else { "ask" };
    assert_eq!(mode_now(&hub, s), want, "{created}");
    // No policy asked: the vmHost approve-all grant comes first, so it settles the same way.
    let mut unasked = start("approve-all", true);
    unasked.as_object_mut().unwrap().remove("policy");
    let created = peer.call("session/new", unasked).await;
    let s = created["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{created}"));
    assert_eq!(mode_now(&hub, s), want, "no policy asked: {created}");
    let created = peer.call("session/new", start("approve-all", false)).await;
    let s = created["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{created}"));
    assert_eq!(mode_now(&hub, s), want, "approve-all named: {created}");
    for (who, params) in
        [("policy ask", start("ask", true)), ("policy ask, no boundary", start("ask", false))]
    {
        let created = peer.call("session/new", params).await;
        let s = created["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{created}"));
        assert_eq!(mode_now(&hub, s), "ask", "{who}: {created}");
    }
    let mut for_web = Client::new(&hub, Origin::Peer, ConnAuth::PeerToken);
    for_web.3 = Some("web");
    let created = for_web.call("session/new", start("ask", true)).await;
    let s = created["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{created}"));
    assert_eq!(mode_now(&hub, s), "ask", "peer via web: {created}");
    let _ = std::fs::remove_dir_all(&d);
}

/// Who starts a bridge chat in what. The owner's own machine that names `ask` or `deny-all` gets
/// it. The Web, a paired device and the owner's machine forwarding for either never start one in
/// full access, whatever they name.
#[tokio::test]
async fn only_the_owners_own_start_is_ever_wider_than_asking() {
    let d = dir("who-starts");
    let hub = hub(&d);
    let start = |policy: Option<&str>| {
        let mut p = json!({"cwd": d.join("work"), "mcpServers": [],
            "_meta": {"acpmux": {"harness": "bridge"}}});
        if let Some(policy) = policy {
            p["policy"] = json!(policy);
        }
        p
    };
    let mut peer = Client::new(&hub, Origin::Peer, ConnAuth::PeerToken);
    for (policy, mode) in [("ask", "ask"), ("deny-all", "read-only")] {
        let created = peer.call("session/new", start(Some(policy))).await;
        let s = created["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{created}"));
        assert_eq!(mode_now(&hub, s), mode, "own machine, {policy}: {created}");
    }
    let mut for_web = Client::new(&hub, Origin::Peer, ConnAuth::PeerToken);
    for_web.3 = Some("web");
    let mut for_device = Client::new(&hub, Origin::Peer, ConnAuth::PeerToken);
    for_device.3 = Some("device");
    let web = Client::new(&hub, Origin::Web, ConnAuth::ListenerToken);
    let (_, device) = Client::paired(&hub, "laptop", false);
    for (who, mut c) in [
        ("web", web),
        ("device", device),
        ("own machine for web", for_web),
        ("own machine for a device", for_device),
    ] {
        for policy in [None, Some("ask"), Some("deny-all")] {
            let created = c.call("session/new", start(policy)).await;
            let s = created["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{created}"));
            let mode = mode_now(&hub, s);
            // For a device's own person, deny-all is the owner's: its read-only mode.
            let reads = policy == Some("deny-all") && who == "own machine for a device";
            assert_eq!(mode, if reads { "read-only" } else { "ask" }, "{who}, {policy:?}");
        }
        // Naming full access is refused, or starts a chat that asks.
        let created = c.call("session/new", start(Some("approve-all"))).await;
        if let Some(s) = created["result"]["sessionId"].as_str() {
            assert_eq!(mode_now(&hub, s), "ask", "{who}, approve-all: {created}");
        } else {
            assert!(created.get("error").is_some(), "{who}, approve-all: {created}");
        }
    }
    let _ = std::fs::remove_dir_all(&d);
}

/// What the agent said in `id`'s chat so far.
fn said(hub: &Hub, id: &str) -> String {
    hub.events(id, 0, 10_000)
        .unwrap()
        .iter()
        .filter(|e| e.kind == "agent_message_chunk")
        .filter_map(|e| e.msg.pointer("/params/update/content/text").and_then(Value::as_str))
        .collect()
}

/// A chat started with deny-all from another connection keeps that policy, and what its agent
/// asks for is refused: a command, one that only reads, a file edit. Nobody answers here, so a
/// turn that ends was not waiting for a person.
#[tokio::test]
async fn a_deny_all_chat_from_another_connection_refuses_every_request() {
    let d = dir("deny-all-asks");
    let hub = hub(&d);
    let own = Client::new(&hub, Origin::Peer, ConnAuth::PeerToken);
    let mut for_web = Client::new(&hub, Origin::Peer, ConnAuth::PeerToken);
    for_web.3 = Some("web");
    let mut for_device = Client::new(&hub, Origin::Peer, ConnAuth::PeerToken);
    for_device.3 = Some("device");
    let web = Client::new(&hub, Origin::Web, ConnAuth::ListenerToken);
    let (_, device) = Client::paired(&hub, "laptop", false);
    for (who, mut c) in [
        ("own machine", own),
        ("web", web),
        ("device", device),
        ("own machine for web", for_web),
        ("own machine for a device", for_device),
    ] {
        let start = json!({"cwd": d.join("work"), "mcpServers": [], "policy": "deny-all",
            "_meta": {"acpmux": {"harness": "bridge-asks"}}});
        let created = c.call("session/new", start).await;
        let s = created["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{created}"));
        let policy = hub.resolve(s).unwrap().meta().permission_policy;
        assert_eq!(policy.as_deref(), Some("deny-all"), "{who}");
        for ask in ["perm-probe", "perm-probe cat note.txt", "perm-probe edit"] {
            let before = said(&hub, s).len();
            let text = json!({"sessionId": s, "prompt": [{"type": "text", "text": ask}]});
            let r = c.call("session/prompt", text).await;
            assert_eq!(r["result"]["stopReason"], "end_turn", "{who}, {ask}: {r}");
            let sent: Vec<Value> = hub
                .events(s, 0, 10_000)
                .unwrap()
                .iter()
                .filter(|e| e.msg.pointer("/params/method") == Some(&json!("turn/start")))
                .map(|e| e.msg["params"]["params"]["input"].clone())
                .collect();
            assert_eq!(
                &said(&hub, s)[before..],
                "perm-probe decline",
                "{who}, {ask}: {:?}",
                sent.last()
            );
        }
    }
    let _ = std::fs::remove_dir_all(&d);
}

/// What a remote connection could already do before a peer's deny-all start settled in
/// `read-only` (the reviewer of cmux#25311, 2026-10-26, on a peer that sets policy `ask` on such
/// a chat): the Web, with the shared token, moves its own bridge chat from `ask` to `read-only`
/// under the `ask` policy and prompts it there. A peer's chat in `read-only` with policy `ask` is
/// that same state.
#[tokio::test]
async fn the_web_already_moves_its_bridge_chat_to_read_only_under_ask() {
    let d = dir("web-read-only");
    let hub = hub(&d);
    let mut web = Client::new(&hub, Origin::Web, ConnAuth::ListenerToken);
    let s = bridge_chat(&mut web, &d).await;
    assert_eq!(mode_now(&hub, &s), "ask");
    let r = web.call("session/set_mode", json!({"sessionId": s, "modeId": "read-only"})).await;
    assert!(r.get("error").is_none(), "{r}");
    assert_eq!(mode_now(&hub, &s), "read-only");
    let r = web.call("session/prompt", prompt(&s)).await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "{r}");
    let _ = std::fs::remove_dir_all(&d);
}

/// The start level's full access (`defaultPermissionMode: fullAccess`) is the person's pick for
/// this Mac's own clients: a start may name it, and a running chat may move to it, without the
/// person (`Hub::may_move_without_person`). The phone with Full access on gets it, as the app
/// does. With it off, the phone is a Web client (T45) and never starts or moves a chat into it.
#[tokio::test]
async fn the_start_levels_full_access_is_the_phones_only_with_its_setting() {
    let d = dir("start-level");
    let level = json!({"defaultPermissionMode": "fullAccess", "permissionPolicy": "approve-all"});
    let hub = hub_with(&d, level);
    let mut person = Client::person(&hub).await;
    let (_, on_token) = issue_phone(&mut person, "phone-on").await;
    let (off_id, off_token) = issue_phone(&mut person, "phone-off").await;
    assert!(set_full_access(&mut person, &off_id, false).await.get("error").is_none());
    let mut on = Client::device(&hub, &on_token, false);
    let mut off = Client::device(&hub, &off_token, false);
    let start = json!({"cwd": d.join("work"), "mcpServers": [],
        "_meta": {"acpmux": {"harness": "bridge", "mode": "agent-full-access"}}});
    let r = on.call("session/new", start.clone()).await;
    assert_eq!(r["result"]["modes"]["currentModeId"], "agent-full-access", "on: {r}");
    let r = off.call("session/new", start).await;
    assert!(r.get("error").is_some() || r["result"]["modes"]["currentModeId"] == "ask", "{r}");
    // A chat the Mac started, in a mode that asks.
    let mac = bridge_chat(&mut person, &d).await;
    let r = person.call("session/set_mode", json!({"sessionId": mac, "modeId": "ask"})).await;
    assert!(r.get("error").is_none(), "{r}");
    let option = json!({"sessionId": mac, "configId": "mode", "value": "agent-full-access"});
    for (m, params) in
        [("session/set_mode", full_access(&mac)), ("session/set_config_option", option)]
    {
        let r = off.call(m, params).await;
        assert!(r.get("error").is_some(), "off, {m}: {r}");
        assert_eq!(mode_now(&hub, &mac), "ask", "off, {m}");
    }
    let r = on.call("session/set_mode", full_access(&mac)).await;
    assert!(r.get("error").is_none(), "on: {r}");
    assert_eq!(mode_now(&hub, &mac), "agent-full-access");
    let _ = std::fs::remove_dir_all(&d);
}
