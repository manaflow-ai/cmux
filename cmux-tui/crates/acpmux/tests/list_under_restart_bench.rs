//! The session list while every working chat restarts (2026-12-06): on a Mac with 1,484 chats,
//! about 200 of them working, a rig cancelled, stopped and prompted each working chat again
//! through the CLI. While it did, `acpmux --json session list` printed nothing twice and a
//! second CLI read ran out its 15 s. A list is a read of what the daemon already holds: its time
//! must not follow the starts and stops beside it.
//!
//! A real daemon (`daemon run`) with a stand-in harness (`fake_agent.py`), [`CHATS`] chats each in
//! a long turn (`work-for:`), and [`IDLE`] saved chats that hold no agent (`god_fixture.rs`). Then the restart
//! as the rig ran it, [`WORKERS`] at a time, each through the CLI: `session cancel`,
//! `session stop`, `send --no-wait --no-steer`. Beside it one reader lists again and again, as
//! the CLI (`--json session list`, the whole list with usage) and as one request on a socket it
//! already holds (`_acpmux/sessions` with a `limit`). The quiet times, the times during the
//! restart and the reads that failed are printed.
//!
//! Before the chats start, the daemon is started twice over the idle chats alone, each time with
//! the list as its first read ([`first_list`]): that list is the first reader of every chat's
//! inbox. On the same Mac, 56 s after an app relaunch, the daemon's runtime ran no task for 16 s
//! with 516 threads saving inbox points at once (its stall capture, 2026-12-07T07:33:44Z).
//!
//! `cargo test -p acpmux --release --test list_under_restart_bench -- --ignored --nocapture`
//! (`LIST_BENCH_CHATS`, `LIST_BENCH_IDLE`, `LIST_BENCH_WORKERS` override the sizes;
//! `LIST_BENCH_SPARE=1` lets the daemon keep its warm spare harness, which the hermetic
//! environment turns off; `LIST_BENCH_ASSERT_MS=N` fails when a read during the restart took
//! longer than N ms or failed; `LIST_BENCH_MARK=FILE` writes the daemon's pid to FILE as the restart
//! begins, for a profile of the restart alone).
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// The daemon this test starts runs tests/fake_agent.py only.
// The knobs below are the bench's own, not the host's: kept through the hermetic re-start.
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in().keep(&[
    "LIST_BENCH_CHATS",
    "LIST_BENCH_IDLE",
    "LIST_BENCH_WORKERS",
    "LIST_BENCH_SPARE",
    "LIST_BENCH_ASSERT_MS",
    "LIST_BENCH_MARK",
]);

use acpmux::god_fixture::{self, Shape};
use serde_json::{Value, json};
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Stdio};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Chats in a turn when the restart begins.
const CHATS: usize = 200;
/// Saved chats beside them that hold no agent: rows of the list only.
const IDLE: usize = 1300;
/// CLI commands in flight during the restart.
const WORKERS: usize = 16;

fn knob(name: &str, default: usize) -> usize {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
}

struct Rpc {
    reader: BufReader<UnixStream>,
    writer: UnixStream,
    next: u64,
}

impl Rpc {
    fn connect(path: &Path) -> Self {
        let s = UnixStream::connect(path).expect("connect to the daemon socket");
        s.set_read_timeout(Some(Duration::from_secs(300))).unwrap();
        let mut rpc = Self { reader: BufReader::new(s.try_clone().unwrap()), writer: s, next: 0 };
        rpc.call("initialize", json!({"protocolVersion": 1})).expect("initialize");
        rpc
    }

    /// The result, or the error (the reply's, or "closed" when the daemon closed the socket or
    /// the read ran out its 300 s).
    fn call(&mut self, method: &str, params: Value) -> Result<Value, String> {
        self.next += 1;
        let id = self.next;
        let line = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        self.writer.write_all(format!("{line}\n").as_bytes()).map_err(|e| e.to_string())?;
        loop {
            let mut text = String::new();
            match self.reader.read_line(&mut text) {
                Ok(0) => return Err("closed".into()),
                Err(e) => return Err(format!("closed: {e}")),
                Ok(_) => {}
            }
            let Ok(v) = serde_json::from_str::<Value>(&text) else { continue };
            if v.get("id") == Some(&json!(id)) && v.get("method").is_none() {
                return match v.get("error") {
                    Some(error) => Err(error.to_string()),
                    None => Ok(v["result"].clone()),
                };
            }
        }
    }
}

struct Daemon(Child);

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn start(scratch: &Path, home: &Path) -> (Daemon, PathBuf) {
    let socket = scratch.join("s.sock");
    let mut child = daemon_env::command(scratch, daemon_env::Agents::StandIn, &[])
        .args(["daemon", "run", "--ready-fd", "1", "--log", "warn"])
        .env("ACPMUX_HOME", home)
        .env("ACPMUX_SOCKET", &socket)
        .env("ACPMUX_SPARE_HARNESS", if knob("LIST_BENCH_SPARE", 0) == 1 { "1" } else { "0" })
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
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
    (Daemon(child), socket)
}

/// One CLI command against the bench's daemon: whether it exited 0, and its stdout.
fn cli(scratch: &Path, home: &Path, socket: &Path, args: &[&str]) -> (bool, Vec<u8>) {
    let (ok, out, _) = cli_said(scratch, home, socket, args);
    (ok, out)
}

/// [`cli`], with what the command wrote to stderr.
fn cli_said(scratch: &Path, home: &Path, socket: &Path, args: &[&str]) -> (bool, Vec<u8>, String) {
    let out = daemon_env::command(scratch, daemon_env::Agents::StandIn, &[])
        .args(args)
        .env("ACPMUX_HOME", home)
        .env("ACPMUX_SOCKET", socket)
        .stdin(Stdio::null())
        .output()
        .expect("run the acpmux CLI");
    (out.status.success(), out.stdout, String::from_utf8_lossy(&out.stderr).into_owned())
}

/// `work` on each of `items`, `workers` at a time.
fn each<T: Sync>(items: &[T], workers: usize, work: impl Fn(&T) + Sync) {
    let next = AtomicUsize::new(0);
    std::thread::scope(|scope| {
        for _ in 0..workers.max(1) {
            scope.spawn(|| {
                while let Some(item) = items.get(next.fetch_add(1, Ordering::SeqCst)) {
                    work(item);
                }
            });
        }
    });
}

#[derive(Default)]
struct Reads {
    /// `--json session list` as the CLI: (time, rows; None when it failed or printed nothing).
    cli: Vec<(Duration, Option<usize>)>,
    /// `_acpmux/sessions {limit: 50}` on a held socket: (time, whether it answered).
    page: Vec<(Duration, bool)>,
    /// What the first CLI list that failed said (its stderr, or its stdout when that held no
    /// list).
    said: Option<String>,
}

/// One CLI list and one page read, timed.
fn read_once(scratch: &Path, home: &Path, socket: &Path, rpc: &mut Rpc, into: &mut Reads) {
    let from = Instant::now();
    let (ok, out, err) = cli_said(scratch, home, socket, &["--json", "session", "list"]);
    let rows = serde_json::from_slice::<Value>(&out)
        .ok()
        .filter(|_| ok)
        .and_then(|v| v.get("sessions").and_then(Value::as_array).map(Vec::len));
    into.cli.push((from.elapsed(), rows));
    if rows.is_none() && into.said.is_none() {
        let out: String = String::from_utf8_lossy(&out).chars().take(300).collect();
        into.said = Some(format!("exit ok {ok}; stderr: {}; stdout: {out}", err.trim()));
    }
    let from = Instant::now();
    let page = rpc.call("_acpmux/sessions", json!({"limit": 50}));
    into.page.push((from.elapsed(), page.is_ok()));
}

/// How long the status reads go on after the first list answered: the work that list started
/// (each chat's inbox point saved) runs on past its reply.
const AFTER_FIRST_LIST: Duration = Duration::from_secs(8);

/// A start's first list (`--json session list`, the first reader of every chat's inbox), and
/// beside it `_acpmux/status` again and again on a held socket, until [`AFTER_FIRST_LIST`] past
/// the list's answer: the longest status read is how long the daemon answered nothing.
fn first_list(which: &str, scratch: &Path, home: &Path, socket: &Path, rows: usize) {
    let mut rpc = Rpc::connect(socket);
    let done = AtomicBool::new(false);
    let mut status = Vec::new();
    let (mut listed, mut took) = (None, Duration::ZERO);
    std::thread::scope(|scope| {
        let reader = scope.spawn(|| {
            let mut end = None;
            loop {
                let from = Instant::now();
                let ok = rpc.call("_acpmux/status", json!({})).is_ok();
                status.push((from.elapsed(), ok));
                if end.is_none() && done.load(Ordering::SeqCst) {
                    end = Some(Instant::now() + AFTER_FIRST_LIST);
                }
                if end.is_some_and(|end| Instant::now() >= end) {
                    break;
                }
            }
        });
        let from = Instant::now();
        let (ok, out) = cli(scratch, home, socket, &["--json", "session", "list"]);
        took = from.elapsed();
        listed = serde_json::from_slice::<Value>(&out)
            .ok()
            .filter(|_| ok)
            .and_then(|v| v.get("sessions").and_then(Value::as_array).map(Vec::len));
        done.store(true, Ordering::SeqCst);
        reader.join().unwrap();
    });
    let times: Vec<Duration> = status.iter().map(|(t, _)| *t).collect();
    let failed = status.iter().filter(|(_, ok)| !ok).count();
    println!(
        "  {which}: first CLI --json session list {:.0} ms, {} of {rows} rows | _acpmux/status \
         beside it and {} s after: {} | failed {failed}",
        ms(took),
        listed.map_or("none".to_owned(), |n| n.to_string()),
        AFTER_FIRST_LIST.as_secs(),
        summary(&times)
    );
}

fn ms(d: Duration) -> f64 {
    d.as_secs_f64() * 1000.0
}

fn summary(times: &[Duration]) -> String {
    let mut sorted = times.to_vec();
    sorted.sort_unstable();
    let at = |p: f64| sorted.get(((sorted.len() as f64 - 1.0) * p).round() as usize).copied();
    match (at(0.5), sorted.last()) {
        (Some(p50), Some(max)) => {
            format!("n {} p50 {:.0} ms max {:.0} ms", sorted.len(), ms(p50), ms(*max))
        }
        _ => "n 0".into(),
    }
}

#[test]
#[ignore = "bench: run by hand with --ignored --nocapture"]
fn a_list_answers_while_every_working_chat_restarts() {
    let (chats, idle) = (knob("LIST_BENCH_CHATS", CHATS), knob("LIST_BENCH_IDLE", IDLE));
    let workers = knob("LIST_BENCH_WORKERS", WORKERS);
    // Removed when the bench ends, passing or not (`ACPMUX_KEEP_SCRATCH=1` keeps it).
    let scratch = daemon_env::Scratch::new("amx-listrestart");
    let home = scratch.join("acpmux");
    fs::create_dir_all(&home).unwrap();
    let work = scratch.join("work");
    fs::create_dir_all(&work).unwrap();
    // The list's other rows: saved chats that hold no agent, written as a home's own are
    // (`god_fixture.rs`), each of a few messages.
    let made = Instant::now();
    if idle > 0 {
        let shape = Shape {
            name: "list-restart",
            chats: idle,
            god_messages: 8,
            god_bytes: 16 << 10,
            chat_messages: 8,
            peers: 0,
            ..Shape::small()
        };
        let claude = daemon_env::home(&scratch).join(".claude");
        god_fixture::write_home(&home, &claude, &work, &shape).expect("write the idle chats");
    }
    let config = json!({
        "harnesses": {"fake": {
            "argv": ["python3", concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py")]
        }},
        "defaultHarness": "fake", "permissionPolicy": "approve-all"
    });
    fs::write(home.join("config.json"), config.to_string()).unwrap();
    println!(
        "list_under_restart_bench: {} CPUs, {chats} working chats, {idle} idle, {workers} CLI \
         commands at a time, spare {}; home written in {:.1} s",
        std::thread::available_parallelism().map_or(0, |n| n.get()),
        knob("LIST_BENCH_SPARE", 0) == 1,
        made.elapsed().as_secs_f64()
    );
    // Two starts over the idle chats, each with the list as its first read: the first finds no
    // inbox point (`hub/inbox_point.rs`), the second the points the first saved.
    for which in ["first start", "second start"] {
        let (mut daemon, socket) = start(&scratch, &home);
        first_list(which, scratch.path(), &home, &socket, idle);
        // A stop the daemon makes itself, so what it had still to write is written.
        cli(scratch.path(), &home, &socket, &["daemon", "stop"]);
        let _ = daemon.0.wait();
    }
    let (daemon, socket) = start(&scratch, &home);
    let (scratch, home, socket) = (scratch.path(), home.as_path(), socket.as_path());

    // The working chats, each in a turn that outlasts the bench.
    let names = Mutex::new(Vec::new());
    let numbers: Vec<usize> = (0..chats).collect();
    each(&numbers, workers, |_| {
        let mut rpc = Rpc::connect(socket);
        let new = rpc.call("session/new", json!({"cwd": work, "mcpServers": []}));
        let id = new.expect("session/new")["sessionId"].as_str().unwrap().to_owned();
        let (ok, _) = cli(scratch, home, socket, &["send", "--no-wait", &id, "work-for: 900"]);
        assert!(ok, "the first send to {id} failed");
        names.lock().unwrap().push(id);
    });
    let names = names.into_inner().unwrap();
    let mut rpc = Rpc::connect(socket);
    let mut quiet = Reads::default();
    for _ in 0..6 {
        read_once(scratch, home, socket, &mut rpc, &mut quiet);
    }

    // For a profile of the restart alone: the daemon's pid, written as the restart begins.
    if let Ok(mark) = std::env::var("LIST_BENCH_MARK") {
        fs::write(mark, daemon.0.id().to_string()).expect("write LIST_BENCH_MARK");
    }
    // The restart, with the reader beside it until the last chat was prompted again.
    let done = Arc::new(AtomicBool::new(false));
    let restarted = AtomicUsize::new(0);
    let mut during = Reads::default();
    let from = Instant::now();
    std::thread::scope(|scope| {
        let reader = scope.spawn(|| {
            while !done.load(Ordering::SeqCst) {
                read_once(scratch, home, socket, &mut rpc, &mut during);
            }
        });
        each(&names, workers, |name| {
            cli(scratch, home, socket, &["--json", "session", "cancel", name]);
            cli(scratch, home, socket, &["--json", "session", "stop", name]);
            let again = ["--json", "send", "--no-wait", "--no-steer", name, "work-for: 900"];
            if cli(scratch, home, socket, &again).0 {
                restarted.fetch_add(1, Ordering::SeqCst);
            }
        });
        done.store(true, Ordering::SeqCst);
        reader.join().unwrap();
    });
    let took = from.elapsed();
    drop(daemon);

    let times = |reads: &[(Duration, Option<usize>)]| -> Vec<Duration> {
        reads.iter().map(|(t, _)| *t).collect()
    };
    let pages =
        |reads: &[(Duration, bool)]| -> Vec<Duration> { reads.iter().map(|(t, _)| *t).collect() };
    let failed_cli = during.cli.iter().filter(|(_, rows)| rows.is_none()).count();
    let failed_page = during.page.iter().filter(|(_, ok)| !ok).count();
    let short =
        during.cli.iter().filter(|(_, rows)| rows.is_some_and(|n| n < chats + idle)).count();
    println!(
        "  restart: {} of {chats} chats prompted again in {:.1} s",
        restarted.load(Ordering::SeqCst),
        took.as_secs_f64()
    );
    println!("  CLI --json session list, quiet:   {}", summary(&times(&quiet.cli)));
    println!(
        "  CLI --json session list, restart: {} | failed or empty {failed_cli} | short {short}",
        summary(&times(&during.cli))
    );
    if let Some(said) = &during.said {
        println!("  the first CLI list that failed said: {said}");
    }
    println!("  _acpmux/sessions limit 50, quiet:   {}", summary(&pages(&quiet.page)));
    println!(
        "  _acpmux/sessions limit 50, restart: {} | failed {failed_page}",
        summary(&pages(&during.page))
    );
    if let Some(bar) =
        std::env::var("LIST_BENCH_ASSERT_MS").ok().and_then(|v| v.parse::<u64>().ok())
    {
        let bar = Duration::from_millis(bar);
        let slow = during.cli.iter().filter(|(t, _)| *t > bar).count()
            + during.page.iter().filter(|(t, _)| *t > bar).count();
        assert!(
            slow == 0 && failed_cli == 0 && failed_page == 0,
            "during the restart {slow} reads took past {bar:?}, {failed_cli} CLI lists and \
             {failed_page} page reads failed"
        );
    }
}
