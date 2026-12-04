#![cfg(unix)]

//! The Mac-side projection CLI against a Unix-socket peer. No FUSE or live account is needed.

use std::io::{BufRead as _, BufReader, Read as _, Write as _};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::time::Duration;

use cmux_projection::manifest::Manifest;
use cmux_tui_core::projection::{
    LineReader, PROJECTION_CAPABILITY, PROJECTION_EXTEND_CAPABILITY, SERVE,
};
use serde_json::{Value, json};

const MOUNT: &str = "/work/shared";

fn cli(state: &Path) -> Command {
    let mut cli = Command::new(env!("CARGO_BIN_EXE_cmux-tui"));
    cli.env("CMUX_TUI_STATE_DIR", state)
        .env("CMUX_PROJECTED_FOLDERS", "1")
        .env("CMUX_PROJECTED_MOVES", "1")
        .env("CMUX_PROJECT_HOT", "0")
        .env("LC_ALL", "C");
    cli
}

fn answer(output: Output) -> Value {
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    let text = String::from_utf8(output.stdout).unwrap();
    let answer: Value = serde_json::from_str(text.lines().last().unwrap()).unwrap();
    assert_eq!(answer["ok"], true, "{answer}");
    answer
}

struct Peer {
    socket: PathBuf,
    closed: Receiver<()>,
    listings: Receiver<(Value, Vec<u8>)>,
}

fn peer(root: &Path, id: &'static str, head_first: bool, forget_mount: bool) -> Peer {
    let socket = root.join(id);
    let listener = UnixListener::bind(&socket).unwrap();
    let (close, closed) = mpsc::channel();
    let (listing, listings) = mpsc::channel();
    let forget_mount = Arc::new(AtomicBool::new(forget_mount));
    std::thread::spawn(move || {
        for stream in listener.incoming().map_while(Result::ok) {
            let close = close.clone();
            let listing = listing.clone();
            let forget = Arc::clone(&forget_mount);
            std::thread::spawn(move || handle(stream, id, head_first, close, listing, &forget));
        }
    });
    Peer { socket, closed, listings }
}

fn handle(
    mut stream: UnixStream,
    id: &str,
    head_first: bool,
    close: Sender<()>,
    listing: Sender<(Value, Vec<u8>)>,
    forget: &AtomicBool,
) {
    stream.set_read_timeout(Some(Duration::from_secs(15))).unwrap();
    let mut reader = BufReader::new(stream.try_clone().unwrap());
    let mut first = String::new();
    reader.read_line(&mut first).unwrap();
    if first.is_empty() {
        return;
    }
    let request: Value = serde_json::from_str(&first).unwrap();
    let cmd = request["cmd"].as_str().unwrap();
    let data = match cmd {
        "identify" => {
            let mut capabilities = vec![PROJECTION_CAPABILITY];
            if head_first {
                capabilities.push(PROJECTION_EXTEND_CAPABILITY);
            }
            json!({"session_id": id, "capabilities": capabilities})
        }
        "projection.detach" => json!({"was_mounted": true}),
        SERVE => {
            let mut bytes = vec![0; request["manifest_bytes"].as_u64().unwrap() as usize];
            LineReader::new(&mut reader).read_exact(&mut bytes).unwrap();
            if bytes.is_empty() && request["redial"] == true {
                writeln!(
                    stream,
                    "{}",
                    json!({"id": request["id"], "ok": false, "error_code": "projection.unknown"})
                )
                .unwrap();
                return;
            }
            listing.send((request.clone(), bytes)).unwrap();
            json!({})
        }
        _ => panic!("unexpected projection command {cmd}"),
    };
    writeln!(stream, "{}", json!({"id": request["id"], "ok": true, "data": data})).unwrap();
    if cmd == SERVE && forget.swap(false, Ordering::Relaxed) {
        return;
    }
    if cmd == SERVE && matches!(reader.read(&mut [0]), Ok(0)) {
        let _ = close.send(());
    }
}

// If an assertion fails, end only helpers spawned by this fixture, including a helper whose
// PID would be overwritten by the second start on the broken base.
#[derive(Default)]
struct Helpers(Vec<String>);

impl Helpers {
    fn remember(&mut self, state: &Path) {
        for entry in std::fs::read_dir(state.join("link-sync/projections")).unwrap() {
            let path = entry.unwrap().path();
            if path.extension().is_some_and(|ext| ext == "pid") {
                let pid = std::fs::read_to_string(path).unwrap();
                if !self.0.contains(&pid) {
                    self.0.push(pid);
                }
            }
        }
    }
}

impl Drop for Helpers {
    fn drop(&mut self) {
        for pid in &self.0 {
            let _ = Command::new("kill")
                .args(["-TERM", "--", &format!("-{pid}")])
                .stderr(std::process::Stdio::null())
                .status();
        }
    }
}

#[test]
fn projections_at_the_same_path_on_two_machines_detach_independently() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let local = root.join("folder");
    let state = root.join("state");
    std::fs::create_dir(&local).unwrap();
    std::fs::write(local.join("file"), "served").unwrap();
    let peers = [peer(root, "vm-a", false, false), peer(root, "vm-b", false, false)];
    let mut helpers = Helpers::default();
    let mut names = Vec::new();
    for peer in &peers {
        let pushed = answer(
            cli(&state)
                .args(["link", "seed", "push", "--socket"])
                .arg(&peer.socket)
                .arg(&local)
                .arg(MOUNT)
                .output()
                .unwrap(),
        );
        assert_eq!(pushed["mode"], "projected", "{pushed}");
        helpers.remember(&state);
        names.push(pushed["projected"]["name"].as_str().unwrap().to_owned());
    }
    for (peer, name) in peers.iter().zip(names) {
        let detached = answer(
            cli(&state)
                .args(["link", "project", "detach", "--socket"])
                .arg(&peer.socket)
                .args(["--at", MOUNT, "--name", &name])
                .arg(&local)
                .output()
                .unwrap(),
        );
        assert_eq!(detached["server_stopped"], true, "{detached}");
        peer.closed.recv_timeout(Duration::from_secs(5)).unwrap();
    }
}

#[test]
fn wide_folder_still_projects_in_whole_and_head_first_modes() {
    let temp = tempfile::tempdir().unwrap();
    let folder = temp.path().join("folder");
    std::fs::create_dir_all(&folder).unwrap();
    let suffix = "a".repeat(200);
    for i in 0..35_000 {
        std::fs::File::create(folder.join(format!("{i:05}-{suffix}"))).unwrap();
    }
    let last = format!("34999-{suffix}");
    let state = temp.path().join("state");
    let mut helpers = Helpers::default();
    for (id, head_first) in [("legacy", false), ("modern", true)] {
        let peer = peer(temp.path(), id, head_first, false);
        let pushed = answer(
            cli(&state)
                .args(["link", "seed", "push", "--socket"])
                .arg(&peer.socket)
                .arg(&folder)
                .arg(MOUNT)
                .output()
                .unwrap(),
        );
        helpers.remember(&state);
        let (first, encoded) = peer.listings.recv_timeout(Duration::from_secs(15)).unwrap();
        let manifest = Manifest::decode(&encoded).unwrap();
        assert_eq!(first["head"] == true, head_first);
        assert_eq!(manifest.len(), 35_001);
        assert!(manifest.resolve(&last).is_some());
        if head_first {
            let (extend, encoded) = peer.listings.recv_timeout(Duration::from_secs(15)).unwrap();
            assert_eq!(extend["extend"], true);
            assert_eq!(Manifest::decode(&encoded).unwrap(), manifest);
        }
        let name = pushed["projected"]["name"].as_str().unwrap();
        let detached = answer(
            cli(&state)
                .args(["link", "project", "detach", "--socket"])
                .arg(&peer.socket)
                .args(["--at", MOUNT, "--name", name])
                .arg(&folder)
                .output()
                .unwrap(),
        );
        assert_eq!(detached["server_stopped"], true, "{detached}");
    }
}

#[test]
fn a_forgotten_mount_receives_the_original_snapshot_after_redial() {
    let temp = tempfile::tempdir().unwrap();
    let folder = temp.path().join("folder");
    let state = temp.path().join("state");
    std::fs::create_dir(&folder).unwrap();
    std::fs::write(folder.join("file"), "before redial").unwrap();
    let peer = peer(temp.path(), "forgetful", false, true);
    let mut helpers = Helpers::default();
    let pushed = answer(
        cli(&state)
            .args(["link", "seed", "push", "--socket"])
            .arg(&peer.socket)
            .arg(&folder)
            .arg(MOUNT)
            .output()
            .unwrap(),
    );
    helpers.remember(&state);
    let (_, before) = peer.listings.recv_timeout(Duration::from_secs(5)).unwrap();
    let (request, after) = peer.listings.recv_timeout(Duration::from_secs(5)).unwrap();
    assert_eq!(request["redial"], true);
    assert_eq!(after, before);
    let name = pushed["projected"]["name"].as_str().unwrap();
    let detached = answer(
        cli(&state)
            .args(["link", "project", "detach", "--socket"])
            .arg(&peer.socket)
            .args(["--at", MOUNT, "--name", name])
            .arg(&folder)
            .output()
            .unwrap(),
    );
    assert_eq!(detached["server_stopped"], true, "{detached}");
    peer.closed.recv_timeout(Duration::from_secs(5)).unwrap();
}
