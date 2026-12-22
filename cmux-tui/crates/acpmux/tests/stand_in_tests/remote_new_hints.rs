//! A `session/new` for a peer that the peer refuses says why (`data.reason`) and what
//! works instead (`data.try`, a command to copy), and that command works (Leo,
//! 2026-10-24: "we improve the instructions and the error messages and the hints ... or we
//! just ... do things more automatically"). The trust rules stay as they are: a remote or
//! Web caller still starts sessions only in the policies and modes it could before.

// Unix only until the Windows port runs the daemon (cmux::local_socket).
#![cfg(unix)]

// This process runs stand-in agents (the fake agents under tests/).

use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::{Message, method};
use acpmux::server::peer_auth::PeerAuth;
use acpmux::server::{Origin, WsAuth, bind_ws, serve_connection_with, serve_ws_with};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");

/// A folder of this test's own under the temp dir, made fresh.
fn scratch(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("remote-new-hints-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::canonicalize(&dir).unwrap()
}

/// A hub whose only remote folder root is `root`.
fn hub(root: &Path) -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", FAKE]}},
        "defaultHarness": "fake",
        "webRoots": [root],
        "webAskingModes": {"fake": ["normal", "strict"]},
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

struct C {
    tx: mpsc::Sender<String>,
    rx: mpsc::Receiver<String>,
    next: i64,
}

impl C {
    fn open(hub: &Arc<Hub>, origin: Origin) -> C {
        let (tx, in_rx) = mpsc::channel(64);
        let (out_tx, rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_with(hub.clone(), in_rx, out_tx, origin));
        C { tx, rx, next: 0 }
    }

    /// The whole response: `result` or `error`.
    async fn call(&mut self, m: &str, p: Value) -> Value {
        self.next += 1;
        let id = self.next;
        self.tx.send(Message::request(id, m, p).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(20), self.rx.recv())
                .await
                .expect("timeout")
                .expect("closed");
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                return v;
            }
        }
    }
}

fn new(meta: Value, cwd: Option<&Path>) -> Value {
    let mut p = json!({"mcpServers": [], "_meta": {"acpmux": meta}});
    if let Some(cwd) = cwd {
        p["cwd"] = json!(cwd);
    }
    p
}

fn reason(r: &Value) -> &str {
    r["error"]["data"]["reason"].as_str().unwrap_or_else(|| panic!("no reason: {r}"))
}

fn cwd_of(hub: &Arc<Hub>, r: &Value) -> PathBuf {
    let id = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("session/new failed: {r}"));
    hub.resolve(id).unwrap().meta().cwd.clone()
}

// The owning daemon's side: each refusal names its reason.

#[tokio::test]
async fn each_remote_new_refusal_names_its_reason_and_a_peer_hears_the_allowed_roots() {
    let root = scratch("reasons");
    let outside = scratch("reasons-outside");
    let hub = hub(&root);

    let mut web = C::open(&hub, Origin::Web);
    let r = web.call(method::SESSION_NEW, new(json!({"policy": "approve-all"}), Some(&root))).await;
    assert_eq!(reason(&r), "remote.policy_refused", "{r}");
    assert_eq!(r["error"]["data"]["servedAs"], "remote", "{r}");
    // The folder is judged first, so one refusal names every field to change.
    let both = new(json!({"policy": "approve-all"}), Some(&root.join("missing")));
    let r = web.call(method::SESSION_NEW, both).await;
    assert_eq!(reason(&r), "remote.cwd_missing", "{r}");
    let r = web.call(method::SESSION_NEW, new(json!({"mode": "yolo"}), Some(&root))).await;
    assert_eq!(reason(&r), "remote.mode_refused", "{r}");
    let r = web.call(method::SESSION_NEW, new(json!({}), Some(&root.join("missing")))).await;
    assert_eq!(reason(&r), "remote.cwd_missing", "{r}");
    assert_eq!(r["error"]["data"]["cause"], "missing", "{r}");
    assert!(!root.join("missing").exists(), "a Web connection never makes a folder");
    // A file is no folder, and no `mkdir -p` makes one there.
    std::fs::write(root.join("file"), "x").unwrap();
    let r = web.call(method::SESSION_NEW, new(json!({}), Some(&root.join("file")))).await;
    assert_eq!(r["error"]["data"]["cause"], "unusable", "{r}");
    let r = web.call(method::SESSION_NEW, new(json!({}), Some(&outside))).await;
    assert_eq!(reason(&r), "remote.cwd_outside_roots", "{r}");
    // The Web is not told which folders this machine has.
    assert!(r["error"]["data"].get("roots").is_none(), "{r}");

    // The owner's own daemon is told the roots it may use, in the message too.
    let mut peer = C::open(&hub, Origin::Peer);
    let r = peer.call(method::SESSION_NEW, new(json!({}), Some(&outside))).await;
    assert_eq!(reason(&r), "remote.cwd_outside_roots", "{r}");
    assert_eq!(r["error"]["data"]["servedAs"], "peer", "{r}");
    assert_eq!(r["error"]["data"]["roots"][0], json!(root), "{r}");
    // And a folder there to use instead: ROOT/<leaf>, or ROOT when that is a link.
    assert_eq!(r["error"]["data"]["tryCwd"], json!(root.join(outside.file_name().unwrap())));
    std::os::unix::fs::symlink(&outside, root.join(outside.file_name().unwrap())).unwrap();
    let r = peer.call(method::SESSION_NEW, new(json!({}), Some(&outside))).await;
    assert_eq!(r["error"]["data"]["tryCwd"], json!(root), "{r}");
    let message = r["error"]["message"].as_str().unwrap();
    assert!(message.contains(&root.to_string_lossy().into_owned()), "{message}");
    let _ = std::fs::remove_dir_all(&root);
    let _ = std::fs::remove_dir_all(&outside);
}

#[tokio::test]
async fn a_peers_missing_folder_inside_a_root_is_made_and_one_outside_is_refused() {
    let root = scratch("mkdir");
    let outside = scratch("mkdir-outside");
    let hub = hub(&root);
    let mut peer = C::open(&hub, Origin::Peer);

    let want = root.join("lane").join("x");
    let r = peer.call(method::SESSION_NEW, new(json!({"name": "made"}), Some(&want))).await;
    assert_eq!(cwd_of(&hub, &r), want, "{r}");
    assert!(want.is_dir());

    // A `..` that leaves the root is not made.
    let escape = root.join("..").join(outside.file_name().unwrap()).join("y");
    let r = peer.call(method::SESSION_NEW, new(json!({}), Some(&escape))).await;
    assert_eq!(reason(&r), "remote.cwd_outside_roots", "{r}");
    let r = peer.call(method::SESSION_NEW, new(json!({}), Some(&outside.join("z")))).await;
    assert_eq!(reason(&r), "remote.cwd_outside_roots", "{r}");
    assert!(!outside.join("y").exists() && !outside.join("z").exists());

    // A link inside the root, dangling or not, is never followed to make a folder.
    let gone = outside.join("gone");
    std::os::unix::fs::symlink(&gone, root.join("dangling")).unwrap();
    std::os::unix::fs::symlink(&outside, root.join("out")).unwrap();
    for asked in [root.join("dangling").join("child"), root.join("out").join("child")] {
        let r = peer.call(method::SESSION_NEW, new(json!({}), Some(&asked))).await;
        assert!(r["error"].is_object(), "{asked:?}: {r}");
    }
    assert!(!gone.exists() && !outside.join("child").exists());

    // Nothing is made for a start refused anyway (a mode at a remote start).
    let later = root.join("later");
    let r = peer.call(method::SESSION_NEW, new(json!({"mode": "yolo"}), Some(&later))).await;
    assert_eq!(reason(&r), "remote.mode_refused", "{r}");
    assert!(!later.exists());
    let _ = std::fs::remove_dir_all(&root);
    let _ = std::fs::remove_dir_all(&outside);
}

// A host added over ssh has no webRoots until someone writes them, so a chat started there
// could use only a scratch folder, never the person's own project on it (remote e2e walk,
// 2026-11-10).
#[tokio::test]
async fn the_owners_daemon_starts_a_chat_in_a_checkout_outside_the_roots_and_no_one_else_does() {
    let root = scratch("checkout-root");
    let elsewhere = scratch("checkout-elsewhere");
    let hub = hub(&root);
    let repo = elsewhere.join("app");
    std::fs::create_dir_all(repo.join(".git")).unwrap();
    std::fs::create_dir_all(repo.join("lib")).unwrap();
    std::fs::create_dir_all(elsewhere.join("plain")).unwrap();

    // Every refusal first: a running chat's folder becomes a root for every caller.
    let mut peer = C::open(&hub, Origin::Peer);
    // A missing folder in a checkout is not made (only one inside a root is).
    let r = peer.call(method::SESSION_NEW, new(json!({}), Some(&repo.join("new")))).await;
    assert!(r["error"].is_object() && !repo.join("new").exists(), "{r}");
    // A Web client, and a peer forwarding for one or for a paired device, are held to the roots.
    let mut web = C::open(&hub, Origin::Web);
    let r = web.call(method::SESSION_NEW, new(json!({}), Some(&repo))).await;
    assert_eq!(reason(&r), "remote.cwd_outside_roots", "{r}");
    for via in ["web", "device"] {
        let r = peer.call(method::SESSION_NEW, new(json!({"via": via}), Some(&repo))).await;
        assert!(r["error"].is_object(), "via {via}: {r}");
    }

    // The owner's own daemon starts in the checkout and in a folder inside it.
    for want in [repo.clone(), repo.join("lib")] {
        let r = peer.call(method::SESSION_NEW, new(json!({}), Some(&want))).await;
        assert_eq!(cwd_of(&hub, &r), want, "{r}");
    }
    // A folder that is no checkout stays outside, and the refusal says a checkout works.
    let r = peer.call(method::SESSION_NEW, new(json!({}), Some(&elsewhere.join("plain")))).await;
    assert_eq!(reason(&r), "remote.cwd_outside_roots", "{r}");
    assert!(r["error"]["message"].as_str().unwrap().contains("a git checkout"), "{r}");
    let _ = std::fs::remove_dir_all(&root);
    let _ = std::fs::remove_dir_all(&elsewhere);
}

#[tokio::test]
async fn a_peers_missing_folder_that_was_removed_with_an_archive_record_is_not_made_again() {
    // A cleaned-up worktree leaves `~/archive/<time>-<name>/manifest.json` naming its path; a
    // stale chat's start that still names it brought it back empty, and the cleanup archived
    // it again on every pass (hygiene audit).
    let root = scratch("removed");
    let hub = hub(&root);
    let mut peer = C::open(&hub, Origin::Peer);
    let gone = root.join("plan-card");
    let record = dirs::home_dir().unwrap().join("archive").join("20261102T113857-plan-card");
    std::fs::create_dir_all(&record).unwrap();
    std::fs::write(record.join("manifest.json"), json!({"path": gone}).to_string()).unwrap();

    for asked in [gone.clone(), gone.join("sub")] {
        let r = peer.call(method::SESSION_NEW, new(json!({}), Some(&asked))).await;
        assert_eq!(reason(&r), "remote.cwd_missing", "{r}");
        assert_eq!(r["error"]["data"]["cause"], "removed", "{r}");
        assert_eq!(r["error"]["data"]["cwd"], json!(gone), "{r}");
        let message = r["error"]["message"].as_str().unwrap();
        assert!(message.contains("start the chat in an existing folder"), "{message}");
    }
    assert!(!gone.exists(), "a removed folder is not made again");

    // An ordinary new folder beside it, and one whose name only starts the same, still are.
    for want in [root.join("fresh"), root.join("plan-card-2")] {
        let r = peer.call(method::SESSION_NEW, new(json!({}), Some(&want))).await;
        assert_eq!(cwd_of(&hub, &r), want, "{r}");
    }
    let _ = std::fs::remove_dir_all(&record);
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn creation_tags_are_recorded_before_new_returns() {
    let root = scratch("tags");
    let hub = hub(&root);
    let mut peer = C::open(&hub, Origin::Peer);
    let r = peer
        .call(
            method::SESSION_NEW,
            new(json!({"name": "tagged", "tags": {"a": "b", "owner": "leo"}}), Some(&root)),
        )
        .await;
    let id = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}"));
    assert_eq!(hub.resolve(id).unwrap().meta().tags["a"].value, "b");
    assert_eq!(hub.resolve(id).unwrap().meta().tags["owner"].value, "leo");
    let _ = std::fs::remove_dir_all(&root);
}

// The forwarding daemon's side: the refusal carries the command that works.

/// B's WebSocket listener, with a peer token when `peer` (A is then served as a peer,
/// else as a remote Web client). Returns the port and the token for A.
async fn listen(b: Arc<Hub>, tag: &str, peer: bool) -> (u16, Option<String>) {
    let home = scratch(&format!("home-{tag}"));
    let auth = peer.then(|| Arc::new(PeerAuth::create(&home).unwrap()));
    let token = peer
        .then(|| std::fs::read_to_string(acpmux::server::peer_auth::token_path(&home)).unwrap());
    let l = bind_ws("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    tokio::spawn(serve_ws_with(b, l, "tok".into(), WsAuth { local_app: None, peer: auth }));
    (port, token)
}

/// A, with B as its peer `b`; and B.
async fn pair(tag: &str, as_peer: bool, root: &Path) -> (Arc<Hub>, Arc<Hub>) {
    let b = hub(root);
    let (port, token) = listen(b.clone(), tag, as_peer).await;
    let a = hub(root);
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), token, true)
        .await
        .unwrap();
    (a, b)
}

#[tokio::test]
async fn cmux_next_app_peer_start_checks_the_folder_and_trust_at_the_destination() {
    let root = scratch("app-peer-start");
    let (a, b) = pair("app-peer-start", true, &root).await;
    b.set_trust_gate(Some(acpmux::trust::Paths {
        claude_json: root.join("claude.json"),
        codex_config: root.join("codex.toml"),
        record: root.join("trust.json"),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    }));
    let mut app = C::open(&a, Origin::LocalApp);
    let cwd = root.join("remote-work");
    let local = app.call(method::SESSION_NEW, new(json!({}), Some(&cwd))).await;
    assert_eq!(reason(&local), "remote.cwd_missing", "{local}");
    let unknown = app.call(method::SESSION_NEW, new(json!({"peer": "unknown"}), Some(&cwd))).await;
    assert_eq!(reason(&unknown), "no_peer", "{unknown}");
    assert!(!cwd.exists());

    let requested = new(json!({"peer": "b", "harness": "fake"}), Some(&cwd));
    for (field, value) in [("cwd", json!("relative")), ("additionalDirectories", json!([42]))] {
        let mut invalid = requested.clone();
        invalid[field] = value;
        let refused = app.call(method::SESSION_NEW, invalid).await;
        assert_eq!(reason(&refused), "remote.cwd_missing", "{refused}");
        assert_eq!(refused["error"]["data"]["field"], field, "{refused}");
        assert!(refused["error"]["data"].get("servedAs").is_none(), "{refused}");
    }
    assert!(!cwd.exists());

    let outside = root.with_extension("outside");
    let refused = app.call(method::SESSION_NEW, new(json!({"peer": "b"}), Some(&outside))).await;
    assert_eq!(reason(&refused), "remote.cwd_outside_roots", "{refused}");
    assert_eq!(refused["error"]["data"]["host"], "b", "{refused}");
    assert!(!outside.exists());

    // Only B can make this folder for an incoming peer start. Its own trust gate must
    // still get an answer before creating the session.
    let pending = app.call(method::SESSION_NEW, requested.clone()).await;
    assert_eq!(reason(&pending), "trust.pending", "{pending}");
    assert!(cwd.is_dir());
    assert!(a.sessions().is_empty() && b.sessions().is_empty());
    let mut destination = C::open(&b, Origin::Local);
    let answered =
        destination.call(method::ACP_TRUST_SET, json!({"cwd": cwd, "level": "trusted"})).await;
    assert!(answered.get("error").is_none(), "{answered}");

    let started = app.call(method::SESSION_NEW, requested).await;
    assert_eq!(cwd_of(&b, &started), cwd, "{started}");
    assert!(a.sessions().is_empty());
    b.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

fn tried(r: &Value) -> String {
    r["error"]["data"]["try"].as_str().unwrap_or_else(|| panic!("no try: {r}")).to_owned()
}

#[tokio::test]
async fn retry_metadata_stays_local_when_new_is_forwarded() {
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::Message as Ws;

    let root = scratch("retry-metadata");
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let (received_tx, mut received_rx) = mpsc::channel(1);
    let server = tokio::spawn(async move {
        let (tcp, _) = listener.accept().await.unwrap();
        let mut ws = acpmux::server::accept_ws(tcp).await.unwrap();
        // Non-text frames (the client's pings, #38015) are not requests: skip them.
        while let Some(Ok(frame)) = ws.next().await {
            let Ws::Text(text) = frame else { continue };
            let Ok(Message::Request { id, method: m, params }) = Message::parse(&text) else {
                continue;
            };
            let reply = if m == method::SESSION_NEW {
                received_tx.send(params.unwrap_or_default()).await.unwrap();
                Message::err(
                    id,
                    acpmux::rpc::RpcError::invalid_params("policy refused").with_data(json!({
                        "reason": "remote.policy_refused", "servedAs": "remote"
                    })),
                )
            } else {
                let result = if m == method::INITIALIZE {
                    json!({"protocolVersion": 1, "_meta": {"acpmux": {
                        "version": "0", "build": "test", "origin": "peer",
                        "features": ["trustGate"]}}})
                } else {
                    json!({})
                };
                Message::ok(id, result)
            };
            ws.send(Ws::Text(reply.to_line().into())).await.unwrap();
        }
    });
    let a = hub(&root);
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), None, None, true).await.unwrap();
    let mut ca = C::open(&a, Origin::Local);
    let r = ca
        .call(
            method::SESSION_NEW,
            new(
                json!({"peer": "b", "harness": "fake", "policy": "approve-all",
                    "tags": {"a": "b"}, "ephemeral": true,
                    "argv": ["new", "--host", "b", "--prompt-file", "brief.md", "inline prompt"],
                    "promptFileText": "file prompt"}),
                Some(&root),
            ),
        )
        .await;
    assert_eq!(reason(&r), "remote.policy_refused");
    let received = received_rx.recv().await.unwrap();
    let meta = &received["_meta"]["acpmux"];
    for key in ["argv", "promptFileText", "peer", "ephemeral"] {
        assert!(meta.get(key).is_none(), "forwarded {key}: {received}");
    }
    assert_eq!(meta["tags"], json!({"a": "b"}));
    // The forwarding daemon still has both inputs to build a complete retry.
    let retry = tried(&r);
    assert!(retry.contains("'inline prompt'"), "{retry}");
    assert!(retry.contains("printf %s 'file prompt'"), "{retry}");
    assert!(retry.contains("--prompt-file=/dev/stdin"), "{retry}");
    server.abort();
    let _ = server.await;
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn approve_all_refused_by_a_peer_that_serves_us_as_web_says_to_start_it_there_asking() {
    let root = scratch("policy");
    let (a, _b) = pair("policy", false, &root).await;
    let mut ca = C::open(&a, Origin::Local);
    let meta = json!({"peer": "b", "harness": "fake", "name": "lane-1", "policy": "approve-all"});
    let r = ca.call(method::SESSION_NEW, new(meta, Some(&root))).await;
    assert_eq!(reason(&r), "remote.policy_refused", "{r}");
    assert_eq!(r["error"]["data"]["fullAccessRefusedBy"], "b", "{r}");
    // The way out is the same start from here, asking (`hub/full_access_children.rs`), not
    // this start on B itself: no `runOn`, and the message names the same command.
    assert!(r["error"]["data"].get("runOn").is_none(), "{r}");
    let want = format!(
        "acpmux new --machine b -m fake -n lane-1 --cwd {} --policy ask -d",
        root.display()
    );
    assert_eq!(tried(&r), want, "{r}");
    let message = r["error"]["message"].as_str().unwrap();
    // The first line and the last both say it was refused, with the command between them.
    let lines: Vec<&str> = message.lines().collect();
    assert!(lines[0].starts_with("refused by b: b does not start chats in full access"), "{r}");
    assert_eq!(lines[1..lines.len() - 1].join("\n"), want, "{r}");
    assert_eq!(
        lines[lines.len() - 1],
        "refused by b: nothing was started; the command above runs it"
    );
    assert!(!message.contains("approve-all") && !message.contains("itself"), "{r}");
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn a_mode_refused_at_a_remote_start_says_to_start_without_it_and_that_start_works() {
    let root = scratch("mode");
    let (a, _b) = pair("mode", true, &root).await;
    let mut ca = C::open(&a, Origin::Local);
    let meta = json!({"peer": "b", "harness": "fake", "name": "lane-2", "mode": "yolo"});
    let r = ca.call(method::SESSION_NEW, new(meta, Some(&root))).await;
    assert_eq!(reason(&r), "remote.mode_refused", "{r}");
    let want = format!("acpmux new --machine b -m fake -n lane-2 --cwd {} -d", root.display());
    assert_eq!(tried(&r), want, "{r}");

    let meta = json!({"peer": "b", "harness": "fake", "name": "lane-2"});
    let r = ca.call(method::SESSION_NEW, new(meta, Some(&root))).await;
    assert!(r["result"]["sessionId"].is_string(), "{r}");
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn a_mode_and_a_folder_outside_the_roots_are_both_fixed_by_one_suggestion() {
    let root = scratch("both");
    let outside = scratch("both-outside");
    let (a, b) = pair("both", true, &root).await;
    let mut ca = C::open(&a, Origin::Local);
    let meta = json!({"peer": "b", "harness": "fake", "name": "lane-4", "mode": "yolo"});
    let r = ca.call(method::SESSION_NEW, new(meta, Some(&outside.join("w")))).await;
    assert_eq!(reason(&r), "remote.cwd_outside_roots", "{r}");
    let inside = root.join("w");
    let want = format!("acpmux new --machine b -m fake -n lane-4 --cwd {} -d", inside.display());
    assert_eq!(tried(&r), want, "{r}");

    let meta = json!({"peer": "b", "harness": "fake", "name": "lane-4"});
    let r = ca.call(method::SESSION_NEW, new(meta, Some(&inside))).await;
    let id = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}"));
    assert!(b.sessions().iter().any(|s| s.id == id && s.meta().cwd == inside));
    let _ = std::fs::remove_dir_all(&root);
    let _ = std::fs::remove_dir_all(&outside);
}

/// The documented rule (acpmux skill §6): `--policy approve-all` at a remote start passes
/// when the peer serves this daemon as a peer (`servedAs` in `acpmux --json host ls`), and
/// only then. What `host ls` shows and what the peer decides agree over a real link: a peer
/// on a build from before #24442 showed `servedAs: peer` and still refused it (cosmic-gray to
/// gcp-agent-lane-1, 2026-10-25), which `acpmux host update` fixes.
#[tokio::test]
async fn approve_all_at_a_remote_start_passes_exactly_when_host_ls_shows_served_as_peer() {
    for (tag, as_peer) in [("served-peer", true), ("served-remote", false)] {
        let root = scratch(tag);
        let (a, b) = pair(tag, as_peer, &root).await;
        let served = a.peers()[0]["servedAs"].clone();
        assert_eq!(served, if as_peer { "peer" } else { "remote" }, "{:?}", a.peers());
        let mut ca = C::open(&a, Origin::Local);
        let name = format!("lane-{tag}");
        let meta = json!({"peer": "b", "harness": "fake", "name": name, "policy": "approve-all"});
        let r = ca.call(method::SESSION_NEW, new(meta, Some(&root))).await;
        if as_peer {
            assert!(r["result"]["sessionId"].is_string(), "{r}");
            let on_b = b.resolve(&name).unwrap_or_else(|e| panic!("{name} on b: {e:?} ({r})"));
            assert_eq!(on_b.meta().permission_policy.as_deref(), Some("approve-all"), "{r}");
        } else {
            assert_eq!(reason(&r), "remote.policy_refused", "{r}");
            assert_eq!(r["error"]["data"]["servedAs"], served, "{r}");
            assert!(b.resolve(&name).is_err(), "a refused start leaves no session on b");
        }
        let _ = std::fs::remove_dir_all(&root);
    }
}

/// Reporting is registered on the caller before its CLI exits, independent of
/// whether the child can open a socket or execute `acpmux send`.
#[tokio::test]
async fn a_remote_start_keeps_its_report_to_watch_on_the_starters_daemon() {
    let root = scratch("report-to");
    let (a, b) = pair("report-to", true, &root).await;
    let mut ca = C::open(&a, Origin::Local);
    let parent = ca
        .call(method::SESSION_NEW, new(json!({"harness": "fake", "name": "starter"}), Some(&root)))
        .await;
    let parent = parent["result"]["sessionId"].as_str().unwrap().to_owned();
    let before = b.sessions().len();
    let refused = ca.call(method::SESSION_NEW, new(json!({"peer": "b", "harness": "fake", "name": "orphan", "reportTo": "missing-recipient"}), Some(&root))).await;
    assert!(refused["error"].is_object(), "{refused}");
    assert_eq!(b.sessions().len(), before, "an invalid recipient must not create an orphan");
    let child = ca
        .call(
            method::SESSION_NEW,
            new(
                json!({
                    "peer": "b", "harness": "fake", "name": "child", "reportTo": "starter"
                }),
                Some(&root),
            ),
        )
        .await;
    let child =
        child["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{child}")).to_owned();
    let watches = ca.call(method::MUX_WATCH_LS, json!({})).await;
    let watches = watches["result"]["watches"].as_array().unwrap();
    assert_eq!(watches.len(), 1);
    assert_eq!(watches[0]["to"], parent);
    assert_eq!(watches[0]["until"], json!(["closed", "blocked"]));
    assert_eq!(watches[0]["sessions"], json!([format!("b/{child}")]));
    assert_eq!(watches[0]["active"], true, "a newborn idle chat has not reported a turn");
    let mut app = C::open(&a, Origin::LocalApp);
    let app_child = app
        .call(
            method::SESSION_NEW,
            new(
                json!({"peer": "b", "harness": "fake", "name": "app-child", "reportTo": "starter"}),
                Some(&root),
            ),
        )
        .await;
    assert!(app_child["result"]["sessionId"].is_string(), "{app_child}");
    let watches = ca.call(method::MUX_WATCH_LS, json!({})).await;
    assert_eq!(watches["result"]["watches"].as_array().unwrap().len(), 2);

    // The child emits its refusal in its journal. The starter's daemon reads it over
    // the peer link and delivers the report without running any tool in the child.
    let mut events = a.subscribe();
    let remote = b.resolve(&child).unwrap();
    // Force the inventory to lag the start reply without deleting the actual child.
    // A missing cached row must not consume the failure watch as a closed session.
    let peer = a.peer_by_name("b").unwrap();
    a.forget_remote(("b", peer.generation), &child, Some(remote.meta().created_at));
    assert!(a.resolve_remote(&format!("b/{child}")).is_none());
    let mut receiver = C::open(&b, Origin::Peer);
    let refused = receiver.call(method::SESSION_PROMPT, json!({
        "sessionId": child, "prompt": [{"type": "text", "text": "remote-repository-refused"}]
    })).await;
    assert!(refused["error"].is_null(), "{refused}");
    a.start_watches();
    let report = tokio::time::timeout(Duration::from_secs(15), async {
        loop {
            let event = events.recv().await.unwrap();
            if event.session_id == parent
                && event.record.kind == "user_message"
                && let Some(text) = event.record.msg["text"].as_str()
                && text.contains("index.lock")
            {
                break text.to_owned();
            }
        }
    })
    .await
    .expect("the remote refusal never reached the starter");
    assert!(report.contains("blocked") && report.contains("Full access"), "{report}");
    b.shutdown_all().await;
    a.shutdown_all().await;
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn an_owner_approve_all_start_without_cwd_uses_a_durable_host_folder() {
    let root = scratch("full-access-folder");
    let (a, b) = pair("full-access-folder", true, &root).await;
    let name = format!("full-access-folder-{}", uuid::Uuid::now_v7());
    let mut caller = C::open(&a, Origin::Local);
    let created = caller
        .call(
            method::SESSION_NEW,
            new(
                json!({
                    "peer": "b", "harness": "fake", "name": name, "policy": "approve-all"
                }),
                None,
            ),
        )
        .await;
    let cwd = cwd_of(&b, &created);
    let home = std::fs::canonicalize(dirs::home_dir().unwrap()).unwrap();
    assert_eq!(cwd, home.join("chats").join(&name));
    assert!(
        b.resolve(created["result"]["sessionId"].as_str().unwrap()).unwrap().meta().vm_boundary
    );
    b.shutdown_all().await;
    a.shutdown_all().await;
    std::fs::remove_dir_all(&cwd).unwrap();
    std::fs::remove_dir_all(&root).unwrap();
}

#[tokio::test]
async fn peer_start_folders_are_served_checkouts_only_and_change_no_trust() {
    let root = scratch("peer-start-folders");
    let outside = scratch("peer-start-outside");
    let alias = outside.join("alias");
    std::os::unix::fs::symlink(&root, &alias).unwrap();
    std::fs::create_dir_all(root.join("atlas/.git")).unwrap();
    std::fs::create_dir_all(root.join("linked")).unwrap();
    std::fs::write(root.join("linked/.git"), "gitdir: ../atlas/.git/worktrees/linked").unwrap();
    std::fs::create_dir_all(root.join("plain")).unwrap();
    std::fs::create_dir_all(outside.join("hidden/.git")).unwrap();
    std::os::unix::fs::symlink(outside.join("hidden"), root.join("escape")).unwrap();

    let mut cfg = Config::default();
    cfg.set("webRoots", &json!([alias, root]).to_string()).unwrap();
    assert_eq!(cfg.web_roots, [root.to_string_lossy()]);
    assert!(cfg.set("webRoots", "/").is_err());
    assert!(cfg.set("webRoots", "relative").is_err());
    assert_eq!(cfg.web_roots, [root.to_string_lossy()]);
    cfg.set("webRoots", "none").unwrap();
    assert!(cfg.web_roots.is_empty());

    let (a, b) = pair("peer-start-folders", true, &alias).await;
    let request = "_acpmux/start_folders";
    b.set_trust_gate(Some(acpmux::trust::Paths {
        claude_json: root.join("claude.json"),
        codex_config: root.join("codex.toml"),
        record: root.join("trust.json"),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    }));
    let mut app = C::open(&a, Origin::LocalApp);
    let reply = app.call(request, json!({"peer": "b"})).await;
    assert_eq!(
        reply["result"]["folders"],
        json!([root.join("atlas"), root.join("linked")]),
        "{reply}"
    );
    assert!(a.sessions().is_empty() && b.sessions().is_empty());
    let mut web = C::open(&b, Origin::Web);
    let mut peer = C::open(&b, Origin::Peer);
    for r in [
        web.call(request, json!({})).await,
        peer.call(request, json!({"peer":"a"})).await,
        peer.call(request, json!({"_meta":{"acpmux":{"via":"web"}}})).await,
    ] {
        assert!(r["error"].is_object(), "{r}");
        assert!(r.get("result").is_none());
    }
    let mut local = C::open(&b, Origin::Local);
    let checkout = alias.join("atlas");
    let start = new(json!({"peer":"b","harness":"fake"}), Some(&checkout));
    let pending = app.call(method::SESSION_NEW, start.clone()).await;
    assert_eq!(reason(&pending), "trust.pending", "{pending}");
    assert!(b.sessions().is_empty());
    let answer = local.call(method::ACP_TRUST_SET, json!({"cwd":checkout,"level":"trusted"})).await;
    assert!(answer.get("error").is_none(), "{answer}");
    let started = app.call(method::SESSION_NEW, start).await;
    assert_eq!(cwd_of(&b, &started), root.join("atlas"));
    assert!(local.call(request, json!({})).await["error"].is_object());
    b.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
    let _ = std::fs::remove_dir_all(&outside);
}
