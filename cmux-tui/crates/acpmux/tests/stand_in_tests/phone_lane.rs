//! The daemon lane of a paired phone (T45): cmux-tui runs a phone's agent verbs
//! (`agent-session-*`, `mobile-chat-send`) on links of its own to this daemon's unix socket, and
//! names the phone first (`_acpmux/phone_lane {device}`, the phone's link id, which the Mac's
//! mobile host stamped on the daemon connection). Such a link is served by the phone's own pairing
//! record (`phone-<device>`, the name the Mac app issues it under), as the phone's own credential
//! is served on the WebSocket listener (`pairing.rs` `origin_of`):
//!
//! - Full access on: the unix socket's rights, the Mac app's own, as before;
//! - Full access off: the Web's rules under the phone's id (asking modes, no folder trust, D13 as
//!   the owner's phone);
//! - removed: refused (`device.revoked`); no record yet: refused with a reason to try again
//!   (`device.pending`), until the Mac app issues the record.
//!
//! A change of the setting or a removal ends the link (the daemon connects again); a new
//! credential for the phone does not, and the lane names the phone by its record on each request.
#![cfg(unix)]

// This process runs stand-in agents (the fake agents under tests/).

use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::server::{Origin, serve_connection_with};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;
use tokio::sync::mpsc;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
const FAKE_CLAUDE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");
/// The phone's link id, as the Mac's mobile host knows it.
const PHONE: &str = "4F1C2B7A-90D3-4E65-8C21-A1B2C3D4E5F6";
/// The pairing name the Mac app issues that phone's credential under
/// (`MobileHostPairedDevices.acpmuxRecordName`).
const RECORD: &str = "phone-4f1c2b7a-90d3-4e65-8c21-a1b2c3d4e5f6";
const WAIT: Duration = Duration::from_secs(30);

fn dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("apl-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(d.join("work")).unwrap();
    std::fs::canonicalize(&d).unwrap()
}

fn hub(d: &Path) -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {
            "fakeclaude": {"argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio"},
            "ftarget": {"argv": ["python3", FAKE], "family": "target"},
        },
        "defaultHarness": "fakeclaude",
        "permissionPolicy": "ask",
        "webRoots": [d.join("work")],
        "webAskingModes": {"target": ["strict"]},
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    // A server, on each machine: a Mac's question is kept in the person's own ~/.acpmux.
    hub.set_trust_mac(Some(false));
    hub
}

/// The daemon's unix socket, served in this process.
fn socket(hub: &Arc<Hub>, d: &Path) -> PathBuf {
    let path = d.join("a.sock");
    let listener = tokio::net::UnixListener::bind(&path).unwrap();
    tokio::spawn(acpmux::server::serve_unix(hub.clone(), listener));
    path
}

/// One connection to the unix socket, as cmux-tui's `AcpmuxLink` opens it.
struct Link {
    read: BufReader<tokio::net::unix::OwnedReadHalf>,
    write: tokio::net::unix::OwnedWriteHalf,
    next: i64,
}

impl Link {
    async fn open(path: &Path) -> Self {
        let (read, write) = UnixStream::connect(path).await.unwrap().into_split();
        Link { read: BufReader::new(read), write, next: 0 }
    }

    /// A link that names `device` first, as cmux-tui does for a phone's daemon lane; the answer.
    async fn phone(path: &Path, device: &str) -> (Self, Value) {
        let mut link = Self::open(path).await;
        let answer = link.call("_acpmux/phone_lane", json!({"device": device})).await;
        (link, answer)
    }

    async fn call(&mut self, method: &str, params: Value) -> Value {
        let id = self.send(method, params).await;
        self.reply(id).await
    }

    /// Sends a request without waiting for its answer: its id.
    async fn send(&mut self, method: &str, params: Value) -> i64 {
        self.next += 1;
        let id = self.next;
        let line = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        self.write.write_all(format!("{line}\n").as_bytes()).await.unwrap();
        id
    }

    /// Sends a notification (no id, no answer), as the phone's Stop is.
    async fn notify(&mut self, method: &str, params: Value) {
        let line = json!({"jsonrpc": "2.0", "method": method, "params": params});
        self.write.write_all(format!("{line}\n").as_bytes()).await.unwrap();
    }

    /// The answer to request `id`.
    async fn reply(&mut self, id: i64) -> Value {
        loop {
            let mut text = String::new();
            let read = tokio::time::timeout(WAIT, self.read.read_line(&mut text)).await.unwrap();
            assert!(read.unwrap() > 0, "request {id}: the link ended before its answer");
            let v: Value = serde_json::from_str(&text).unwrap();
            if v.get("id").and_then(Value::as_i64) == Some(id) && v.get("method").is_none() {
                return v;
            }
        }
    }

    /// Whether the daemon ends this link within `within` (its read half reads the end).
    async fn ends_within(&mut self, within: Duration) -> bool {
        tokio::time::timeout(within, async {
            loop {
                let mut text = String::new();
                match self.read.read_line(&mut text).await {
                    Ok(0) | Err(_) => return,
                    Ok(_) => {}
                }
            }
        })
        .await
        .is_ok()
    }

    async fn prompt(&mut self, s: &str, text: &str) -> Value {
        let p = json!({"sessionId": s, "prompt": [{"type": "text", "text": text}]});
        self.call("session/prompt", p).await
    }
}

/// An in-process unix socket client (the Mac's own: Origin::Local).
struct Local(mpsc::Sender<String>, mpsc::Receiver<String>, i64);

impl Local {
    fn new(hub: &Arc<Hub>) -> Self {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_with(hub.clone(), in_rx, out_tx, Origin::Local));
        Local(in_tx, out_rx, 0)
    }

    async fn call(&mut self, m: &str, params: Value) -> Value {
        self.2 += 1;
        let id = self.2;
        let line = json!({"jsonrpc": "2.0", "id": id, "method": m, "params": params});
        self.0.send(line.to_string()).await.unwrap();
        loop {
            let line = tokio::time::timeout(WAIT, self.1.recv()).await.unwrap().unwrap();
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id").and_then(Value::as_i64) == Some(id) && v.get("method").is_none() {
                return v;
            }
        }
    }

    /// A Claude chat the Mac started: the stand-in runs `bypassPermissions`, a mode that does not
    /// ask, after its first turn.
    async fn mac_chat(&mut self, d: &Path) -> String {
        let p = json!({"cwd": d.join("work"), "mcpServers": [], "_meta": {"acpmux": {"harness": "fakeclaude"}}});
        let r = self.call("session/new", p).await;
        let s = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
        let p = json!({"sessionId": s, "prompt": [{"type": "text", "text": "hello"}]});
        assert!(self.call("session/prompt", p).await.get("error").is_none());
        s
    }
}

/// Waits until chat `s` runs a turn, as the Mac reads it.
async fn turn_runs(mac: &mut Local, s: &str, tag: &str) {
    let running = tokio::time::timeout(WAIT, async {
        while mac.call("_acpmux/info", json!({"sessionId": s})).await["result"]["turn"].is_null() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    });
    running.await.unwrap_or_else(|_| panic!("{tag}: the phone's turn never started"));
}

fn reason(v: &Value) -> &str {
    v["error"]["data"]["reason"].as_str().unwrap_or_default()
}

/// The workspace the app tab opens in.
const WORKSPACE: &str = "8d0f4c2e-6b1a-4f3e-9c7d-2a5b8e1f0c34";

/// The app tab start's own `session/new` (cmux-tui `agent_session_start_app_tab.rs`): no policy,
/// so the start level decides for the Mac.
fn app_tab_new(d: &Path, harness: &str) -> Value {
    json!({"cwd": d.join("work"), "mcpServers": [],
        "_meta": {"acpmux": {"harness": harness, "workspaceId": WORKSPACE}}})
}

/// The phone's own record, issued as the Mac app issues it, with its Full-access setting.
fn paired(hub: &Hub, full_access: bool) -> String {
    let (device, _) = hub.pairing.issue_phone(RECORD).unwrap();
    if !full_access {
        hub.pairing.set_full_access(&device.id, false).unwrap();
    }
    device.id
}

/// Full access off: the phone's daemon lane is held to the Web's rules, as its own credential is.
/// A prompt into a chat the Mac runs in a mode that does not ask, a mode switch out of the asking
/// modes, a folder trust answer: refused, as on the phone's own lane. A chat it starts (the app
/// tab start, which names no policy) is started, under the asking policy.
#[tokio::test]
async fn full_access_off_holds_the_phones_daemon_lane_to_the_web_rules() {
    let d = dir("off");
    let hub = hub(&d);
    let path = socket(&hub, &d);
    let mut mac = Local::new(&hub);
    let s = mac.mac_chat(&d).await;
    paired(&hub, false);
    let (mut lane, answer) = Link::phone(&path, PHONE).await;
    assert_eq!(answer["result"]["origin"], "web", "{answer}");
    assert_eq!(answer["result"]["fullAccess"], false, "{answer}");
    let r = lane.prompt(&s, "from the phone").await;
    assert_eq!(reason(&r), "remote.mode_not_asking", "{r}");
    let r =
        lane.call("session/set_mode", json!({"sessionId": s, "modeId": "bypassPermissions"})).await;
    assert!(r.get("error").is_some(), "a mode that does not ask: {r}");
    let r = lane.call("acp.trust.set", json!({"cwd": d.join("work"), "level": "trusted"})).await;
    assert_eq!(reason(&r), "trust.remote", "{r}");
    // Reading the folder's trust stays.
    let r = lane.call("acp.trust.get", json!({"cwd": d.join("work")})).await;
    assert!(r.get("error").is_none(), "{r}");
    // The app tab start goes on, under the asking policy (not refused).
    let r = lane.call("session/new", app_tab_new(&d, "ftarget")).await;
    let started = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    let info = mac.call("_acpmux/info", json!({"sessionId": started})).await;
    assert_eq!(info["result"]["policy"], "ask", "{info}");
    let _ = std::fs::remove_dir_all(&d);
}

/// The Cloud mobile marker (`via: cloud-mobile`), which cmux-tui's mobile relay stamps on every
/// phone prompt, changes nothing on a phone's lane: the phone's Full access setting decides. Off,
/// a prompt into a chat in a mode that does not ask is refused, whatever the prompt claims; on,
/// it runs, as the Mac app's does.
#[tokio::test]
async fn a_marked_phone_prompt_follows_the_phones_full_access() {
    for on in [false, true] {
        let d = dir(if on { "marker-on" } else { "marker-off" });
        let hub = hub(&d);
        let path = socket(&hub, &d);
        let mut mac = Local::new(&hub);
        let s = mac.mac_chat(&d).await;
        paired(&hub, on);
        let (mut lane, _) = Link::phone(&path, PHONE).await;
        let p = json!({"sessionId": s, "prompt": [{"type": "text", "text": "marked"}],
            "_meta": {"acpmux": {"promptId": "phone-1", "via": "cloud-mobile",
                "ownerPhone": {"device": PHONE, "fullAccess": true}}}});
        let r = lane.call("session/prompt", p).await;
        if on {
            assert_eq!(r["result"]["stopReason"], "end_turn", "Full access on: {r}");
        } else {
            assert_eq!(reason(&r), "remote.mode_not_asking", "Full access off: {r}");
        }
        let _ = std::fs::remove_dir_all(&d);
    }
}

/// Full access on (the default for a phone): the lane is the unix socket's, the Mac app's own
/// rights, nothing refused that the Mac app does: the prompt runs, the mode switches, the folder
/// trust answer is recorded, and the app tab start names no policy.
#[tokio::test]
async fn full_access_on_serves_the_phones_daemon_lane_as_the_mac_app() {
    let d = dir("on");
    let hub = hub(&d);
    let path = socket(&hub, &d);
    let mut mac = Local::new(&hub);
    let s = mac.mac_chat(&d).await;
    paired(&hub, true);
    let (mut lane, answer) = Link::phone(&path, PHONE).await;
    assert_eq!(answer["result"]["origin"], "local", "{answer}");
    assert_eq!(answer["result"]["fullAccess"], true, "{answer}");
    let r = lane.prompt(&s, "from the phone").await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "{r}");
    let r = lane.call("session/set_mode", json!({"sessionId": s, "modeId": "plan"})).await;
    assert!(r.get("error").is_none(), "{r}");
    let r = lane.call("acp.trust.set", json!({"cwd": d.join("work"), "level": "trusted"})).await;
    assert!(r.get("error").is_none(), "{r}");
    let r = lane.call("session/new", app_tab_new(&d, "ftarget")).await;
    let started = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    let info = mac.call("_acpmux/info", json!({"sessionId": started})).await;
    assert_eq!(info["result"]["policy"], Value::Null, "the Mac's own start names none: {info}");
    let _ = std::fs::remove_dir_all(&d);
}

/// A removed phone (its record revoked in Settings) is refused at the lane's first line, and a
/// lane it held open ends with the removal.
#[tokio::test]
async fn a_removed_phones_daemon_lane_is_refused_and_ended() {
    let d = dir("removed");
    let hub = hub(&d);
    let path = socket(&hub, &d);
    let id = paired(&hub, true);
    let (mut open, answer) = Link::phone(&path, PHONE).await;
    assert!(answer.get("error").is_none(), "{answer}");
    hub.pairing.revoke(&id).unwrap();
    assert!(open.ends_within(Duration::from_secs(5)).await, "the open lane outlived the removal");
    let (_, answer) = Link::phone(&path, PHONE).await;
    assert_eq!(reason(&answer), "device.revoked", "{answer}");
    let _ = std::fs::remove_dir_all(&d);
}

/// The person's switch ends an open lane, which was served by the setting it had; the daemon's
/// next lane is served by the new one.
#[tokio::test]
async fn turning_full_access_off_ends_an_open_phone_lane() {
    let d = dir("toggle");
    let hub = hub(&d);
    let path = socket(&hub, &d);
    let id = paired(&hub, true);
    let (mut open, _) = Link::phone(&path, PHONE).await;
    hub.pairing.set_full_access(&id, false).unwrap();
    assert!(open.ends_within(Duration::from_secs(5)).await, "the lane outlived the switch");
    let (_, answer) = Link::phone(&path, PHONE).await;
    assert_eq!(answer["result"]["origin"], "web", "{answer}");
    let _ = std::fs::remove_dir_all(&d);
}

/// A phone whose record the Mac app has not issued yet is refused at the lane's first line with a
/// reason to try again (`device.pending`), never served under other rules in the meantime: a chat
/// it started then would keep them once the record came. Once the record is there, a new lane is
/// served by it, Full access on as the Mac app.
#[tokio::test]
async fn a_phone_with_no_record_yet_waits_for_it() {
    let d = dir("unpaired");
    let hub = hub(&d);
    let path = socket(&hub, &d);
    let mut mac = Local::new(&hub);
    let s = mac.mac_chat(&d).await;
    let (_, answer) = Link::phone(&path, PHONE).await;
    assert_eq!(reason(&answer), "device.pending", "{answer}");
    assert_eq!(answer["error"]["data"]["retryable"], true, "{answer}");
    paired(&hub, true);
    let (mut lane, answer) = Link::phone(&path, PHONE).await;
    assert_eq!(answer["result"]["origin"], "local", "{answer}");
    let r = lane.prompt(&s, "with its record").await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "{r}");
    let r = lane.call("session/new", app_tab_new(&d, "ftarget")).await;
    let started = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    let info = mac.call("_acpmux/info", json!({"sessionId": started})).await;
    assert_eq!(info["result"]["policy"], Value::Null, "a full-access start: {info}");
    let _ = std::fs::remove_dir_all(&d);
}

/// A link that names no phone is the unix socket's, unchanged (the Mac app's own, an agent's).
#[tokio::test]
async fn a_link_that_names_no_phone_is_unchanged() {
    let d = dir("plain");
    let hub = hub(&d);
    let path = socket(&hub, &d);
    let mut mac = Local::new(&hub);
    let s = mac.mac_chat(&d).await;
    paired(&hub, false);
    let mut link = Link::open(&path).await;
    let r = link.prompt(&s, "the Mac").await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "{r}");
    let _ = std::fs::remove_dir_all(&d);
}

/// Only a phone id as the link gives it (ASCII letters, digits and `-`, at most 74) names a lane:
/// any other id could map onto another phone's pairing name (a character dropped, a long id cut),
/// so it is refused, and the daemon treats the refusal as it treats a removed phone's.
#[tokio::test]
async fn a_lane_naming_a_phone_id_that_is_not_canonical_is_refused() {
    let d = dir("canonical");
    let hub = hub(&d);
    let path = socket(&hub, &d);
    paired(&hub, true);
    let accented = format!("{}\u{e9}", &PHONE[..PHONE.len() - 1]);
    let long = format!("{PHONE}-{}", "a".repeat(74 - PHONE.len()));
    for device in [accented.as_str(), long.as_str(), "4F1C/2B7A", ""] {
        let (_, answer) = Link::phone(&path, device).await;
        assert_eq!(answer["error"]["code"], -32602, "{device:?}: {answer}");
        assert_eq!(reason(&answer), "device.invalid", "{device:?}: {answer}");
    }
    let (_, answer) = Link::phone(&path, PHONE).await;
    assert_eq!(answer["result"]["origin"], "local", "the phone's own id: {answer}");
    let _ = std::fs::remove_dir_all(&d);
}

/// A turn the phone's lane started with Full access on, in a mode that does not ask, ends when the
/// person turns that phone's Full access off or removes the phone, as a turn its own credential
/// started does (#76046): the lane's turn carries the phone (`remote_guard::sending_device`),
/// which `Hub::hold_policies_again` reads. Ending the lane alone would leave the turn running.
#[tokio::test]
async fn turning_full_access_off_or_removing_the_phone_ends_its_lanes_running_turn() {
    for (tag, removed) in [("lane-turn-off", false), ("lane-turn-removed", true)] {
        let d = dir(tag);
        let hub = hub(&d);
        let path = socket(&hub, &d);
        let mut mac = Local::new(&hub);
        let s = mac.mac_chat(&d).await;
        let id = paired(&hub, true);
        let (mut lane, answer) = Link::phone(&path, PHONE).await;
        assert_eq!(answer["result"]["origin"], "local", "{tag}: {answer}");
        let p = json!({"sessionId": s, "prompt": [{"type": "text", "text": "long-step"}]});
        let turn = lane.send("session/prompt", p).await;
        turn_runs(&mut mac, &s, tag).await;
        let r = if removed {
            mac.call("_acpmux/pair_revoke", json!({"id": id})).await
        } else {
            mac.call("_acpmux/pair_set", json!({"id": id, "fullAccess": false})).await
        };
        assert!(r.get("error").is_none(), "{tag}: {r}");
        let r = tokio::time::timeout(Duration::from_secs(10), lane.reply(turn))
            .await
            .unwrap_or_else(|_| panic!("{tag}: the phone's turn still runs"));
        assert_eq!(r["result"]["stopReason"], "cancelled", "{tag}: {r}");
        let _ = std::fs::remove_dir_all(&d);
    }
}

/// The Mac app issues the phone a new credential at each launch and reconnect, which keeps its
/// Full-access setting: an open lane is served the same, so it stays open, its next prompt runs
/// and its Stop stops that turn (`pairing::device_refusal` reads the lane by its record), with
/// Full access on or off. Off, the lane still names the id it was served under, and a chat it
/// started under that id stays its own (`Pairing::current_phone`). Turning the switch off, or
/// removing the phone, still ends it.
#[tokio::test]
async fn a_new_credential_for_the_phone_leaves_its_open_lane_open() {
    for (tag, full_access) in [("reissue-on", true), ("reissue-off", false)] {
        let d = dir(tag);
        let hub = hub(&d);
        let path = socket(&hub, &d);
        let mut mac = Local::new(&hub);
        let before = paired(&hub, full_access);
        let (mut lane, answer) = Link::phone(&path, PHONE).await;
        assert_eq!(answer["result"]["fullAccess"], full_access, "{tag}: {answer}");
        // On, the Mac's own chat; off, one the phone started on the lane before the new credential.
        let (s, long_turn) = if full_access {
            (mac.mac_chat(&d).await, "long-step")
        } else {
            let r = lane.call("session/new", app_tab_new(&d, "ftarget")).await;
            let s = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{tag}: {r}"));
            (s.to_owned(), "until-cancel")
        };
        let (now, _) = hub.pairing.issue_phone(RECORD).unwrap();
        assert_ne!(now.id, before, "{tag}: a new credential");
        assert_eq!(hub.pairing.full_access(&now.id), full_access, "{tag}: the setting stays");
        assert!(!lane.ends_within(Duration::from_millis(300)).await, "{tag}: the lane ended");
        let p = json!({"sessionId": s, "prompt": [{"type": "text", "text": long_turn}]});
        let turn = lane.send("session/prompt", p).await;
        turn_runs(&mut mac, &s, tag).await;
        lane.notify("session/cancel", json!({"sessionId": s})).await;
        let r = tokio::time::timeout(Duration::from_secs(10), lane.reply(turn))
            .await
            .unwrap_or_else(|_| panic!("{tag}: the lane's Stop did not stop its turn"));
        assert_eq!(r["result"]["stopReason"], "cancelled", "{tag}: {r}");
        if full_access {
            hub.pairing.set_full_access(&now.id, false).unwrap();
        } else {
            let trust = json!({"cwd": d.join("work"), "level": "trusted"});
            let r = lane.call("acp.trust.set", trust).await;
            assert_eq!(reason(&r), "trust.remote", "{tag}: still the Web's rules: {r}");
            hub.pairing.revoke(&now.id).unwrap();
        }
        assert!(
            lane.ends_within(Duration::from_secs(5)).await,
            "{tag}: the lane outlived the change"
        );
        let _ = std::fs::remove_dir_all(&d);
    }
}

/// A lane names its phone by the record on each request (`Transport::lane_device`), not by the
/// credential it opened under: after more new credentials than the store follows back
/// (`Pairing::current_phone`, 256), an open lane's prompt still runs as the phone's, with its Full
/// access.
#[tokio::test]
async fn a_lane_is_its_phones_after_any_number_of_new_credentials() {
    let d = dir("reissue-many");
    let hub = hub(&d);
    let path = socket(&hub, &d);
    let mut mac = Local::new(&hub);
    let s = mac.mac_chat(&d).await;
    paired(&hub, true);
    let (mut lane, answer) = Link::phone(&path, PHONE).await;
    assert_eq!(answer["result"]["origin"], "local", "{answer}");
    for _ in 0..257 {
        hub.pairing.issue_phone(RECORD).unwrap();
    }
    let r = lane.prompt(&s, "after many new credentials").await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "{r}");
    let _ = std::fs::remove_dir_all(&d);
}

/// A lane whose phone's Full access is off sends a prompt to a Claude chat another of the owner's
/// machines started (peer `b`): this Mac says on it that it is the owner's own phone
/// (`remote_guard::attest_owner_phone`), so the peer holds it to the Web's asking rule rather than
/// refusing it as a stranger's (`remote.local_claude_session`). It still says so after the Mac app
/// issued the phone a new credential: the claim names the phone's live record.
#[tokio::test]
async fn an_off_lanes_prompt_to_a_peers_claude_chat_names_the_phone_after_a_new_credential() {
    use acpmux::server::peer_auth::{PeerAuth, token_path};
    use acpmux::server::{ConnAuth, WsAuth, bind_ws, serve_connection_authed, serve_ws_with};
    let db = dir("peer-b");
    let b = hub(&db);
    let home = db.join("home");
    let auth = PeerAuth::create(&home).unwrap();
    let token = std::fs::read_to_string(token_path(&home)).unwrap();
    let l = bind_ws("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    let ws = WsAuth { local_app: None, peer: Some(Arc::new(auth)) };
    tokio::spawn(serve_ws_with(b.clone(), l, "tok".into(), ws));
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    let (o, a) = (Origin::Local, ConnAuth::LocalSocket);
    tokio::spawn(serve_connection_authed(b.clone(), in_rx, out_tx, o, a));
    let mut b_mac = Local(in_tx, out_rx, 0);
    let p =
        json!({"cwd": db.join("work"), "mcpServers": [], "_meta": {"acpmux": {"name": "coord"}}});
    let r = b_mac.call("session/new", p).await;
    let coord = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    let p = json!({"sessionId": coord, "prompt": [{"type": "text", "text": "hello"}]});
    assert!(b_mac.call("session/prompt", p).await.get("error").is_none());
    let da = dir("peer-a");
    let a = hub(&da);
    let url = format!("ws://127.0.0.1:{port}");
    a.add_peer("b", &url, Some("tok".into()), Some(token), true).await.unwrap();
    let connected = async {
        while a.peers().into_iter().find(|p| p["name"] == "b").expect("listed")["state"]
            != "connected"
        {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    };
    tokio::time::timeout(Duration::from_secs(60), connected).await.expect("b never connected");
    let path = socket(&a, &da);
    paired(&a, false);
    let (mut lane, answer) = Link::phone(&path, PHONE).await;
    assert_eq!(answer["result"]["origin"], "web", "{answer}");
    let r = lane.prompt("b/coord", "before the new credential").await;
    assert_eq!(reason(&r), "remote.mode_not_asking", "the owner's phone on b: {r}");
    a.pairing.issue_phone(RECORD).unwrap();
    let r = lane.prompt("b/coord", "after the new credential").await;
    assert_eq!(reason(&r), "remote.mode_not_asking", "still the owner's phone on b: {r}");
    b.shutdown_all().await;
    a.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&da);
    let _ = std::fs::remove_dir_all(&db);
}
