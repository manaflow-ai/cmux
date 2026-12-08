//! A paired phone's daemon lane (T45). The Mac's mobile host marks the phone's connection
//! (`set-client-info {remote, device_id, capabilities: [phone-lane-v1]}`) before any line of the
//! phone's, and each link the daemon opens to acpmux for that connection's agent verbs names the
//! phone on its first line (`_acpmux/phone_lane {device}`), so acpmux serves it by that phone's
//! own Full access (acpmux `tests/phone_lane.rs`). Every other connection's links are unchanged.

use crate::server::AgentStartHost;
use crate::server::agent_session_attach::MuxAgentSessionAttachExt;
use crate::server::agent_session_attach_tests::{
    Client, FakeAcpmux, Fixture, SESSION, agent_tab, assert_code, run, terminal_pane,
};
use crate::server::*;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::net::Shutdown;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::time::Duration;

const APP: &str = "install:mac-app-1";
const PHONE: &str = "4F1C2B7A-90D3-4E65-8C21-A1B2C3D4E5F6";

struct Mac {
    mux: Arc<Mux>,
    door: LaneDoor,
    client: Client,
    _fake: FakeAcpmux,
}

/// A Mac daemon whose acpmux answers a start and folder trust, behind a [`LaneDoor`] that
/// refuses a phone's lane with `refusal` (the phone was removed); only the phone's connection
/// (the mobile host's splice) talks to it.
fn mac(label: &str, refusal: Option<&'static str>) -> Mac {
    let fake = FakeAcpmux::start_with(
        label,
        Fixture { start_folder_trusted: Some(true), ..Fixture::default() },
    );
    let door = LaneDoor::open(&fake, label, refusal);
    let mux = Mux::new_for_test(label, crate::SurfaceOptions::default());
    mux.set_acpmux_socket(Some(door.socket.clone()));
    mux.set_agent_start_host(Arc::new(|| AgentStartHost::Allowed));
    let client = Client::connect(&mux, label);
    Mac { mux, door, client, _fake: fake }
}

/// acpmux's side of the lane (acpmux `server/phone_lane.rs`), in front of the fake: a link whose
/// first line is `_acpmux/phone_lane` is answered here, served as the Mac app (or refused with
/// `refusal`), then passed through. Every frame read is recorded, those on a phone's lane with
/// the phone as `_lane`, so a test sees which link a request came on.
struct LaneDoor {
    socket: PathBuf,
    frames: Receiver<Value>,
}

impl LaneDoor {
    fn open(fake: &FakeAcpmux, label: &str, refusal: Option<&'static str>) -> Self {
        static SEQUENCE: AtomicU64 = AtomicU64::new(0);
        let directory = PathBuf::from(format!(
            "/tmp/cmux-lane-{label}-{}-{}",
            std::process::id(),
            SEQUENCE.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&directory).unwrap();
        let socket = directory.join("l.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let (frames_tx, frames) = channel();
        let upstream = fake.socket.clone();
        std::thread::spawn(move || {
            for client in listener.incoming() {
                let Ok(client) = client else { return };
                let (upstream, frames_tx) = (upstream.clone(), frames_tx.clone());
                std::thread::spawn(move || pass(client, &upstream, refusal, &frames_tx));
            }
        });
        Self { socket, frames }
    }
}

/// One link through the door: a phone lane's first line answered here, every other line passed
/// to the fake and its answers passed back.
fn pass(client: UnixStream, upstream: &Path, refusal: Option<&str>, frames: &Sender<Value>) {
    let mut back = client.try_clone().unwrap();
    let mut lines = BufReader::new(client.try_clone().unwrap()).lines().map_while(Result::ok);
    let Some(first) = lines.next() else { return };
    let opening: Value = serde_json::from_str(&first).unwrap();
    let lane =
        (opening["method"] == "_acpmux/phone_lane").then(|| opening["params"]["device"].clone());
    if lane.is_some() {
        let _ = frames.send(opening.clone());
        let id = &opening["id"];
        let answer = match refusal {
            Some(reason) => json!({"jsonrpc":"2.0","id":id,"error":{"code":-32003,
                "message":"refused","data":{"reason":reason}}}),
            None => json!({"jsonrpc":"2.0","id":id,"result":{"origin":"local","fullAccess":true}}),
        };
        writeln!(back, "{answer}").unwrap();
        if refusal.is_some() {
            let _ = client.shutdown(Shutdown::Both);
            return;
        }
    }
    let mut fake = UnixStream::connect(upstream).unwrap();
    let mut answers = fake.try_clone().unwrap();
    std::thread::spawn(move || {
        let _ = std::io::copy(&mut answers, &mut back);
        let _ = back.shutdown(Shutdown::Both);
    });
    for line in lane.is_none().then_some(first).into_iter().chain(lines) {
        let mut frame: Value = serde_json::from_str(&line).unwrap();
        if let Some(phone) = &lane {
            frame["_lane"] = phone.clone();
        }
        let _ = frames.send(frame);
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
    let mut mac = mac("lane-start", None);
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
    for frame in named(&frames, "acp.trust.get").iter().chain(&named(&frames, "_acpmux/harnesses"))
    {
        assert_eq!(frame["_lane"], json!(PHONE), "{frame}");
    }
}

/// The app's Trust Folder answer from a phone's lane reads and records on the phone's link.
#[test]
fn a_phones_trust_answer_goes_on_its_lane() {
    let mut mac = mac("lane-trust", None);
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

/// A phone acpmux no longer serves (removed in Settings) starts nothing: the start is refused,
/// never run on the daemon's own link instead, and the tab stays unbound.
#[test]
fn a_removed_phones_start_and_trust_are_refused_and_reach_nothing() {
    let mut mac = mac("lane-removed", Some("device.revoked"));
    mac.mark_phone(PHONE);
    let surface = mac.tab();
    let cwd = folder("removed");
    assert_code(&mac.start(surface, &cwd), "agent_session.not_trusted");
    assert_code(&mac.trust(surface, &cwd, Some("trusted")), "agent_session.not_trusted");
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
        let mut mac = mac("lane-none", None);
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
    }
}

/// The lane's phone is the one the mobile host marked first: a later declaration on the same
/// connection (another device id, the capability again) names no other phone.
#[test]
fn a_later_declaration_names_no_other_phone() {
    let mut mac = mac("lane-sticky", None);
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
    let mut mac = mac("lane-attach", None);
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
