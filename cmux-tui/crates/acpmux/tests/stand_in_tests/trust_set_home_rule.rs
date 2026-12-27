//! T45: an `acp.trust.set` from a connection that is not the person's own unix socket follows the
//! folder rule the Mac's pane and the daemon's `agent-session-trust` hold
//! (`server/remote_guard/home_rule.rs`): never `/` or a folder above the home folder, and the home
//! folder itself only with `homeConfirmed`, once the person chose it as the chat's folder. Each
//! kind of connection, with the home folder named for the test (`Hub::set_trust_home`), never the
//! real one: the owner's phone served as the app's pane, a set a peer daemon forwards for it, a Web
//! client (which keeps the roots refusal, so it learns nothing of home), and the unix socket and
//! the Mac app's own pane, which keep what they had. The guard of a set recorded here past the
//! folder step is `src/server/remote_guard/home_rule_tests.rs`.
#![cfg(unix)]

use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::{Message, method};
use acpmux::server::peer_auth::PeerAuth;
use acpmux::server::{
    ConnAuth, Origin, WsAuth, bind_ws, serve_connection_authed, serve_connection_device,
    serve_ws_with,
};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const ABOVE_HOME: &str = "trust.above_home";
const HOME_UNCONFIRMED: &str = "trust.home_unconfirmed";
const OUTSIDE_ROOTS: &str = "remote.cwd_outside_roots";

/// `<t>/home` is the home folder the hubs judge against; `<t>/home/project` a project in it, and
/// the only Web root; `<t>/home/project/up` a link to `<t>`.
struct Folders {
    t: PathBuf,
    home: PathBuf,
    project: PathBuf,
}

fn folders(tag: &str) -> Folders {
    let t = std::env::temp_dir().join(format!("tshr-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&t);
    std::fs::create_dir_all(t.join("home/project")).unwrap();
    let t = std::fs::canonicalize(&t).unwrap();
    std::os::unix::fs::symlink(&t, t.join("home/project/up")).unwrap();
    Folders { home: t.join("home"), project: t.join("home/project"), t }
}

impl Drop for Folders {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.t);
    }
}

/// A hub whose trust record is `<t>/<name>/trust.json` and whose home folder is `<t>/home`.
fn hub(f: &Folders, name: &str) -> Arc<Hub> {
    let mut cfg =
        Config { web_roots: vec![f.project.to_string_lossy().into_owned()], ..Default::default() };
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let state = f.t.join(name);
    hub.set_trust_gate(Some(acpmux::trust::Paths {
        claude_json: state.join("claude.json"),
        codex_config: state.join("config.toml"),
        record: state.join("trust.json"),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    }));
    hub.set_trust_home(Some(f.home.clone()));
    // The folder rule alone: a Mac also asks its person (`read_grant/trust_ask.rs`).
    hub.set_trust_mac(Some(false));
    hub
}

/// What `name`'s trust record holds: each folder and its level.
fn record(f: &Folders, name: &str) -> BTreeMap<String, String> {
    std::fs::read(f.t.join(name).join("trust.json"))
        .map(|bytes| serde_json::from_slice(&bytes).unwrap())
        .unwrap_or_default()
}

fn text(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

/// Every answer the tests send, by what it names: `(what, cwd, homeConfirmed)`. The first six are
/// home or above it, spelled each way the folder rule resolves.
fn asks(f: &Folders) -> [(&'static str, String, bool); 8] {
    [
        ("/", "/".into(), false),
        ("a folder above home", text(&f.t), false),
        ("home", text(&f.home), false),
        ("home with a trailing slash", format!("{}/", text(&f.home)), false),
        ("a `..` path above home", text(&f.project.join("../..")), false),
        ("a link above home", text(&f.project.join("up")), false),
        ("home, chosen by the person", text(&f.home), true),
        ("a project under home", text(&f.project), false),
    ]
}

/// Why the folder rule refuses `what` (one of [`asks`]), or None for the last two.
fn rule(what: &str) -> Option<&'static str> {
    match what {
        "home" | "home with a trailing slash" => Some(HOME_UNCONFIRMED),
        "home, chosen by the person" | "a project under home" => None,
        _ => Some(ABOVE_HOME),
    }
}

fn set(cwd: &str, confirmed: bool) -> Value {
    let mut params = json!({"cwd": cwd, "level": "trusted"});
    if confirmed {
        params["homeConfirmed"] = json!(true);
    }
    params
}

fn reason(v: &Value) -> &str {
    v["error"]["data"]["reason"].as_str().unwrap_or_default()
}

/// Whether a refusal names the folder it resolved to (`data.cwd`): only the owner's phone is told.
fn tells_folder(v: &Value) -> bool {
    v["error"]["data"].get("cwd").is_some()
}

struct Client(mpsc::Sender<String>, mpsc::Receiver<String>, i64);

impl Client {
    fn new(hub: &Arc<Hub>, origin: Origin, auth: ConnAuth) -> Self {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_authed(hub.clone(), in_rx, out_tx, origin, auth));
        Client(in_tx, out_rx, 0)
    }

    /// A phone's own credential, served as its Full-access setting says (`pairing.rs` `origin_of`).
    fn device(hub: &Arc<Hub>, token: &str) -> Self {
        let proof = hub.pairing.device_for(token).expect("a live credential");
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_device(hub.clone(), in_rx, out_tx, proof));
        Client(in_tx, out_rx, 0)
    }

    /// The whole reply to `m`.
    async fn call(&mut self, m: &str, params: Value) -> Value {
        self.2 += 1;
        let id = self.2;
        self.0.send(Message::request(id, m, params).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.1.recv())
                .await
                .expect("an answer in time")
                .expect("the connection stays open");
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) && v.get("method").is_none() {
                return v;
            }
        }
    }
}

/// The owner's phone with Full access on (served as the app's pane, `Origin::LocalApp` with
/// `ConnAuth::Device`) could trust `/`, a folder above home and home itself with no confirmation:
/// now only what the Mac allows, and the same `homeConfirmed` the daemon reads lets home through.
#[tokio::test]
async fn the_owners_phone_trusts_only_the_folders_the_mac_would() {
    let f = folders("phone");
    let hub = hub(&f, "mac");
    let (_, token) = hub.pairing.issue_phone("phone-iphone").unwrap();
    let mut phone = Client::device(&hub, &token);
    for (what, cwd, confirmed) in asks(&f) {
        let r = phone.call(method::ACP_TRUST_SET, set(&cwd, confirmed)).await;
        match rule(what) {
            Some(refusal) => {
                assert_eq!(reason(&r), refusal, "{what}: {r}");
                assert!(!r["error"]["message"].as_str().unwrap().contains("trust."), "{r}");
                // The phone is told what its answer resolved to.
                let resolved = match (what, refusal) {
                    ("/", _) => "/".to_owned(),
                    (_, HOME_UNCONFIRMED) => text(&f.home),
                    _ => text(&f.t),
                };
                assert_eq!(r["error"]["data"]["cwd"], json!(resolved), "{what}: {r}");
            }
            None => assert_eq!(r["result"]["level"], "trusted", "{what}: {r}"),
        }
    }
    // Don't Trust and Undo stay open on any folder: they record no trust.
    for level in ["untrusted", "unknown"] {
        let r = phone.call(method::ACP_TRUST_SET, json!({"cwd": "/", "level": level})).await;
        assert!(r.get("error").is_none(), "{level} on /: {r}");
    }
    let wrong = json!({"cwd": f.project, "level": "trusted", "homeConfirmed": "yes"});
    let r = phone.call(method::ACP_TRUST_SET, wrong).await;
    assert_eq!(r["error"]["message"], "homeConfirmed must be true or false", "{r}");
    let trusted = BTreeMap::from([
        (text(&f.home), "trusted".to_owned()),
        (text(&f.project), "trusted".to_owned()),
    ]);
    assert_eq!(record(&f, "mac"), trusted, "only home (chosen) and the project are recorded");
    hub.shutdown_all().await;
}

/// A Web client never answers folder trust (`trust.remote`), and home and above are outside its
/// roots: it keeps that refusal (`remote.cwd_outside_roots`), the same for home, the folders above
/// it and any other folder outside the roots, so no answer tells it which folder is home. So does a
/// phone whose Full access the person turned off, which is served as the Web.
#[tokio::test]
async fn a_web_client_keeps_the_roots_refusal_and_learns_nothing_of_home() {
    let f = folders("web");
    let hub = hub(&f, "mac");
    let (held, held_token) = hub.pairing.issue_phone("phone-held").unwrap();
    hub.pairing.set_full_access(&held.id, false).unwrap();
    let clients = [
        ("the dashboard token", Client::new(&hub, Origin::Web, ConnAuth::ListenerToken)),
        ("a phone with Full access off", Client::device(&hub, &held_token)),
    ];
    for (who, mut client) in clients {
        for (what, cwd, confirmed) in asks(&f) {
            let r = client.call(method::ACP_TRUST_SET, set(&cwd, confirmed)).await;
            let refusal = match what {
                "a project under home" => "trust.remote",
                _ => OUTSIDE_ROOTS,
            };
            assert_eq!(reason(&r), refusal, "{who}, {what}: {r}");
            assert!(!tells_folder(&r), "the Web is not told this machine's folders: {r}");
        }
    }
    assert!(record(&f, "mac").is_empty(), "a Web client records no trust");
    hub.shutdown_all().await;
}

/// B's WebSocket listener with a peer token (`server/peer_auth.rs`): its port and the token.
async fn listen_with_peer_token(f: &Folders, b: Arc<Hub>) -> (u16, String) {
    let home = f.t.join("b-peer-auth");
    let auth = PeerAuth::create(&home).unwrap();
    let token = std::fs::read_to_string(acpmux::server::peer_auth::token_path(&home)).unwrap();
    let l = bind_ws("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    let auth = WsAuth { local_app: None, peer: Some(Arc::new(auth)) };
    tokio::spawn(serve_ws_with(b, l, "tok".into(), auth));
    (port, token)
}

/// The owner's phone on Mac A names Mac B (`peer`): A checks only the path's shape and forwards
/// the set, and B, which serves it as a peer, judges the folder by its own home folder rule.
#[tokio::test]
async fn a_set_a_peer_forwards_meets_the_folder_rule_where_the_folder_is() {
    let f = folders("peer");
    let (a, b) = (hub(&f, "a"), hub(&f, "b"));
    let (port, peer_token) = listen_with_peer_token(&f, b.clone()).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let (_, token) = a.pairing.issue_phone("phone-iphone").unwrap();
    let mut phone = Client::device(&a, &token);
    for (what, cwd, confirmed) in asks(&f) {
        let mut params = set(&cwd, confirmed);
        params["peer"] = json!("b");
        let r = phone.call(method::ACP_TRUST_SET, params).await;
        match (what, rule(what)) {
            // B's Web roots, which never hold home, still refuse it past the folder rule.
            ("home, chosen by the person", _) => assert_eq!(reason(&r), OUTSIDE_ROOTS, "{r}"),
            (_, Some(refusal)) => {
                assert_eq!(reason(&r), refusal, "{what}: {r}");
                assert!(!tells_folder(&r), "B tells a peer none of its folders: {r}");
            }
            (_, None) => {
                assert_eq!(r["result"]["peer"], "b", "{what}: {r}");
                assert_eq!(r["result"]["level"], "trusted", "{what}: {r}");
            }
        }
    }
    let project = BTreeMap::from([(text(&f.project), "trusted".to_owned())]);
    assert_eq!(record(&f, "b"), project, "B records only the project");
    assert!(record(&f, "a").is_empty(), "A records nothing for B's folder");
    a.shutdown_all().await;
    b.shutdown_all().await;
}

/// The unix socket (the person's CLI, the app's own calls, the daemon) and the Mac app's own pane,
/// proven by this launch's app token, keep what they had: the pane's host already holds the rule
/// with its roots, and the daemon judges it before it asks.
#[tokio::test]
async fn the_unix_socket_and_the_macs_own_pane_keep_what_they_had() {
    let f = folders("local");
    let hub = hub(&f, "mac");
    let clients = [
        ("the unix socket", Client::new(&hub, Origin::Local, ConnAuth::LocalSocket)),
        ("the Mac app's own pane", Client::new(&hub, Origin::LocalApp, ConnAuth::LocalApp)),
    ];
    for (who, mut client) in clients {
        for (what, cwd, confirmed) in asks(&f) {
            let r = client.call(method::ACP_TRUST_SET, set(&cwd, confirmed)).await;
            assert_eq!(r["result"]["level"], "trusted", "{who}, {what}: {r}");
        }
    }
    let kept = record(&f, "mac");
    for folder in ["/".to_owned(), text(&f.t), text(&f.home), text(&f.project)] {
        assert_eq!(kept.get(&folder).map(String::as_str), Some("trusted"), "{folder}: {kept:?}");
    }
    hub.shutdown_all().await;
}
