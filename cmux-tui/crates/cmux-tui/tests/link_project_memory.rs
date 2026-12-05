//! Regression tests for streaming projection memory bounds and multi-machine helper lifecycle.
//!
//! Runs without FUSE on both Linux and macOS by speaking the `projection.serve` / `wire::Ask`
//! protocol directly over a local Unix socket.
#![cfg(unix)]

use std::io::{BufRead as _, BufReader, Read as _, Write as _};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use cmux_projection::manifest::Manifest;
use cmux_projection::wire::{self, Part};
use cmux_tui_core::fs_ops::{self, FsService, Roots, stream};
use cmux_tui_core::projection::{LineReader, LineWriter};
use serde_json::{Value, json};

struct MountedConn {
    manifest: Manifest,
    is_head: bool,
    is_extend: bool,
    stream: UnixStream,
}

#[derive(Default)]
struct MockState {
    mounts: Vec<MountedConn>,
    detaches: Vec<String>,
    releases: Vec<String>,
}

struct MockMachine {
    socket: PathBuf,
    state: Arc<(Mutex<MockState>, Condvar)>,
}

impl MockMachine {
    fn start(socket: PathBuf, home: PathBuf, session_id: &'static str, extend: bool) -> Self {
        let listener = UnixListener::bind(&socket).unwrap();
        let state = Arc::new((Mutex::new(MockState::default()), Condvar::new()));
        let shared = Arc::clone(&state);
        let service = Arc::new(FsService::new(Roots::new([home])));
        std::thread::spawn(move || {
            for conn in listener.incoming() {
                let Ok(stream) = conn else { break };
                let shared = Arc::clone(&shared);
                let service = Arc::clone(&service);
                std::thread::spawn(move || {
                    handle_conn(stream, session_id, extend, shared, service);
                });
            }
        });
        Self { socket, state }
    }

    fn wait_for_mounts(&self, want: usize, timeout: Duration) {
        let (lock, cv) = &*self.state;
        let deadline = Instant::now() + timeout;
        let mut guard = lock.lock().unwrap();
        while guard.mounts.len() < want {
            let left = deadline.saturating_duration_since(Instant::now());
            assert!(
                !left.is_zero(),
                "timed out waiting for {want} mounts, got {}",
                guard.mounts.len()
            );
            guard = cv.wait_timeout(guard, left).unwrap().0;
        }
    }

    fn read_entry(&self, mount_idx: usize, path: &str, len: u32) -> Part {
        let (lock, _) = &*self.state;
        let mut guard = lock.lock().unwrap();
        let mount = guard.mounts.get_mut(mount_idx).expect("mount index");
        let entry =
            mount.manifest.resolve(path).unwrap_or_else(|| panic!("missing {path} in manifest"));
        ask_read(&mut mount.stream, entry, 0, len)
    }

    fn read_entry_raw(&self, mount_idx: usize, entry: u32, len: u32) -> Part {
        let (lock, _) = &*self.state;
        let mut guard = lock.lock().unwrap();
        let mount = guard.mounts.get_mut(mount_idx).expect("mount index");
        ask_read(&mut mount.stream, entry, 0, len)
    }

    fn manifest_len(&self, mount_idx: usize) -> usize {
        let (lock, _) = &*self.state;
        let guard = lock.lock().unwrap();
        guard.mounts[mount_idx].manifest.len()
    }

    fn resolve(&self, mount_idx: usize, path: &str) -> Option<u32> {
        let (lock, _) = &*self.state;
        let guard = lock.lock().unwrap();
        guard.mounts[mount_idx].manifest.resolve(path)
    }

    fn kept_reason(&self, mount_idx: usize, path: &str) -> Option<String> {
        let (lock, _) = &*self.state;
        let guard = lock.lock().unwrap();
        let m = &guard.mounts[mount_idx].manifest;
        let idx = m.resolve(path)?;
        m.kept(idx).map(str::to_owned)
    }

    fn mount_flags(&self, mount_idx: usize) -> (bool, bool) {
        let (lock, _) = &*self.state;
        let guard = lock.lock().unwrap();
        let m = &guard.mounts[mount_idx];
        (m.is_head, m.is_extend)
    }

    fn close_all_mounts(&self) {
        let (lock, _) = &*self.state;
        let mut guard = lock.lock().unwrap();
        guard.mounts.clear();
    }
}

fn ask_read(stream: &mut UnixStream, entry: u32, offset: u64, len: u32) -> Part {
    stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    stream.set_write_timeout(Some(Duration::from_secs(10))).unwrap();
    let mut writer = LineWriter::binary(stream.try_clone().unwrap());
    wire::Ask::Read { ask: 1, entry, offset, len }.write(&mut writer).unwrap();
    writer.flush().unwrap();
    let mut reader = LineReader::new(BufReader::new(stream.try_clone().unwrap()));
    let (_, mut parts) = wire::read_answer(&mut reader).unwrap().expect("answer");
    parts.pop().expect("part")
}

fn handle_conn(
    stream: UnixStream,
    session_id: &str,
    extend: bool,
    shared: Arc<(Mutex<MockState>, Condvar)>,
    service: Arc<FsService>,
) {
    let mut reader = BufReader::new(stream.try_clone().unwrap());
    let mut writer = stream;
    loop {
        let mut line = String::new();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => return,
            Ok(_) => {}
        }
        let Ok(req) = serde_json::from_str::<Value>(line.trim()) else {
            return;
        };
        let id = req["id"].clone();
        let cmd = req["cmd"].as_str().unwrap_or_default().to_owned();
        if cmd == cmux_tui_core::projection::SERVE {
            let length = usize::try_from(req["manifest_bytes"].as_u64().unwrap_or(0)).unwrap();
            let mut raw = vec![0u8; length];
            if length > 0 && LineReader::new(&mut reader).read_exact(&mut raw).is_err() {
                return;
            }
            let manifest = Manifest::decode(&raw).expect("valid streamed manifest");
            let is_head = req["head"].as_bool() == Some(true);
            let is_extend = req["extend"].as_bool() == Some(true);
            let reply = json!({
                "id": id,
                "ok": true,
                "data": {"wire": cmux_tui_core::projection::WIRE, "mount_ms": 1, "extend_ms": 1}
            });
            let mut text = reply.to_string();
            text.push('\n');
            if writer.write_all(text.as_bytes()).is_err() || writer.flush().is_err() {
                return;
            }
            let held = writer;
            let (lock, cv) = &*shared;
            let mut guard = lock.lock().unwrap();
            guard.mounts.push(MountedConn { manifest, is_head, is_extend, stream: held });
            cv.notify_all();
            return;
        }
        let reply = match cmd.as_str() {
            "identify" => {
                let mut caps = vec![
                    fs_ops::FS_CAPABILITY,
                    fs_ops::FS_SYMLINK_CAPABILITY,
                    fs_ops::FS_WRITE_DEFLATE_CAPABILITY,
                    fs_ops::FS_WRITE_NOFOLLOW_CAPABILITY,
                    cmux_tui_core::projection::PROJECTION_CAPABILITY,
                ];
                if extend {
                    caps.push(cmux_tui_core::projection::PROJECTION_EXTEND_CAPABILITY);
                }
                json!({"id": id, "ok": true, "data": {"session_id": session_id, "capabilities": caps}})
            }
            "projection.warm" => json!({"id": id, "ok": true, "data": {"warmed": 0}}),
            "projection.detach" => {
                let name = req["name"].as_str().unwrap_or_default().to_owned();
                shared.0.lock().unwrap().detaches.push(name);
                json!({"id": id, "ok": true, "data": {"mark": "m1", "was_mounted": true}})
            }
            "projection.release" => {
                let name = req["name"].as_str().unwrap_or_default().to_owned();
                shared.0.lock().unwrap().releases.push(name);
                json!({"id": id, "ok": true, "data": {"freed_bytes": 0}})
            }
            _ => stream::answer(&id, service.call("local", &cmd, req)),
        };
        let mut text = reply.to_string();
        text.push('\n');
        if writer.write_all(text.as_bytes()).is_err() || writer.flush().is_err() {
            return;
        }
    }
}

fn last_json(text: &str) -> Value {
    text.lines()
        .rev()
        .find_map(|line| serde_json::from_str::<Value>(line).ok())
        .unwrap_or(Value::Null)
}

fn start_chat_copy(
    state: &Path,
    socket: &Path,
    local: &Path,
    work: &Path,
    key: &str,
) -> (String, String) {
    let out = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .env("CMUX_TUI_STATE_DIR", state)
        .env("CMUX_PROJECTED_FOLDERS", "1")
        .env("CMUX_PROJECT_HOT", "0")
        .args(["link", "start-chat", "copy", "--key", key, "--account", "dev", "--machine", "vm"])
        .arg("--socket")
        .arg(socket)
        .arg("--local")
        .arg(local)
        .arg("--work-root")
        .arg(work)
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    let answer = last_json(&stdout);
    assert_eq!(answer["ok"], true, "start-chat failed: {stdout}\n{stderr}");
    assert_eq!(answer["mode"], "projected", "{answer}");
    let remote = answer["folder"].as_str().unwrap().to_owned();
    let name = answer["projected"]["name"].as_str().unwrap().to_owned();
    (remote, name)
}

fn seed_push_project(state: &Path, socket: &Path, local: &Path, remote: &str) -> String {
    let out = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .env("CMUX_TUI_STATE_DIR", state)
        .env("CMUX_PROJECTED_FOLDERS", "1")
        .env("CMUX_PROJECTED_MOVES", "1")
        .env("CMUX_PROJECT_HOT", "0")
        .args(["link", "seed", "push", "--socket"])
        .arg(socket)
        .arg(local)
        .arg(remote)
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    let answer = last_json(&stdout);
    assert_eq!(answer["ok"], true, "seed push failed: {stdout}\n{stderr}");
    assert_eq!(answer["mode"], "projected", "{answer}");
    answer["projected"]["name"].as_str().unwrap().to_owned()
}

fn pid_files(state: &Path) -> Vec<u32> {
    let dir = state.join("link-sync").join("projections");
    let Ok(entries) = std::fs::read_dir(&dir) else {
        return Vec::new();
    };
    entries
        .flatten()
        .filter(|e| e.path().extension().and_then(|s| s.to_str()) == Some("pid"))
        .filter_map(|e| std::fs::read_to_string(e.path()).ok()?.trim().parse::<u32>().ok())
        .collect()
}

fn process_alive(pid: u32) -> bool {
    Command::new("kill")
        .args(["-0", &pid.to_string()])
        .stderr(std::process::Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

fn wait_pid_dead(pid: u32, timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if !process_alive(pid) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(25));
    }
    !process_alive(pid)
}

#[test]
fn two_machines_sharing_remote_path_detach_independently() {
    let root = tempfile::tempdir().unwrap();
    let base = std::fs::canonicalize(root.path()).unwrap();
    let local = base.join("workspace");
    std::fs::create_dir_all(local.join("src")).unwrap();
    std::fs::write(local.join("AGENTS.md"), "# shared\n").unwrap();
    std::fs::write(local.join("src/main.rs"), "fn main() {}\n").unwrap();
    let state = base.join("state");
    let home = base.join("home");
    std::fs::create_dir_all(home.join("work")).unwrap();

    let sock_dir = tempfile::Builder::new().prefix("pm").tempdir_in("/tmp").unwrap();
    let mach_a =
        MockMachine::start(sock_dir.path().join("a.sock"), home.clone(), "machine-a", true);
    let mach_b =
        MockMachine::start(sock_dir.path().join("b.sock"), home.clone(), "machine-b", true);

    let shared_remote = home.join("work/shared-repo").display().to_string();
    let name_a = seed_push_project(&state, &mach_a.socket, &local, &shared_remote);
    mach_a.wait_for_mounts(2, Duration::from_secs(15));
    assert_eq!(mach_a.mount_flags(0), (true, false));
    assert_eq!(mach_a.mount_flags(1), (false, true));
    let pids_after_a = pid_files(&state);
    assert_eq!(pids_after_a.len(), 1, "one helper after machine A start");
    let pid_a = pids_after_a[0];

    // Ensure move_key generates a distinct timestamped name on machine B at the exact same remote path.
    std::thread::sleep(Duration::from_millis(5));
    let name_b = seed_push_project(&state, &mach_b.socket, &local, &shared_remote);
    assert_ne!(name_a, name_b);
    mach_b.wait_for_mounts(2, Duration::from_secs(15));

    let pids_both = pid_files(&state);
    assert_eq!(
        pids_both.len(),
        2,
        "scoped registration must keep distinct PID files for both machines"
    );
    let pid_b = *pids_both.iter().find(|&&p| p != pid_a).expect("distinct helper B pid");
    assert!(process_alive(pid_a) && process_alive(pid_b));
    assert_eq!(mach_a.read_entry(1, "src/main.rs", 64), Part::ok(b"fn main() {}\n".to_vec()));
    assert_eq!(mach_b.read_entry(1, "src/main.rs", 64), Part::ok(b"fn main() {}\n".to_vec()));

    // Detach machine A: stops ONLY helper A, leaving helper B alive and serving reads.
    let detach_a = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .env("CMUX_TUI_STATE_DIR", &state)
        .args(["link", "project", "detach", "--socket"])
        .arg(&mach_a.socket)
        .args(["--at", &shared_remote, "--name", &name_a])
        .arg(&local)
        .output()
        .unwrap();
    let ans_a = last_json(&String::from_utf8_lossy(&detach_a.stdout));
    assert_eq!(ans_a["ok"], true, "{ans_a}");
    assert_eq!(ans_a["detached"], true, "{ans_a}");
    assert_eq!(ans_a["server_stopped"], true, "helper A must stop: {ans_a}");
    assert!(wait_pid_dead(pid_a, Duration::from_secs(5)), "helper A must exit");
    assert!(process_alive(pid_b), "helper B must stay alive when machine A detaches");
    assert_eq!(mach_b.read_entry(1, "src/main.rs", 64), Part::ok(b"fn main() {}\n".to_vec()));

    // Detach machine B without --name: machine-id disambiguation selects machine B's record and stops helper B.
    let detach_b = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .env("CMUX_TUI_STATE_DIR", &state)
        .args(["link", "project", "detach", "--socket"])
        .arg(&mach_b.socket)
        .args(["--at", &shared_remote])
        .arg(&local)
        .output()
        .unwrap();
    let ans_b = last_json(&String::from_utf8_lossy(&detach_b.stdout));
    assert_eq!(ans_b["ok"], true, "{ans_b}");
    assert_eq!(ans_b["server_stopped"], true, "helper B must stop: {ans_b}");
    assert!(wait_pid_dead(pid_b, Duration::from_secs(5)), "helper B must exit");
    mach_a.close_all_mounts();
    mach_b.close_all_mounts();
}

#[test]
fn release_on_one_machine_leaves_other_machine_helper_running() {
    let root = tempfile::tempdir().unwrap();
    let base = std::fs::canonicalize(root.path()).unwrap();
    let local = base.join("workspace");
    std::fs::create_dir_all(&local).unwrap();
    std::fs::write(local.join("note.txt"), "hello\n").unwrap();
    let state = base.join("state");
    let home = base.join("home");
    std::fs::create_dir_all(home.join("work")).unwrap();

    let sock_dir = tempfile::Builder::new().prefix("pr").tempdir_in("/tmp").unwrap();
    let mach_a = MockMachine::start(sock_dir.path().join("a.sock"), home.clone(), "rel-a", false);
    let mach_b = MockMachine::start(sock_dir.path().join("b.sock"), home.clone(), "rel-b", false);

    let remote = home.join("work/shared-release").display().to_string();
    let _name_a = seed_push_project(&state, &mach_a.socket, &local, &remote);
    mach_a.wait_for_mounts(1, Duration::from_secs(15));
    let pid_a = pid_files(&state)[0];

    std::thread::sleep(Duration::from_millis(5));
    let _name_b = seed_push_project(&state, &mach_b.socket, &local, &remote);
    mach_b.wait_for_mounts(1, Duration::from_secs(15));
    let pid_b = *pid_files(&state).iter().find(|&&p| p != pid_a).unwrap();

    let rel_a = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .env("CMUX_TUI_STATE_DIR", &state)
        .args(["link", "project", "release", "--socket"])
        .arg(&mach_a.socket)
        .args(["--at", &remote])
        .arg(&local)
        .output()
        .unwrap();
    let ans = last_json(&String::from_utf8_lossy(&rel_a.stdout));
    assert_eq!(ans["ok"], true, "{ans}");
    assert!(wait_pid_dead(pid_a, Duration::from_secs(5)), "released helper A must stop");
    assert!(process_alive(pid_b), "helper B must not be killed by machine A release");
    assert_eq!(mach_b.read_entry(0, "note.txt", 64), Part::ok(b"hello\n".to_vec()));

    let _ = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .env("CMUX_TUI_STATE_DIR", &state)
        .args(["link", "project", "stop", "--at", &remote])
        .output();
    assert!(wait_pid_dead(pid_b, Duration::from_secs(5)));
    mach_a.close_all_mounts();
    mach_b.close_all_mounts();
}

#[cfg(target_os = "linux")]
fn proc_memory_kb(pid: u32) -> (u64, u64, u64) {
    let text = std::fs::read_to_string(format!("/proc/{pid}/status")).unwrap_or_default();
    let parse = |key: &str| -> u64 {
        text.lines()
            .find_map(|line| line.strip_prefix(key))
            .and_then(|rest| rest.split_whitespace().next())
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(0)
    };
    (parse("VmHWM:"), parse("VmRSS:"), parse("RssAnon:"))
}

#[test]
fn large_folder_projects_whole_in_bounded_ram_and_serves_reads_and_relists() {
    let file_count: usize =
        std::env::var("CMUX_PROJECT_MEM_FILES").ok().and_then(|v| v.parse().ok()).unwrap_or(20_000);
    let dirs = 100usize;

    let root = tempfile::tempdir().unwrap();
    let base = std::fs::canonicalize(root.path()).unwrap();
    let local = base.join("big-workspace");
    std::fs::create_dir_all(&local).unwrap();
    std::fs::write(local.join("AGENTS.md"), "# Large folder test\n").unwrap();
    for d in 0..dirs {
        std::fs::create_dir_all(local.join(format!("pkg-{d:03}/src"))).unwrap();
    }
    for i in 0..file_count {
        let d = i % dirs;
        let path = local.join(format!("pkg-{d:03}/src/file_{i:06}.rs"));
        std::fs::write(path, format!("pub const N: usize = {i};\n")).unwrap();
    }
    // Add a nested git repo with a tracked secret key to verify streaming tracked_kept.
    let nested = local.join("nested-repo");
    std::fs::create_dir_all(&nested).unwrap();
    std::fs::write(nested.join("app.rs"), "fn app() {}\n").unwrap();
    std::fs::write(nested.join("secret.key"), "PRIVATE\n").unwrap();
    assert!(
        Command::new("git").arg("-C").arg(&nested).args(["init", "-q"]).status().unwrap().success()
    );
    assert!(
        Command::new("git")
            .arg("-C")
            .arg(&nested)
            .args(["-c", "user.name=t", "-c", "user.email=t@e.invalid", "add", "-f", "."])
            .status()
            .unwrap()
            .success()
    );
    assert!(
        Command::new("git")
            .arg("-C")
            .arg(&nested)
            .args(["-c", "user.name=t", "-c", "user.email=t@e.invalid", "commit", "-qm", "init"])
            .status()
            .unwrap()
            .success()
    );

    let state = base.join("state");
    let home = base.join("home");
    std::fs::create_dir_all(home.join("work")).unwrap();
    let sock_dir = tempfile::Builder::new().prefix("pmem").tempdir_in("/tmp").unwrap();
    let machine = MockMachine::start(sock_dir.path().join("m.sock"), home.clone(), "mem-vm", true);

    let started = Instant::now();
    let (remote, _name) = start_chat_copy(
        &state,
        &machine.socket,
        &local,
        &home.join("work"),
        "a1100005-0b0a-4908-8706-050403020105",
    );
    // Wait for both head mount (0) and full extended mount (1).
    machine.wait_for_mounts(2, Duration::from_secs(120));
    assert_eq!(machine.mount_flags(0), (true, false));
    assert_eq!(machine.mount_flags(1), (false, true));
    let full_elapsed = started.elapsed();

    // Head stays tiny; full contains ALL files (no arbitrary folder-size cutoff).
    assert!(machine.manifest_len(0) < 1_000, "head must stay small: {}", machine.manifest_len(0));
    assert!(
        machine.manifest_len(1) > file_count,
        "full manifest must contain all {file_count} files, got {}",
        machine.manifest_len(1)
    );

    // Verify reads, restat on edit, rename relist, and kept-home refusal.
    assert_eq!(
        machine.read_entry(1, "AGENTS.md", 128),
        Part::ok(b"# Large folder test\n".to_vec())
    );
    let probe = format!("pkg-{:03}/src/file_{:06}.rs", (file_count - 1) % dirs, file_count - 1);
    assert_eq!(
        machine.read_entry(1, &probe, 128),
        Part::ok(format!("pub const N: usize = {};\n", file_count - 1).into_bytes())
    );
    // Edit via atomic rename and verify relist + RESTATED.
    let probe_path = local.join(&probe);
    let tmp_path = local.join("tmp-swap");
    std::fs::write(&tmp_path, b"updated via rename\n").unwrap();
    std::fs::rename(&tmp_path, &probe_path).unwrap();
    let restated = machine.read_entry(1, &probe, 128);
    let (stat, bytes) = restated.restat().expect("rename must restat and relist");
    assert_eq!((stat.size, bytes), (19, &b"updated via rename\n"[..]));

    // Tracked secret in nested repo is listed as kept-home and refused on read.
    assert!(
        machine.kept_reason(1, "nested-repo/secret.key").is_some(),
        "tracked secret must be marked kept-home"
    );
    let secret_idx = machine.resolve(1, "nested-repo/secret.key").unwrap();
    assert_eq!(machine.read_entry_raw(1, secret_idx, 128), Part::status(wire::REFUSED));

    // Check settled & peak memory on Linux (/proc/<pid>/status).
    let pids = pid_files(&state);
    assert_eq!(pids.len(), 1);
    let helper_pid = pids[0];
    #[cfg(target_os = "linux")]
    {
        // Give allocator a brief beat to settle after extend completes.
        std::thread::sleep(Duration::from_millis(200));
        let (hwm_kb, rss_kb, anon_kb) = proc_memory_kb(helper_pid);
        eprintln!(
            "projection memory ({file_count} files, {} entries, {:?}): VmHWM={:.1} MiB, VmRSS={:.1} MiB, RssAnon={:.1} MiB",
            machine.manifest_len(1),
            full_elapsed,
            hwm_kb as f64 / 1024.0,
            rss_kb as f64 / 1024.0,
            anon_kb as f64 / 1024.0,
        );
        // Bounded RAM even for very large folders (no linear heap growth).
        assert!(
            hwm_kb < 160 * 1024,
            "peak VmHWM {hwm_kb} KiB exceeded 160 MiB bound for {file_count} files"
        );
        assert!(
            anon_kb < 64 * 1024,
            "steady-state RssAnon {anon_kb} KiB exceeded 64 MiB bound for {file_count} files"
        );
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = (full_elapsed, helper_pid);
    }

    // Verify Bring Back base revision was streamed to disk.
    let rev_dir = state.join("link-sync").join("revisions");
    let rev_count = std::fs::read_dir(&rev_dir).unwrap().flatten().count();
    assert!(rev_count >= 1, "Bring Back base revision must be saved");

    let _ = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .env("CMUX_TUI_STATE_DIR", &state)
        .args(["link", "project", "stop", "--at", &remote])
        .output();
    assert!(wait_pid_dead(helper_pid, Duration::from_secs(5)));
    machine.close_all_mounts();
}

#[test]
fn prewarm_populates_cache_and_speeds_up_subsequent_projection_and_invalidates_on_change() {
    let root = tempfile::tempdir().unwrap();
    let base = std::fs::canonicalize(root.path()).unwrap();
    let local = base.join("prewarm-workspace");
    std::fs::create_dir_all(local.join("src")).unwrap();
    std::fs::write(local.join("AGENTS.md"), "# prewarm\n").unwrap();
    std::fs::write(local.join("src/main.rs"), "fn main() {}\n").unwrap();

    let state = base.join("state");
    let home = base.join("home");
    std::fs::create_dir_all(home.join("work")).unwrap();

    // 1. Cold prewarm builds and persists the cache.
    let first = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .env("CMUX_TUI_STATE_DIR", &state)
        .args(["link", "project", "prewarm"])
        .arg(&local)
        .output()
        .unwrap();
    assert!(first.status.success(), "{}", String::from_utf8_lossy(&first.stderr));
    let first_json: Value = serde_json::from_slice(&first.stdout).unwrap();
    assert_eq!(first_json["ok"], true, "{first_json}");
    assert_eq!(first_json["cached"], false, "{first_json}");
    let entries_before = first_json["entries"].as_u64().unwrap();
    assert!(entries_before >= 4, "{first_json}");

    // 2. Second prewarm hits the warm cache immediately.
    let second = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .env("CMUX_TUI_STATE_DIR", &state)
        .args(["link", "project", "prewarm"])
        .arg(&local)
        .output()
        .unwrap();
    assert!(second.status.success(), "{}", String::from_utf8_lossy(&second.stderr));
    let second_json: Value = serde_json::from_slice(&second.stdout).unwrap();
    assert_eq!(second_json["ok"], true, "{second_json}");
    assert_eq!(second_json["cached"], true, "{second_json}");
    assert_eq!(second_json["entries"], entries_before);

    // 3. A Cloud chat start uses the warm cache and serves live reads + Bring Back base.
    let sock_dir = tempfile::Builder::new().prefix("pwrm").tempdir_in("/tmp").unwrap();
    let machine = MockMachine::start(sock_dir.path().join("m.sock"), home.clone(), "pwrm-vm", true);
    let (remote, _name) = start_chat_copy(
        &state,
        &machine.socket,
        &local,
        &home.join("work"),
        "b2200005-0b0a-4908-8706-050403020105",
    );
    machine.wait_for_mounts(2, Duration::from_secs(30));
    assert_eq!(machine.read_entry(1, "src/main.rs", 128), Part::ok(b"fn main() {}\n".to_vec()));

    let proj_dir = state.join("link-sync").join("projections");
    let logs: String = std::fs::read_dir(&proj_dir)
        .unwrap()
        .flatten()
        .filter(|e| e.path().extension().and_then(|s| s.to_str()) == Some("log"))
        .filter_map(|e| std::fs::read_to_string(e.path()).ok())
        .collect();
    assert!(logs.contains("cache hit"), "expected cache hit in helper log, got:\n{logs}");

    let rev_dir = state.join("link-sync").join("revisions");
    assert!(
        std::fs::read_dir(&rev_dir).unwrap().flatten().count() >= 1,
        "cached projection must still commit Bring Back base"
    );

    let _ = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .env("CMUX_TUI_STATE_DIR", &state)
        .args(["link", "project", "stop", "--at", &remote])
        .output();
    machine.close_all_mounts();

    // 4. Adding a root entry invalidates the cache fingerprint cleanly.
    std::fs::write(local.join("NEW.md"), "new\n").unwrap();
    let third = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .env("CMUX_TUI_STATE_DIR", &state)
        .args(["link", "project", "prewarm"])
        .arg(&local)
        .output()
        .unwrap();
    assert!(third.status.success(), "{}", String::from_utf8_lossy(&third.stderr));
    let third_json: Value = serde_json::from_slice(&third.stdout).unwrap();
    assert_eq!(third_json["ok"], true, "{third_json}");
    assert_eq!(third_json["cached"], false, "{third_json}");
    assert!(third_json["entries"].as_u64().unwrap() > entries_before, "{third_json}");
}
