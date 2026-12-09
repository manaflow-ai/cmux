//! Move to Cloud and Bring Back of a chat's folder, timed end to end and under duress, on one
//! harness (Leo, 2026-12-01: "we ought to do that as the bridging steps i think it should be able
//! to go faster end to end").
//!
//! Both ends are real, as in `link_project_chaos.rs`: this Mac's side is the real `cmux link seed
//! push` (what Move to Cloud runs for the folder) and `cmux link seed pull --or-copy` (Bring Back);
//! the machine is `cmux_tui_core`'s real `FsService` and `projection-v1` server (FUSE). The link
//! between them has a round trip and a rate ([`Link`]) and can be cut ([`Switch`]).
//!
//! Scenarios (`MOVE_BENCH`, a comma list; the default is all but `big`), each printing `MOVE
//! {json}` rows:
//!
//! - `small`, `nongit`, `big`: one row per arm, `copy` (projection off for moves: the folder is
//!   copied before the chat can use it) and `projected`. `usable_ms` is from the ask to the first
//!   file read on the machine; `synced_ms` is from the ask to the whole folder held there.
//!   `back_ms` is one Bring Back of 20 files the machine wrote. `big` clones the repository
//!   `MOVE_BENCH_BIG_REPO` names.
//! - `cuts_up`: the link is cut ten times while the folder syncs up behind a projected move.
//! - `cuts_back`: the link is cut ten times during Bring Back.
//! - `offline`: the Mac is unreachable for `MOVE_BENCH_OFFLINE_S` seconds (30) mid-sync: a read of
//!   a file not there yet fails within a bound, the status says the copy waits for the Mac, and
//!   the sync finishes once it is back. (Before this test the copy stayed stopped until the next
//!   mount: `synced_after_back_ms` was null.)
//!
//! Every scenario ends by comparing each file both ways: `lost` and `corrupt` must be 0, and what
//! stays on the Mac (`.env`, `node_modules`) must not have arrived.
//!
//! ```text
//! cargo test -p cmux-tui --test it -- link_project_move_bench:: --nocapture
//! MOVE_BENCH=big MOVE_BENCH_BIG_REPO=/path/to/a/2GB/checkout MOVE_BENCH_WAIT_S=1800 cargo test ... (as above)
//! ```
#![cfg(target_os = "linux")]

use std::io::{BufRead as _, BufReader, Read as _, Write as _};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use cmux_tui_core::fs_ops::{self, FsService, Roots, stream};
use serde_json::{Value, json};

/// The link between this Mac and the machine.
#[derive(Clone, Copy)]
struct Link {
    rtt: Duration,
    bytes_per_s: u64,
}

impl Link {
    /// `MOVE_BENCH_RTT_MS` (20) and `MOVE_BENCH_MBPS` (100): a home uplink.
    fn from_env() -> Self {
        let rtt = env_u64("MOVE_BENCH_RTT_MS", 20);
        let mbps = env_u64("MOVE_BENCH_MBPS", 100).max(1);
        Link { rtt: Duration::from_millis(rtt), bytes_per_s: mbps * 125_000 }
    }
}

fn env_u64(name: &str, default: u64) -> u64 {
    std::env::var(name).ok().and_then(|value| value.parse().ok()).unwrap_or(default)
}

/// Every stream the link carries, and whether it is cut.
#[derive(Default)]
struct Switch {
    cut: AtomicBool,
    live: Mutex<Vec<UnixStream>>,
}

impl Switch {
    fn cut(&self) {
        self.cut.store(true, Ordering::SeqCst);
        let live = std::mem::take(&mut *self.live.lock().unwrap());
        for stream in live {
            let _ = stream.shutdown(std::net::Shutdown::Both);
        }
    }

    fn resume(&self) {
        self.cut.store(false, Ordering::SeqCst);
    }

    fn keep(&self, stream: &UnixStream) {
        if let Ok(copy) = stream.try_clone() {
            self.live.lock().unwrap().push(copy);
        }
    }
}

/// One direction of the link: when it is next free to send. Every stream that way shares it, so
/// parallel streams split the link's rate instead of each getting all of it.
type Lane = Arc<Mutex<Instant>>;

/// Copies `from` to `to` at the link's rate, each read arriving half a round trip after it left.
/// The reader waits out each read's turn on `lane`, so the sender is held back as a real link
/// holds it.
fn paced(mut from: UnixStream, mut to: UnixStream, link: Link, lane: Lane) {
    let (due, arrivals) = std::sync::mpsc::channel::<(Instant, Vec<u8>)>();
    std::thread::spawn(move || {
        for (at, bytes) in arrivals {
            std::thread::sleep(at.saturating_duration_since(Instant::now()));
            if to.write_all(&bytes).is_err() {
                break;
            }
        }
        let _ = to.shutdown(std::net::Shutdown::Write);
    });
    std::thread::spawn(move || {
        let mut buffer = vec![0u8; 64 * 1024];
        loop {
            match from.read(&mut buffer) {
                Ok(0) | Err(_) => return,
                Ok(read) => {
                    let Some(bytes) = buffer.get(..read) else { return };
                    let send = Duration::from_secs_f64(read as f64 / link.bytes_per_s as f64);
                    let sent = {
                        let mut free = lane.lock().unwrap();
                        *free = (*free).max(Instant::now()) + send;
                        *free
                    };
                    std::thread::sleep(sent.saturating_duration_since(Instant::now()));
                    if due.send((Instant::now() + link.rtt / 2, bytes.to_vec())).is_err() {
                        return;
                    }
                }
            }
        }
    });
}

/// A Cloud machine on `socket` over `home`, behind `switch` and `link`.
fn machine(socket: &Path, home: &Path, switch: Arc<Switch>, link: Link) {
    let listener = UnixListener::bind(socket).unwrap();
    let home = home.to_path_buf();
    let service: &'static FsService =
        Box::leak(Box::new(FsService::new(Roots::new([home.clone()]))));
    let (up, down): (Lane, Lane) =
        (Arc::new(Mutex::new(Instant::now())), Arc::new(Mutex::new(Instant::now())));
    std::thread::spawn(move || {
        for connection in listener.incoming() {
            let Ok(connection) = connection else { return };
            if switch.cut.load(Ordering::SeqCst) {
                let _ = connection.shutdown(std::net::Shutdown::Both);
                continue;
            }
            let (near, far) = UnixStream::pair().unwrap();
            switch.keep(&connection);
            switch.keep(&near);
            paced(
                connection.try_clone().unwrap(),
                near.try_clone().unwrap(),
                link,
                Arc::clone(&up),
            );
            paced(near, connection, link, Arc::clone(&down));
            let home = home.clone();
            std::thread::spawn(move || serve(far, service, &home));
        }
    });
}

fn serve(connection: UnixStream, service: &FsService, home: &Path) {
    let mut writer = connection.try_clone().unwrap();
    let mut reader = BufReader::new(connection.try_clone().unwrap());
    let mut first = true;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).unwrap_or(0) == 0 {
            return;
        }
        if first && cmux_tui_core::projection::frame_command(&line).is_some() {
            let leftover = reader.buffer().to_vec();
            cmux_tui_core::projection::serve(
                &connection,
                line.trim_end(),
                leftover,
                &[home.to_path_buf()],
            );
            return;
        }
        first = false;
        // A streamed read or write (the copy's files, deflated): its bytes follow the line.
        match stream::StreamRequest::parse(&line) {
            Some(Ok(request)) => {
                if stream::serve(Some(service), request, &mut reader, &mut writer).is_err() {
                    return;
                }
                continue;
            }
            Some(Err((id, error))) => {
                let mut text = stream::answer(&id, Err(error)).to_string();
                text.push('\n');
                if writer.write_all(text.as_bytes()).is_err() {
                    return;
                }
                continue;
            }
            None => {}
        }
        let Ok(request) = serde_json::from_str::<Value>(&line) else { return };
        let id = request["id"].clone();
        let cmd = request["cmd"].as_str().unwrap_or_default().to_string();
        let reply = if cmd == "identify" {
            json!({"id": id, "ok": true, "data": {"session_id": "vm-bench", "capabilities": [
                fs_ops::FS_CAPABILITY, fs_ops::FS_SYMLINK_CAPABILITY,
                fs_ops::FS_WRITE_DEFLATE_CAPABILITY, fs_ops::FS_WRITE_NOFOLLOW_CAPABILITY,
                cmux_tui_core::projection::PROJECTION_CAPABILITY,
            ]}})
        } else {
            stream::answer(&id, service.call("local", &cmd, request))
        };
        let mut text = reply.to_string();
        text.push('\n');
        if writer.write_all(text.as_bytes()).is_err() {
            return;
        }
    }
}

fn fuse_here() -> bool {
    Path::new("/dev/fuse").exists()
        && Command::new("fusermount3").arg("-V").output().is_ok_and(|out| out.status.success())
}

fn write(path: &Path, bytes: &[u8]) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, bytes).unwrap();
}

fn git(dir: &Path, args: &[&str]) -> String {
    let output = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.name=t", "-c", "user.email=t@example.invalid"])
        .args(args)
        .output()
        .unwrap();
    assert!(output.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8_lossy(&output.stdout).into_owned()
}

/// `len` bytes that do not compress, the same for the same `seed`.
fn noise(seed: u64, len: usize) -> Vec<u8> {
    let mut state = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1;
    let mut bytes = Vec::with_capacity(len + 8);
    while bytes.len() < len {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        bytes.extend_from_slice(&state.to_le_bytes());
    }
    bytes.truncate(len);
    bytes
}

/// What every fixture also holds: a file the chat reads first, and what must stay on the Mac.
fn extras(at: &Path) {
    write(&at.join("AGENTS.md"), b"# Probe\n\nThe first file the chat reads.\n");
    write(&at.join(".env"), b"SECRET=stays-on-the-mac\n");
    write(&at.join("node_modules/dep/index.js"), b"module.exports = 1;\n");
}

/// A git repository: this repository's projection and link sources at HEAD, committed.
fn small_repo(at: &Path) {
    std::fs::create_dir_all(at).unwrap();
    git(at, &["init", "-q", "-b", "main"]);
    let here = std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR").leak();
    let top = git(Path::new(here), &["rev-parse", "--show-toplevel"]);
    let archive = Command::new("git")
        .arg("-C")
        .arg(top.trim())
        .args(["archive", "HEAD", "cmux-tui/crates/cmux-projection"])
        .arg("cmux-tui/crates/cmux-tui/src/link")
        .output()
        .unwrap();
    assert!(archive.status.success(), "git archive");
    let mut tar = Command::new("tar")
        .arg("-x")
        .arg("-C")
        .arg(at)
        .stdin(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    tar.stdin.take().unwrap().write_all(&archive.stdout).unwrap();
    assert!(tar.wait().unwrap().success());
    write(&at.join(".gitignore"), b"target/\nnode_modules/\n.env\n");
    write(&at.join("AGENTS.md"), b"# Probe\n\nThe first file the chat reads.\n");
    git(at, &["add", "."]);
    git(at, &["commit", "-qm", "workspace"]);
    extras(at);
}

/// A clone of the repository at `source`, with its working tree.
fn big_repo(at: &Path, source: &str) {
    let cloned = Command::new("git")
        .args(["clone", "-q", "--local", "--no-hardlinks"])
        .arg(source)
        .arg(at)
        .status()
        .unwrap();
    assert!(cloned.success(), "cloning {source}");
    extras(at);
}

/// A folder no git owns: `megabytes` of files of 64 KiB to 1 MiB that do not compress.
fn plain_folder(at: &Path, megabytes: u64, seed: u64) {
    let mut left = megabytes * 1024 * 1024;
    let mut index = 0u64;
    while left > 0 {
        let size = (64 * 1024 + (index * 7919 % 15) * 64 * 1024).min(left);
        let path = at.join(format!("data/d{:03}/f{index:05}.bin", index / 50));
        write(&path, &noise(seed ^ index.wrapping_mul(0xA24B_AED4_963E_E407), size as usize));
        left -= size;
        index += 1;
    }
    extras(at);
}

fn last_json(text: &str) -> Value {
    text.lines()
        .rev()
        .find_map(|line| serde_json::from_str::<Value>(line).ok())
        .unwrap_or(Value::Null)
}

/// Every file below `root` (relative paths), symlinks and `.git` left out.
fn files_below(root: &Path) -> Vec<String> {
    let mut found = Vec::new();
    let mut folders = vec![root.to_path_buf()];
    while let Some(folder) = folders.pop() {
        let Ok(entries) = std::fs::read_dir(&folder) else { continue };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(kind) = entry.file_type() else { continue };
            if kind.is_dir() {
                if entry.file_name() != ".git" {
                    folders.push(path);
                }
            } else if kind.is_file() {
                found.push(path.strip_prefix(root).unwrap().to_string_lossy().into_owned());
            }
        }
    }
    found.sort();
    found
}

/// Whether `path` is one the move leaves on the Mac.
fn stays_on_mac(path: &str) -> bool {
    path == ".env" || path.starts_with("node_modules/")
}

/// One comparison of a tree against the tree it came from.
#[derive(Default, Debug)]
struct Diff {
    files: usize,
    lost: usize,
    corrupt: usize,
    leaked: usize,
}

/// `to` against `from`: every file of `from` that should have arrived is in `to` with the same
/// bytes, and none that stays on the Mac is.
fn compare(from: &Path, to: &Path) -> Diff {
    let mut diff = Diff::default();
    for path in files_below(from) {
        if stays_on_mac(&path) {
            if to.join(&path).exists() {
                diff.leaked += 1;
            }
            continue;
        }
        diff.files += 1;
        match (std::fs::read(from.join(&path)), std::fs::read(to.join(&path))) {
            (Ok(expected), Ok(found)) if expected == found => {}
            (Ok(_), Ok(_)) => diff.corrupt += 1,
            _ => diff.lost += 1,
        }
    }
    diff
}

struct World {
    _root: tempfile::TempDir,
    _sockets: tempfile::TempDir,
    state: PathBuf,
    local: PathBuf,
    remote: PathBuf,
    socket: PathBuf,
    /// The same machine over a link that is never cut: what the machine itself would say.
    inside: PathBuf,
    switch: Arc<Switch>,
    asked: Instant,
}

impl World {
    /// A machine and an empty `local` for `fill` to make.
    fn new(fill: impl FnOnce(&Path)) -> Self {
        let root = tempfile::Builder::new()
            .prefix("move-bench")
            .tempdir_in(std::env::var("MOVE_BENCH_TMP").unwrap_or_else(|_| "/tmp".into()))
            .unwrap();
        let base = std::fs::canonicalize(root.path()).unwrap();
        let local = base.join("Folder");
        fill(&local);
        let home = base.join("home");
        std::fs::create_dir_all(home.join("work")).unwrap();
        let sockets = tempfile::Builder::new().prefix("moveb").tempdir_in("/tmp").unwrap();
        let socket = sockets.path().join("m.sock");
        let inside = sockets.path().join("i.sock");
        let switch = Arc::new(Switch::default());
        machine(&socket, &home, Arc::clone(&switch), Link::from_env());
        let direct = Link { rtt: Duration::ZERO, bytes_per_s: u64::MAX / 2 };
        machine(&inside, &home, Arc::new(Switch::default()), direct);
        let remote = home.join("work").join("Folder");
        World {
            _root: root,
            _sockets: sockets,
            state: base.join("state"),
            local,
            remote,
            socket,
            inside,
            switch,
            asked: Instant::now(),
        }
    }

    fn cli(&self) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cmux-tui"));
        command
            .env("CMUX_TUI_STATE_DIR", &self.state)
            .env("CMUX_PROJECTED_FOLDERS", "1")
            .env_remove("CMUX_SYNC_COPY_RATE")
            .env_remove("MOVE_BENCH_INNER");
        command
    }

    /// Move to Cloud's push of the folder: its answer. The clock starts here.
    fn push(&mut self, projected: bool) -> Value {
        self.push_within(projected, None).expect("a push with no cap ends")
    }

    /// [`World::push`], given up on after `cap` (the push is killed): none then.
    fn push_within(&mut self, projected: bool, cap: Option<Duration>) -> Option<Value> {
        self.asked = Instant::now();
        let mut child = self
            .cli()
            .env("CMUX_PROJECTED_MOVES", if projected { "1" } else { "0" })
            .args(["link", "seed", "push", "--allow-large", "--socket"])
            .arg(&self.socket)
            .arg(&self.local)
            .arg(&self.remote)
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        // Its pipes are read while it runs, so a long push never blocks on a full one.
        let mut out = child.stdout.take().unwrap();
        let mut err = child.stderr.take().unwrap();
        let read_out = std::thread::spawn(move || {
            let mut bytes = Vec::new();
            let _ = out.read_to_end(&mut bytes);
            bytes
        });
        let read_err = std::thread::spawn(move || {
            let mut bytes = Vec::new();
            let _ = err.read_to_end(&mut bytes);
            bytes
        });
        loop {
            if child.try_wait().unwrap().is_some() {
                break;
            }
            if cap.is_some_and(|cap| self.asked.elapsed() >= cap) {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        let output = (read_out.join().unwrap(), read_err.join().unwrap());
        let output = std::process::Output {
            status: child.wait().unwrap(),
            stdout: output.0,
            stderr: output.1,
        };
        let stdout = String::from_utf8_lossy(&output.stdout);
        let answer = last_json(&stdout);
        assert_eq!(
            answer["ok"],
            true,
            "seed push: {stdout}{}",
            String::from_utf8_lossy(&output.stderr)
        );
        Some(answer)
    }

    fn since_ask(&self) -> u64 {
        u64::try_from(self.asked.elapsed().as_millis()).unwrap_or(u64::MAX)
    }

    /// Reads the chat's first file on the machine: the folder is usable from here.
    fn first_read(&self) -> u64 {
        let found = std::fs::read(self.remote.join("AGENTS.md")).expect("the first read");
        assert_eq!(found, std::fs::read(self.local.join("AGENTS.md")).unwrap());
        self.since_ask()
    }

    /// The machine's sync status of projection `name`, asked over `socket`.
    fn status_over(&self, socket: &Path, name: &str) -> Value {
        let output = self
            .cli()
            .args(["link", "project", "sync-status", "--json", "--name", name, "--socket"])
            .arg(socket)
            .output()
            .unwrap();
        let answer = last_json(&String::from_utf8_lossy(&output.stdout));
        answer.pointer("/chats/0/status/full").cloned().unwrap_or(Value::Null)
    }

    /// Waits until the whole folder is held on the machine: milliseconds since the ask, or none
    /// when `within` passed first.
    fn synced(&self, name: &str, within: Duration) -> Option<u64> {
        let deadline = Instant::now() + within;
        while Instant::now() < deadline {
            if self.status_over(&self.inside, name)["done"] == true {
                return Some(self.since_ask());
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        None
    }

    fn bring_back(&self) -> Value {
        let output = self
            .cli()
            .args(["link", "seed", "pull", "--or-copy", "--socket"])
            .arg(&self.socket)
            .arg(&self.local)
            .arg(&self.remote)
            .output()
            .unwrap();
        let answer = last_json(&String::from_utf8_lossy(&output.stdout));
        if answer.is_null() {
            json!({"ok": false, "error": String::from_utf8_lossy(&output.stderr).trim().to_owned()})
        } else {
            answer
        }
    }

    /// The machine writes `count` files of `size` bytes into the folder: their paths and bytes.
    fn machine_writes(&self, count: usize, size: usize, seed: u64) -> Vec<(String, Vec<u8>)> {
        (0..count)
            .map(|index| {
                let path = format!("agent-out/o{:02}/w{index:04}.bin", index / 40);
                let bytes = noise(seed ^ (index as u64 + 1), size);
                write(&self.remote.join(&path), &bytes);
                (path, bytes)
            })
            .collect()
    }

    /// How many of `written` this Mac lacks, and how many it holds with other bytes.
    fn back_diff(&self, written: &[(String, Vec<u8>)]) -> (usize, usize) {
        let (mut lost, mut corrupt) = (0, 0);
        for (path, bytes) in written {
            match std::fs::read(self.local.join(path)) {
                Ok(found) if &found == bytes => {}
                Ok(_) => corrupt += 1,
                Err(_) => lost += 1,
            }
        }
        (lost, corrupt)
    }
}

impl Drop for World {
    fn drop(&mut self) {
        self.switch.resume();
        let _ = self.cli().args(["link", "project", "stop", "--at"]).arg(&self.remote).output();
        let _ = Command::new("fusermount3").args(["-u", "-z"]).arg(&self.remote).status();
    }
}

fn name_of(answer: &Value) -> String {
    answer.pointer("/projected/name").and_then(Value::as_str).unwrap_or_default().to_owned()
}

fn row(fields: Value) {
    // On a line of its own, whatever the test runner printed before it.
    println!("\nMOVE {fields}");
}

fn folder_size(root: &Path) -> (usize, u64) {
    let files = files_below(root);
    let bytes = files
        .iter()
        .filter_map(|path| std::fs::metadata(root.join(path)).ok())
        .map(|meta| meta.len())
        .sum();
    (files.len(), bytes)
}

/// Both arms of one folder: the projection, then the copy. `MOVE_BENCH_COPY_CAP_S` gives up on a
/// copy that takes longer (its row then says `copy_unfinished_after_ms` and nothing else).
fn timed(scenario: &str, fill: &dyn Fn(&Path), wait: Duration) {
    let cap = std::env::var("MOVE_BENCH_COPY_CAP_S")
        .ok()
        .and_then(|cap| cap.parse().ok())
        .map(Duration::from_secs);
    for projected in [true, false] {
        let mut world = World::new(fill);
        let (files, bytes) = folder_size(&world.local);
        let Some(answer) = world.push_within(projected, cap.filter(|_| !projected)) else {
            let arrived = folder_size(&world.remote);
            row(json!({
                "scenario": scenario, "arm": "copy", "files": files, "bytes": bytes,
                "copy_unfinished_after_ms": world.since_ask(),
                "files_arrived": arrived.0, "bytes_arrived": arrived.1,
            }));
            continue;
        };
        let pushed_ms = world.since_ask();
        let usable_ms = world.first_read();
        let synced_ms = if projected {
            assert_eq!(answer["mode"], "projected", "{answer}");
            world.synced(&name_of(&answer), wait)
        } else {
            assert_ne!(answer["mode"], "projected", "{answer}");
            Some(pushed_ms)
        };
        let diff = compare(&world.local, &world.remote);
        let written = world.machine_writes(20, 16 * 1024, 7);
        let back_started = Instant::now();
        let back = world.bring_back();
        let back_ms = back_started.elapsed().as_millis();
        let (back_lost, back_corrupt) = world.back_diff(&written);
        row(json!({
            "scenario": scenario, "arm": if projected { "projected" } else { "copy" },
            "mode": answer["mode"], "files": files, "bytes": bytes,
            "pushed_ms": pushed_ms, "usable_ms": usable_ms, "synced_ms": synced_ms,
            "lost": diff.lost, "corrupt": diff.corrupt, "leaked": diff.leaked,
            "back_ok": back["ok"], "back_ms": back_ms,
            "back_lost": back_lost, "back_corrupt": back_corrupt,
        }));
        assert_eq!((diff.lost, diff.corrupt, diff.leaked), (0, 0, 0), "{scenario}: {diff:?}");
        assert_eq!(back["ok"], true, "{scenario}: bring back: {back}");
        assert_eq!((back_lost, back_corrupt), (0, 0), "{scenario}: bring back");
        assert!(synced_ms.is_some(), "{scenario}: the folder never finished syncing");
    }
}

/// The link is cut `CUTS` times while the folder syncs up behind a projected move.
fn cuts_up() {
    let megabytes = env_u64("MOVE_BENCH_DURESS_MB", 96);
    let mut world = World::new(|at| plain_folder(at, megabytes, 0xC0FFEE));
    let answer = world.push(true);
    assert_eq!(answer["mode"], "projected", "{answer}");
    let name = name_of(&answer);
    let usable_ms = world.first_read();
    // `MOVE_BENCH_CUT_GAP_MS` (350): how long the link is up between cuts. Long enough (1500) and
    // the copy moves between them, so each cut lands mid-copy at another place.
    let gap = Duration::from_millis(env_u64("MOVE_BENCH_CUT_GAP_MS", 350));
    let mut held_at_cut = Vec::new();
    for _ in 0..CUTS {
        std::thread::sleep(gap);
        held_at_cut.push(world.status_over(&world.inside, &name)["held_bytes"].clone());
        world.switch.cut();
        std::thread::sleep(Duration::from_millis(350));
        world.switch.resume();
    }
    let synced_ms = world.synced(&name, Duration::from_secs(env_u64("MOVE_BENCH_WAIT_S", 180)));
    let diff = compare(&world.local, &world.remote);
    row(json!({
        "scenario": "cuts_up", "cuts": CUTS, "megabytes": megabytes, "usable_ms": usable_ms,
        "held_bytes_at_each_cut": held_at_cut, "synced_ms": synced_ms,
        "files": diff.files, "lost": diff.lost, "corrupt": diff.corrupt, "leaked": diff.leaked,
    }));
    assert_eq!((diff.lost, diff.corrupt, diff.leaked), (0, 0, 0), "cuts_up: {diff:?}");
    assert!(synced_ms.is_some(), "cuts_up: the folder never finished syncing after the cuts");
}

const CUTS: usize = 10;

/// The link is cut `CUTS` times during Bring Back, each a little later into it.
fn cuts_back() {
    let mut world = World::new(small_repo);
    let answer = world.push(true);
    assert_eq!(answer["mode"], "projected", "{answer}");
    let written = world.machine_writes(200, 48 * 1024, 11);
    let mut applied_under_cut = 0;
    std::thread::scope(|scope| {
        for cut in 0..CUTS {
            let pull = scope.spawn(|| world.bring_back());
            std::thread::sleep(Duration::from_millis(60 + 45 * cut as u64));
            world.switch.cut();
            if pull.join().unwrap()["ok"] == true {
                applied_under_cut += 1;
            }
            world.switch.resume();
            std::thread::sleep(Duration::from_millis(150));
        }
    });
    let mut tries = 0;
    let mut last = Value::Null;
    let started = Instant::now();
    while tries < 8 && last["ok"] != true {
        tries += 1;
        last = world.bring_back();
        if last["ok"] != true {
            std::thread::sleep(Duration::from_millis(400));
        }
    }
    let (lost, corrupt) = world.back_diff(&written);
    let torn = files_below(&world.local).iter().filter(|path| path.contains(".cmux-tmp")).count();
    row(json!({
        "scenario": "cuts_back", "cuts": CUTS, "files": written.len(),
        "applied_under_cut": applied_under_cut, "tries_after": tries,
        "back_ok": last["ok"], "back_ms_after": started.elapsed().as_millis(),
        "lost": lost, "corrupt": corrupt, "torn": torn,
    }));
    assert_eq!(last["ok"], true, "cuts_back: bring back never applied: {last}");
    assert_eq!((lost, corrupt, torn), (0, 0, 0), "cuts_back");
}

/// The Mac is unreachable for a while mid-sync.
fn offline() {
    let megabytes = env_u64("MOVE_BENCH_DURESS_MB", 96);
    let seconds = env_u64("MOVE_BENCH_OFFLINE_S", 30);
    let mut world = World::new(|at| plain_folder(at, megabytes, 0x0FF11E));
    let answer = world.push(true);
    assert_eq!(answer["mode"], "projected", "{answer}");
    let name = name_of(&answer);
    world.first_read();
    std::thread::sleep(Duration::from_millis(500));
    world.switch.cut();
    let gone = Instant::now();
    // The last file of the listing: the copy, which walks in order, has not reached it.
    let far =
        files_below(&world.local).into_iter().rev().find(|path| path.starts_with("data/")).unwrap();
    let read_started = Instant::now();
    let read = std::fs::read(world.remote.join(&far));
    let read_ms = read_started.elapsed().as_millis();
    let read_error = read.as_ref().err().map(ToString::to_string);
    std::thread::sleep(Duration::from_secs(seconds).saturating_sub(gone.elapsed()));
    let while_gone = world.status_over(&world.inside, &name);
    world.switch.resume();
    let back = Instant::now();
    let synced = world.synced(&name, Duration::from_secs(env_u64("MOVE_BENCH_WAIT_S", 180)));
    let resumed_ms = synced.map(|_| back.elapsed().as_millis());
    let diff = compare(&world.local, &world.remote);
    row(json!({
        "scenario": "offline", "offline_s": seconds, "megabytes": megabytes,
        "read_failed": read.is_err(), "read_ms": read_ms, "read_error": read_error,
        "status_while_gone": {"paused": while_gone["paused"], "done": while_gone["done"],
            "held_bytes": while_gone["held_bytes"], "bytes": while_gone["bytes"]},
        "synced_after_back_ms": resumed_ms,
        "files": diff.files, "lost": diff.lost, "corrupt": diff.corrupt, "leaked": diff.leaked,
    }));
    assert!(read.is_err(), "offline: a read of a file not synced yet answered with the Mac gone");
    // The link's drop grace (20 s) and the read's own retries: about 35 s, never the whole absence.
    assert!(read_ms < 60_000, "offline: the read took {read_ms} ms to fail");
    assert_eq!(while_gone["paused"], "away", "offline: the status does not say the Mac is away");
    assert_eq!((diff.lost, diff.corrupt, diff.leaked), (0, 0, 0), "offline: {diff:?}");
    assert!(synced.is_some(), "offline: the sync did not finish once the Mac was back");
}

fn scenarios() {
    let wait = Duration::from_secs(env_u64("MOVE_BENCH_WAIT_S", 180));
    let chosen = std::env::var("MOVE_BENCH")
        .unwrap_or_else(|_| "small,nongit,cuts_up,cuts_back,offline".into());
    for scenario in chosen.split(',').map(str::trim).filter(|name| !name.is_empty()) {
        match scenario {
            "small" => timed("small", &small_repo, wait),
            "nongit" => {
                let megabytes = env_u64("MOVE_BENCH_NONGIT_MB", 48);
                timed("nongit", &|at| plain_folder(at, megabytes, 0xF01DE4), wait);
            }
            "big" => {
                let source = std::env::var("MOVE_BENCH_BIG_REPO")
                    .expect("MOVE_BENCH_BIG_REPO names the repository to clone");
                timed("big", &|at| big_repo(at, &source), wait);
            }
            "cuts_up" => cuts_up(),
            "cuts_back" => cuts_back(),
            "offline" => offline(),
            other => panic!("MOVE_BENCH: no scenario named {other}"),
        }
    }
}

/// Runs the scenarios in a process of its own, whose machine keeps its state in a folder of its
/// own (`CMUX_TUI_STATE_DIR`), so no run reads another's content store.
#[test]
fn move_to_cloud_and_back_end_to_end_and_under_duress() {
    if !fuse_here() {
        eprintln!("skipped: no FUSE here");
        return;
    }
    if std::env::var_os("MOVE_BENCH_INNER").is_some() {
        scenarios();
        return;
    }
    let state = tempfile::tempdir().unwrap();
    let status = Command::new(std::env::current_exe().unwrap())
        .env("MOVE_BENCH_INNER", "1")
        .env("CMUX_TUI_STATE_DIR", state.path())
        .args(["--exact", "--nocapture", "--test-threads", "1"])
        .arg(format!(
            "{}::move_to_cloud_and_back_end_to_end_and_under_duress",
            module_path!().split_once("::").map_or(module_path!(), |(_, module)| module)
        ))
        .status()
        .unwrap();
    assert!(status.success(), "the move bench failed: see its rows and panics above");
}
