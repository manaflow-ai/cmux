//! A paired phone's daemon lane (T45). The Mac's mobile host marks the phone's connection
//! (`set-client-info {remote, device_id, capabilities: [phone-lane-v1]}`) before any line of the
//! phone's, and each link the daemon opens to acpmux for that connection's agent verbs names the
//! phone on its first line (`_acpmux/phone_lane {device}`), so acpmux serves it by that phone's
//! own Full access (acpmux `tests/phone_lane.rs`). Every other connection's links are unchanged.

use crate::server::AgentStartHost;
use crate::server::agent_session_attach::MuxAgentSessionAttachExt;
use crate::server::agent_session_attach::proxy::shares::guest::expire_grants;
use crate::server::agent_session_attach_tests::{
    Client, FakeAcpmux, Fixture, SESSION, agent_tab, assert_code, mux_with, run, terminal_pane,
};
use crate::server::*;
use crate::server::{
    BoundedOutbound, ClientTransport, ConnectionSurfaceScheduler, QueuedSink,
    handle_connection_frame,
};
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::net::Shutdown;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const APP: &str = "install:mac-app-1";
/// How long a refusal or the trust question may take to reach the phone (acpmux refuses at once;
/// the daemon's own calls wait at most 5 s).
const PROMPT: Duration = Duration::from_secs(4);
const PHONE: &str = "4F1C2B7A-90D3-4E65-8C21-A1B2C3D4E5F6";

struct Mac {
    mux: Arc<Mux>,
    door: LaneDoor,
    client: Client,
    _fake: FakeAcpmux,
}

/// How acpmux serves a phone's lane, by the phone's own pairing record (acpmux `PhoneLane`).
#[derive(Clone)]
enum Served {
    /// Full access on: as its unix socket, the Mac app's rules.
    On,
    /// Full access off: under the Web's rules. No folder trust answer (`trust.remote`), and a
    /// chat starts only in a folder inside `roots` (`remote.cwd_outside_roots`), as acpmux's
    /// `remote_guard` answers them.
    Off { roots: Vec<String> },
    /// The phone was removed: the lane's first line is refused (`device.revoked`).
    Removed,
    /// An acpmux older than the lane: its first line is an unknown method (-32601).
    Outdated,
    /// The phone has no pairing record yet (the acpmux helper's `device.pending`, retryable).
    Pending,
    /// acpmux takes the lane's first line and never answers it.
    Silent,
    /// acpmux takes the lane's first line and ends the lane without an answer (restarting).
    Closed,
    /// acpmux answers the lane's first line with a line longer than any answer the daemon reads.
    Overlong,
}

/// A Mac daemon whose acpmux answers a start and folder trust (the folder trusted), behind a
/// [`LaneDoor`] serving a phone's lane as `served`; only the phone's connection (the mobile
/// host's splice) talks to it.
fn mac(label: &str, served: Served) -> Mac {
    mac_with(label, served, true)
}

/// [`mac`], the folder `trusted` or not on this Mac.
fn mac_with(label: &str, served: Served, trusted: bool) -> Mac {
    let fake = FakeAcpmux::start_with(
        label,
        Fixture { start_folder_trusted: Some(trusted), ..Fixture::default() },
    );
    let door = LaneDoor::open(&fake, label, served);
    let mux = Mux::new_for_test(label, crate::SurfaceOptions::default());
    mux.set_acpmux_socket(Some(door.socket.clone()));
    mux.set_agent_start_host(Arc::new(|| AgentStartHost::Allowed));
    let client = Client::connect(&mux, label);
    Mac { mux, door, client, _fake: fake }
}

/// acpmux's side of the lane (acpmux `server/phone_lane.rs`), in front of the fake: a link whose
/// first line is `_acpmux/phone_lane` is answered here as `served` says, and what the Web's rules
/// refuse on it is refused here with acpmux's own error; everything else passes through. Every
/// frame read is recorded, those on a phone's lane with the phone as `_lane`, so a test sees
/// which link a request came on.
struct LaneDoor {
    socket: PathBuf,
    frames: Receiver<Value>,
    state: Arc<Mutex<DoorState>>,
}

/// What the door does next, which a test may change while the daemon runs.
#[derive(Default)]
struct DoorState {
    /// How the next lanes are served, one each in order; the last stays.
    served: Vec<Served>,
    /// A method whose next request on a phone's lane is refused because the phone's Full access
    /// changed since the lane opened (`device.full_access_changed`), the lane then ended, once.
    changes: Option<&'static str>,
    /// What `_acpmux/pair_list` answers on the daemon's own link (the pairing store), if set.
    store: Option<Value>,
}

impl LaneDoor {
    /// Serves the next lanes as `served` says, one each in order (the last stays).
    fn serve(&self, served: Vec<Served>) {
        self.state.lock().unwrap().served = served;
    }

    /// The next `method` on a phone's lane meets a change of the phone's Full access.
    fn change_at(&self, method: &'static str) {
        self.state.lock().unwrap().changes = Some(method);
    }

    /// The pairing store holds `PHONE`'s live record with Full access `on`, or (`None`) a record
    /// from an acpmux older than the setting, without it.
    fn store(&self, on: Option<bool>) {
        let mut phone = json!({"id": "d1", "name": format!("phone-{}", PHONE.to_lowercase()),
            "role": "phone", "revoked_at": null});
        if let Some(on) = on {
            phone["full_access"] = json!(on);
        }
        self.state.lock().unwrap().store = Some(json!({"tickets": [], "devices": [phone]}));
    }
}

impl LaneDoor {
    fn open(fake: &FakeAcpmux, label: &str, served: Served) -> Self {
        static SEQUENCE: AtomicU64 = AtomicU64::new(0);
        let directory = PathBuf::from(format!(
            "/tmp/cmux-lane-{label}-{}-{}",
            std::process::id(),
            SEQUENCE.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&directory).unwrap();
        let socket = directory.join("l.sock");
        // An earlier run of the same pid (a builder's container) may have left one.
        let _ = std::fs::remove_file(&socket);
        let listener = UnixListener::bind(&socket).unwrap();
        let (frames_tx, frames) = channel();
        let upstream = fake.socket.clone();
        let state =
            Arc::new(Mutex::new(DoorState { served: vec![served], ..DoorState::default() }));
        let door = state.clone();
        std::thread::spawn(move || {
            for client in listener.incoming() {
                let Ok(client) = client else { return };
                let (upstream, frames_tx, door) =
                    (upstream.clone(), frames_tx.clone(), door.clone());
                std::thread::spawn(move || pass(client, &upstream, &door, &frames_tx));
            }
        });
        Self { socket, frames, state }
    }
}

/// acpmux's answer to a lane's first line.
fn lane_answer(served: &Served, id: &Value) -> Value {
    match served {
        Served::On => {
            json!({"jsonrpc":"2.0","id":id,"result":{"origin":"local","fullAccess":true}})
        }
        Served::Off { .. } => {
            json!({"jsonrpc":"2.0","id":id,"result":{"origin":"web","fullAccess":false}})
        }
        Served::Removed => json!({"jsonrpc":"2.0","id":id,"error":{"code":-32003,
            "message":"refused","data":{"reason":"device.revoked"}}}),
        Served::Outdated => json!({"jsonrpc":"2.0","id":id,"error":{"code":-32601,
            "message":"method not found: _acpmux/phone_lane"}}),
        Served::Pending => json!({"jsonrpc":"2.0","id":id,"error":{"code":-32003,
            "message":"this phone's access is still being set up",
            "data":{"reason":"device.pending","retryable":true}}}),
        Served::Silent | Served::Closed => Value::Null,
        Served::Overlong => json!({"jsonrpc":"2.0","id":id,"result":{"origin":"local",
            "fullAccess":true,"padding":"x".repeat(5000)}}),
    }
}

/// acpmux's refusal of `frame` on a lane held to the Web's rules (`remote_guard.rs`), if any.
fn web_refusal(served: &Served, frame: &Value) -> Option<Value> {
    let Served::Off { roots } = served else { return None };
    let id = &frame["id"];
    match frame["method"].as_str() {
        Some("acp.trust.set") => Some(json!({"jsonrpc":"2.0","id":id,"error":{"code":-32602,
            "message":"trust.remote: the folder's trust is answered only in the app or over the local unix socket",
            "data":{"reason":"trust.remote"}}})),
        Some("session/set_mode") if frame["params"]["modeId"] == "bypassPermissions" => {
            Some(json!({"jsonrpc":"2.0","id":id,"error":{"code":-32003,
                "message":"Full access is off for this phone","data":{"reason":"remote.mode_not_asking"}}}))
        }
        Some("session/new")
            if !roots.iter().any(|root| {
                frame["params"]["cwd"].as_str().is_some_and(|c| c.starts_with(root))
            }) =>
        {
            Some(json!({"jsonrpc":"2.0","id":id,"error":{"code":-32602,
                "message":"cwd is refused: a remote WebSocket connection may use only a known project or a configured webRoots folder",
                "data":{"reason":"remote.cwd_outside_roots","field":"cwd","servedAs":"remote"}}}))
        }
        _ => None,
    }
}

/// One link through the door: a phone lane's first line answered here, what the lane's rules
/// refuse refused here, every other line passed to the fake and its answers passed back, whole
/// lines only.
fn pass(client: UnixStream, upstream: &Path, door: &Mutex<DoorState>, frames: &Sender<Value>) {
    let back = Arc::new(Mutex::new(client.try_clone().unwrap()));
    let say = |line: &Value| {
        let mut back = back.lock().unwrap();
        let _ = writeln!(back, "{line}");
    };
    let mut lines = BufReader::new(client.try_clone().unwrap()).lines().map_while(Result::ok);
    let Some(first) = lines.next() else { return };
    let opening: Value = serde_json::from_str(&first).unwrap();
    let lane =
        (opening["method"] == "_acpmux/phone_lane").then(|| opening["params"]["device"].clone());
    let served = lane.is_some().then(|| {
        let mut door = door.lock().unwrap();
        if door.served.len() > 1 { door.served.remove(0) } else { door.served[0].clone() }
    });
    let served = served.unwrap_or(Served::On);
    if lane.is_some() {
        let _ = frames.send(opening.clone());
        if matches!(served, Served::Silent) {
            // Held unanswered until the daemon hangs up.
            for _ in lines.by_ref() {}
            return;
        }
        if !matches!(served, Served::Closed) {
            say(&lane_answer(&served, &opening["id"]));
        }
        if matches!(
            served,
            Served::Removed
                | Served::Outdated
                | Served::Pending
                | Served::Closed
                | Served::Overlong
        ) {
            let _ = client.shutdown(Shutdown::Both);
            return;
        }
    }
    let mut fake = UnixStream::connect(upstream).unwrap();
    let answers = BufReader::new(fake.try_clone().unwrap());
    let answered = back.clone();
    std::thread::spawn(move || {
        for line in answers.lines().map_while(Result::ok) {
            let mut back = answered.lock().unwrap();
            if writeln!(back, "{line}").is_err() {
                break;
            }
        }
        let _ = answered.lock().unwrap().shutdown(Shutdown::Both);
    });
    for line in lane.is_none().then_some(first).into_iter().chain(lines) {
        let mut frame: Value = serde_json::from_str(&line).unwrap();
        if let Some(phone) = &lane {
            frame["_lane"] = phone.clone();
        }
        let _ = frames.send(frame.clone());
        if let Some(refusal) = web_refusal(&served, &frame) {
            say(&refusal);
            continue;
        }
        let mut state = door.lock().unwrap();
        if lane.is_some() && state.changes.is_some_and(|m| frame["method"] == m) {
            state.changes = None;
            drop(state);
            say(&json!({"jsonrpc":"2.0","id":frame["id"],"error":{"code":-32003,
                "message":"this phone's Full access changed","data":{"reason":"device.full_access_changed"}}}));
            let _ = client.shutdown(Shutdown::Both);
            break;
        }
        if lane.is_none()
            && frame["method"] == "_acpmux/pair_list"
            && let Some(store) = state.store.clone()
        {
            drop(state);
            say(&json!({"jsonrpc":"2.0","id":frame["id"],"result":store}));
            continue;
        }
        drop(state);
        if writeln!(fake, "{line}").is_err() {
            break;
        }
    }
    let _ = fake.shutdown(Shutdown::Both);
}

/// A fresh canonical folder (macOS's `/tmp` is a symlink).
fn folder(label: &str) -> String {
    let path = PathBuf::from(format!("/tmp/cmux-phone-lane-{label}-{}", std::process::id()));
    std::fs::create_dir_all(&path).unwrap();
    std::fs::canonicalize(&path).unwrap().to_string_lossy().into_owned()
}

impl Mac {
    /// The mobile host's mark on a phone's daemon lane (cmux-mobile-host `services.rs`).
    fn mark_phone(&mut self, device: &str) {
        let marked = self.client.request(json!({"cmd": "set-client-info", "remote": true,
            "device_id": device, "capabilities": ["phone-lane-v1"]}));
        assert_eq!(marked["ok"], json!(true), "{marked}");
    }

    /// The mobile host's mark on a phone's Chief lane: the phone's lane, not a remote device's
    /// (cmux-mobile-host `services.rs` `Lane::Chief`).
    fn mark_chief_lane(&mut self, device: &str) {
        let marked = self.client.request(json!({"cmd": "set-client-info", "device_id": device,
            "capabilities": ["phone-lane-v1"]}));
        assert_eq!(marked["ok"], json!(true), "{marked}");
    }

    /// An unbound agent tab of the Mac app, as its New Tab page makes one.
    fn tab(&self) -> u64 {
        let (_, pane) = terminal_pane(&self.mux);
        run(
            &self.mux,
            json!({"cmd":"new-conversation-tab","pane":pane,
                   "agent_session":{"host":APP,"harness":"claude","session":null}}),
        )["surface"]
            .as_u64()
            .unwrap()
    }

    /// The app's first prompt to that tab (`LiveWorkspaceCreation.swift` `startAppTab`).
    fn start(&mut self, surface: u64, cwd: &str) -> Value {
        self.client.request(json!({"cmd": "agent-session-start", "app_host": APP,
            "surface": surface, "cwd": cwd}))
    }

    /// The app's Trust Folder answer for that tab.
    fn trust(&mut self, surface: u64, cwd: &str, level: Option<&str>) -> Value {
        let mut trust =
            json!({"cmd": "agent-session-trust", "app_host": APP, "surface": surface, "cwd": cwd});
        if let Some(level) = level {
            trust["level"] = json!(level);
        }
        self.client.request(trust)
    }

    /// The daemon's answer to `request`, which must come within [`PROMPT`]: a refusal the phone
    /// waits on, or that never comes, fails the test.
    fn answered_promptly(&mut self, request: Value) -> Value {
        let began = Instant::now();
        let id = self.client.send(request);
        let answer = self.client.answer_within(id, PROMPT);
        assert!(began.elapsed() < PROMPT, "answered after {:?}: {answer}", began.elapsed());
        answer
    }

    /// Every acpmux request the daemon sent, in order, until the fake goes quiet; a request read
    /// on a phone's lane carries the phone it named (`_lane`).
    fn sent(&self) -> Vec<Value> {
        let mut frames = Vec::new();
        while let Ok(frame) = self.door.frames.recv_timeout(Duration::from_millis(300)) {
            if frame["method"].is_string() && frame["method"] != "_acpmux/watch" {
                frames.push(frame);
            }
        }
        frames
    }
}

fn named(frames: &[Value], method: &str) -> Vec<Value> {
    frames.iter().filter(|frame| frame["method"] == method).cloned().collect()
}

fn lanes(frames: &[Value]) -> Vec<Value> {
    named(frames, "_acpmux/phone_lane").iter().map(|f| f["params"]["device"].clone()).collect()
}

/// The app tab start from a phone's lane runs as the Mac's own first send (no policy, no mode
/// table), on a link that names the phone first: acpmux, not the daemon, applies the phone's Full
/// access to it (on: the Mac app's rules; off: the Web's asking rules).
#[test]
fn a_phones_app_tab_start_names_the_phone_to_acpmux() {
    let mut mac = mac("lane-start", Served::On);
    mac.mark_phone(PHONE);
    let surface = mac.tab();
    let cwd = folder("start");
    let started = mac.start(surface, &cwd);
    assert_eq!(started["ok"], json!(true), "{started}");
    assert_eq!(started["data"]["session"], json!(SESSION));
    let frames = mac.sent();
    assert!(lanes(&frames).iter().all(|device| device == PHONE), "{frames:?}");
    let new = named(&frames, "session/new");
    assert_eq!(new.len(), 1, "{frames:?}");
    assert_eq!(new[0]["_lane"], json!(PHONE), "the start ran on the daemon's own link: {new:?}");
    let meta = &new[0]["params"]["_meta"]["acpmux"];
    assert!(meta.get("policy").is_none(), "the Mac's start names no policy: {meta}");
    // The person's chat, as the Mac pane's: acpmux gives it the warm agent the Mac keeps for its
    // next chat instead of a cold start (`not_person`).
    assert_eq!(meta["openedForPerson"], json!(true), "{meta}");
    for frame in named(&frames, "acp.trust.get").iter().chain(&named(&frames, "_acpmux/harnesses"))
    {
        assert_eq!(frame["_lane"], json!(PHONE), "{frame}");
    }
}

/// The app's Trust Folder answer from a phone's lane reads and records on the phone's link.
#[test]
fn a_phones_trust_answer_goes_on_its_lane() {
    let mut mac = mac("lane-trust", Served::On);
    mac.mark_phone(PHONE);
    let surface = mac.tab();
    let cwd = folder("trust");
    let read = mac.trust(surface, &cwd, None);
    assert_eq!(read["ok"], json!(true), "{read}");
    let set = mac.trust(surface, &cwd, Some("trusted"));
    assert_eq!(set["ok"], json!(true), "{set}");
    let frames = mac.sent();
    let calls: Vec<Value> = frames
        .iter()
        .filter(|f| f["method"].as_str().is_some_and(|m| m.starts_with("acp.trust.")))
        .cloned()
        .collect();
    assert_eq!(calls.len(), 2, "{frames:?}");
    for call in &calls {
        assert_eq!(call["_lane"], json!(PHONE), "{call}");
    }
}

/// A phone acpmux no longer serves (removed in Settings) starts nothing: the start, the trust
/// answer and an attach are refused, never run on the daemon's own link instead, and each reply
/// says the phone was removed (`agent_session.not_trusted`, `data.reason: device.revoked`).
#[test]
fn a_removed_phones_start_and_trust_are_refused_and_reach_nothing() {
    let mut mac = mac("lane-removed", Served::Removed);
    mac.mark_phone(PHONE);
    let surface = mac.tab();
    let cwd = folder("removed");
    let attachable = agent_tab(&mac.mux, Some(SESSION));
    for reply in [
        mac.start(surface, &cwd),
        mac.trust(surface, &cwd, Some("trusted")),
        mac.client.request(json!({"cmd":"agent-session-attach","surface":attachable,
            "limit":400,"kinds":["transcript"]})),
    ] {
        assert_code(&reply, "agent_session.not_trusted");
        assert_eq!(reply["data"]["reason"], json!("device.revoked"), "{reply}");
    }
    let frames = mac.sent();
    assert!(!lanes(&frames).is_empty(), "{frames:?}");
    let methods: Vec<&str> = frames.iter().filter_map(|f| f["method"].as_str()).collect();
    assert!(!methods.contains(&"session/new"), "{methods:?}");
    assert!(!methods.contains(&"acp.trust.set"), "{methods:?}");
}

/// A connection the mobile host never marked as a phone's lane (the Mac app, a CLI, a paired
/// Mac's machine lane, which says `remote` and a device but not the lane) names no phone.
#[test]
fn a_connection_never_marked_a_phones_lane_names_no_phone() {
    for remote in [false, true] {
        let mut mac = mac("lane-none", Served::On);
        if remote {
            let marked = mac.client.request(
                json!({"cmd": "set-client-info", "remote": true, "device_id": "machine-1"}),
            );
            assert_eq!(marked["ok"], json!(true), "{marked}");
        }
        let surface = mac.tab();
        let started = mac.start(surface, &folder("none"));
        assert_eq!(started["ok"], json!(true), "{started}");
        let frames = mac.sent();
        assert!(lanes(&frames).is_empty(), "{frames:?}");
        let new = named(&frames, "session/new");
        assert!(new[0].get("_lane").is_none(), "{new:?}");
        // A script's or an agent's start on this Mac is not the person's chat.
        if !remote {
            assert!(
                new[0]["params"]["_meta"]["acpmux"].get("openedForPerson").is_none(),
                "{new:?}"
            );
        }
    }
}

/// The lane's phone is the one the mobile host marked first: a later declaration on the same
/// connection (another device id, the capability again) names no other phone.
#[test]
fn a_later_declaration_names_no_other_phone() {
    let mut mac = mac("lane-sticky", Served::On);
    mac.mark_phone(PHONE);
    mac.mark_phone("another-phone");
    let undeclared = mac.client.request(json!({"cmd": "set-client-info", "capabilities": []}));
    assert_eq!(undeclared["ok"], json!(true), "{undeclared}");
    let surface = mac.tab();
    let started = mac.start(surface, &folder("sticky"));
    assert_eq!(started["ok"], json!(true), "{started}");
    let frames = mac.sent();
    assert_eq!(lanes(&frames), vec![json!(PHONE)], "{frames:?}");
    assert_eq!(named(&frames, "session/new")[0]["_lane"], json!(PHONE));
}

/// A chat the phone opens and prompts from its lane (`agent-session-attach`, then
/// `agent-session-prompt` on the attachment) goes on the phone's link too.
#[test]
fn a_phones_attach_and_prompt_go_on_its_lane() {
    let mut mac = mac("lane-attach", Served::On);
    mac.mark_phone(PHONE);
    let surface = agent_tab(&mac.mux, Some(SESSION));
    let attached = mac.client.request(json!({"cmd":"agent-session-attach","surface":surface,
        "limit":400,"kinds":["transcript"]}));
    assert_eq!(attached["ok"], json!(true), "{attached}");
    let reply = mac.client.request(json!({"cmd":"agent-session-prompt","surface":surface,
        "prompt_id":"prompt-1","text":"from the phone"}));
    assert_eq!(reply["ok"], json!(true), "{reply}");
    let frames = mac.sent();
    assert!(!lanes(&frames).is_empty(), "{frames:?}");
    for method in ["_acpmux/attach", "session/prompt"] {
        let sent = named(&frames, method);
        assert_eq!(sent.len(), 1, "{method}: {frames:?}");
        assert_eq!(sent[0]["_lane"], json!(PHONE), "{method}: {sent:?}");
    }
}

/// Full access off, a folder this Mac does not trust yet: the start from the phone's lane comes
/// back as the trust question the app already asks (`agent_session.untrusted_folder` with the
/// folder), at once, and starts nothing.
#[test]
fn an_off_phones_start_in_an_untrusted_folder_gets_the_trust_question() {
    let mut mac = mac_with("lane-off-ask", Served::Off { roots: vec!["/".into()] }, false);
    mac.mark_phone(PHONE);
    let surface = mac.tab();
    let cwd = folder("off-ask");
    let started = mac.answered_promptly(json!({"cmd": "agent-session-start", "app_host": APP,
        "surface": surface, "cwd": cwd}));
    assert_eq!(started["ok"], json!(false), "{started}");
    assert_eq!(started["error_code"], json!("agent_session.untrusted_folder"), "{started}");
    assert_eq!(started["data"]["cwd"], json!(cwd), "{started}");
    let frames = mac.sent();
    let read = named(&frames, "acp.trust.get");
    assert_eq!(read.len(), 1, "{frames:?}");
    assert_eq!(read[0]["_lane"], json!(PHONE), "{read:?}");
    assert!(named(&frames, "session/new").is_empty(), "{frames:?}");
}

/// Full access off: the phone's trust answer on its lane is refused by acpmux's Web rule
/// (`trust.remote`), and the daemon says so at once with a stable code and acpmux's reason
/// (`agent_session.refused`, `data.reason: trust.remote`), never a bare refusal or a wait.
/// Reading the folder's trust stays.
#[test]
fn an_off_phones_trust_answer_is_refused_at_once_with_acpmuxs_reason() {
    let mut mac = mac("lane-off-trust", Served::Off { roots: vec!["/".into()] });
    mac.mark_phone(PHONE);
    let surface = mac.tab();
    let cwd = folder("off-trust");
    let read = mac.answered_promptly(json!({"cmd": "agent-session-trust", "app_host": APP,
        "surface": surface, "cwd": cwd}));
    assert_eq!(read["ok"], json!(true), "{read}");
    let set = mac.answered_promptly(json!({"cmd": "agent-session-trust", "app_host": APP,
        "surface": surface, "cwd": cwd, "level": "trusted"}));
    assert_eq!(set["ok"], json!(false), "{set}");
    assert_eq!(set["error_code"], json!("agent_session.refused"), "{set}");
    assert_eq!(set["data"]["reason"], json!("trust.remote"), "{set}");
    let frames = mac.sent();
    let calls = named(&frames, "acp.trust.set");
    assert_eq!(calls.len(), 1, "never asked again on the daemon's own link: {frames:?}");
    assert_eq!(calls[0]["_lane"], json!(PHONE), "{calls:?}");
}

/// Full access off, a folder this Mac trusts and acpmux's Web roots hold: the start goes on, on
/// the phone's link, as the Mac's own first send (acpmux starts it under the asking policy:
/// acpmux `tests/phone_lane.rs`).
#[test]
fn an_off_phones_start_in_a_trusted_folder_starts_on_its_lane() {
    let mut mac = mac("lane-off-start", Served::Off { roots: vec!["/".into()] });
    mac.mark_phone(PHONE);
    let surface = mac.tab();
    let started = mac.answered_promptly(json!({"cmd": "agent-session-start", "app_host": APP,
        "surface": surface, "cwd": folder("off-start")}));
    assert_eq!(started["ok"], json!(true), "{started}");
    assert_eq!(started["data"]["session"], json!(SESSION));
    let new = named(&mac.sent(), "session/new");
    assert_eq!(new.len(), 1, "{new:?}");
    assert_eq!(new[0]["_lane"], json!(PHONE), "{new:?}");
}

/// Full access off, a folder outside acpmux's Web roots: the start is refused at once with
/// acpmux's reason (`agent_session.refused`, `data.reason: remote.cwd_outside_roots`).
#[test]
fn an_off_phones_start_outside_the_web_roots_is_refused_with_acpmuxs_reason() {
    let mut mac = mac("lane-off-roots", Served::Off { roots: vec!["/nowhere".into()] });
    mac.mark_phone(PHONE);
    let surface = mac.tab();
    let started = mac.answered_promptly(json!({"cmd": "agent-session-start", "app_host": APP,
        "surface": surface, "cwd": folder("off-roots")}));
    assert_eq!(started["ok"], json!(false), "{started}");
    assert_eq!(started["error_code"], json!("agent_session.refused"), "{started}");
    assert_eq!(started["data"]["reason"], json!("remote.cwd_outside_roots"), "{started}");
}

/// Full access off: a mode switch on the phone's attachment out of the asking modes is refused by
/// acpmux's Web rule, and the reply keeps acpmux's reason (`data.reason: remote.mode_not_asking`).
#[test]
fn an_off_phones_mode_switch_keeps_acpmuxs_reason() {
    let mut mac = mac("lane-off-mode", Served::Off { roots: vec!["/".into()] });
    mac.mark_phone(PHONE);
    let surface = agent_tab(&mac.mux, Some(SESSION));
    let attached = mac.client.request(json!({"cmd":"agent-session-attach","surface":surface,
        "limit":400,"kinds":["transcript"]}));
    assert_eq!(attached["ok"], json!(true), "{attached}");
    let switched = mac.answered_promptly(json!({"cmd":"agent-session-set-mode","surface":surface,
        "mode_id":"bypassPermissions"}));
    assert_code(&switched, "agent_session.refused");
    assert_eq!(switched["data"]["reason"], json!("remote.mode_not_asking"), "{switched}");
}

/// The Chief's owner runs the agent verbs a phone's Chief lane sends (an app tab start, a mobile
/// chat send) on links that name the phone, as the daemon lane's are: the mobile host marks that
/// lane the phone's, without `remote`.
#[test]
fn a_phones_chief_lane_start_and_mobile_chat_send_go_on_its_link() {
    let mut mac = mac("lane-chief", Served::On);
    mac.mark_chief_lane(PHONE);
    let surface = mac.tab();
    let started = mac.start(surface, &folder("chief"));
    assert_eq!(started["ok"], json!(true), "{started}");
    let sent = mac.client.request(json!({"cmd": "mobile-chat-send", "session_id": SESSION,
        "text": "from the phone", "prompt_id": "chief-1"}));
    assert_eq!(sent["ok"], json!(true), "{sent}");
    let frames = mac.sent();
    let lanes = lanes(&frames);
    assert!(!lanes.is_empty() && lanes.iter().all(|d| d == PHONE), "{frames:?}");
    for method in ["session/new", "session/prompt"] {
        let calls = named(&frames, method);
        assert_eq!(calls.len(), 1, "{method}: {frames:?}");
        assert_eq!(calls[0]["_lane"], json!(PHONE), "{method}: {calls:?}");
    }
}

/// A removed phone's mobile chat send on its Chief lane says the phone was removed
/// (`not_trusted`, `data.reason: device.revoked`), never acpmux unavailable.
#[test]
fn a_removed_phones_mobile_chat_send_says_it_was_removed() {
    let mut mac = mac("lane-chief-removed", Served::Removed);
    mac.mark_chief_lane(PHONE);
    let sent = mac.client.request(json!({"cmd": "mobile-chat-send", "session_id": SESSION,
        "text": "from the phone", "prompt_id": "chief-2"}));
    assert_eq!(sent["error_code"], json!("not_trusted"), "{sent}");
    assert_eq!(sent["data"]["reason"], json!("device.revoked"), "{sent}");
    assert!(named(&mac.sent(), "session/prompt").is_empty());
}

/// The daemon says which acpmux it runs the agent verbs on (`data.acpmux_socket`) to the Mac's
/// mobile host's bare probe, before it marks a phone's Chief lane: it marks that lane only when the
/// owner dials the app's acpmux, which holds the phone's record (cmux-mobile-host `lane_mark.rs`
/// `Lane::Chief`), and `null` without one (a daemon that says nothing is older than the lane). A
/// path in the person's home, it is never said on a lane already marked a phone's or a remote
/// device's.
#[test]
fn the_daemon_says_the_acpmux_it_runs_the_agent_verbs_on() {
    let mut mac = mac("lane-socket", Served::On);
    let probe = mac.client.request(json!({"cmd": "set-client-info"}));
    assert_eq!(probe["data"], json!({"acpmux_socket": mac.door.socket}), "{probe}");
    mac.mark_chief_lane(PHONE);
    let again = mac.client.request(json!({"cmd": "set-client-info"}));
    assert_eq!(again["data"], json!({"phone_lane": PHONE}), "{again}");
    let mut remote = Client::connect(&mac.mux, "lane-socket-remote");
    let marked =
        remote.request(json!({"cmd": "set-client-info", "remote": true, "device_id": "m-1"}));
    let later = remote.request(json!({"cmd": "set-client-info"}));
    for answer in [marked, later] {
        assert!(answer["data"].get("acpmux_socket").is_none(), "{answer}");
    }
    mac.mux.set_acpmux_socket(None);
    let none =
        Client::connect(&mac.mux, "lane-socket-none").request(json!({"cmd": "set-client-info"}));
    assert_eq!(none["data"], json!({"acpmux_socket": null}), "{none}");
}

/// A Drive invite lets its guest prompt with no owner approval, on the daemon's own link (the Mac
/// app's rules): a phone's lane gives one while acpmux serves it with Full access, and an off or
/// removed phone's is refused (`share.not_trusted`) before any share is read. A Talk invite, whose
/// guest's prompts wait for an approval acpmux judges on the approver's link, passes the lane.
#[test]
fn a_phones_drive_invite_needs_its_full_access() {
    let off = Served::Off { roots: vec!["/".into()] };
    for (served, drive) in [(Served::On, true), (off, false), (Served::Removed, false)] {
        let mut mac = mac("lane-share", served);
        mac.mark_phone(PHONE);
        for role in ["drive", "talk"] {
            let reply = mac.client.request(json!({"cmd": "agent-session-share-invite",
                "share_id": "share-1", "account": "ann@example.com", "role": role}));
            let lane_refuses = role == "drive" && !drive;
            let expected = if lane_refuses { "share.not_trusted" } else { "share.unknown" };
            assert_code(&reply, expected);
        }
        let lanes = lanes(&mac.sent());
        assert!(!lanes.is_empty() && lanes.iter().all(|d| d == PHONE), "{lanes:?}");
    }
}

/// A Drive grant (an invite, an approved request as `drive`) from a connection that is not the
/// owner's own (the Web's and the dashboard's WebSocket) is refused with `share.not_trusted`, the
/// shares' owner check's one refusal: the same answer, from the same check, a paired phone's lane
/// gets for one while its Full access is off or it was removed
/// (`a_phones_drive_invite_needs_its_full_access`). Neither has an approval path to a Drive grant.
#[test]
fn a_drive_grant_from_a_connection_not_the_owners_own_is_not_trusted() {
    let fake = FakeAcpmux::start("share-drive-web");
    let mux = mux_with(&fake, "share-drive-web");
    let transport = ClientTransport::WebSocket;
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound: outbound.clone(), control: None });
    let client = mux.control_clients().register(transport, writer.clone());
    let scheduler =
        Arc::new(ConnectionSurfaceScheduler::new(mux.surface_operation_admission.clone()));
    for frame in [
        json!({"id":1, "cmd":"agent-session-share-invite", "share_id":"share-1",
            "account":"ann@example.com", "role":"drive"}),
        json!({"id":2, "cmd":"agent-session-share-request-approve", "share_id":"share-1",
            "request_id":"r1", "role":"drive"}),
    ] {
        handle_connection_frame(&mux, client, transport, &frame.to_string(), &writer, &scheduler);
    }
    let mut replies = 0;
    while let Some(line) = outbound.try_pop() {
        let reply: Value = serde_json::from_str(&line).unwrap_or_default();
        assert_code(&reply, "share.not_trusted");
        replies += 1;
    }
    assert_eq!(replies, 2, "one refusal per grant");
}

/// An acpmux older than the daemon serves no phone lane (method-not-found on its first line): a
/// phone's start and mobile chat send are refused at once with a reason the phone can show
/// (`agent_session.not_trusted` / `not_trusted`, `data.reason: acpmux.outdated`), and nothing runs
/// on the daemon's own link instead. The daemon is newer than its acpmux only while the app's
/// update hands over to a new one, so the refusal says so and is retryable, as hostd's
/// `daemon.updating` is.
#[test]
fn an_outdated_acpmux_refuses_a_phones_lane_with_its_reason() {
    let updating = "cmux on this Mac is finishing an update";
    let data = json!({"reason": "acpmux.outdated", "retryable": true});
    let mut mac = mac("lane-outdated", Served::Outdated);
    mac.mark_phone(PHONE);
    let surface = mac.tab();
    let started = mac.answered_promptly(json!({"cmd": "agent-session-start", "app_host": APP,
        "surface": surface, "cwd": folder("outdated")}));
    assert_code(&started, "agent_session.not_trusted");
    assert_eq!(started["data"], data, "{started}");
    assert_eq!(started["error"], json!(updating), "{started}");
    let sent = mac.answered_promptly(json!({"cmd": "mobile-chat-send", "session_id": SESSION,
        "text": "from the phone", "prompt_id": "outdated-1"}));
    assert_eq!(sent["error_code"], json!("not_trusted"), "{sent}");
    assert_eq!(sent["data"], data, "{sent}");
    assert_eq!(sent["error"], json!(updating), "{sent}");
    let frames = mac.sent();
    assert!(!lanes(&frames).is_empty(), "{frames:?}");
    for method in ["session/new", "session/prompt"] {
        assert!(named(&frames, method).is_empty(), "{method}: {frames:?}");
    }
}

/// An agent transfer, an agent update and a chat's added folder run on the daemon's own link (the
/// unix socket's rights in acpmux; acpmux refuses `_acpmux/transfer_*` to the Web): a phone's lane
/// gets them while acpmux serves it as the Mac app, and an off or removed phone's is refused as
/// any client acpmux does not serve as the Mac is (`*.not_trusted`), before acpmux runs anything.
#[test]
fn a_phones_agent_transfer_update_and_added_folder_need_its_full_access() {
    let off = Served::Off { roots: vec!["/".into()] };
    // Each request is one its verb itself refuses: a lane served as the Mac gets that refusal.
    let requests = [
        (json!({"cmd": "agent-transfer-info", "sessionId": SESSION}), "agent_transfer"),
        (json!({"cmd": "agent-update-apply", "ids": "claude"}), "agent_update"),
        (json!({"cmd": "chat-folder-add", "session": SESSION, "path": "/tmp"}), "chat_folder"),
    ];
    let as_the_mac =
        ["agent_transfer.bad_request", "agent_update.bad_request", "chat_folder.unavailable"];
    for (served, on) in [(Served::On, true), (off, false), (Served::Removed, false)] {
        let mut mac = mac("lane-transfer", served);
        mac.mark_phone(PHONE);
        for ((request, verb), mac_code) in requests.iter().zip(as_the_mac) {
            let reply = mac.answered_promptly(request.clone());
            let refused = format!("{verb}.not_trusted");
            assert_code(&reply, if on { mac_code } else { &refused });
        }
        let frames = mac.sent();
        let lanes = lanes(&frames);
        assert!(!lanes.is_empty() && lanes.iter().all(|d| d == PHONE), "{lanes:?}");
        let asked = frames.iter().all(|f| f["method"] == "_acpmux/phone_lane");
        assert!(asked, "only the lane's own question reached acpmux: {frames:?}");
    }
}

/// The daemon says back the phone a lane serves (`data.phone_lane`), so the Mac's mobile host
/// knows this daemon serves the lane (cmux-mobile-host `lane_mark.rs`; an older daemon drops the
/// capability): the phone the lane was first marked with, whatever a later declaration names; a
/// connection never marked a phone's lane gets none.
#[test]
fn the_daemon_says_back_the_phone_its_lane_serves() {
    let mut mac = mac("lane-echo", Served::On);
    let plain = mac.client.request(json!({"cmd": "set-client-info", "remote": true,
        "device_id": "machine-1"}));
    assert_eq!(plain["ok"], json!(true), "{plain}");
    assert!(plain["data"].get("phone_lane").is_none(), "no lane: {plain}");
    for device in [PHONE, "another-phone"] {
        let marked = mac.client.request(json!({"cmd": "set-client-info", "remote": true,
            "device_id": device, "capabilities": ["phone-lane-v1"]}));
        assert_eq!(marked["data"]["phone_lane"], json!(PHONE), "{marked}");
    }
}

/// A phone the Mac app has not given its pairing record yet (acpmux `device.pending`): its start,
/// attach and mobile chat send, and the verbs that run on the daemon's own link, are unavailable
/// with that reason, retryable (`data.reason: device.pending`, `data.retryable: true`), and
/// nothing runs on the daemon's own link instead.
#[test]
fn a_pending_phones_lane_is_unavailable_retryable_and_never_the_daemons_own() {
    let mut mac = mac("lane-pending", Served::Pending);
    mac.mark_phone(PHONE);
    let surface = mac.tab();
    let attachable = agent_tab(&mac.mux, Some(SESSION));
    let requests = [
        (
            json!({"cmd": "agent-session-start", "app_host": APP, "surface": surface,
            "cwd": folder("pending")}),
            "agent_session.unavailable",
        ),
        (
            json!({"cmd":"agent-session-attach","surface":attachable,"limit":400,
            "kinds":["transcript"]}),
            "agent_session.unavailable",
        ),
        (
            json!({"cmd": "mobile-chat-send", "session_id": SESSION, "text": "from the phone",
            "prompt_id": "pending-1"}),
            "unavailable",
        ),
        (json!({"cmd": "agent-transfer-info", "sessionId": SESSION}), "agent_transfer.unavailable"),
        (json!({"cmd": "agent-update-apply", "ids": ["claude"]}), "agent_update.unavailable"),
        (
            json!({"cmd": "chat-folder-add", "session": SESSION, "path": "/tmp"}),
            "chat_folder.unavailable",
        ),
    ];
    for (request, code) in requests {
        let reply = mac.answered_promptly(request);
        assert_eq!(reply["error_code"], json!(code), "{reply}");
        assert_eq!(reply["data"]["reason"], json!("device.pending"), "{reply}");
        assert_eq!(reply["data"]["retryable"], json!(true), "{reply}");
    }
    let frames = mac.sent();
    assert!(!lanes(&frames).is_empty(), "{frames:?}");
    assert!(frames.iter().all(|f| f["method"] == "_acpmux/phone_lane"), "{frames:?}");
}

/// The verbs that run on the daemon's own link (an agent transfer, an agent update, a chat's
/// added folder) say why acpmux does not serve a phone's lane as the Mac app: an acpmux older than
/// the lane is `acpmux.outdated`, one that does not answer is unavailable, each `*.unavailable`,
/// never `*.not_trusted`, which stays the answer for a phone acpmux holds to the Web's rules.
#[test]
fn a_phones_own_link_verbs_say_why_acpmux_does_not_serve_its_lane() {
    let requests = [
        (json!({"cmd": "agent-transfer-info", "sessionId": SESSION}), "agent_transfer"),
        (json!({"cmd": "agent-update-apply", "ids": ["claude"]}), "agent_update"),
        (json!({"cmd": "chat-folder-add", "session": SESSION, "path": "/tmp"}), "chat_folder"),
    ];
    for (served, reason) in [(Served::Outdated, Some("acpmux.outdated")), (Served::Silent, None)] {
        let mut mac = mac("lane-own-why", served);
        mac.mark_phone(PHONE);
        for (request, verb) in &requests {
            let reply = mac.client.request(request.clone());
            assert_eq!(reply["error_code"], json!(format!("{verb}.unavailable")), "{reply}");
            assert_eq!(reply["data"]["reason"].as_str(), reason, "{reply}");
            // An acpmux older than the lane is the app's update handing over: it clears.
            let retryable = reason.map(|_| json!(true)).unwrap_or(Value::Null);
            assert_eq!(reply["data"]["retryable"], retryable, "{reply}");
        }
        // The lane's question, and for the update the pairing store's read on the daemon's own
        // link: nothing runs.
        let frames = mac.sent();
        let asked = |f: &Value| {
            f["method"] == "_acpmux/phone_lane"
                || (f["method"] == "_acpmux/pair_list" && f.get("_lane").is_none())
        };
        assert!(frames.iter().all(asked), "{frames:?}");
    }
}

/// acpmux ends a phone's lane before answering its first line (restarting), or answers it with a
/// line longer than any answer: it said nothing of the phone, so a start on that lane gets what
/// it gets while acpmux is down (`acpmux_unavailable`) and a transfer is unavailable, neither ever
/// refused as not trusted.
#[test]
fn a_lane_ended_before_its_answer_is_unavailable_never_refused() {
    for (label, served) in [("lane-closed", Served::Closed), ("lane-overlong", Served::Overlong)] {
        let mut mac = mac(label, served);
        mac.mark_phone(PHONE);
        let surface = mac.tab();
        let started = mac.start(surface, &folder(label));
        let down = json!("agent_session.acpmux_unavailable");
        assert_eq!(started["error_code"], down, "{label}: {started}");
        let transfer =
            mac.client.request(json!({"cmd": "agent-transfer-info", "sessionId": SESSION}));
        assert_eq!(transfer["error_code"], json!("agent_transfer.unavailable"), "{transfer}");
        let frames = mac.sent();
        assert!(frames.iter().all(|f| f["method"] == "_acpmux/phone_lane"), "{frames:?}");
    }
}

/// An acpmux too old to serve the phone's lane lets the phone's agent update through while this
/// Mac's pairing store says the phone's Full access is on (an update is what brings acpmux up to
/// date): read on the daemon's own link (`_acpmux/pair_list`). Off, or a store without the
/// setting, it stays `acpmux.outdated`; a transfer and an added folder stay refused either way.
#[test]
fn an_outdated_acpmux_lets_a_phones_agent_update_through_while_the_store_says_on() {
    for (store, passes) in [(Some(true), true), (Some(false), false), (None, false)] {
        let mut mac = mac("lane-outdated-update", Served::Outdated);
        mac.door.store(store);
        mac.mark_phone(PHONE);
        // An `ids` that is no list: past the gate, the verb's own refusal.
        let update = mac.client.request(json!({"cmd": "agent-update-apply", "ids": "claude"}));
        let expected = if passes { "agent_update.bad_request" } else { "agent_update.unavailable" };
        assert_eq!(update["error_code"], json!(expected), "{store:?}: {update}");
        let transfer =
            mac.client.request(json!({"cmd": "agent-transfer-info", "sessionId": SESSION}));
        assert_eq!(transfer["data"]["reason"], json!("acpmux.outdated"), "{transfer}");
        let asked = named(&mac.sent(), "_acpmux/pair_list");
        assert!(asked.iter().all(|f| f.get("_lane").is_none()), "on the daemon's own: {asked:?}");
    }
}

/// A phone's Full access switched off while its agent transfer or update waits (acpmux starting,
/// the chat narrowed) stops it before the long step that hands the chat over or updates the
/// agents: acpmux is asked again there, and the chat never moves nor the agents update.
#[test]
fn a_phones_transfer_and_update_ask_again_before_their_long_step() {
    let off = Served::Off { roots: vec!["/".into()] };
    let mut mac = mac("lane-recheck", Served::On);
    mac.mark_phone(PHONE);
    let surface = agent_tab(&mac.mux, Some(SESSION));
    for (request, refused, long_step) in [
        (
            json!({"cmd": "agent-transfer-begin", "surface": surface}),
            "agent_transfer",
            "_acpmux/transfer_begin",
        ),
        (
            json!({"cmd": "agent-update-apply", "ids": ["claude"]}),
            "agent_update",
            "_acpmux/harness/update",
        ),
    ] {
        // The gate asks first (on), the long step asks again (off).
        mac.door.serve(vec![Served::On, off.clone()]);
        let reply = mac.client.request(request);
        assert_eq!(reply["error_code"], json!(format!("{refused}.not_trusted")), "{reply}");
        let frames = mac.sent();
        assert_eq!(lanes(&frames).len(), 2, "asked at the gate and again: {frames:?}");
        assert!(named(&frames, long_step).is_empty(), "{frames:?}");
    }
}

/// A phone's transfer that asks first and meets the phone's Full access switched off when acpmux
/// is asked again leaves the source chat as it was: asked before the chat is narrowed to asking,
/// so nothing reads or changes its policy, rules or mode.
#[test]
fn a_phones_refused_transfer_leaves_its_chats_mode_as_it_was() {
    let mut mac = mac("lane-recheck-narrow", Served::On);
    mac.mark_phone(PHONE);
    let surface = agent_tab(&mac.mux, Some(SESSION));
    mac.door.serve(vec![Served::On, Served::Off { roots: vec!["/".into()] }]);
    let reply = mac
        .client
        .request(json!({"cmd": "agent-transfer-begin", "surface": surface, "ask_first": true}));
    assert_eq!(reply["error_code"], json!("agent_transfer.not_trusted"), "{reply}");
    let frames = mac.sent();
    assert_eq!(lanes(&frames).len(), 2, "asked at the gate and again: {frames:?}");
    let narrowing = ["_acpmux/web_modes", "_acpmux/set_policy", "_acpmux/set_rules"];
    for method in narrowing.into_iter().chain(["session/set_mode", "session/set_config_option"]) {
        assert!(named(&frames, method).is_empty(), "{method}: {frames:?}");
    }
}

/// A phone's Full access that changes while its start or attach is in flight (on or off): acpmux
/// refuses the request that met the change (`device.full_access_changed`) and ends the lane, and
/// the daemon asks once more on a new lane, served by the setting as it is now, instead of
/// failing the start or the attach.
#[test]
fn a_phones_start_and_attach_go_on_a_new_lane_after_its_access_changed() {
    for method in ["_acpmux/harnesses", "session/new"] {
        let mut mac = mac("lane-changed-start", Served::On);
        mac.mark_phone(PHONE);
        let surface = mac.tab();
        mac.door.change_at(method);
        let started = mac.start(surface, &folder("changed"));
        assert_eq!(started["ok"], json!(true), "{method}: {started}");
        let frames = mac.sent();
        let asked = named(&frames, method);
        assert_eq!(asked.len(), 2, "{method}: once refused, once taken: {frames:?}");
        assert!(asked.iter().all(|f| f["_lane"] == PHONE), "{method}: {asked:?}");
    }
    let mut mac = mac("lane-changed-attach", Served::On);
    mac.mark_phone(PHONE);
    let surface = agent_tab(&mac.mux, Some(SESSION));
    mac.door.change_at("_acpmux/attach");
    let attached = mac.client.request(json!({"cmd":"agent-session-attach","surface":surface,
        "limit":400,"kinds":["transcript"]}));
    assert_eq!(attached["ok"], json!(true), "{attached}");
    let asked = named(&mac.sent(), "_acpmux/attach");
    assert_eq!(asked.len(), 2, "{asked:?}");
    assert!(asked.iter().all(|f| f["_lane"] == PHONE), "{asked:?}");
}

/// A share of the tab's chat, made by the Mac app (a connection that is not the phone's lane),
/// with `account` invited as Drive by `granter` and redeemed: the share and the guest.
fn drive_guest(mux: &Arc<Mux>, granter: &mut Client, surface: u64) -> (Value, Value) {
    let mut owner = Client::connect(mux, "lane-drive-owner");
    let share = owner.request(json!({"cmd":"agent-session-share-create", "surface":surface}));
    let share = share["data"].clone();
    let invited = granter.request(json!({"cmd": "agent-session-share-invite",
        "share_id": share["share_id"], "account": "ann@example.com", "role": "drive"}));
    assert_eq!(invited["ok"], json!(true), "{invited}");
    let guest = owner.request(json!({"cmd":"agent-session-share-redeem",
        "share_id":share["share_id"], "account":"ann@example.com", "name":"Ann Lee",
        "attempt_id":"a1"}));
    assert_eq!(guest["data"]["role"], json!("drive"), "{guest}");
    (share, guest)
}

/// The guest bound and attached to the shared chat: its connection, and the author acpmux read on
/// its attach.
fn bound_guest(mac: &Mac, share: &Value, guest: &Value, surface: u64) -> (Client, Value) {
    let mut client = Client::connect(&mac.mux, "lane-drive-guest");
    let bound = client.request(json!({"cmd":"agent-session-proxy-bind",
        "link_guest": {"share_id": share["share_id"], "guest_id": guest["data"]["guest_id"]}}));
    assert_eq!(bound["ok"], json!(true), "{bound}");
    let attached = client.request(json!({"cmd":"agent-session-attach","surface":surface}));
    assert_eq!(attached["ok"], json!(true), "{attached}");
    let attach = named(&mac.sent(), "_acpmux/attach");
    (client, attach.last().unwrap()["params"]["_meta"]["acpmux"]["author"].clone())
}

/// A Drive invite a phone's lane made while its Full access was on needs that access as it is now
/// (Rule 4): switched off or removed, its guest binds as Talk (its prompts wait for the owner's
/// approval). The phone's lane back on a new connection (a reissued credential) keeps Drive, and
/// the person's own Drive invite does not depend on any phone.
#[test]
fn a_phones_drive_invite_reads_as_talk_while_the_phone_is_off_or_removed() {
    let off = Served::Off { roots: vec!["/".into()] };
    for (case, now, by_phone, role) in [
        ("off", off.clone(), true, "talk"),
        ("removed", Served::Removed, true, "talk"),
        ("reissued", Served::On, true, "drive"),
        ("the person's own", off, false, "drive"),
    ] {
        let mut mac = mac("lane-drive", Served::On);
        mac.mark_phone(PHONE);
        let surface = agent_tab(&mac.mux, Some(SESSION));
        let mut person = Client::connect(&mac.mux, "lane-drive-person");
        let granter = if by_phone { &mut mac.client } else { &mut person };
        let (share, guest) = drive_guest(&mac.mux, granter, surface);
        if case == "reissued" {
            mac.client = Client::connect(&mac.mux, "lane-drive-again");
            mac.mark_phone(PHONE);
        }
        mac.door.serve(vec![now]);
        let (_, author) = bound_guest(&mac, &share, &guest, surface);
        assert_eq!(author["role"], json!(role), "{case}: {author}");
        let approval = if role == "talk" { json!("owner") } else { Value::Null };
        assert_eq!(author["approval"], approval, "{case}: {author}");
    }
}

/// A guest bound as Drive while the granting phone was on is held to it on every frame: once the
/// phone is off, its next frame is refused and its connection closes, so its relay binds again,
/// as Talk; nothing it sent ran as Drive.
#[test]
fn a_bound_drive_guest_binds_again_as_talk_once_the_granting_phone_is_off() {
    let mut mac = mac("lane-drive-bound", Served::On);
    mac.mark_phone(PHONE);
    let surface = agent_tab(&mac.mux, Some(SESSION));
    let (share, guest) = drive_guest(&mac.mux, &mut mac.client, surface);
    let (mut drive, author) = bound_guest(&mac, &share, &guest, surface);
    assert_eq!(author["role"], json!("drive"), "{author}");
    mac.door.serve(vec![Served::Off { roots: vec!["/".into()] }]);
    expire_grants(&mac.door.socket);
    drive.send(json!({"cmd":"agent-session-prompt", "surface":surface, "client_id":"c1",
        "text":"run it"}));
    assert!(drive.ends_within(PROMPT), "the guest's connection closes to bind again");
    assert!(named(&mac.sent(), "session/prompt").is_empty());
    let (_, author) = bound_guest(&mac, &share, &guest, surface);
    assert_eq!(
        (author["role"].clone(), author["approval"].clone()),
        (json!("talk"), json!("owner"))
    );
}

/// A bound Drive guest loses its role only when acpmux refuses the granting phone the Mac app's
/// rules (switched off, removed): while acpmux does not say (it does not answer, or the phone's
/// record is pending), the guest keeps the role it bound with, Drive or Talk, and its prompt runs
/// as that. An acpmux older than the lane is read by this Mac's pairing store (the next test).
#[test]
fn a_bound_guest_keeps_its_role_until_acpmux_refuses_the_granting_phone() {
    let off = Served::Off { roots: vec!["/".into()] };
    for (case, bound_as, now, kept) in [
        ("silent", Served::On, Served::Silent, Some("drive")),
        ("pending", Served::On, Served::Pending, Some("drive")),
        ("closed", Served::On, Served::Closed, Some("drive")),
        ("talk, silent", off.clone(), Served::Silent, Some("talk")),
        ("removed", Served::On, Served::Removed, None),
        ("off", Served::On, off, None),
    ] {
        let mut mac = mac("lane-drive-kept", Served::On);
        mac.mark_phone(PHONE);
        let surface = agent_tab(&mac.mux, Some(SESSION));
        let (share, guest) = drive_guest(&mac.mux, &mut mac.client, surface);
        mac.door.serve(vec![bound_as]);
        let (mut drive, _) = bound_guest(&mac, &share, &guest, surface);
        mac.door.serve(vec![now]);
        expire_grants(&mac.door.socket);
        let prompt = json!({"cmd":"agent-session-prompt", "surface":surface, "client_id":"c1",
            "text":"run it"});
        let Some(role) = kept else {
            drive.send(prompt);
            assert!(drive.ends_within(PROMPT), "{case}: the connection closes to bind again");
            assert!(named(&mac.sent(), "session/prompt").is_empty(), "{case}");
            continue;
        };
        let reply = drive.request(prompt);
        assert_eq!(reply["ok"], json!(true), "{case}: {reply}");
        let prompts = named(&mac.sent(), "session/prompt");
        assert_eq!(prompts.len(), 1, "{case}: {prompts:?}");
        let author = &prompts[0]["params"]["_meta"]["acpmux"]["author"];
        assert_eq!(author["role"], json!(role), "{case}: {author}");
    }
}

/// An acpmux older than the lane does not say how it serves the granting phone, so the daemon
/// reads this Mac's pairing store on its own link (`_acpmux/pair_list`), by which such an acpmux
/// serves the phone (Rule 4): Full access on there, a bound Drive guest keeps Drive and binds again
/// as Drive; off, or a store without the setting, its next frame is refused and it binds again as
/// Talk (its prompts wait for the owner's approval). Never kept by an acpmux that cannot say.
#[test]
fn an_outdated_acpmux_holds_a_phones_drive_guest_to_the_pairing_store() {
    for (store, role) in [(Some(true), "drive"), (Some(false), "talk"), (None, "talk")] {
        let mut mac = mac("lane-drive-outdated", Served::On);
        mac.mark_phone(PHONE);
        let surface = agent_tab(&mac.mux, Some(SESSION));
        let (share, guest) = drive_guest(&mac.mux, &mut mac.client, surface);
        let (mut drive, _) = bound_guest(&mac, &share, &guest, surface);
        mac.door.serve(vec![Served::Outdated]);
        mac.door.store(store);
        expire_grants(&mac.door.socket);
        let prompt = json!({"cmd":"agent-session-prompt", "surface":surface, "client_id":"c1",
            "text":"run it"});
        if role == "drive" {
            let reply = drive.request(prompt);
            assert_eq!(reply["ok"], json!(true), "{store:?}: {reply}");
            let prompts = named(&mac.sent(), "session/prompt");
            assert_eq!(prompts.len(), 1, "{store:?}: {prompts:?}");
            let author = &prompts[0]["params"]["_meta"]["acpmux"]["author"];
            assert_eq!(author["role"], json!("drive"), "{store:?}: {author}");
        } else {
            drive.send(prompt);
            assert!(drive.ends_within(PROMPT), "{store:?}: the connection closes to bind again");
            let frames = mac.sent();
            assert!(named(&frames, "session/prompt").is_empty(), "{store:?}: {frames:?}");
        }
        expire_grants(&mac.door.socket);
        let (_, author) = bound_guest(&mac, &share, &guest, surface);
        assert_eq!(author["role"], json!(role), "{store:?}: {author}");
        let approval = if role == "talk" { json!("owner") } else { Value::Null };
        assert_eq!(author["approval"], approval, "{store:?}: {author}");
    }
}

/// A bound guest's frames that come within moments of each other ask acpmux about the granting
/// phone once, not once each (every ask is a link of its own, which may wait seconds).
#[test]
fn a_bound_guests_frames_ask_after_the_granting_phone_once_in_a_moment() {
    let mut mac = mac("lane-drive-asked-once", Served::On);
    mac.mark_phone(PHONE);
    let surface = agent_tab(&mac.mux, Some(SESSION));
    let (share, guest) = drive_guest(&mac.mux, &mut mac.client, surface);
    let (mut drive, _) = bound_guest(&mac, &share, &guest, surface);
    expire_grants(&mac.door.socket);
    for client_id in ["c1", "c2"] {
        let reply = drive.request(json!({"cmd":"agent-session-prompt", "surface":surface,
            "client_id":client_id, "text":"run it"}));
        assert_eq!(reply["ok"], json!(true), "{client_id}: {reply}");
    }
    let frames = mac.sent();
    assert_eq!(lanes(&frames).len(), 1, "{frames:?}");
    assert_eq!(named(&frames, "session/prompt").len(), 2, "{frames:?}");
}
