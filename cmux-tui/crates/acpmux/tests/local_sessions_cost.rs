//! What the daemon pays for each LOCAL chat it holds, as a function of their count (fanout agents
//! on a Mac, 2026-11-29). Leo: "we need to improve cmux" / "dont stop at the first pass".
//! `sessions_scale.rs` prices peer rows (Linux only); this prices the chats a Mac's own daemon
//! keeps: each made, answered once by the stand-in harness, hibernated (its harness gone after
//! `ACPMUX_IDLE_CHILD_SECS`), and a few attached as the app keeps open panes.
//!
//! For each N in `ACPMUX_COST_NS` (default `0,25,100,300`), a fresh home and daemon:
//! - `warm`: after the N chats and a settle, the daemon's RSS, threads, open fds, the processes it
//!   started still alive (and their RSS), and its idle CPU and context switches over
//!   `ACPMUX_COST_WINDOWS` windows of `ACPMUX_COST_WINDOW_SECS` (median);
//! - `cold`: the same daemon binary started again over that home (the app's launch with N chats
//!   in the store, none running), the same readings after its settle;
//! - at the largest N, `duress`: `ACPMUX_COST_STREAMING` (default 20) of the chats stream at once
//!   (`delta-chunks: ACPMUX_COST_CHUNKS 256` each, as many times as `ACPMUX_COST_ROUNDS`) while
//!   the app's watch reads; the daemon's CPU per streamed chunk, its peak RSS, and the wall time.
//!
//! Each N prints a `COST-ROW {json}` line, then `COST-SLOPE {json}`: each reading's growth per
//! chat between the smallest and the largest N. `ACPMUX_COST_DAEMON_BIN` runs another daemon
//! binary (a before/after control). Linux reads `/proc`; macOS reads `ps` and `lsof`.
//! `cargo test -p acpmux --release --test local_sessions_cost -- --ignored --nocapture`.
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
#[path = "support/dhat_sites.rs"]
mod dhat_sites;
// The daemon runs tests/fake_agent.py only; the knobs hold no credential.
const HERMETIC: daemon_env::Process = daemon_env::Process::deny().keep(&[
    "ACPMUX_COST_NS",
    "ACPMUX_COST_ATTACHED",
    "ACPMUX_COST_STREAMING",
    "ACPMUX_COST_CHUNKS",
    "ACPMUX_COST_ROUNDS",
    "ACPMUX_COST_WINDOWS",
    "ACPMUX_COST_WINDOW_SECS",
    "ACPMUX_COST_SETTLE_SECS",
    "ACPMUX_COST_DAEMON_BIN",
    "ACPMUX_COST_DHAT_DIR",
<<<<<<< ours
=======
    "ACPMUX_COST_DHAT_TOP",
>>>>>>> theirs
]);

use serde_json::{Value, json};
use std::collections::BTreeSet;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

/// How long an unused harness lives (the daemon's default is 120 s).
const IDLE_CHILD_SECS: &str = "3";

fn env_or<T: std::str::FromStr>(name: &str, default: T) -> T {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
}

struct Rpc {
    reader: BufReader<std::os::unix::net::UnixStream>,
    writer: std::os::unix::net::UnixStream,
    next: u64,
}

impl Rpc {
    fn connect(path: &Path) -> Self {
        let s = std::os::unix::net::UnixStream::connect(path).expect("connect to the daemon");
        s.set_read_timeout(Some(Duration::from_secs(120))).unwrap();
        let mut rpc = Self { reader: BufReader::new(s.try_clone().unwrap()), writer: s, next: 0 };
        rpc.call("initialize", json!({"protocolVersion": 1}));
        rpc
    }

    fn call(&mut self, method: &str, params: Value) -> Value {
        self.next += 1;
        let line = json!({"jsonrpc": "2.0", "id": self.next, "method": method, "params": params});
        self.writer.write_all(format!("{line}\n").as_bytes()).unwrap();
        loop {
            let mut text = String::new();
            assert!(self.reader.read_line(&mut text).unwrap() > 0, "the daemon closed the socket");
            let Ok(v) = serde_json::from_str::<Value>(&text) else { continue };
            if v.get("id") == Some(&json!(self.next)) {
                assert!(v.get("error").is_none(), "{method} failed: {v}");
                return v["result"].clone();
            }
        }
    }

    /// Keeps the connection open and counts the lines and bytes the daemon pushes, as the app's
    /// watch reads them.
    fn drain(self, lines: Arc<AtomicU64>, bytes: Arc<AtomicU64>) -> std::thread::JoinHandle<()> {
        let mut reader = self.reader;
        let writer = self.writer;
        std::thread::spawn(move || {
            let _keep = writer;
            let _ = reader.get_ref().set_read_timeout(None);
            let mut line = String::new();
            while reader.read_line(&mut line).map(|n| n > 0).unwrap_or(false) {
                lines.fetch_add(1, Ordering::Relaxed);
                bytes.fetch_add(line.len() as u64, Ordering::Relaxed);
                line.clear();
            }
        })
    }
}

/// `ps -A` rows: pid, ppid, RSS bytes.
fn table() -> Vec<(u32, u32, u64)> {
    let out = std::process::Command::new("/bin/ps")
        .args(["-A", "-o", "pid=", "-o", "ppid=", "-o", "rss="])
        .output()
        .expect("ps");
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|line| {
            let mut f = line.split_whitespace().map(|x| x.parse::<u64>().ok());
            Some((f.next()?? as u32, f.next()?? as u32, f.next()?? * 1024))
        })
        .collect()
}

/// The daemon's descendants still alive: their count and summed RSS.
fn children(daemon: u32) -> (u64, u64) {
    let rows = table();
    let mut ours = BTreeSet::from([daemon]);
    loop {
        let before = ours.len();
        for (pid, ppid, _) in &rows {
            if ours.contains(ppid) {
                ours.insert(*pid);
            }
        }
        if ours.len() == before {
            break;
        }
    }
    ours.remove(&daemon);
    let rss = rows.iter().filter(|(p, _, _)| ours.contains(p)).map(|(_, _, r)| r).sum();
    (ours.len() as u64, rss)
}

#[derive(Clone, Copy, Default, Debug)]
struct Reading {
    rss: u64,
    threads: u64,
    fds: u64,
    cpu: Duration,
    switches: u64,
}

#[cfg(target_os = "linux")]
fn read(pid: u32) -> Reading {
    let status = std::fs::read_to_string(format!("/proc/{pid}/status")).unwrap_or_default();
    let field = |name: &str| {
        status
            .lines()
            .find(|l| l.starts_with(name))
            .and_then(|l| l.split_whitespace().nth(1))
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(0)
    };
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).unwrap_or_default();
    let rest = stat.rsplit_once(')').map_or("", |(_, r)| r);
    let fields: Vec<&str> = rest.split_whitespace().collect();
    let ticks = |n: usize| fields.get(n - 3).and_then(|f| f.parse::<u64>().ok()).unwrap_or(0);
    // SAFETY: sysconf reads a constant.
    let hz = unsafe { libc::sysconf(libc::_SC_CLK_TCK) }.max(1) as u64;
    let switches = std::fs::read_dir(format!("/proc/{pid}/task"))
        .map(|d| {
            d.filter_map(Result::ok)
                .filter_map(|t| std::fs::read_to_string(t.path().join("status")).ok())
                .flat_map(|s| {
                    s.lines()
                        .filter(|l| l.contains("ctxt_switches:"))
                        .filter_map(|l| l.split_whitespace().nth(1)?.parse::<u64>().ok())
                        .collect::<Vec<_>>()
                })
                .sum()
        })
        .unwrap_or(0);
    Reading {
        rss: field("VmRSS:") * 1024,
        threads: field("Threads:"),
        fds: std::fs::read_dir(format!("/proc/{pid}/fd")).map_or(0, |d| d.count() as u64),
        cpu: Duration::from_millis((ticks(14) + ticks(15)) * 1000 / hz),
        switches,
    }
}

#[cfg(target_os = "macos")]
fn read(pid: u32) -> Reading {
    let ps = |args: &[&str]| {
        let out = std::process::Command::new("/bin/ps").args(args).output().expect("ps");
        String::from_utf8_lossy(&out.stdout).into_owned()
    };
    let row = ps(&["-o", "rss=", "-o", "time=", "-p", &pid.to_string()]);
    let mut f = row.split_whitespace();
    let rss = f.next().and_then(|v| v.parse::<u64>().ok()).unwrap_or(0) * 1024;
    // `time` is [[HH:]MM:]SS.ss.
    let cpu = f.next().map_or(0.0, |t| {
        t.split(':').fold(0.0, |acc, p| acc * 60.0 + p.parse::<f64>().unwrap_or(0.0))
    });
    let threads = ps(&["-M", "-p", &pid.to_string()]).lines().count().saturating_sub(1) as u64;
    let lsof = std::process::Command::new("/usr/sbin/lsof")
        .args(["-n", "-P", "-p", &pid.to_string(), "-F", "f"])
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).lines().filter(|l| l.starts_with('f')).count())
        .unwrap_or(0);
    // `ps` has no context switch count; leave it 0 (daemon_idle_chats.rs reads them on macOS).
    Reading { rss, threads, fds: lsof as u64, cpu: Duration::from_secs_f64(cpu), switches: 0 }
}

struct Daemon {
    child: Child,
    socket: PathBuf,
}

impl Drop for Daemon {
    fn drop(&mut self) {
<<<<<<< ours
=======
        // SIGTERM first: a `dhat-heap` daemon writes its profile on the way out (SIGKILL loses it).
        if std::env::var_os("ACPMUX_COST_DHAT_DIR").is_some()
            && matches!(self.child.try_wait(), Ok(None))
        {
            use wait_timeout::ChildExt as _;
            // SAFETY: the pid is this test's own child, not yet reaped.
            unsafe { libc::kill(self.child.id() as i32, libc::SIGTERM) };
            let _ = self.child.wait_timeout(Duration::from_secs(60));
        }
>>>>>>> theirs
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_file(&self.socket);
    }
}

impl Daemon {
    fn start(scratch: &Path, home: &Path, tag: &str) -> Self {
        // AF_UNIX paths are short (108 bytes on Linux): keep the socket out of the scratch tree.
        let socket = PathBuf::from(format!("/tmp/amx-cost-{}-{tag}.sock", std::process::id()));
        let _ = std::fs::remove_file(&socket);
        let mut command = match std::env::var_os("ACPMUX_COST_DAEMON_BIN") {
            Some(bin) => {
                daemon_env::command_at(Path::new(&bin), scratch, daemon_env::Agents::StandIn, &[])
            }
            None => daemon_env::command(scratch, daemon_env::Agents::StandIn, &[]),
        };
        let mut child = command
            .args(["daemon", "run", "--ready-fd", "1", "--log", "warn"])
            .env("ACPMUX_HOME", home)
            .env("ACPMUX_SOCKET", &socket)
            .env("ACPMUX_IDLE_CHILD_SECS", IDLE_CHILD_SECS)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            // A `dhat-heap` build writes its heap profile here when it stops (`heap_profile.rs`).
            .envs(std::env::var_os("ACPMUX_COST_DHAT_DIR").map(|dir| {
                ("ACPMUX_DHAT_OUT", PathBuf::from(dir).join(format!("dhat-{tag}.json")))
            }))
            .spawn()
            .unwrap();
        let stdout = child.stdout.take().unwrap();
        let ready = BufReader::new(stdout)
            .lines()
            .map_while(Result::ok)
            .any(|line| serde_json::from_str::<Value>(&line).is_ok_and(|v| v["ready"] == true));
        if !ready {
            let _ = child.kill();
            panic!("the daemon exited without a readiness line: {:?}", child.wait());
        }
        Self { child, socket }
    }

    fn pid(&self) -> u32 {
        self.child.id()
    }
}

/// The daemon's open fds by kind: `socket`, `pipe`, an anon inode's name, else a file's path
/// with ids folded to `*` (a run of 8+ hex digits or dashes), so a per-chat file counts as one
/// kind. Linux only (`/proc`); elsewhere empty.
fn fd_kinds(pid: u32) -> Value {
    let mut kinds = std::collections::BTreeMap::<String, u64>::new();
    let Ok(dir) = std::fs::read_dir(format!("/proc/{pid}/fd")) else { return json!({}) };
    for entry in dir.flatten() {
        let Ok(target) = std::fs::read_link(entry.path()) else { continue };
        let target = target.to_string_lossy();
        let kind = if let Some((kind, _)) = target.split_once(":[") {
            kind.to_owned()
        } else if let Some(name) = target.strip_prefix("anon_inode:") {
            name.to_owned()
        } else {
            fold_ids(&target)
        };
        *kinds.entry(kind).or_default() += 1;
    }
    json!(kinds)
}

/// `path` with each run of 8 or more hex digits and dashes made `*`, and the scratch dir's own
/// prefix (up to the last `scratch-` style tmp component) left as it is.
fn fold_ids(path: &str) -> String {
    let mut out = String::new();
    let mut run = String::new();
    for c in path.chars().chain(std::iter::once('/')) {
        if c.is_ascii_hexdigit() || c == '-' {
            run.push(c);
            continue;
        }
        if run.len() >= 8 {
            out.push('*');
        } else {
            out.push_str(&run);
        }
        run.clear();
        out.push(c);
    }
    out.pop();
    out
}

/// The readings of a settled daemon: RSS, threads, fds, children, and the median idle window.
fn settled(daemon: &Daemon) -> Value {
    let windows: u32 = env_or("ACPMUX_COST_WINDOWS", 3);
    let window = Duration::from_secs(env_or("ACPMUX_COST_WINDOW_SECS", 10));
    let pid = daemon.pid();
    let mut marks = vec![read(pid)];
    for _ in 0..windows {
        std::thread::sleep(window);
        marks.push(read(pid));
    }
    let mut cpu: Vec<Duration> =
        marks.windows(2).map(|w| w[1].cpu.saturating_sub(w[0].cpu)).collect();
    let mut switches: Vec<u64> =
        marks.windows(2).map(|w| w[1].switches.saturating_sub(w[0].switches)).collect();
    cpu.sort_unstable();
    switches.sort_unstable();
    let last = marks.last().copied().unwrap_or_default();
    let (procs, procs_rss) = children(pid);
    json!({
        "rssMiB": last.rss as f64 / 1048576.0,
        "threads": last.threads,
        "fds": last.fds,
        "fdKinds": fd_kinds(pid),
        "children": procs,
        "childrenRssMiB": procs_rss as f64 / 1048576.0,
        "idleCpuPct": cpu[cpu.len() / 2].as_secs_f64() * 100.0 / window.as_secs_f64(),
        "idleSwitchesPerSec": switches[switches.len() / 2] as f64 / window.as_secs_f64(),
    })
}

const ATTACH_KINDS: &[&str] = &[
    "transcript",
    "available_commands_update",
    "usage_update",
    "config_option_update",
    "bookmarks",
    "queue_order",
    "queue_updated",
    "prompt_refused",
];

/// A home with N chats, each answered once; the first `attached` kept attached by their own
/// connection. Returns the daemon, the chats' ids and the held streams.
struct Home {
    scratch: daemon_env::Scratch,
    home: PathBuf,
    work: PathBuf,
}

impl Home {
    fn new(n: usize) -> Self {
        let scratch = daemon_env::Scratch::new(&format!("amx-cost-{n}"));
        let home = scratch.path().join("acpmux");
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::create_dir_all(&home).unwrap();
            std::fs::set_permissions(&home, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let work = scratch.path().join("work");
        std::fs::create_dir_all(&work).unwrap();
        let config = json!({
            "harnesses": {"fake": {
                "argv": ["python3", concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py")]
            }},
            "defaultHarness": "fake", "permissionPolicy": "approve-all"
        });
        std::fs::write(home.join("config.json"), config.to_string()).unwrap();
        Self { scratch, home, work }
    }
}

type Streams = Vec<std::thread::JoinHandle<()>>;

fn watch(daemon: &Daemon, lines: &Arc<AtomicU64>, bytes: &Arc<AtomicU64>) -> Streams {
    let mut app = Rpc::connect(&daemon.socket);
    app.call("_acpmux/watch", json!({"enabled": true}));
    app.call("_acpmux/chats_watch", json!({"enabled": true}));
    vec![app.drain(lines.clone(), bytes.clone())]
}

fn make_chats(daemon: &Daemon, home: &Home, n: usize, attached: usize) -> (Vec<String>, Streams) {
    let mut ids = Vec::with_capacity(n);
    let mut streams = Vec::new();
    let (lines, bytes) = (Arc::new(AtomicU64::new(0)), Arc::new(AtomicU64::new(0)));
    for i in 0..n {
        let mut rpc = Rpc::connect(&daemon.socket);
        let made = rpc.call("session/new", json!({"cwd": home.work, "mcpServers": []}));
        let id = made["sessionId"].as_str().expect("session/new gave no sessionId").to_owned();
        let ended = rpc.call(
            "session/prompt",
            json!({"sessionId": id, "prompt": [{"type": "text", "text": format!("chat {i}")}]}),
        );
        assert!(ended.get("stopReason").is_some(), "the turn did not end: {ended}");
        if i < attached {
            rpc.call(
                "_acpmux/attach",
                json!({"sessionId": id, "limit": 400, "maxBytes": 128 * 1024,
                       "kinds": ATTACH_KINDS, "eventStream": true, "visible": i == 0}),
            );
            streams.push(rpc.drain(lines.clone(), bytes.clone()));
        }
        ids.push(id);
    }
    (ids, streams)
}

/// K chats stream at once while the app watches: the daemon's CPU per chunk, peak RSS, wall.
fn duress(daemon: &Daemon, ids: &[String], k: usize) -> Value {
    let chunks: usize = env_or("ACPMUX_COST_CHUNKS", 400);
    let rounds: usize = env_or("ACPMUX_COST_ROUNDS", 3);
    let (lines, bytes) = (Arc::new(AtomicU64::new(0)), Arc::new(AtomicU64::new(0)));
    let _app = watch(daemon, &lines, &bytes);
    let pid = daemon.pid();
    let before = read(pid);
    let began = Instant::now();
    let peak = Arc::new(AtomicU64::new(before.rss));
    let done = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let sampler = {
        let (peak, done) = (peak.clone(), done.clone());
        std::thread::spawn(move || {
            while !done.load(Ordering::Relaxed) {
                peak.fetch_max(read(pid).rss, Ordering::Relaxed);
                std::thread::sleep(Duration::from_millis(250));
            }
        })
    };
    let socket = daemon.socket.clone();
    let workers: Vec<_> = ids
        .iter()
        .take(k)
        .cloned()
        .map(|id| {
            let socket = socket.clone();
            std::thread::spawn(move || {
                let mut rpc = Rpc::connect(&socket);
                rpc.call(
                    "_acpmux/attach",
                    json!({"sessionId": id, "limit": 400, "maxBytes": 128 * 1024,
                           "kinds": ATTACH_KINDS, "eventStream": true, "visible": false}),
                );
                for _ in 0..rounds {
                    let text = format!("delta-chunks: {chunks} 256");
                    let ended = rpc.call(
                        "session/prompt",
                        json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]}),
                    );
                    assert!(ended.get("stopReason").is_some(), "a streaming turn did not end");
                }
            })
        })
        .collect();
    for w in workers {
        w.join().unwrap();
    }
    let wall = began.elapsed();
    done.store(true, Ordering::Relaxed);
    sampler.join().unwrap();
    let after = read(pid);
    let streamed = (k * rounds * chunks) as f64;
    let cpu = after.cpu.saturating_sub(before.cpu).as_secs_f64();
    json!({
        "streaming": k,
        "chunks": streamed,
        "wallMs": wall.as_millis() as u64,
        "cpuMs": cpu * 1000.0,
        "cpuPct": cpu * 100.0 / wall.as_secs_f64().max(1e-9),
        "cpuUsPerChunk": cpu * 1e6 / streamed.max(1.0),
        "peakRssMiB": peak.load(Ordering::Relaxed) as f64 / 1048576.0,
        "watchLines": lines.load(Ordering::Relaxed),
        "watchBytes": bytes.load(Ordering::Relaxed),
    })
}

<<<<<<< ours
=======
/// With `ACPMUX_COST_DHAT_DIR` (a `dhat-heap` daemon), the heap of the daemon `tag` by
/// acpmux allocation site: `COST-DHAT {"tag", "heap"}` (gb held at its peak, eb at its exit).
fn heap_sites(tag: &str) {
    let Some(dir) = std::env::var_os("ACPMUX_COST_DHAT_DIR") else { return };
    let top = env_or("ACPMUX_COST_DHAT_TOP", 40);
    let heap = dhat_sites::attribute(&PathBuf::from(dir).join(format!("dhat-{tag}.json")), top);
    println!("COST-DHAT {}", json!({"tag": tag, "heap": heap}));
}

>>>>>>> theirs
#[test]
#[ignore = "manual: minutes of chats made per N; run on a fleet Mac or Linux CI"]
fn daemon_cost_per_local_chat() {
    let ns: Vec<usize> = std::env::var("ACPMUX_COST_NS")
        .unwrap_or_else(|_| "0,25,100,300".into())
        .split(',')
        .filter_map(|n| n.trim().parse().ok())
        .collect();
    let attached: usize = env_or("ACPMUX_COST_ATTACHED", 10);
    let streaming: usize = env_or("ACPMUX_COST_STREAMING", 20);
    let settle = Duration::from_secs(env_or("ACPMUX_COST_SETTLE_SECS", 15));
    let largest = ns.iter().copied().max().unwrap_or(0);
    let mut rows = Vec::new();
    for &n in &ns {
        let home = Home::new(n);
        let made = Instant::now();
        let (warm, cold, under) = {
            let daemon = Daemon::start(home.scratch.path(), &home.home, &format!("{n}w"));
            let (lines, bytes) = (Arc::new(AtomicU64::new(0)), Arc::new(AtomicU64::new(0)));
            let _app = watch(&daemon, &lines, &bytes);
            let (ids, _streams) = make_chats(&daemon, &home, n, attached.min(n));
            let make_ms = made.elapsed().as_millis() as u64;
            std::thread::sleep(settle);
            let mut warm = settled(&daemon);
            warm["makeMs"] = json!(make_ms);
            warm["watchBytes"] = json!(bytes.load(Ordering::Relaxed));
            drop(daemon);
<<<<<<< ours
=======
            heap_sites(&format!("{n}w"));
>>>>>>> theirs
            let daemon = Daemon::start(home.scratch.path(), &home.home, &format!("{n}c"));
            let started = Instant::now();
            let (lines, bytes) = (Arc::new(AtomicU64::new(0)), Arc::new(AtomicU64::new(0)));
            let mut app = Rpc::connect(&daemon.socket);
            let listed = app.call("_acpmux/watch", json!({"enabled": true}));
            let list_ms = started.elapsed().as_millis() as u64;
            let list_bytes = listed.to_string().len();
            let _app = vec![app.drain(lines.clone(), bytes.clone())];
            std::thread::sleep(settle);
            let mut cold = settled(&daemon);
            cold["firstListMs"] = json!(list_ms);
            cold["firstListBytes"] = json!(list_bytes);
            let under = (n == largest && n > 0).then(|| duress(&daemon, &ids, streaming.min(n)));
            (warm, cold, under)
        };
<<<<<<< ours
=======
        heap_sites(&format!("{n}c"));
>>>>>>> theirs
        let row = json!({"n": n, "attached": attached.min(n), "warm": warm, "cold": cold, "duress": under});
        println!("COST-ROW {row}");
        rows.push(row);
    }
    if let (Some(lo), Some(hi)) = (rows.first(), rows.last()) {
        let dn = (hi["n"].as_u64().unwrap_or(0) - lo["n"].as_u64().unwrap_or(0)).max(1) as f64;
        let mut slope = serde_json::Map::new();
        for phase in ["warm", "cold"] {
            for key in [
                "rssMiB",
                "threads",
                "fds",
                "children",
                "childrenRssMiB",
                "idleCpuPct",
                "idleSwitchesPerSec",
            ] {
                let (a, b) = (
                    lo[phase][key].as_f64().unwrap_or(0.0),
                    hi[phase][key].as_f64().unwrap_or(0.0),
                );
                slope.insert(format!("{phase}.{key}PerChat"), json!((b - a) / dn));
            }
        }
        slope.insert("from".into(), lo["n"].clone());
        slope.insert("to".into(), hi["n"].clone());
        println!("COST-SLOPE {}", Value::Object(slope));
    }
}
