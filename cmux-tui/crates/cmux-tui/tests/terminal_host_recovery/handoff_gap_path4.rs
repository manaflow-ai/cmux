//! `handoff-gap-path4` (RFD 0082 path 4, cmuxterm-hq
//! docs/rfd/0082-make-before-break-handoffs.md, "Every restart path today" row 4; hardening
//! plan item 13, "update while live"): how long a client that follows a live terminal's output
//! goes without an answer while the terminal daemon is replaced, and what output it loses or sees
//! twice.
//!
//! Today's replacement is what the app does on a version mismatch: `identify`, a fenced
//! `shutdown-daemon` (pid and generation), wait for the old pid to exit, then start the new owner
//! (`server ensure`), which restores the session and adopts the terminal hosts. Several terminals
//! print numbered lines meanwhile (the load); a reader follows one of them with
//! `terminal.output_read`, resuming from the `next_offset` it last got, every 10 ms, the way a
//! view resumes. On a refused connect, a socket closed before the answer, an error reply or no
//! answer in 2 s it counts a failed request, by kind (`failed_by_kind`), and tries again. Each
//! replacement's gap is the time from the last output read the old owner answered to the first
//! one the new owner answered (told apart by the pid `identify` reports on the same tick).
//! Lost lines are numbers between the first and last line the reader saw that it never saw;
//! duplicated lines are numbers it saw more than once; both are
//! reported in bytes (each line is 10 bytes).
//!
//! Prints one `handoff-gap-path4: p50_ms=.. p95_ms=.. max_ms=.. failed=.. lost_bytes=..
//! dup_bytes=..` line and, under `$ACPMUX_HANDOFF_GAP_OUT`, `handoff-gap-path4.json`, so a run
//! on the base and one on a fix compare from the same harness. It asserts only that every
//! replacement ended with the terminal running again (a baseline, no gap bound yet).
//! `CMUX_TUI_HANDOFF_GAP_N` sets the replacement count (default 10) and
//! `CMUX_TUI_HANDOFF_GAP_TERMINALS` the printing terminals (default 6).

use super::process_support::create_empty_workspace;
use super::*;
use std::collections::HashMap;
use std::sync::Mutex;
use std::sync::atomic::AtomicBool;

const PROBE_EVERY: Duration = Duration::from_millis(10);
/// A read the daemon does not answer in this long counts as failed.
const READ_BOUND: Duration = Duration::from_secs(2);
/// One printed line: `L` + 8 digits + newline.
const LINE_BYTES: u64 = 10;
/// About 200 lines a second per terminal.
const PRINTER: &str =
    "i=0; while [ $i -lt 99999999 ]; do i=$((i+1)); printf 'L%08d\\n' $i; sleep 0.005; done";

fn env_count(name: &str, default: usize) -> usize {
    std::env::var(name).ok().and_then(|value| value.parse().ok()).unwrap_or(default)
}

/// Why one request failed: its kind (what the summary counts) and the detail.
type Failure = (&'static str, String);

const REFUSED: &str = "connect refused";
const CLOSED: &str = "closed before the answer";
const ERROR_REPLY: &str = "error reply";
const TIMED_OUT: &str = "no answer within 2s";

/// One request on its own connection; the failure says which kind: a refused connect, a socket
/// closed before the answer line, or an answer that is not JSON.
fn try_request(socket: &Path, value: &serde_json::Value) -> Result<serde_json::Value, Failure> {
    let stream = transport::connect(socket).map_err(|error| (REFUSED, error.to_string()))?;
    let mut writer = stream.try_clone_box().map_err(|error| (REFUSED, error.to_string()))?;
    let mut reader = BufReader::new(stream);
    writeln!(writer, "{value}").map_err(|error| (CLOSED, format!("write: {error}")))?;
    let mut line = String::new();
    match reader.read_line(&mut line) {
        Ok(0) => return Err((CLOSED, "end of stream".into())),
        Ok(_) => {}
        Err(error) => return Err((CLOSED, format!("read: {error}"))),
    }
    serde_json::from_str(&line).map_err(|error| (CLOSED, format!("partial answer: {error}")))
}

fn identify_pid(socket: &Path) -> Result<u64, Failure> {
    let reply = try_request(socket, &serde_json::json!({"id": 1, "cmd": "identify"}))?;
    match reply["data"]["pid"].as_u64() {
        Some(pid) if reply["ok"] == true => Ok(pid),
        _ => Err((ERROR_REPLY, reply.to_string())),
    }
}

fn read_output(
    socket: &Path,
    terminal: &str,
    after: Option<u64>,
) -> Result<serde_json::Value, Failure> {
    let mut params = serde_json::json!({
        "machine": "current", "session": "current", "terminal": terminal, "max_bytes": 65536,
    });
    if let Some(after) = after {
        params["after"] = serde_json::json!(after.to_string());
    }
    let reply = try_request(
        socket,
        &serde_json::json!({
            "protocol": "cmux.protocol/2", "type": "request", "id": "gap-read",
            "operation": "terminal.output_read", "params": params,
        }),
    )?;
    if reply["ok"] == true {
        Ok(reply["result"].clone())
    } else {
        Err((ERROR_REPLY, reply.to_string()))
    }
}

/// Runs `f` with a deadline: a call still running after READ_BOUND counts as failed (its thread
/// is left to finish on its own; the probe goes on).
fn bounded<T: Send + 'static>(
    f: impl FnOnce() -> Result<T, Failure> + Send + 'static,
) -> Result<T, Failure> {
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(f());
    });
    rx.recv_timeout(READ_BOUND).unwrap_or_else(|_| Err((TIMED_OUT, String::new())))
}

#[derive(Default)]
struct Seen {
    /// (when, owner pid) of every answered output read.
    answers: Vec<(Instant, u64)>,
    failed: u64,
    /// Failed requests by `identify`/`read` and kind (refused, closed, error reply, timed out).
    failed_by_kind: std::collections::BTreeMap<String, u64>,
    /// Why each failed request failed (the first few), with the take-over it fell in and how
    /// long after that take-over began.
    failures: Vec<String>,
    /// When each take-over began.
    take_over_started: Vec<Instant>,
    /// How many times each printed line number was read.
    lines: HashMap<u64, u32>,
    /// Text after the last newline of the previous contiguous window.
    carry: String,
    /// Times the reader's offset was past the new owner's stream and it read from the start.
    rewinds: u64,
    /// Answers whose window started past the reader's offset: (after, start, owner pid).
    holes: Vec<(u64, u64, u64)>,
}

impl Seen {
    fn take_text(&mut self, text: &str, contiguous: bool) {
        if !contiguous {
            self.carry.clear();
        }
        let mut joined = std::mem::take(&mut self.carry);
        joined.push_str(text);
        let (whole, rest) = match joined.rfind('\n') {
            Some(at) => joined.split_at(at + 1),
            None => ("", joined.as_str()),
        };
        for line in whole.lines() {
            let line = line.trim();
            if line.len() == 9
                && let Some(number) = line.strip_prefix('L').and_then(|n| n.parse::<u64>().ok())
            {
                *self.lines.entry(number).or_default() += 1;
            }
        }
        self.carry = rest.to_string();
    }
}

fn reader(socket: PathBuf, terminal: String, stop: Arc<AtomicBool>, seen: Arc<Mutex<Seen>>) {
    let mut next: Option<u64> = None;
    while !stop.load(Ordering::Relaxed) {
        let tick = Instant::now();
        let probe_socket = socket.clone();
        let pid = bounded(move || identify_pid(&probe_socket));
        let (read_socket, read_terminal) = (socket.clone(), terminal.clone());
        let after = next;
        let read = match pid {
            Ok(_) => bounded(move || read_output(&read_socket, &read_terminal, after)),
            Err(_) => Err(("", String::new())),
        };
        let mut seen = seen.lock().unwrap();
        match (pid, read) {
            (Ok(pid), Ok(result)) => {
                let start = result["start_offset"].as_str().and_then(|v| v.parse::<u64>().ok());
                let end = result["next_offset"].as_str().and_then(|v| v.parse::<u64>().ok());
                seen.answers.push((Instant::now(), pid));
                if let (Some(start), Some(end)) = (start, end) {
                    if after.is_some_and(|after| end < after) {
                        // The new owner's stream is shorter than where this reader was: it
                        // starts over, as a view does when its offset is gone.
                        seen.rewinds += 1;
                        next = None;
                    } else {
                        let contiguous = after == Some(start);
                        if let Some(after) = after.filter(|after| start > *after) {
                            seen.holes.push((after, start, pid));
                        }
                        seen.take_text(result["text"].as_str().unwrap_or_default(), contiguous);
                        next = Some(end);
                    }
                }
            }
            (pid, read) => {
                let (what, (kind, detail)) = match (pid, read) {
                    (Err(failure), _) => ("identify", failure),
                    (_, Err(failure)) => ("read", failure),
                    _ => unreachable!(),
                };
                seen.failed += 1;
                *seen.failed_by_kind.entry(format!("{what}: {kind}")).or_default() += 1;
                if seen.failures.len() < 8 {
                    let at = match seen.take_over_started.last() {
                        Some(started) => format!(
                            "take-over {} +{} ms",
                            seen.take_over_started.len() - 1,
                            started.elapsed().as_millis()
                        ),
                        None => "before the first take-over".into(),
                    };
                    seen.failures.push(format!(
                        "{at}: {what}: {kind}: {}",
                        detail.chars().take(300).collect::<String>()
                    ));
                }
            }
        }
        drop(seen);
        if let Some(rest) = PROBE_EVERY.checked_sub(tick.elapsed()) {
            std::thread::sleep(rest);
        }
    }
}

fn gap_ms(answers: &[(Instant, u64)], old: u64, new: u64) -> Option<u128> {
    let last_old = answers.iter().filter(|(_, pid)| *pid == old).map(|(at, _)| *at).max()?;
    let first_new = answers.iter().filter(|(_, pid)| *pid == new).map(|(at, _)| *at).min()?;
    Some(first_new.saturating_duration_since(last_old).as_millis())
}

fn percentile(sorted: &[u128], p: usize) -> u128 {
    if sorted.is_empty() {
        return 0;
    }
    sorted[((sorted.len() - 1) * p).div_ceil(100)]
}

/// Today's replacement, as the app runs it on a version mismatch: fenced shutdown, wait for the
/// old pid, start the new owner. Returns the old and new pids.
fn replace_owner(harness: &mut RecoveryHarness, n: usize) -> (u64, u64) {
    let identify = request(&harness.socket, serde_json::json!({"id": 10 + n, "cmd": "identify"}));
    let old = identify["pid"].as_u64().unwrap();
    let generation = identify["generation"].as_str().unwrap().to_string();
    // The product's replacement: the new owner takes the socket over from
    // the old one (`--take-over-from`, RFD 0082 path 4); the socket file
    // stays and no client is refused.
    let mut daemon = harness.child.take().unwrap();
    let mut command = harness.daemon_command();
    command.arg("--take-over-from").arg(format!("{old}:{generation}"));
    harness.child = Some(command.spawn().unwrap());
    let new = harness.child.as_ref().unwrap().id() as u64;
    let deadline = Instant::now() + test_timeout(Duration::from_secs(30));
    while daemon.try_wait().unwrap().is_none() {
        assert!(Instant::now() < deadline, "take-over {n}: the old owner did not exit");
        std::thread::sleep(Duration::from_millis(1));
    }
    (old, new)
}

/// Per take-over, when each phase the owners reported (`takeover-phase NAME UNIX_MS` on stderr)
/// came, in ms after the old owner's `request` (the shutdown-daemon arriving): reserve, snapshot
/// of the reservation (`begun`), `committed`, `fd-passed`, the new owner's `listener-received`
/// and `attached`.
fn phases(stderr: &Path) -> serde_json::Value {
    let text = fs::read_to_string(stderr).unwrap_or_default();
    let mut all: Vec<serde_json::Value> = Vec::new();
    let mut start = 0u64;
    for line in text.lines() {
        let Some(rest) = line.strip_prefix("cmux-tui: takeover-phase ") else { continue };
        let mut words = rest.split_whitespace();
        let (Some(name), Some(at)) = (words.next(), words.next().and_then(|at| at.parse().ok()))
        else {
            continue;
        };
        if name == "request" {
            start = at;
            all.push(serde_json::json!({}));
        }
        if let Some(last) = all.last_mut() {
            last[name] = serde_json::json!(at.saturating_sub(start));
        }
    }
    serde_json::Value::Array(all)
}

/// The owners' own startup laps (`startup-timings.jsonl`, one line per start): each start's
/// total and the steps over 40 ms, so a slow restore names its step.
fn startups(dir: &Path) -> serde_json::Value {
    let mut lines = Vec::new();
    let mut stack = vec![dir.to_path_buf()];
    while let Some(at) = stack.pop() {
        for entry in fs::read_dir(&at).into_iter().flatten().flatten() {
            let path = entry.path();
            if path.is_dir() {
                stack.push(path);
            } else if path.file_name().is_some_and(|name| name == "startup-timings.jsonl") {
                lines.extend(
                    fs::read_to_string(&path)
                        .unwrap_or_default()
                        .lines()
                        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok()),
                );
            }
        }
    }
    lines.sort_by_key(|line| line["at_ms"].as_u64().unwrap_or(0));
    let slow = |line: &serde_json::Value| {
        let steps: Vec<_> = line["steps"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|step| step["ms"].as_f64().unwrap_or(0.0) > 40.0)
            .map(|step| format!("{} {:.0}", step["step"].as_str().unwrap_or("?"), step["ms"]))
            .collect();
        serde_json::json!({"total_ms": line["total_ms"], "slow_steps": steps})
    };
    serde_json::Value::Array(lines.iter().map(slow).collect())
}

fn wait_running(socket: &Path, terminals: &[String], n: usize) -> bool {
    let deadline = Instant::now() + test_timeout(Duration::from_secs(60));
    let mut pending: Vec<&String> = terminals.iter().collect();
    while !pending.is_empty() {
        if Instant::now() >= deadline {
            eprintln!("handoff_gap_path4: take-over {n}: {} terminals not running", pending.len());
            return false;
        }
        pending.retain(|terminal| {
            let reply = try_request(
                socket,
                &serde_json::json!({"id": 5, "cmd": "resolve-terminal", "terminal_id": terminal}),
            );
            !reply
                .ok()
                .is_some_and(|reply| reply["ok"] == true && reply["data"]["lifecycle"] == "running")
        });
        std::thread::sleep(Duration::from_millis(10));
    }
    true
}

#[test]
fn handoff_gap_path4_across_owner_replacements_under_load() {
    let _exclusive = exclusive_process_test();
    let take_overs = env_count("CMUX_TUI_HANDOFF_GAP_N", 10);
    let printers = env_count("CMUX_TUI_HANDOFF_GAP_TERMINALS", 6).max(1);
    let mut harness = RecoveryHarness::start_unstarted("handoff-gap-path4");
    harness.shell_integration = false;
    harness.stderr_path = Some(harness.dir.join("daemon.stderr"));
    harness.restart();
    let workspace = create_empty_workspace(&harness.socket, "gap-path4-workspace", "Gap path4");
    let mut terminals = Vec::with_capacity(printers);
    for index in 0..printers {
        let run = resource_request(
            &harness.socket,
            &format!("gap-path4-run-{index}"),
            "workspace.run",
            serde_json::json!({
                "machine": "current", "session": "current", "workspace": workspace,
                "argv": ["/bin/sh", "-c", PRINTER],
            }),
            Some(&format!("gap-path4-run-{index}")),
        );
        terminals.push(run["value"]["terminal_id"].as_str().unwrap().to_string());
    }
    // The terminals, not per-terminal host records: macOS runs terminals on one
    // holder by default (holder_runtime.rs), which writes no host record.
    assert!(wait_running(&harness.socket, &terminals, 0), "the printers did not start");
    let watched = terminals[0].clone();

    let stop = Arc::new(AtomicBool::new(false));
    let seen = Arc::new(Mutex::new(Seen::default()));
    let follower = {
        let (socket, watched, stop, seen) =
            (harness.socket.clone(), watched.clone(), stop.clone(), seen.clone());
        std::thread::spawn(move || reader(socket, watched, stop, seen))
    };
    std::thread::sleep(Duration::from_millis(500));

    let mut gaps = Vec::with_capacity(take_overs);
    let mut ready_ms = Vec::with_capacity(take_overs);
    let mut unrecovered = 0usize;
    for n in 0..take_overs {
        let started = Instant::now();
        seen.lock().unwrap().take_over_started.push(started);
        let (old, new) = replace_owner(&mut harness, n);
        let running = wait_running(&harness.socket, &terminals, n);
        ready_ms.push(started.elapsed().as_millis());
        if !running {
            unrecovered += 1;
        }
        // Let the reader hear the new owner before the next replacement.
        let heard = Instant::now() + test_timeout(Duration::from_secs(10));
        while Instant::now() < heard
            && !seen.lock().unwrap().answers.iter().any(|(_, pid)| *pid == new)
        {
            std::thread::sleep(Duration::from_millis(5));
        }
        std::thread::sleep(Duration::from_millis(300));
        match gap_ms(&seen.lock().unwrap().answers, old, new) {
            Some(gap) => {
                eprintln!("handoff_gap_path4: take-over {n}: {gap} ms");
                gaps.push(gap);
            }
            None => {
                eprintln!("handoff_gap_path4: take-over {n}: not heard from both");
                unrecovered += 1;
            }
        }
    }
    stop.store(true, Ordering::Relaxed);
    follower.join().unwrap();

    let seen = seen.lock().unwrap();
    let mut sorted = gaps.clone();
    sorted.sort_unstable();
    let (p50, p95, max) =
        (percentile(&sorted, 50), percentile(&sorted, 95), sorted.last().copied().unwrap_or(0));
    let (lo, hi) = (
        seen.lines.keys().min().copied().unwrap_or(0),
        seen.lines.keys().max().copied().unwrap_or(0),
    );
    let lost_lines = if seen.lines.is_empty() {
        0
    } else {
        (lo..=hi).filter(|number| !seen.lines.contains_key(number)).count() as u64
    };
    let dup_lines: u64 = seen.lines.values().map(|count| u64::from(count - 1)).sum();
    let (lost_bytes, dup_bytes) = (lost_lines * LINE_BYTES, dup_lines * LINE_BYTES);
    println!(
        "handoff-gap-path4: p50_ms={p50} p95_ms={p95} max_ms={max} failed={} lost_bytes={lost_bytes} \
         dup_bytes={dup_bytes} unrecovered={unrecovered} n={} failed_by_kind={:?}",
        seen.failed,
        gaps.len(),
        seen.failed_by_kind
    );
    let result = serde_json::json!({
        "schema": "cmux-tui.handoff-gap-path4.v1", "path": "terminal-daemon-replacement",
        "n": gaps.len(), "take_overs": take_overs, "terminals": printers,
        "p50_ms": p50, "p95_ms": p95, "max_ms": max,
        "failed_requests": seen.failed, "failed_by_kind": seen.failed_by_kind,
        "lost_bytes": lost_bytes, "dup_bytes": dup_bytes,
        "lines_seen": seen.lines.len(), "first_line": lo, "last_line": hi,
        "rewinds": seen.rewinds, "holes": seen.holes, "failures": seen.failures, "unrecovered": unrecovered,
        "gaps_ms": gaps, "all_running_ms": ready_ms,
    });
    let mut result = result;
    result["phases_ms"] = phases(&harness.dir.join("daemon.stderr"));
    result["startups"] = startups(&harness.dir);
    println!("HANDOFF_GAP_PATH4 {result}");
    if let Some(dir) = std::env::var_os("ACPMUX_HANDOFF_GAP_OUT") {
        let dir = PathBuf::from(dir);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("handoff-gap-path4.json"), serde_json::to_vec_pretty(&result).unwrap())
            .unwrap();
        let _ = fs::copy(harness.dir.join("daemon.stderr"), dir.join("daemon.stderr"));
        let mut stack = vec![harness.dir.clone()];
        while let Some(at) = stack.pop() {
            for entry in fs::read_dir(&at).into_iter().flatten().flatten() {
                let path = entry.path();
                if path.is_dir() {
                    stack.push(path);
                } else if path.file_name().is_some_and(|name| name == "startup-timings.jsonl") {
                    let _ = fs::copy(&path, dir.join("startup-timings.jsonl"));
                }
            }
        }
    }
    assert_eq!(unrecovered, 0, "a replacement left a terminal not running or the reader unheard");
}
