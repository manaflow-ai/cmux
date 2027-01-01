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

/// The load a take-over carries, as on a working Mac: [`RUNNING`] agents inside a tool call, each
/// waiting on its gate, and [`IDLE`] chats with one finished turn. Returns the running sessions
/// with their gates, and the idle sessions.
async fn start_load(daemon: &Daemon) -> (Vec<(String, PathBuf)>, Vec<String>) {
    let mut running = Vec::new();
    let mut clients = Vec::new();
    for i in 0..RUNNING {
        let session = new_session(daemon).await;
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
    let mut idle = Vec::new();
    for i in 0..IDLE {
        let session = new_session(daemon).await;
        let mut rpc = daemon.rpc().await;
        rpc.call(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": format!("idle chat {i}")}]}),
        )
        .await;
        idle.push(session);
    }
    (running, idle)
}

/// Opens the gates of [`start_load`]'s running agents and waits for each tool call to end.
fn release_load(daemon: &Daemon, running: &[(String, PathBuf)]) {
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

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn handoff_gap_across_take_overs_under_load() {
    let mut daemon = Daemon::new("hgap", "approve-all");
    let (running, _idle) = start_load(&daemon).await;

    let stop = Arc::new(AtomicBool::new(false));
    let failed = Arc::new(AtomicU64::new(0));
    let prober = tokio::spawn(probe(daemon.socket.clone(), stop.clone(), failed.clone()));
    // The client is answered by the first daemon before any take-over starts.
    tokio::time::sleep(Duration::from_millis(200)).await;

    let mut pids = vec![daemon.child.as_ref().unwrap().id() as u64];
    for n in 0..TAKE_OVERS {
        tokio::task::block_in_place(|| daemon.take_over());
        pids.push(daemon.child.as_ref().unwrap().id() as u64);
        // The client must reach the new daemon before the next take-over, so each gap is its own.
        tokio::time::sleep(Duration::from_millis(300)).await;
        eprintln!("handoff_gap: take-over {n} done");
    }
    stop.store(true, Ordering::Relaxed);
    let answers = prober.await.unwrap();
    let failed_requests = failed.load(Ordering::Relaxed);

    let mut gaps = Vec::new();
    for (n, pair) in pids.windows(2).enumerate() {
        let gap = gap_ms(&answers, pair[0], pair[1])
            .unwrap_or_else(|| panic!("take-over {n}: the client never heard from both daemons"));
        eprintln!("handoff_gap: take-over {n}: {gap} ms");
        gaps.push(gap);
    }
    let mut sorted = gaps.clone();
    sorted.sort_unstable();
    let (p50, p95, max) =
        (percentile(&sorted, 50), percentile(&sorted, 95), sorted[sorted.len() - 1]);
    println!(
        "HANDOFF_GAP {}",
        json!({"path": "acpmux-take-over", "n": gaps.len(), "p50_ms": p50, "p95_ms": p95,
               "max_ms": max, "failed_requests": failed_requests, "gaps_ms": gaps})
    );

    release_load(&daemon, &running);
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

// ---- An initialized client (RFD 0082 path 3, the second half) ----
//
// The status-only client above holds no state, so its connection moves to the next daemon. Every
// real client (the Mac app, the chat pane, a CLI agent session) holds some: it said `initialize`,
// attached a chat with `eventStream: true`, and has a turn going. Such a connection still ends at
// a take-over (`daemon.restarting`, then end of file); the client redials, initializes again and
// attaches again from the last event it holds (`afterSeq`), as the chat pane does. This measures
// what that costs, from the same harness and load: the longest unanswered gap per take-over,
// failed requests, the chat's events lost (in the log, never delivered) or delivered twice, and
// turns ended `outcome_unknown`. It asserts nothing: it is the baseline the handover of
// initialized connections is measured against.

/// The turn the initialized client watches: a word every 100 ms for 10 minutes, far longer than
/// the run, cancelled at its end.
const TICKING: &str = "ticking:6000:100";
/// How long the held prompt may take to be answered after the last take-over.
const PROMPT_WITHIN: Duration = Duration::from_secs(60);
/// How long a take-over waits for the client to reach the new daemon before the next one starts.
const REACH_WITHIN: Duration = Duration::from_secs(10);

/// What the initialized client saw.
#[derive(Default)]
struct Seen {
    answers: Vec<Answer>,
    failed: u64,
    /// Each time the client dialed again, initialized and attached after a failure.
    redials: u64,
    /// The `seq` of each record of the watched chat delivered (a page's or live), in order.
    seqs: Vec<u64>,
}

/// Notes an `_acpmux/event` of `session` in `seqs`.
fn note_event(v: &Value, session: &str, seqs: &mut Vec<u64>) {
    if v["method"] == "_acpmux/event"
        && v["params"]["sessionId"] == session
        && let Some(seq) = v["params"]["seq"].as_u64()
    {
        seqs.push(seq);
    }
}

/// One request on `conn`, noting the chat's events read meanwhile; its result, `None` when the
/// connection broke, the read went unanswered or the daemon answered an error.
async fn ask(
    conn: &mut Rpc,
    method: &str,
    params: Value,
    session: &str,
    seqs: &mut Vec<u64>,
) -> Option<Value> {
    conn.next += 1;
    let id = conn.next;
    let line = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
    conn.wr.write_all(format!("{line}\n").as_bytes()).await.ok()?;
    let read = async {
        loop {
            let text = conn.lines.next_line().await.ok()??;
            let v: Value = serde_json::from_str(&text).ok()?;
            if v.get("id") == Some(&json!(id)) {
                return v.get("result").cloned();
            }
            note_event(&v, session, seqs);
        }
    };
    tokio::time::timeout(READ_BOUND, read).await.ok()?
}

/// Dials, says `initialize` and attaches `session` with its event stream: after the last record
/// the client holds, or the newest few on the first attach.
async fn dial_initialized(socket: &Path, session: &str, seen: &mut Seen) -> Option<Rpc> {
    let mut conn = dial(socket).await?;
    ask(&mut conn, "initialize", json!({"protocolVersion": 1}), session, &mut seen.seqs).await?;
    let mut params = json!({"sessionId": session, "waitLogs": false, "eventStream": true,
                            "visible": true});
    match seen.seqs.iter().max() {
        Some(last) => params["afterSeq"] = json!(last),
        None => params["limit"] = json!(20),
    }
    let page = ask(&mut conn, "_acpmux/attach", params, session, &mut seen.seqs).await?;
    for e in page["events"].as_array().into_iter().flatten() {
        if let Some(seq) = e["seq"].as_u64() {
            seen.seqs.push(seq);
        }
    }
    Some(conn)
}

/// The initialized client: asks `_acpmux/status` every [`PROBE_EVERY`] on its attached
/// connection until `stop`; after any failure it redials, initializes and attaches again at
/// once. `heard` is the pid of the daemon that answered last.
async fn initialized_probe(
    socket: PathBuf,
    session: String,
    stop: Arc<AtomicBool>,
    heard: Arc<AtomicU64>,
) -> Seen {
    let mut seen = Seen::default();
    let mut conn: Option<Rpc> = None;
    let mut first = true;
    while !stop.load(Ordering::Relaxed) {
        if conn.is_none() {
            conn = dial_initialized(&socket, &session, &mut seen).await;
            match conn {
                Some(_) if !first => seen.redials += 1,
                Some(_) => first = false,
                None => {
                    seen.failed += 1;
                    tokio::time::sleep(PROBE_EVERY).await;
                    continue;
                }
            }
        }
        let c = conn.as_mut().expect("dialed");
        match ask(c, "_acpmux/status", json!({}), &session, &mut seen.seqs).await {
            Some(result) => {
                if let Some(pid) = result["pid"].as_u64() {
                    seen.answers.push((Instant::now(), pid));
                    heard.store(pid, Ordering::Relaxed);
                }
            }
            None => {
                seen.failed += 1;
                conn = None;
            }
        }
        tokio::time::sleep(PROBE_EVERY).await;
    }
    seen
}

/// The client that started the turn, as a CLI agent session holds its prompt: initialized, its
/// `session/prompt` open. Returns the prompt's answer, or what ended it (`None`: the connection
/// ended with no answer).
async fn hold_prompt(socket: PathBuf, session: String) -> Option<Value> {
    let mut conn = dial(&socket).await.expect("dial for the prompt");
    let mut none = Vec::new();
    ask(&mut conn, "initialize", json!({"protocolVersion": 1}), &session, &mut none)
        .await
        .expect("initialize");
    conn.next += 1;
    let id = conn.next;
    let line = json!({"jsonrpc": "2.0", "id": id, "method": "session/prompt",
                      "params": {"sessionId": session, "prompt": [{"type": "text", "text": TICKING}]}});
    conn.wr.write_all(format!("{line}\n").as_bytes()).await.ok()?;
    loop {
        let text = conn.lines.next_line().await.ok()??;
        let v: Value = serde_json::from_str(&text).ok()?;
        if v.get("id") == Some(&json!(id)) {
            return Some(v);
        }
    }
}

/// Whether the client hears daemon `pid` within [`REACH_WITHIN`].
async fn reached(heard: &AtomicU64, pid: u64) -> bool {
    let deadline = Instant::now() + REACH_WITHIN;
    while heard.load(Ordering::Relaxed) != pid && Instant::now() < deadline {
        tokio::time::sleep(PROBE_EVERY).await;
    }
    heard.load(Ordering::Relaxed) == pid
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn handoff_gap_initialized_across_take_overs_under_load() {
    let mut daemon = Daemon::new("hgapi", "approve-all");
    let (running, idle) = start_load(&daemon).await;
    let watched = new_session(&daemon).await;
    let prompter = tokio::spawn(hold_prompt(daemon.socket.clone(), watched.clone()));
    daemon.wait_event(&watched, "tick3", |e| chunk(e, "tick3 "));

    let stop = Arc::new(AtomicBool::new(false));
    let heard = Arc::new(AtomicU64::new(0));
    let prober = tokio::spawn(initialized_probe(
        daemon.socket.clone(),
        watched.clone(),
        stop.clone(),
        heard.clone(),
    ));
    let mut pids = vec![daemon.child.as_ref().unwrap().id() as u64];
    assert!(reached(&heard, pids[0]).await, "the client never heard the first daemon");
    tokio::time::sleep(Duration::from_millis(200)).await;

    let mut unreached = 0;
    for n in 0..TAKE_OVERS {
        tokio::task::block_in_place(|| daemon.take_over());
        let pid = daemon.child.as_ref().unwrap().id() as u64;
        pids.push(pid);
        // Each gap its own: the client reaches the new daemon before the next take-over.
        if !reached(&heard, pid).await {
            unreached += 1;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
        eprintln!("handoff_gap_initialized: take-over {n} done");
    }
    stop.store(true, Ordering::Relaxed);
    let seen = prober.await.unwrap();

    let mut gaps = Vec::new();
    for (n, pair) in pids.windows(2).enumerate() {
        match gap_ms(&seen.answers, pair[0], pair[1]) {
            Some(gap) => {
                eprintln!("handoff_gap_initialized: take-over {n}: {gap} ms");
                gaps.push(gap);
            }
            None => eprintln!("handoff_gap_initialized: take-over {n}: not heard from both"),
        }
    }
    assert!(!gaps.is_empty(), "the client heard no take-over through");
    let mut sorted = gaps.clone();
    sorted.sort_unstable();
    let (p50, p95, max) =
        (percentile(&sorted, 50), percentile(&sorted, 95), sorted[sorted.len() - 1]);

    // Events: every record of the watched chat the log holds between the first and the last the
    // client got must have reached it once.
    let got: std::collections::HashMap<u64, usize> =
        seen.seqs.iter().fold(Default::default(), |mut m, s| {
            *m.entry(*s).or_default() += 1;
            m
        });
    let (lo, hi) = (*got.keys().min().unwrap_or(&0), *got.keys().max().unwrap_or(&0));
    let logged: Vec<u64> = daemon
        .events(&watched)
        .iter()
        .filter_map(|e| e["seq"].as_u64())
        .filter(|s| (lo..=hi).contains(s))
        .collect();
    let lost = logged.iter().filter(|s| !got.contains_key(s)).count();
    let duplicated: usize = got.values().map(|n| n - 1).sum();

    // The prompt holder's answer: its turn's own, across every take-over (RFD 0082 path 3), not
    // `daemon.restarting`. `prompt_cut`: it was answered before the take-overs ended.
    let prompt_cut = prompter.is_finished();
    // The held turn ticks for minutes: cancel it, so it ends and its prompt is answered.
    daemon.rpc().await.send("session/cancel", json!({"sessionId": watched})).await;
    let prompt_answer =
        tokio::time::timeout(PROMPT_WITHIN, prompter).await.ok().and_then(Result::ok).flatten();
    // Turns a take-over settled with no outcome, over every chat of the run.
    let sessions = running.iter().map(|(s, _)| s).chain(&idle).chain(std::iter::once(&watched));
    let unknown_turns = sessions
        .map(|s| {
            daemon.events(s).iter().filter(|e| e["msg"]["detail"] == "outcome_unknown").count()
        })
        .sum::<usize>();

    println!(
        "handoff-gap-initialized: p50_ms={p50} p95_ms={p95} max_ms={max} failed={} lost_events={lost} \
         dup_events={duplicated} unknown_turns={unknown_turns} n={}",
        seen.failed,
        gaps.len()
    );
    let result = json!({
        "schema": "acpmux.handoff-gap-initialized.v1", "path": "acpmux-take-over-initialized",
        "n": gaps.len(), "p50_ms": p50, "p95_ms": p95, "max_ms": max,
        "failed_requests": seen.failed, "redials": seen.redials, "lost_events": lost,
        "duplicate_events": duplicated, "unknown_turns": unknown_turns, "unreached": unreached,
        "events_seen": seen.seqs.len(), "prompt_cut": prompt_cut, "prompt_answer": prompt_answer,
        "gaps_ms": gaps,
    });
    println!("HANDOFF_GAP_INITIALIZED {result}");
    if let Some(dir) = std::env::var_os("ACPMUX_HANDOFF_GAP_OUT") {
        let dir = PathBuf::from(dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("handoff-gap-initialized.json"),
            serde_json::to_vec_pretty(&result).unwrap(),
        )
        .unwrap();
    }

    daemon.rpc().await.send("session/cancel", json!({"sessionId": watched})).await;
    release_load(&daemon, &running);
    assert_eq!(unknown_turns, 0, "a take-over left turns with no outcome");
    let answer = prompt_answer.expect("the held prompt's connection ended with no answer");
    assert!(
        answer.get("error").is_none() && answer.get("result").is_some(),
        "the held prompt was not answered with its turn's result: {answer}"
    );
}

// ---- RFD 0082 path 1: the app update's version handoff ----
//
// An app update today never takes the home over: the new app finds the old build's daemon, asks it
// to stop (`_acpmux/shutdown`, agents kept; SIGTERM when that misses its deadline,
// `AcpmuxVersionHandoff.handOffShutdown`), waits for it to exit and only then starts the bundled
// build, which adopts the agents. Between the two no daemon serves the home. This measures that
// stop-then-start from the same harness, load and initialized client as above, so the fix (the new
// app launches beside the old one and the daemon is handed over, never stopped first) compares
// against it. The new daemon starts the moment the old one exits: no app relaunch time is in these
// numbers, so they are the floor of what a phone or a chat pane sees today. It asserts nothing.

/// How many version handoffs a run makes ([`TAKE_OVERS`] unless `ACPMUX_HANDOFF_GAP_PATH1_N`).
fn path1_handoffs() -> usize {
    std::env::var("ACPMUX_HANDOFF_GAP_PATH1_N")
        .ok()
        .and_then(|n| n.parse().ok())
        .unwrap_or(TAKE_OVERS)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn handoff_gap_path1_across_version_handoffs_under_load() {
    let mut daemon = Daemon::new("hgap1", "approve-all");
    let (running, idle) = start_load(&daemon).await;
    let watched = new_session(&daemon).await;
    let prompter = tokio::spawn(hold_prompt(daemon.socket.clone(), watched.clone()));
    daemon.wait_event(&watched, "tick3", |e| chunk(e, "tick3 "));

    let stop = Arc::new(AtomicBool::new(false));
    let heard = Arc::new(AtomicU64::new(0));
    let prober = tokio::spawn(initialized_probe(
        daemon.socket.clone(),
        watched.clone(),
        stop.clone(),
        heard.clone(),
    ));
    let mut pids = vec![daemon.child.as_ref().unwrap().id() as u64];
    assert!(reached(&heard, pids[0]).await, "the client never heard the first daemon");
    tokio::time::sleep(Duration::from_millis(200)).await;

    let handoffs = path1_handoffs();
    let mut unreached = 0;
    // From the stop's ask to the new daemon's ready line: the time no daemon serves the home.
    let mut dark_ms = Vec::new();
    for n in 0..handoffs {
        let asked = Instant::now();
        let mut rpc = daemon.rpc().await;
        rpc.call(
            "_acpmux/shutdown",
            json!({"reason": "version handoff: another build (handoff-gap-path1)"}),
        )
        .await;
        drop(rpc);
        tokio::task::block_in_place(|| {
            daemon.wait_exit();
            daemon.start();
        });
        dark_ms.push(asked.elapsed().as_millis());
        let pid = daemon.child.as_ref().unwrap().id() as u64;
        pids.push(pid);
        if !reached(&heard, pid).await {
            unreached += 1;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
        eprintln!("handoff_gap_path1: handoff {n} done");
    }
    stop.store(true, Ordering::Relaxed);
    let seen = prober.await.unwrap();

    let mut gaps = Vec::new();
    for (n, pair) in pids.windows(2).enumerate() {
        match gap_ms(&seen.answers, pair[0], pair[1]) {
            Some(gap) => {
                eprintln!("handoff_gap_path1: handoff {n}: {gap} ms");
                gaps.push(gap);
            }
            None => eprintln!("handoff_gap_path1: handoff {n}: not heard from both"),
        }
    }
    assert!(!gaps.is_empty(), "the client heard no handoff through");
    let mut sorted = gaps.clone();
    sorted.sort_unstable();
    let (p50, p95, max) =
        (percentile(&sorted, 50), percentile(&sorted, 95), sorted[sorted.len() - 1]);
    let mut dark = dark_ms.clone();
    dark.sort_unstable();
    let dark_p95 = percentile(&dark, 95);

    let got: std::collections::HashMap<u64, usize> =
        seen.seqs.iter().fold(Default::default(), |mut m, s| {
            *m.entry(*s).or_default() += 1;
            m
        });
    let (lo, hi) = (*got.keys().min().unwrap_or(&0), *got.keys().max().unwrap_or(&0));
    let logged: Vec<u64> = daemon
        .events(&watched)
        .iter()
        .filter_map(|e| e["seq"].as_u64())
        .filter(|s| (lo..=hi).contains(s))
        .collect();
    let lost = logged.iter().filter(|s| !got.contains_key(s)).count();
    let duplicated: usize = got.values().map(|n| n - 1).sum();
    let sessions = running.iter().map(|(s, _)| s).chain(&idle).chain(std::iter::once(&watched));
    let unknown_turns = sessions
        .map(|s| {
            daemon.events(s).iter().filter(|e| e["msg"]["detail"] == "outcome_unknown").count()
        })
        .sum::<usize>();
    let prompt_cut = prompter.is_finished();
    // The chat's own lines for the handoffs: a pause line (`restart_pause`, drawn as "Updated cmux
    // · 3 s") only for a pause long enough to see, and never a cancelled turn ("You stopped").
    let watched_events = daemon.events(&watched);
    let pause_lines = watched_events.iter().filter(|e| e["kind"] == "restart_pause").count();
    let cancelled_turns = watched_events
        .iter()
        .filter(|e| e["kind"] == "turn_result" && e["msg"]["stopReason"] == "cancelled")
        .count();

    println!(
        "handoff-gap-path1: p50_ms={p50} p95_ms={p95} max_ms={max} failed={} redials={} \
         lost_events={lost} dup_events={duplicated} unknown_turns={unknown_turns} \
         dark_p95_ms={dark_p95} unreached={unreached} n={}",
        seen.failed,
        seen.redials,
        gaps.len()
    );
    let result = json!({
        "schema": "acpmux.handoff-gap-path1.v1", "path": "app-update-version-handoff",
        "n": gaps.len(), "handoffs": handoffs, "p50_ms": p50, "p95_ms": p95, "max_ms": max,
        "failed_requests": seen.failed, "redials": seen.redials, "lost_events": lost,
        "duplicate_events": duplicated, "unknown_turns": unknown_turns, "unreached": unreached,
        "events_seen": seen.seqs.len(), "prompt_cut": prompt_cut, "dark_p95_ms": dark_p95,
        "dark_ms": dark_ms, "gaps_ms": gaps, "pause_lines": pause_lines,
        "cancelled_turns": cancelled_turns,
    });
    println!("HANDOFF_GAP_PATH1 {result}");
    if let Some(dir) = std::env::var_os("ACPMUX_HANDOFF_GAP_OUT") {
        let dir = PathBuf::from(dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("handoff-gap-path1.json"),
            serde_json::to_vec_pretty(&result).unwrap(),
        )
        .unwrap();
    }

    daemon.rpc().await.send("session/cancel", json!({"sessionId": watched})).await;
    release_load(&daemon, &running);
}

/// A turn running across an app update's version handoff whose pause is long enough to see (the
/// new daemon starts 1.5 s after the old one stops, as when the relaunch is slow) goes on in the
/// next daemon, and its chat gets one pause line where it paused (`update_turns.rs`
/// `pause_line`, drawn by the transcript's move divider as "Updated cmux · 2 s"), never a
/// cancelled turn. Leo, 2026-12-09: "can we make it as if a session in progress just had an extra
/// long tool call response or something? worst case is just a graceful pause and resume."
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_turn_handed_over_after_a_visible_pause_gets_one_pause_line() {
    let mut daemon = Daemon::new("hgap1p", "approve-all");
    let watched = new_session(&daemon).await;
    let _prompter = tokio::spawn(hold_prompt(daemon.socket.clone(), watched.clone()));
    daemon.wait_event(&watched, "tick3", |e| chunk(e, "tick3 "));

    let mut rpc = daemon.rpc().await;
    rpc.call("_acpmux/shutdown", json!({"reason": "version handoff: another build (pause line)"}))
        .await;
    drop(rpc);
    tokio::task::block_in_place(|| {
        daemon.wait_exit();
        std::thread::sleep(Duration::from_millis(1_500));
        daemon.start();
    });

    let pause = daemon.wait_event(&watched, "the pause line", |e| e["kind"] == "restart_pause");
    let gap = pause["msg"]["gapMs"].as_u64().expect("the pause's gap");
    assert!(gap >= 1_500, "the pause line's gap {gap} ms is shorter than the dark time");
    // Same build both sides: the daemon says restarted; an app update (another build) says updated.
    assert_eq!(pause["msg"]["cause"], "restart", "{pause}");
    let text = pause["msg"]["text"].as_str().unwrap_or_default();
    assert!(text.starts_with("Restarted cmux · ") && text.ends_with(" s"), "{text}");
    let at = pause["seq"].as_u64().expect("the pause's seq");
    // The turn goes on below the line, in the next daemon.
    daemon.wait_event(&watched, "a tick after the pause", |e| {
        e["seq"].as_u64().is_some_and(|s| s > at)
            && e["msg"]["params"]["update"]["content"]["text"]
                .as_str()
                .is_some_and(|t| t.starts_with("tick"))
    });
    let events = daemon.events(&watched);
    assert_eq!(events.iter().filter(|e| e["kind"] == "restart_pause").count(), 1);
    assert!(
        !events.iter().any(|e| e["kind"] == "turn_result"),
        "the handoff ended the turn: {:?}",
        events.iter().filter(|e| e["kind"] == "turn_result").collect::<Vec<_>>()
    );
    daemon.rpc().await.send("session/cancel", json!({"sessionId": watched})).await;
}
