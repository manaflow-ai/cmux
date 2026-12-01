//! The rig of the move bench and the move duress suite (`link_project_move_bench.rs`,
//! `link_project_move_duress.rs`): a Cloud machine that is `cmux_tui_core`'s real `FsService` and
//! `projection-v1` server (FUSE) in this process, behind a link with a round trip and a rate that
//! every stream shares and that can be cut ([`Switch`]); this Mac's side is the real `cmux-tui`
//! CLI ([`World`]).
#![cfg(target_os = "linux")]
#![allow(dead_code)]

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
pub(crate) struct Link {
    pub(crate) rtt: Duration,
    pub(crate) bytes_per_s: u64,
}

impl Link {
    /// `MOVE_BENCH_RTT_MS` (20) and `MOVE_BENCH_MBPS` (100): a home uplink.
    pub(crate) fn from_env() -> Self {
        let rtt = env_u64("MOVE_BENCH_RTT_MS", 20);
        let mbps = env_u64("MOVE_BENCH_MBPS", 100).max(1);
        Link { rtt: Duration::from_millis(rtt), bytes_per_s: mbps * 125_000 }
    }
}

pub(crate) fn env_u64(name: &str, default: u64) -> u64 {
    std::env::var(name).ok().and_then(|value| value.parse().ok()).unwrap_or(default)
}

/// Every stream the link carries, and whether it is cut.
#[derive(Default)]
pub(crate) struct Switch {
    pub(crate) cut: AtomicBool,
    pub(crate) live: Mutex<Vec<(UnixStream, std::sync::Weak<()>)>>,
}

impl Switch {
    pub(crate) fn cut(&self) {
        self.cut.store(true, Ordering::SeqCst);
        let live = std::mem::take(&mut *self.live.lock().unwrap());
        for (stream, _) in live {
            let _ = stream.shutdown(std::net::Shutdown::Both);
        }
    }

    pub(crate) fn resume(&self) {
        self.cut.store(false, Ordering::SeqCst);
    }

    /// Keeps a copy of `stream` to cut, for as long as `serving` it lasts.
    pub(crate) fn keep(&self, stream: &UnixStream, serving: &Arc<()>) {
        if let Ok(copy) = stream.try_clone() {
            let mut live = self.live.lock().unwrap();
            live.retain(|(_, serving)| serving.strong_count() > 0);
            live.push((copy, Arc::downgrade(serving)));
        }
    }

    /// Lets go of the copies of streams no longer served: they only hold file descriptors.
    pub(crate) fn prune(&self) {
        self.live.lock().unwrap().retain(|(_, serving)| serving.strong_count() > 0);
    }
}

/// One direction of the link: when it is next free to send. Every stream that way shares it, so
/// parallel streams split the link's rate instead of each getting all of it.
pub(crate) type Lane = Arc<Mutex<Instant>>;

/// Copies `from` to `to` at the link's rate, each read arriving half a round trip after it left.
/// The reader waits out each read's turn on `lane`, so the sender is held back as a real link
/// holds it.
pub(crate) fn paced(mut from: UnixStream, mut to: UnixStream, link: Link, lane: Lane) {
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
pub(crate) fn machine(socket: &Path, home: &Path, switch: Arc<Switch>, link: Link) {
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
            let serving = Arc::new(());
            switch.keep(&connection, &serving);
            switch.keep(&near, &serving);
            paced(
                connection.try_clone().unwrap(),
                near.try_clone().unwrap(),
                link,
                Arc::clone(&up),
            );
            paced(near, connection, link, Arc::clone(&down));
            let home = home.clone();
            std::thread::spawn(move || {
                serve(far, service, &home);
                drop(serving);
            });
        }
    });
}

pub(crate) fn serve(connection: UnixStream, service: &FsService, home: &Path) {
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

pub(crate) fn fuse_here() -> bool {
    Path::new("/dev/fuse").exists()
        && Command::new("fusermount3").arg("-V").output().is_ok_and(|out| out.status.success())
}

pub(crate) fn write(path: &Path, bytes: &[u8]) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, bytes).unwrap();
}

pub(crate) fn git(dir: &Path, args: &[&str]) -> String {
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
pub(crate) fn noise(seed: u64, len: usize) -> Vec<u8> {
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
pub(crate) fn extras(at: &Path) {
    write(&at.join("AGENTS.md"), b"# Probe\n\nThe first file the chat reads.\n");
    write(&at.join(".env"), b"SECRET=stays-on-the-mac\n");
    write(&at.join("node_modules/dep/index.js"), b"module.exports = 1;\n");
}

/// A git repository: this repository's projection and link sources at HEAD, committed.
pub(crate) fn small_repo(at: &Path) {
    std::fs::create_dir_all(at).unwrap();
    git(at, &["init", "-q", "-b", "main"]);
    let here = env!("CARGO_MANIFEST_DIR");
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
pub(crate) fn big_repo(at: &Path, source: &str) {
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
pub(crate) fn plain_folder(at: &Path, megabytes: u64, seed: u64) {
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

pub(crate) fn last_json(text: &str) -> Value {
    text.lines()
        .rev()
        .find_map(|line| serde_json::from_str::<Value>(line).ok())
        .unwrap_or(Value::Null)
}

/// Every file below `root` (relative paths), symlinks and `.git` left out.
pub(crate) fn files_below(root: &Path) -> Vec<String> {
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
pub(crate) fn stays_on_mac(path: &str) -> bool {
    path == ".env" || path.starts_with("node_modules/")
}

/// One comparison of a tree against the tree it came from.
#[derive(Default, Debug)]
pub(crate) struct Diff {
    pub(crate) files: usize,
    pub(crate) lost: usize,
    pub(crate) corrupt: usize,
    pub(crate) leaked: usize,
}

/// `to` against `from`: every file of `from` that should have arrived is in `to` with the same
/// bytes, and none that stays on the Mac is.
pub(crate) fn compare(from: &Path, to: &Path) -> Diff {
    let mut diff = Diff::default();
    for path in files_below(from) {
        if stays_on_mac(&path) {
            if to.join(&path).exists() {
                diff.leaked += 1;
            }
            continue;
        }
        diff.files += 1;
        match (sha256_of(&from.join(&path)), sha256_of(&to.join(&path))) {
            (Some(expected), Some(found)) if expected == found => {}
            (Some(_), Some(_)) => diff.corrupt += 1,
            _ => diff.lost += 1,
        }
    }
    diff
}

pub(crate) struct World {
    pub(crate) _root: tempfile::TempDir,
    pub(crate) _sockets: tempfile::TempDir,
    pub(crate) state: PathBuf,
    pub(crate) local: PathBuf,
    pub(crate) remote: PathBuf,
    /// The machine's home: its work folders are below `home/work`.
    pub(crate) home: PathBuf,
    pub(crate) socket: PathBuf,
    /// The same machine over a link that is never cut: what the machine itself would say.
    pub(crate) inside: PathBuf,
    pub(crate) switch: Arc<Switch>,
    pub(crate) asked: Instant,
}

impl World {
    /// A machine and an empty `local` for `fill` to make.
    pub(crate) fn new(fill: impl FnOnce(&Path)) -> Self {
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
            home,
            socket,
            inside,
            switch,
            asked: Instant::now(),
        }
    }

    pub(crate) fn cli(&self) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cmux-tui"));
        command
            .env("CMUX_TUI_STATE_DIR", &self.state)
            .env("CMUX_PROJECTED_FOLDERS", "1")
            .env_remove("CMUX_SYNC_COPY_RATE")
            .env_remove("MOVE_BENCH_INNER");
        command
    }

    /// Move to Cloud's push of the folder: its answer. The clock starts here.
    pub(crate) fn push(&mut self, projected: bool) -> Value {
        self.push_within(projected, None).expect("a push with no cap ends")
    }

    /// [`World::push`], given up on after `cap` (the push is killed): none then.
    pub(crate) fn push_within(&mut self, projected: bool, cap: Option<Duration>) -> Option<Value> {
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

    pub(crate) fn since_ask(&self) -> u64 {
        u64::try_from(self.asked.elapsed().as_millis()).unwrap_or(u64::MAX)
    }

    /// Reads the chat's first file on the machine: the folder is usable from here.
    pub(crate) fn first_read(&self) -> u64 {
        let found = std::fs::read(self.remote.join("AGENTS.md")).expect("the first read");
        assert_eq!(found, std::fs::read(self.local.join("AGENTS.md")).unwrap());
        self.since_ask()
    }

    /// The machine's sync status of projection `name`, asked over `socket`.
    /// The plain line a person reads: `cmux link project sync-status` of projection `name`.
    pub(crate) fn status_words(&self, name: &str) -> String {
        let output = self
            .cli()
            .args(["link", "project", "sync-status", "--name", name, "--socket"])
            .arg(&self.inside)
            .output()
            .unwrap();
        String::from_utf8_lossy(&output.stdout).trim().to_owned()
    }

    /// The pids of this Mac's folder servers that are alive (`link project serve`).
    pub(crate) fn servers(&self) -> Vec<u32> {
        let mut pids = Vec::new();
        let mut folders = vec![self.state.clone()];
        while let Some(folder) = folders.pop() {
            for entry in std::fs::read_dir(&folder).into_iter().flatten().flatten() {
                let path = entry.path();
                if path.is_dir() {
                    folders.push(path);
                } else if path.extension().is_some_and(|ext| ext == "pid") {
                    let pid = std::fs::read_to_string(&path)
                        .ok()
                        .and_then(|pid| pid.trim().parse::<u32>().ok());
                    pids.extend(pid.filter(|pid| Path::new(&format!("/proc/{pid}/stat")).exists()));
                }
            }
        }
        pids
    }

    pub(crate) fn status_over(&self, socket: &Path, name: &str) -> Value {
        let output = self
            .cli()
            .args(["link", "project", "sync-status", "--json", "--name", name, "--socket"])
            .arg(socket)
            .output()
            .unwrap();
        let answer = last_json(&String::from_utf8_lossy(&output.stdout));
        answer.pointer("/chats/0/status/full").cloned().unwrap_or(Value::Null)
    }

    /// The paths projection `name` left on this Mac, as `sync-status --json` names them, with
    /// each one's kind (`chats[].left_behind[].left.files`).
    pub(crate) fn left_behind(&self, name: &str) -> Vec<(String, String)> {
        let output = self
            .cli()
            .args(["link", "project", "sync-status", "--json", "--name", name, "--socket"])
            .arg(&self.inside)
            .output()
            .unwrap();
        let answer = last_json(&String::from_utf8_lossy(&output.stdout));
        answer
            .pointer("/chats/0/left_behind/0/left/files")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|file| {
                Some((file["path"].as_str()?.to_owned(), file["kind"].as_str()?.to_owned()))
            })
            .collect()
    }

    /// Waits until the whole folder is held on the machine: milliseconds since the ask, or none
    /// when `within` passed first.
    pub(crate) fn synced(&self, name: &str, within: Duration) -> Option<u64> {
        let deadline = Instant::now() + within;
        while Instant::now() < deadline {
            if self.status_over(&self.inside, name)["done"] == true {
                return Some(self.since_ask());
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        None
    }

    pub(crate) fn bring_back(&self) -> Value {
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
    pub(crate) fn machine_writes(
        &self,
        count: usize,
        size: usize,
        seed: u64,
    ) -> Vec<(String, Vec<u8>)> {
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
    pub(crate) fn back_diff(&self, written: &[(String, Vec<u8>)]) -> (usize, usize) {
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

pub(crate) fn name_of(answer: &Value) -> String {
    answer.pointer("/projected/name").and_then(Value::as_str).unwrap_or_default().to_owned()
}

pub(crate) fn row(fields: Value) {
    // On a line of its own, whatever the test runner printed before it.
    println!("\nMOVE {fields}");
}

pub(crate) fn folder_size(root: &Path) -> (usize, u64) {
    let files = files_below(root);
    let bytes = files
        .iter()
        .filter_map(|path| std::fs::metadata(root.join(path)).ok())
        .map(|meta| meta.len())
        .sum();
    (files.len(), bytes)
}

/// A process's resident memory in KiB (`VmRSS`), 0 when it is gone.
pub(crate) fn rss_kb(pid: u32) -> u64 {
    std::fs::read_to_string(format!("/proc/{pid}/status"))
        .ok()
        .and_then(|status| {
            let line = status.lines().find(|line| line.starts_with("VmRSS:"))?.to_owned();
            line.split_whitespace().nth(1)?.parse().ok()
        })
        .unwrap_or(0)
}

/// How many file descriptors a process holds, 0 when it is gone.
pub(crate) fn fds(pid: u32) -> usize {
    std::fs::read_dir(format!("/proc/{pid}/fd")).map_or(0, Iterator::count)
}

/// How many mounts are at or below `path`.
pub(crate) fn mounts_below(path: &Path) -> usize {
    let prefix = path.to_string_lossy().into_owned();
    std::fs::read_to_string("/proc/mounts")
        .unwrap_or_default()
        .lines()
        .filter(|line| line.split(' ').nth(1).is_some_and(|at| at.starts_with(&prefix)))
        .count()
}

/// The SHA-256 of a file, read in pieces (a file of any size), none when it cannot be read.
pub(crate) fn sha256_of(path: &Path) -> Option<String> {
    use sha2::Digest as _;
    let mut file = std::fs::File::open(path).ok()?;
    let mut hasher = sha2::Sha256::new();
    let mut buffer = vec![0u8; 1024 * 1024];
    loop {
        let read = file.read(&mut buffer).ok()?;
        if read == 0 {
            break;
        }
        hasher.update(buffer.get(..read)?);
    }
    Some(hasher.finalize().iter().map(|byte| format!("{byte:02x}")).collect())
}
