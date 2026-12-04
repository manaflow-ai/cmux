#![cfg(unix)]

//! The Mac-side projection CLI against a Unix-socket peer. No FUSE or live account is needed.

use std::io::{BufRead as _, BufReader, Read as _, Write as _};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::mpsc::{self, Receiver, Sender};
use std::time::Duration;

use cmux_tui_core::projection::{
    HEAD_ONLY, LineReader, PROJECTION_CAPABILITY, PROJECTION_EXTEND_CAPABILITY,
    PROJECTION_HEAD_ONLY_CAPABILITY, SERVE,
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
    limited: Receiver<String>,
}

fn peer(root: &Path, id: &'static str, head_first: bool) -> Peer {
    let socket = root.join(id);
    let listener = UnixListener::bind(&socket).unwrap();
    let (close, closed) = mpsc::channel();
    let (limit, limited) = mpsc::channel();
    std::thread::spawn(move || {
        for stream in listener.incoming().map_while(Result::ok) {
            let close = close.clone();
            let limit = limit.clone();
            std::thread::spawn(move || handle(stream, id, head_first, close, limit));
        }
    });
    Peer { socket, closed, limited }
}

fn handle(
    mut stream: UnixStream,
    id: &str,
    head_first: bool,
    close: Sender<()>,
    limit: Sender<String>,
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
    let mut ok = true;
    let data = match cmd {
        "identify" => {
            let mut capabilities = vec![PROJECTION_CAPABILITY];
            if head_first {
                capabilities
                    .extend([PROJECTION_EXTEND_CAPABILITY, PROJECTION_HEAD_ONLY_CAPABILITY]);
            }
            json!({"session_id": id, "capabilities": capabilities})
        }
        HEAD_ONLY => {
            limit.send(request["reason"].as_str().unwrap().to_owned()).unwrap();
            json!({})
        }
        "projection.detach" => json!({"was_mounted": true}),
        SERVE => {
            let mut bytes = vec![0; request["manifest_bytes"].as_u64().unwrap() as usize];
            LineReader::new(&mut reader).read_exact(&mut bytes).unwrap();
            ok = !head_first || request["head"] == true;
            json!({})
        }
        _ => panic!("unexpected projection command {cmd}"),
    };
    writeln!(stream, "{}", json!({"id": request["id"], "ok": ok, "data": data})).unwrap();
    if ok && cmd == SERVE && matches!(reader.read(&mut [0]), Ok(0)) {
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
    let peers = [peer(root, "vm-a", false), peer(root, "vm-b", false)];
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
fn projection_rejects_a_wide_folder_before_sending_a_manifest() {
    let temp = tempfile::tempdir().unwrap();
    let folder = temp.path().join("folder");
    wide_folder(&folder);
    for mode in ["--whole-folder", "--head-first"] {
        let output = cli(&temp.path().join("state"))
            .args(["link", "project", "serve", mode, "--socket"])
            .arg(temp.path().join("no-link"))
            .args(["--at", MOUNT])
            .arg(&folder)
            .output()
            .unwrap();
        assert!(!output.status.success());
        let stdout = String::from_utf8(output.stdout).unwrap();
        assert!(stdout.contains("too many entries to project"), "{stdout}");
    }
}

fn wide_folder(folder: &Path) {
    std::fs::create_dir_all(folder).unwrap();
    let suffix = "a".repeat(200);
    for i in 0..35_000 {
        std::fs::File::create(folder.join(format!("{i:05}-{suffix}"))).unwrap();
    }
}

#[test]
fn projection_reports_when_only_the_head_fits() {
    let temp = tempfile::tempdir().unwrap();
    let folder = temp.path().join("folder");
    wide_folder(&folder.join("deep"));
    let peer = peer(temp.path(), "vm", true);
    let output = cli(&temp.path().join("state"))
        .args(["link", "project", "serve", "--head-first", "--socket"])
        .arg(&peer.socket)
        .args(["--at", MOUNT])
        .arg(&folder)
        .output()
        .unwrap();
    let stdout = String::from_utf8(output.stdout).unwrap();
    let ready: Value = serde_json::from_str(&stdout).unwrap();
    assert_eq!(ready["ok"], true, "{stdout}");
    let reason = peer.limited.recv_timeout(Duration::from_secs(3)).unwrap();
    assert!(reason.contains("too many entries to project"), "{reason}");
    peer.closed.recv_timeout(Duration::from_secs(3)).unwrap();
}
