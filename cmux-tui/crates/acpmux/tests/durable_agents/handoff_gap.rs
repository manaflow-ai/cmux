//! `handoff-gap` (RFD 0082, cmuxterm-hq docs/rfd/0082-make-before-break-handoffs.md, order step 2): how
//! long a connected client goes without an answer while a new daemon takes the home over (`daemon run
//! --take-over`, as every cmux NIGHTLY install and daemon update starts one). A client holds a
//! connection and asks the cheap `_acpmux/status` read every 10 ms, the way a client that reconnects
//! at once would: on a refused connect, a closed socket or an unanswered read it counts a failed
//! request and dials again. Each take-over's gap is the time from the last answer the old daemon gave
//! to the first answer from the new one (told apart by the pid `_acpmux/status` reports). The daemon
//! carries load meanwhile: agents inside a tool call and idle chats, as on a working Mac.
//!
//! Prints one `HANDOFF_GAP {...}` line (n, p50_ms, p95_ms, max_ms, failed_requests) so a run on the
//! base and one on a fix (RFD 0082 path 3, listener handover) compare from the same harness, and fails
//! only past a bound far above today's, so it catches a regression without flaking on noise.
//!
//! Leo, 2026-11-23: "how can you do better handoffs all around? restarting... ok what if you made a
//! new one and had that gracefully and quickly transition to it? similar to network drains."
//!
//! `handoff_gap_of_an_initialized_client_with_a_streaming_turn` is the same take-over run for the
//! client every real one is (Mac app, chat pane, CLI session): it sent `initialize`, attached a chat
//! with an event stream, and that chat's turn streams while the daemons change. It prints
//! `HANDOFF_GAP {"path": "acpmux-take-over-initialized", ...}` and one
//! `handoff-gap-initialized: p95_ms=.. failed=.. lost_events=.. dup_events=.. unknown_turns=..`
//! line (NOW: `acpmux.handoff_gap_initialized_p95_ms`). It is the baseline of RFD 0082 path 3's
//! second half (stateful connections and open turns handed over): it asserts only the far bound.

use super::*;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

const RUNNING: usize = 2;
const IDLE: usize = 8;
const TAKE_OVERS: usize = 20;
const PROBE_EVERY: Duration = Duration::from_millis(10);
/// A read the daemon does not answer in this long counts as failed and the client dials again.
const READ_BOUND: Duration = Duration::from_secs(2);

/// One answer: when it came and which daemon (pid) gave it.
type Answer = (Instant, u64);

/// One `_acpmux/status` on `conn`; `None` when the connection broke or the read went unanswered.
async fn status_pid(conn: &mut Rpc) -> Option<u64> {
    let id = {
        conn.next += 1;
        conn.next
    };
    let line = json!({"jsonrpc": "2.0", "id": id, "method": "_acpmux/status", "params": {}});
    conn.wr.write_all(format!("{line}\n").as_bytes()).await.ok()?;
    let read = async {
        loop {
            let text = conn.lines.next_line().await.ok()??;
            let v: Value = serde_json::from_str(&text).ok()?;
            if v.get("id") == Some(&json!(id)) {
                return v["result"]["pid"].as_u64();
            }
        }
    };
    tokio::time::timeout(READ_BOUND, read).await.ok()?
}

async fn dial(socket: &Path) -> Option<Rpc> {
    let s = tokio::net::UnixStream::connect(socket).await.ok()?;
    let (rd, wr) = s.into_split();
    Some(Rpc { lines: tokio::io::BufReader::new(rd).lines(), wr, next: 0 })
}

/// The client: asks every [`PROBE_EVERY`] until `stop`, redialing at once after any failure.
async fn probe(socket: PathBuf, stop: Arc<AtomicBool>, failed: Arc<AtomicU64>) -> Vec<Answer> {
    let mut answers = Vec::new();
    let mut conn: Option<Rpc> = None;
    while !stop.load(Ordering::Relaxed) {
        if conn.is_none() {
            conn = dial(&socket).await;
        }
        let answered = match conn.as_mut() {
            Some(c) => status_pid(c).await,
            None => None,
        };
        match answered {
            Some(pid) => answers.push((Instant::now(), pid)),
            None => {
                failed.fetch_add(1, Ordering::Relaxed);
                conn = None;
            }
        }
        tokio::time::sleep(PROBE_EVERY).await;
    }
    answers
}

/// The gap of one take-over from `old` to `new`: last answer from `old`, first from `new`.
fn gap_ms(answers: &[Answer], old: u64, new: u64) -> Option<u128> {
    let last_old = answers.iter().rev().find(|(_, pid)| *pid == old)?.0;
    let first_new = answers.iter().find(|(_, pid)| *pid == new)?.0;
    Some(first_new.saturating_duration_since(last_old).as_millis())
}

fn percentile(sorted: &[u128], p: usize) -> u128 {
    sorted[((sorted.len() * p).div_ceil(100)).saturating_sub(1).min(sorted.len() - 1)]
}

/// The load a working Mac carries: [`RUNNING`] agents inside a tool call (each waits on its gate
/// fifo) and [`IDLE`] chats that answered a prompt.
async fn carry_load(daemon: &Daemon) -> Vec<(String, PathBuf)> {
    let mut running = Vec::new();
    let mut clients = Vec::new();
    for i in 0..RUNNING {
        let session = new_session(&daemon).await;
        let gate = daemon.home.join(format!("g{i}"));
        make_fifo(&gate);
        let mut client = daemon.rpc().await;
        client
            .send(
                "session/prompt",
                json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": format!("work-gate: {}", gate.display())}]}),
            )
            .await;
        clients.push(client);
        running.push((session, gate));
    }
    for (session, _) in &running {
        daemon.wait_event(session, "the running tool call", |e| e["kind"] == "tool_call");
    }
    drop(clients);
    for i in 0..IDLE {
        let session = new_session(&daemon).await;
        let mut rpc = daemon.rpc().await;
        rpc.call(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": format!("idle chat {i}")}]}),
        )
        .await;
    }
    running
}

/// Opens each gate and waits for its tool call to end: the agents lived through every take-over.
fn release(daemon: &Daemon, running: &[(String, PathBuf)]) {
    for (_, gate) in running {
        let mut writer = std::fs::OpenOptions::new()
            .write(true)
            .custom_flags(libc::O_NONBLOCK)
            .open(gate)
            .expect("the agent still waits on its gate");
        std::io::Write::write_all(&mut writer, b"go").unwrap();
    }
    for (session, _) in running {
        daemon.wait_event(session, "the tool call's end", |e| chunk(e, "worked"));
    }
}

/// The take-overs: one per [`TAKE_OVERS`], each daemon's pid in order (the first one's first).
async fn take_overs(daemon: &mut Daemon, tag: &str) -> Vec<u64> {
    let mut pids = vec![daemon.child.as_ref().unwrap().id() as u64];
    for n in 0..TAKE_OVERS {
        tokio::task::block_in_place(|| daemon.take_over());
        pids.push(daemon.child.as_ref().unwrap().id() as u64);
        // The client must reach the new daemon before the next take-over, so each gap is its own.
        tokio::time::sleep(Duration::from_millis(300)).await;
        eprintln!("{tag}: take-over {n} done");
    }
    pids
}

/// Each take-over's gap, in order, and its p50, p95 and max.
fn gaps_of(answers: &[Answer], pids: &[u64], tag: &str) -> (Vec<u128>, u128, u128, u128) {
    let mut gaps = Vec::new();
    for (n, pair) in pids.windows(2).enumerate() {
        let gap = gap_ms(answers, pair[0], pair[1])
            .unwrap_or_else(|| panic!("take-over {n}: the client never heard from both daemons"));
        eprintln!("{tag}: take-over {n}: {gap} ms");
        gaps.push(gap);
    }
    let mut sorted = gaps.clone();
    sorted.sort_unstable();
    let (p50, p95, max) =
        (percentile(&sorted, 50), percentile(&sorted, 95), sorted[sorted.len() - 1]);
    (gaps, p50, p95, max)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn handoff_gap_across_take_overs_under_load() {
    let mut daemon = Daemon::new("hgap", "approve-all");
    let running = carry_load(&daemon).await;

    let stop = Arc::new(AtomicBool::new(false));
    let failed = Arc::new(AtomicU64::new(0));
    let prober = tokio::spawn(probe(daemon.socket.clone(), stop.clone(), failed.clone()));
    // The client is answered by the first daemon before any take-over starts.
    tokio::time::sleep(Duration::from_millis(200)).await;

    let pids = take_overs(&mut daemon, "handoff_gap").await;
    stop.store(true, Ordering::Relaxed);
    let answers = prober.await.unwrap();
    let failed_requests = failed.load(Ordering::Relaxed);

    let (gaps, p50, p95, max) = gaps_of(&answers, &pids, "handoff_gap");
    println!(
        "HANDOFF_GAP {}",
        json!({"path": "acpmux-take-over", "n": gaps.len(), "p50_ms": p50, "p95_ms": p95,
               "max_ms": max, "failed_requests": failed_requests, "gaps_ms": gaps})
    );

    release(&daemon, &running);
    // Far above today's handover, so this catches a regression and not noise. RFD 0082's target for
    // this path is under 0.2 s.
    assert!(max < 10_000, "a take-over left the client unanswered {max} ms: {gaps:?}");
    // The listener goes to the new daemon by descriptor (`daemon/listener_handover.rs`), and so
    // does this client's connection, which holds no state (`server/conn_handover.rs`): no connect
    // is refused and no request goes unanswered. Before the connection moved, each take-over
    // failed one request (20 over this run); before the listener did, 89.
    #[cfg(unix)]
    assert_eq!(
        failed_requests, 0,
        "a take-over failed a request of a client that only reads the status: {gaps:?}"
    );
}

/// The streaming turn's words: one every [`TICK_MS`], long enough to outlast every take-over.
const TICKS: usize = 4000;
const TICK_MS: u64 = 15;

/// What the initialized client saw of its chat's stream: each `agent_message_chunk` event's seq,
/// in the order it came, over every connection it held.
struct Seen {
    session: String,
    chunks: Vec<u64>,
}

impl Seen {
    fn note(&mut self, v: &Value) {
        let params = &v["params"];
        if v["method"] == "_acpmux/event"
            && params["sessionId"].as_str() == Some(self.session.as_str())
            && params["kind"] == "agent_message_chunk"
        {
            if let Some(seq) = params["seq"].as_u64() {
                self.chunks.push(seq);
            }
        }
    }
}

/// One request on `conn`, noting every event that comes before its answer; `None` when the
/// connection broke or the request went unanswered in [`READ_BOUND`].
async fn ask(conn: &mut Rpc, seen: &mut Seen, method: &str, params: Value) -> Option<Value> {
    conn.next += 1;
    let id = conn.next;
    let line = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
    conn.wr.write_all(format!("{line}\n").as_bytes()).await.ok()?;
    let read = async {
        loop {
            let text = conn.lines.next_line().await.ok()??;
            let v: Value = serde_json::from_str(&text).ok()?;
            if v.get("id") == Some(&json!(id)) {
                return Some(v);
            }
            seen.note(&v);
        }
    };
    tokio::time::timeout(READ_BOUND, read).await.ok()?
}

/// What a real client does on each connection before it reads: `initialize`, then attach its chat
/// with an event stream. `None` when either is not answered with a result.
async fn hello(conn: &mut Rpc, seen: &mut Seen) -> Option<()> {
    let init = json!({"protocolVersion": 1, "clientInfo": {"name": "handoff-gap", "version": "1"},
                      "clientCapabilities": {}});
    ask(conn, seen, "initialize", init).await?.get("result")?;
    let session = seen.session.clone();
    let attach = json!({"sessionId": session, "waitLogs": false, "eventStream": true});
    ask(conn, seen, "_acpmux/attach", attach).await?.get("result")?;
    Some(())
}

/// The initialized client: like [`probe`], but each connection says hello first and its status
/// reads interleave with its chat's events. A redial says hello again, as a client does after
/// `daemon.restarting`.
async fn probe_initialized(
    socket: PathBuf,
    session: String,
    stop: Arc<AtomicBool>,
    failed: Arc<AtomicU64>,
) -> (Vec<Answer>, Seen) {
    let mut seen = Seen { session, chunks: Vec::new() };
    let mut answers = Vec::new();
    let mut conn: Option<Rpc> = None;
    while !stop.load(Ordering::Relaxed) {
        if conn.is_none() {
            if let Some(mut c) = dial(&socket).await {
                if hello(&mut c, &mut seen).await.is_some() {
                    conn = Some(c);
                }
            }
        }
        let answered = match conn.as_mut() {
            Some(c) => ask(c, &mut seen, "_acpmux/status", json!({}))
                .await
                .and_then(|v| v["result"]["pid"].as_u64()),
            None => None,
        };
        match answered {
            Some(pid) => answers.push((Instant::now(), pid)),
            None => {
                failed.fetch_add(1, Ordering::Relaxed);
                conn = None;
            }
        }
        tokio::time::sleep(PROBE_EVERY).await;
    }
    (answers, seen)
}

fn is_chunk(e: &Value) -> bool {
    e["msg"]["params"]["update"]["sessionUpdate"] == "agent_message_chunk"
}

/// Turns the log ended `outcome_unknown` (a daemon went away under them).
fn unknown_turns(daemon: &Daemon, session: &str) -> usize {
    daemon.events(session).iter().filter(|e| e["msg"]["detail"] == "outcome_unknown").count()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn handoff_gap_of_an_initialized_client_with_a_streaming_turn() {
    let mut daemon = Daemon::new("hgi", "approve-all");
    let running = carry_load(&daemon).await;
    // The client's chat: a turn that streams a word every TICK_MS through every take-over.
    let session = new_session(&daemon).await;
    let mut prompter = daemon.rpc().await;
    prompter
        .send(
            "session/prompt",
            json!({"sessionId": session,
                   "prompt": [{"type": "text", "text": format!("ticking:{TICKS}:{TICK_MS}")}]}),
        )
        .await;
    daemon.wait_event(&session, "the turn's first word", is_chunk);
    drop(prompter);

    let stop = Arc::new(AtomicBool::new(false));
    let failed = Arc::new(AtomicU64::new(0));
    let prober = tokio::spawn(probe_initialized(
        daemon.socket.clone(),
        session.clone(),
        stop.clone(),
        failed.clone(),
    ));
    tokio::time::sleep(Duration::from_millis(200)).await;

    let pids = take_overs(&mut daemon, "handoff_gap_initialized").await;
    stop.store(true, Ordering::Relaxed);
    let (answers, seen) = prober.await.unwrap();
    let failed_requests = failed.load(Ordering::Relaxed);
    let (gaps, p50, p95, max) = gaps_of(&answers, &pids, "handoff_gap_initialized");

    // Lost: a word the log has, inside the span the client read, that no stream delivered (a
    // client must page `_acpmux/events` to fill it). Duplicated: a word delivered twice.
    let delivered: std::collections::BTreeSet<u64> = seen.chunks.iter().copied().collect();
    let dup_events = seen.chunks.len() - delivered.len();
    let (first, last) = (
        delivered.first().copied().expect("the client saw its chat's stream"),
        delivered.last().copied().unwrap(),
    );
    let lost_events = daemon
        .events(&session)
        .iter()
        .filter(|e| is_chunk(e))
        .filter_map(|e| e["seq"].as_u64())
        .filter(|seq| (first..=last).contains(seq) && !delivered.contains(seq))
        .count();
    let unknown: usize = std::iter::once(&session)
        .chain(running.iter().map(|(s, _)| s))
        .map(|s| unknown_turns(&daemon, s))
        .sum();

    println!(
        "HANDOFF_GAP {}",
        json!({"path": "acpmux-take-over-initialized", "n": gaps.len(), "p50_ms": p50,
               "p95_ms": p95, "max_ms": max, "failed_requests": failed_requests,
               "lost_events": lost_events, "dup_events": dup_events, "unknown_turns": unknown,
               "gaps_ms": gaps})
    );
    println!(
        "handoff-gap-initialized: p95_ms={p95} failed={failed_requests} lost_events={lost_events} \
         dup_events={dup_events} unknown_turns={unknown}"
    );

    release(&daemon, &running);
    // The baseline: only the far bound the status-only run has. RFD 0082 path 3's second half
    // brings failed, lost, duplicated and unknown to 0 and the gap under 0.2 s, and asserts it.
    assert!(max < 10_000, "a take-over left the initialized client unanswered {max} ms: {gaps:?}");
}
