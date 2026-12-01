//! Agent-service reconnect, timed the way chat pages see it (Leo, 2026-11-29: "this happens a lot on
//! loading chat pages. it happened on restaring to update same bc of the same rendering situation we
//! need to hill climb acpmux agner service reconnection stability and speed and stuff").
//!
//! One harness for the three moments a chat page (re)connects to this app's acpmux, each with `PAGES`
//! chat pages at once over a home of `CHATS` long chats (`TURNS` turns each, four records a turn, and
//! a busy Claude chat's commands and tools: `god_fixture::write_scale_home`), the real binary on its
//! on-disk store:
//!
//! - `cold`: no daemon; the app starts one (`daemon run`) and every page dials from that moment, as
//!   pages restored at launch do before acpmux is up;
//! - `restart`: the daemon keeps running and every page dials at once, as after an app restart (the
//!   daemon outlives the app);
//! - `takeover`: as `update`, by the make-before-break swap the app asks of a daemon whose bundle an
//!   update replaced (`swapReplaced`, acpmux `daemon/exe_swap.rs`): the new build starts
//!   `daemon run --take-over` and the old one hands the home over;
//! - `update`: every page is connected and attached; the app asks the daemon to stop
//!   (`_acpmux/shutdown`, AcpmuxVersionHandoff.swift `handOffShutdown`) and starts the new build's
//!   daemon once the old one exited, as after "restart to update"; the pages see their socket close
//!   and reconnect.
//!
//! Each page follows the pane's own schedule (webviews hostRetry.ts): a refused or failed handshake
//! asks again after a jittered wait starting at `RETRY_FIRST_MS` and doubling to `QUICK_RETRY_MAX_MS`
//! for `QUICK_RETRY_WINDOW_MS`, then to 2 s; a lost connection reconnects after `lostRetryDelay`. A
//! connect is the pane's (direct.ts `open`): `initialize`, then `_acpmux/status`, the list's first
//! page (`_acpmux/watch {limit: 200}`, sessionPages.ts `first`) and the chat's `_acpmux/attach` side
//! by side. A page is usable when its attach answered with the
//! chat's newest page and its model (`configOptions` category `model`): the composer's model pill
//! has its live answer and the history is drawn.
//!
//! Per case it prints `RECONNECT {json}`: usable p50/p95/max in ms from the moment, attempts per
//! page (dials and handshakes), failures (a handshake that failed after the socket connected, a page
//! not usable within `DEADLINE_S`), and the daemon's own ready time. `#[ignore]`: run it with
//!
//! `cargo test -p acpmux --release --features mimalloc-gnu --test reconnect_bench -- --ignored --nocapture`
//!
//! `mimalloc-gnu` gives a gnu build the allocator the musl packages ship (`src/main.rs`). On glibc's
//! malloc the daemon's allocator lock dominated: restart at 60 pages was 346 ms p50 against 106 ms
//! on mimalloc (2026-11-30). That measures the allocator, not the reconnect, so a gnu run without the
//! feature fails, unless `ALLOCATOR=glibc` asks for that A/B on purpose.
//!
//! Knobs: `PAGES` (default 60), `CHATS` (default 60), `TURNS` (default 1000), `ROUNDS` (default 3),
//! `CASES` (default `cold,restart,update`), `DEADLINE_S` (default 60), `DAEMON_LOG` (a file for the
//! daemons' debug logs), `ALLOCATOR=glibc` (run a gnu build on glibc's malloc anyway).
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// Sizes and counts only; no credential.
const HERMETIC: daemon_env::Process = daemon_env::Process::deny().keep(&[
    "PAGES",
    "CHATS",
    "TURNS",
    "ROUNDS",
    "CASES",
    "DEADLINE_S",
    "DAEMON_LOG",
    "BENCH_DIR",
]);

use acpmux::god_fixture;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Stdio};
use std::sync::{Arc, Barrier};
use std::time::{Duration, Instant};

/// hostRetry.ts `RETRY_FIRST_MS`, `QUICK_RETRY_MAX_MS`, `QUICK_RETRY_WINDOW_MS` and the 2 s pace.
const RETRY_FIRST_MS: u64 = 250;
const QUICK_RETRY_MAX_MS: u64 = 500;
const QUICK_RETRY_WINDOW_MS: u64 = 10_000;
const SLOW_RETRY_MAX_MS: u64 = 2_000;

const ATTACH_KINDS: &[&str] = &[
    "transcript",
    "available_commands_update",
    "usage_update",
    "config_option_update",
    "bookmarks",
    "secret_request",
    "secret_decision",
    "queue_order",
    "queue_updated",
    "prompt_refused",
];

fn env_or(name: &str, default: u64) -> u64 {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
}

/// A small deterministic jitter per page (hostRetry.ts `jitteredDelay`: 50-100% of the step).
struct Jitter(u64);

impl Jitter {
    fn delay(&mut self, step: u64) -> Duration {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        let fraction = (self.0 % 1000) as f64 / 1000.0;
        Duration::from_millis((step as f64 * (0.5 + fraction / 2.0)).round() as u64)
    }
}

/// One page's connection: the pane's handshake and its first reads, side by side.
struct Conn {
    reader: BufReader<UnixStream>,
    writer: UnixStream,
    /// When the dial connected, and the ms from then to each answer (initialize, status, list,
    /// attach): where a page's time goes.
    opened: Instant,
    steps: [u64; 4],
}

#[derive(Debug)]
enum Fail {
    /// The socket was not there or refused the dial: acpmux not up yet.
    Refused,
    /// It connected, then the handshake or a first read failed or the socket closed.
    Broken(String),
}

impl Conn {
    fn open(socket: &Path) -> Result<Self, Fail> {
        let s = UnixStream::connect(socket).map_err(|_| Fail::Refused)?;
        s.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
        Ok(Self {
            reader: BufReader::new(s.try_clone().unwrap()),
            writer: s,
            opened: Instant::now(),
            steps: [0; 4],
        })
    }

    fn send(&mut self, id: u64, method: &str, params: Value) -> Result<(), Fail> {
        let line = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        self.writer
            .write_all(format!("{line}\n").as_bytes())
            .map_err(|e| Fail::Broken(format!("write {method}: {e}")))
    }

    /// Reads until every id in `want` answered; returns their results by id.
    fn answers(&mut self, want: &[u64]) -> Result<Vec<(u64, Value)>, Fail> {
        let mut got = Vec::new();
        while got.len() < want.len() {
            let mut text = String::new();
            match self.reader.read_line(&mut text) {
                Ok(0) => return Err(Fail::Broken("closed".into())),
                Ok(_) => {}
                Err(e) => return Err(Fail::Broken(format!("read: {e}"))),
            }
            let Ok(v) = serde_json::from_str::<Value>(&text) else { continue };
            let Some(id) = v.get("id").and_then(Value::as_u64) else { continue };
            if (1..=4).contains(&id) && self.steps[id as usize - 1] == 0 {
                self.steps[id as usize - 1] = self.opened.elapsed().as_millis().max(1) as u64;
            }
            if !want.contains(&id) {
                continue;
            }
            if let Some(error) = v.get("error") {
                return Err(Fail::Broken(format!("id {id}: {error}")));
            }
            got.push((id, v["result"].clone()));
        }
        Ok(got)
    }

    /// The pane's open of `chat`: true when the chat is usable (its newest page and its model).
    fn connect(socket: &Path, chat: &str) -> Result<(Self, Option<Instant>), Fail> {
        let mut c = Self::open(socket)?;
        c.send(
            1,
            "initialize",
            json!({"protocolVersion": 1, "clientInfo": {"name": "cmux-react-agent-pane", "version": "1"},
                   "clientCapabilities": {},
                   "_meta": {"acpmux": {"peerRowBatches": true, "chunkDeltas": true, "sessionChangedDelta": true}}}),
        )?;
        c.answers(&[1])?;
        c.send(2, "_acpmux/status", json!({}))?;
        // sessionPages.ts `first`: the list as keyset pages over `_acpmux/watch`.
        c.send(3, "_acpmux/watch", json!({"enabled": true, "limit": 200}))?;
        c.send(
            4,
            "_acpmux/attach",
            json!({"sessionId": chat, "limit": 400, "maxBytes": 128 * 1024, "kinds": ATTACH_KINDS,
                   "eventStream": true, "visible": true}),
        )?;
        // direct.ts `attachedBeforeList`: the chat opens on its attach; the status and the list settle
        // behind it, so a page is usable at its attach (their times are still read, `steps`).
        let got = c.answers(&[4])?;
        let attach = &got[0].1;
        let drawn = attach["events"].as_array().is_some_and(|e| !e.is_empty());
        let model = attach["session"]["configOptions"].as_array().is_some_and(|options| {
            options.iter().any(|o| o["category"] == "model" && o["currentValue"].is_string())
        });
        let usable_at = (drawn && model).then(Instant::now);
        // The status and the list behind it: not on the way to usable, but their times and failures
        // count (a list that fails leaves the sidebar empty).
        if !(c.steps[1] > 0 && c.steps[2] > 0) {
            let behind: Vec<u64> =
                [2, 3].into_iter().filter(|id| c.steps[*id as usize - 1] == 0).collect();
            c.answers(&behind)?;
        }
        Ok((c, usable_at))
    }
}

/// What one page saw from the moment to usable.
#[derive(Debug, Clone)]
struct Page {
    usable_ms: Option<u64>,
    attempts: u32,
    broken: u32,
    last_error: Option<String>,
    /// The usable connect's ms from its dial to each answer (initialize, status, list, attach).
    steps: [u64; 4],
}

/// One page's dial loop from `t0` until usable or `deadline`, on the pane's schedule. `lost`: the
/// page had a connection that stayed up (its first wait is `lostRetryDelay`'s, the quick one).
fn dial_until_usable(
    socket: &Path,
    chat: &str,
    t0: Instant,
    deadline: Duration,
    seed: u64,
) -> (Page, Option<Conn>) {
    let mut jitter = Jitter(seed | 1);
    let mut page =
        Page { usable_ms: None, attempts: 0, broken: 0, last_error: None, steps: [0; 4] };
    let mut step = RETRY_FIRST_MS;
    loop {
        page.attempts += 1;
        match Conn::connect(socket, chat) {
            Ok((conn, Some(at))) => {
                page.usable_ms = Some((at - t0).as_millis() as u64);
                page.steps = conn.steps;
                return (page, Some(conn));
            }
            Ok((_, None)) => {
                page.broken += 1;
                page.last_error = Some("attach without its page or model".into());
            }
            Err(Fail::Refused) => {}
            Err(Fail::Broken(why)) => {
                page.broken += 1;
                page.last_error = Some(why);
            }
        }
        if t0.elapsed() >= deadline {
            return (page, None);
        }
        let quick = t0.elapsed() < Duration::from_millis(QUICK_RETRY_WINDOW_MS);
        std::thread::sleep(jitter.delay(step));
        step = (step * 2).min(if quick { QUICK_RETRY_MAX_MS } else { SLOW_RETRY_MAX_MS });
    }
}

/// `daemon run` in `home`, on its store; returns once its ready line arrived (not waiting for its
/// logs to load: pages dial from the spawn).
fn spawn_daemon(
    scratch: &Path,
    home: &Path,
    socket: &Path,
) -> (Child, std::sync::mpsc::Receiver<Instant>) {
    spawn_daemon_with(scratch, home, socket, &[])
}

fn spawn_daemon_with(
    scratch: &Path,
    home: &Path,
    socket: &Path,
    extra: &[&str],
) -> (Child, std::sync::mpsc::Receiver<Instant>) {
    // `DAEMON_LOG=path`: every daemon's debug log appended there, to see where a case's time goes.
    let log = std::env::var_os("DAEMON_LOG")
        .map(|path| std::fs::OpenOptions::new().create(true).append(true).open(path).unwrap());
    let mut child = daemon_env::acpmux(scratch)
        .args([
            "daemon",
            "run",
            "--ready-fd",
            "1",
            "--log",
            if log.is_some() { "debug" } else { "warn" },
        ])
        .args(extra)
        .env("ACPMUX_HOME", home)
        .env("ACPMUX_SOCKET", socket)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(match &log {
            Some(file) => Stdio::from(file.try_clone().unwrap()),
            None => Stdio::null(),
        })
        .spawn()
        .unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    let stdout = child.stdout.take().unwrap();
    std::thread::spawn(move || {
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            if serde_json::from_str::<Value>(&line).is_ok_and(|v| v["ready"] == true) {
                let _ = tx.send(Instant::now());
            }
        }
    });
    (child, rx)
}

fn stop(child: &mut Child) {
    // SAFETY: the pid is this test's own child.
    unsafe { libc::kill(child.id() as i32, libc::SIGTERM) };
    let _ = child.wait();
}

fn percentile(sorted: &[u64], p: f64) -> u64 {
    if sorted.is_empty() {
        return 0;
    }
    let rank = ((p / 100.0) * (sorted.len() as f64 - 1.0)).round() as usize;
    sorted[rank.min(sorted.len() - 1)]
}

/// Starts every page at once from `t0` and returns what each saw (and its live connection).
fn pages_from(
    socket: &Path,
    chats: &[String],
    pages: usize,
    t0: Instant,
    deadline: Duration,
    round: u64,
) -> Vec<(Page, Option<Conn>)> {
    let gate = Arc::new(Barrier::new(pages));
    let handles: Vec<_> = (0..pages)
        .map(|n| {
            let socket = socket.to_path_buf();
            let chat = chats[n % chats.len()].clone();
            let gate = gate.clone();
            std::thread::spawn(move || {
                gate.wait();
                dial_until_usable(&socket, &chat, t0, deadline, (round << 32) ^ (n as u64 + 0x9e37))
            })
        })
        .collect();
    handles.into_iter().map(|h| h.join().unwrap()).collect()
}

/// Per step (initialize, status, list, attach), the p50 over the usable pages of ms from the dial.
fn step_p50(seen: &[Page]) -> Value {
    let names = ["initialize", "status", "list", "attach"];
    let mut out = serde_json::Map::new();
    for (i, name) in names.iter().enumerate() {
        let mut ms: Vec<u64> =
            seen.iter().filter(|p| p.usable_ms.is_some()).map(|p| p.steps[i]).collect();
        ms.sort_unstable();
        out.insert((*name).to_owned(), json!(percentile(&ms, 50.0)));
    }
    Value::Object(out)
}

fn summarize(case: &str, round: u64, seen: &[Page], ready_ms: Option<u64>) -> Value {
    let mut usable: Vec<u64> = seen.iter().filter_map(|p| p.usable_ms).collect();
    usable.sort_unstable();
    let never = seen.iter().filter(|p| p.usable_ms.is_none()).count();
    let broken: u32 = seen.iter().map(|p| p.broken).sum();
    let attempts: Vec<u32> = seen.iter().map(|p| p.attempts).collect();
    let errors: Vec<&str> = seen.iter().filter_map(|p| p.last_error.as_deref()).take(3).collect();
    json!({
        "case": case, "round": round, "pages": seen.len(),
        "usable_p50_ms": percentile(&usable, 50.0), "usable_p95_ms": percentile(&usable, 95.0),
        "usable_max_ms": usable.last().copied().unwrap_or(0),
        "attempts_mean": attempts.iter().map(|a| f64::from(*a)).sum::<f64>() / attempts.len().max(1) as f64,
        "attempts_max": attempts.iter().max().copied().unwrap_or(0),
        "broken_handshakes": broken, "never_usable": never, "daemon_ready_ms": ready_ms,
        "sample_errors": errors,
        "step_p50_ms": step_p50(seen),
    })
}

#[test]
#[ignore = "bench: cargo test -p acpmux --release --test reconnect_bench -- --ignored --nocapture"]
fn chat_pages_reconnect_to_the_agent_service() {
    let _ = HERMETIC;
    let shipped = cfg!(any(target_env = "musl", feature = "mimalloc-gnu"));
    assert!(
        shipped || std::env::var("ALLOCATOR").as_deref() == Ok("glibc"),
        "this daemon runs on glibc's malloc, not the allocator the packages ship: run with \
         `--features mimalloc-gnu`, or set ALLOCATOR=glibc for that A/B on purpose"
    );
    let pages = env_or("PAGES", 60) as usize;
    let chats_n = env_or("CHATS", 60) as usize;
    let turns = env_or("TURNS", 1000) as usize;
    let rounds = env_or("ROUNDS", 3);
    let deadline = Duration::from_secs(env_or("DEADLINE_S", 60));
    let cases = std::env::var("CASES").unwrap_or_else(|_| "cold,restart,update".into());
    let cases: Vec<&str> = cases.split(',').map(str::trim).filter(|c| !c.is_empty()).collect();

    // `BENCH_DIR=folder`: the scratch home there instead of /tmp (a host whose /tmp the store's
    // ancestor check refuses, such as a user namespace where host root shows as the overflow uid).
    let dir = match std::env::var_os("BENCH_DIR") {
        Some(root) => tempfile::Builder::new().prefix("rcb").tempdir_in(root).unwrap(),
        None => cmux_unix_socket::short_test_dir("amx-rcb"),
    };
    let scratch = dir.path().to_path_buf();
    let home = scratch.join("h");
    std::fs::create_dir_all(&home).unwrap();
    let socket: PathBuf = scratch.join("s.sock");
    let seeded = Instant::now();
    let chats = god_fixture::write_scale_home(&home, chats_n, turns, 4).unwrap();
    eprintln!("seeded {chats_n} chats of {turns} turns in {:?}", seeded.elapsed());

    let mut all = Vec::new();
    for round in 1..=rounds {
        for case in &cases {
            let summary = match *case {
                "cold" => {
                    let t0 = Instant::now();
                    let (mut child, ready) = spawn_daemon(&scratch, &home, &socket);
                    let seen = pages_from(&socket, &chats, pages, t0, deadline, round);
                    let ready_ms = ready.try_recv().ok().map(|at| (at - t0).as_millis() as u64);
                    let seen: Vec<Page> = seen.into_iter().map(|(p, _)| p).collect();
                    stop(&mut child);
                    summarize(case, round, &seen, ready_ms)
                }
                "restart" => {
                    let (mut child, ready) = spawn_daemon(&scratch, &home, &socket);
                    ready.recv_timeout(Duration::from_secs(120)).expect("daemon ready");
                    // Its logs loaded and the pages of an earlier app run gone: a settled daemon.
                    let warm = pages_from(&socket, &chats, 1, Instant::now(), deadline, round);
                    drop(warm);
                    std::thread::sleep(Duration::from_millis(500));
                    let t0 = Instant::now();
                    let seen = pages_from(&socket, &chats, pages, t0, deadline, round);
                    let seen: Vec<Page> = seen.into_iter().map(|(p, _)| p).collect();
                    stop(&mut child);
                    summarize(case, round, &seen, None)
                }
                "update" | "takeover" => {
                    let (mut old, ready) = spawn_daemon(&scratch, &home, &socket);
                    ready.recv_timeout(Duration::from_secs(120)).expect("daemon ready");
                    let live = pages_from(&socket, &chats, pages, Instant::now(), deadline, round);
                    assert!(
                        live.iter().all(|(_, c)| c.is_some()),
                        "pages did not connect before the update"
                    );
                    // Each page watches its socket; on close it reconnects (a connection that stayed up:
                    // lostRetryDelay's first wait, then the handshake schedule).
                    let t0 = Instant::now();
                    let watchers: Vec<_> = live
                        .into_iter()
                        .enumerate()
                        .map(|(n, (_, conn))| {
                            let socket = socket.clone();
                            let chat = chats[n % chats.len()].clone();
                            let mut conn = conn.unwrap();
                            std::thread::spawn(move || {
                                conn.writer.set_read_timeout(None).ok();
                                conn.reader.get_ref().set_read_timeout(None).ok();
                                let mut sink = String::new();
                                loop {
                                    sink.clear();
                                    match conn.reader.read_line(&mut sink) {
                                        Ok(0) | Err(_) => break,
                                        Ok(_) => {}
                                    }
                                }
                                let mut jitter = Jitter((round << 32) ^ (n as u64 + 0x51ed) | 1);
                                std::thread::sleep(jitter.delay(RETRY_FIRST_MS));
                                dial_until_usable(
                                    &socket,
                                    &chat,
                                    t0,
                                    deadline,
                                    (round << 40) ^ n as u64,
                                )
                                .0
                            })
                        })
                        .collect();
                    let (mut new, ready, exited_ms) = if *case == "update" {
                        // The app's stop-then-start handoff (AcpmuxVersionHandoff `handOffShutdown`):
                        // ask the old daemon to stop, wait for it to exit, start the new.
                        let mut ask = UnixStream::connect(&socket).unwrap();
                        let line = json!({"jsonrpc": "2.0", "id": 1, "method": "_acpmux/shutdown", "params": {"reason": "reconnect_bench update"}});
                        ask.write_all(format!("{line}\n").as_bytes()).unwrap();
                        let _ = old.wait();
                        let exited_ms = t0.elapsed().as_millis() as u64;
                        let (new, ready) = spawn_daemon(&scratch, &home, &socket);
                        (new, ready, exited_ms)
                    } else {
                        // A replaced bundle's make-before-break swap (`swapReplaced`, acpmux
                        // `daemon/exe_swap.rs`): the installed build starts `--take-over` and the old
                        // daemon hands the home over.
                        let (new, ready) =
                            spawn_daemon_with(&scratch, &home, &socket, &["--take-over"]);
                        let _ = old.wait();
                        (new, ready, t0.elapsed().as_millis() as u64)
                    };
                    let seen: Vec<Page> = watchers.into_iter().map(|h| h.join().unwrap()).collect();
                    let ready_ms = ready.try_recv().ok().map(|at| (at - t0).as_millis() as u64);
                    stop(&mut new);
                    let mut s = summarize(case, round, &seen, ready_ms);
                    s["old_exited_ms"] = json!(exited_ms);
                    s
                }
                other => panic!("unknown case {other}"),
            };
            println!("RECONNECT {summary}");
            all.push(summary);
            // The daemons log to the home's `daemon.log`, not stderr: copied out per case.
            if let Some(path) = std::env::var_os("DAEMON_LOG") {
                let logged = std::fs::read(home.join("daemon.log")).unwrap_or_default();
                let mut out =
                    std::fs::OpenOptions::new().create(true).append(true).open(path).unwrap();
                writeln!(out, "== reconnect_bench case {case} round {round}").unwrap();
                out.write_all(&logged).unwrap();
                let _ = std::fs::remove_file(home.join("daemon.log"));
            }
        }
    }
    // Per case over every round: medians of the rounds' p50 and p95.
    let mut table = serde_json::Map::new();
    for case in &cases {
        let mut p50: Vec<u64> = all
            .iter()
            .filter(|s| s["case"] == *case)
            .map(|s| s["usable_p50_ms"].as_u64().unwrap())
            .collect();
        let mut p95: Vec<u64> = all
            .iter()
            .filter(|s| s["case"] == *case)
            .map(|s| s["usable_p95_ms"].as_u64().unwrap())
            .collect();
        let broken: u64 = all
            .iter()
            .filter(|s| s["case"] == *case)
            .map(|s| s["broken_handshakes"].as_u64().unwrap())
            .sum();
        let never: u64 = all
            .iter()
            .filter(|s| s["case"] == *case)
            .map(|s| s["never_usable"].as_u64().unwrap())
            .sum();
        p50.sort_unstable();
        p95.sort_unstable();
        table.insert(
            (*case).to_owned(),
            json!({"p50_ms": percentile(&p50, 50.0), "p95_ms": percentile(&p95, 50.0),
            "broken_handshakes": broken, "never_usable": never}),
        );
    }
    println!(
        "RECONNECT_SUMMARY {}",
        json!({"pages": pages, "chats": chats_n, "turns": turns, "rounds": rounds, "cases": table})
    );
    drop(dir);
}
