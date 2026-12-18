//! A daemon restart on a home with hundreds of stored chats reattaches the agents that kept
//! running before it reads the other chats' logs (claude-sr2, 2026-10-26: "After each restart,
//! the daemon reads all 685 sessions' logs (453 of them closed) before it reattaches any agent.
//! For about 3–7 minutes every live session shows idle and the daemon reports 0 live agents,
//! while the agents keep working ... Fix: reattach running and waiting sessions first, from a
//! small index, and load closed or idle sessions' logs lazily").
//!
//! The harness: a daemon starts `ACPMUX_REATTACH_LIVE` chats whose turns wait on a FIFO, stops
//! the way an update stops it (their agents outlive it), and the store gets
//! `ACPMUX_REATTACH_CLOSED` closed and `ACPMUX_REATTACH_IDLE` idle chats with
//! `ACPMUX_REATTACH_RECORDS` records each. `ACPMUX_TEST_SCAN_DELAY_MS` (debug builds) holds
//! each log scan of the store, as a slow disk or a long log does, and `ACPMUX_TEST_HOLD_LOG_PASS`
//! holds the background pass over the other chats' logs until the test releases it: the live
//! agents must reattach, and an idle chat must open, while that pass cannot read a log. That
//! order holds under any load; a wall-clock budget did not (the full run on a loaded gate host
//! took 11.4 s against 4 s with the order right). The test prints `acpmux-reattach: {...}`: the
//! time from the daemon's start to every live agent reattached (each live chat shows its turn
//! and `liveAgents` counts it), and how long an idle chat's first open took. A bench run that
//! sets `ACPMUX_REATTACH_BUDGET_MS` or `ACPMUX_REATTACH_OPEN_BUDGET_MS` also checks those times.

use super::*;
use acpmux::config::{Config, StoreMode};
use acpmux::store::{EventRecord, META_SCHEMA, SessionMeta};

fn env_or(name: &str, default: u64) -> u64 {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
}

fn record(seq: u64, dir: &str, kind: &str, msg: Value) -> EventRecord {
    EventRecord {
        seq,
        at: 1_791_540_000_000 + seq,
        dir: dir.into(),
        kind: kind.into(),
        msg,
        host_seq: None,
    }
}

/// Writes a stored chat with `records` records: turns of agent output, each settled, so a
/// restart finds nothing to resume in it.
fn stored_chat(store: &dyn acpmux::store::Store, id: &str, cwd: &Path, status: &str, records: u64) {
    let chunk = "x".repeat(240);
    let mut seq = 0;
    while seq < records {
        let turn = format!("t-{seq}");
        seq += 1;
        store.append(id, &record(seq, "mux", "turn_started", json!({"turnId": turn, "promptId": format!("p-{seq}"), "prompt": "go", "client": "cli"}))).unwrap();
        for _ in 0..48 {
            seq += 1;
            let update = json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": chunk}});
            let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": id, "update": update}});
            store.append(id, &record(seq, "in", "update", msg)).unwrap();
        }
        seq += 1;
        store
            .append(
                id,
                &record(seq, "mux", "turn_result", json!({"turnId": turn, "status": "completed"})),
            )
            .unwrap();
    }
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": META_SCHEMA, "id": id, "name": id, "harness": "fake", "cwd": cwd,
        "status": status, "createdAt": 1, "updatedAt": 1, "lastSeq": seq, "eventCount": seq,
    }))
    .unwrap();
    store.save(&meta).unwrap();
}

/// Every row of `_acpmux/sessions`, page by page: with no `limit` a reply is one page that fits
/// the message budget (about 530 of these rows), and a live chat on the next page was not seen
/// until rows moved (the old test's 11.4 s "reattach" on a loaded gate host).
async fn every_session(rpc: &mut Rpc) -> Vec<Value> {
    let mut rows = Vec::new();
    let mut params = json!({});
    loop {
        let page = rpc.call("_acpmux/sessions", params.clone()).await;
        rows.extend(page["sessions"].as_array().into_iter().flatten().cloned());
        match page["nextCursor"].as_str() {
            Some(next) => params["cursor"] = json!(next),
            None => return rows,
        }
    }
}

/// Live chats reattach within the budget however many other chats the store holds, and an
/// idle chat opened while the rest still load answers without waiting for them.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_restart_reattaches_live_agents_before_reading_the_other_chats_logs() {
    let live = env_or("ACPMUX_REATTACH_LIVE", 3) as usize;
    let idle = env_or("ACPMUX_REATTACH_IDLE", 100);
    let closed = env_or("ACPMUX_REATTACH_CLOSED", 450);
    let records = env_or("ACPMUX_REATTACH_RECORDS", 500);
    let scan_delay_ms = env_or("ACPMUX_REATTACH_SCAN_DELAY_MS", 100);
    // A bench's budgets, checked only when it sets them: a correctness run checks the order.
    let budget_ms: Option<u128> =
        std::env::var("ACPMUX_REATTACH_BUDGET_MS").ok().and_then(|v| v.parse().ok());
    let open_budget_ms: Option<u128> =
        std::env::var("ACPMUX_REATTACH_OPEN_BUDGET_MS").ok().and_then(|v| v.parse().ok());

    let mut daemon = Daemon::new("rt", "approve-all");
    let mut live_ids = Vec::new();
    let mut clients = Vec::new();
    for _ in 0..live {
        let mut rpc = daemon.rpc().await;
        let created = rpc.call("session/new", json!({"cwd": daemon.home, "mcpServers": []})).await;
        let session = created["sessionId"].as_str().unwrap().to_owned();
        let gate = daemon.home.join(format!("gate-{session}"));
        make_fifo(&gate);
        let text = format!("gate: {}", gate.display());
        rpc.send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": text}]}),
        )
        .await;
        daemon.wait_event(&session, "before-gate chunk", |e| {
            e["msg"]["params"]["update"]["content"]["text"] == "before-gate"
        });
        live_ids.push(session);
        clients.push(rpc);
    }
    daemon.sigterm();
    drop(clients);

    let mut cfg: Config = serde_json::from_value(json!({})).unwrap();
    cfg.store.mode = StoreMode::Local;
    let mut idle_ids = Vec::new();
    {
        let store = acpmux::store::open(&cfg.store, &daemon.home).unwrap();
        for i in 0..closed {
            let id = format!("01a15800-0000-7000-8000-{i:012}");
            stored_chat(&*store, &id, &daemon.home, "closed", records);
        }
        for i in 0..idle {
            let id = format!("01a15800-0000-7000-9000-{i:012}");
            stored_chat(&*store, &id, &daemon.home, "idle", records);
            idle_ids.push(id);
        }
        store.flush().unwrap();
    }

    // The background pass over the other chats' logs waits until the test releases it.
    let hold = daemon.home.join("log-pass-hold");
    std::fs::write(&hold, b"").unwrap();
    daemon.env = vec![
        ("ACPMUX_TEST_SCAN_DELAY_MS".into(), scan_delay_ms.to_string()),
        ("ACPMUX_TEST_HOLD_LOG_PASS".into(), hold.display().to_string()),
    ];
    let started = Instant::now();
    daemon.start();
    let ready_ms = started.elapsed().as_millis();
    let mut rpc = daemon.rpc().await;
    // Short of the seam's 120 s bound: a reattach that waits for the other chats' logs never
    // comes before it.
    let deadline = Instant::now() + Duration::from_secs(100);
    let reattach_ms = loop {
        let status = rpc.call("_acpmux/status", json!({})).await;
        let all = every_session(&mut rpc).await;
        let running = live_ids
            .iter()
            .filter(|id| {
                all.iter().any(|s| {
                    s["sessionId"] == id.as_str() && !s["turn"].is_null() && s["status"] != "idle"
                })
            })
            .count();
        if status["liveAgents"].as_u64() == Some(live as u64) && running == live {
            break started.elapsed().as_millis();
        }
        assert!(
            Instant::now() < deadline,
            "the live agents waited for the other chats' logs to reattach: {status:#} {:#}",
            Value::Array(
                all.iter()
                    .filter(|s| live_ids.iter().any(|id| s["sessionId"] == id.as_str()))
                    .cloned()
                    .collect()
            )
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    };
    // An idle chat's first open, while the pass over the other logs is still held: it reads
    // its own.
    let last_idle = idle_ids.last().cloned().unwrap_or_else(|| live_ids[0].clone());
    let opened = Instant::now();
    let attached = rpc.call("_acpmux/attach", json!({"sessionId": last_idle, "limit": 0})).await;
    let open_ms = opened.elapsed().as_millis();
    assert!(attached["session"]["queue"].is_array(), "{attached:#}");
    println!(
        "acpmux-reattach: {}",
        json!({"live": live, "idle": idle, "closed": closed, "records_per_chat": records,
               "scan_delay_ms": scan_delay_ms, "ready_ms": ready_ms, "reattach_ms": reattach_ms,
               "idle_open_ms": open_ms, "budget_ms": budget_ms})
    );
    // The pass reached the hold, so the order above was proven, not passed by a daemon that
    // reads no other log.
    let reached = daemon.home.join("log-pass-hold.reached");
    daemon.wait_event(&live_ids[0], "the held pass over the other logs", |_| reached.exists());
    std::fs::remove_file(&hold).unwrap();

    // The adopted turns still end normally.
    for id in &live_ids {
        std::fs::write(daemon.home.join(format!("gate-{id}")), b"go").unwrap();
    }
    for id in &live_ids {
        daemon.wait_event(id, "turn_result", |e| {
            e["kind"] == "turn_result" && e["msg"]["status"] == "completed"
        });
    }
    if let Some(budget_ms) = budget_ms {
        assert!(
            reattach_ms <= budget_ms,
            "the live agents reattached {reattach_ms} ms after the start over {closed} closed and {idle} idle chats (budget {budget_ms} ms)"
        );
    }
    if let Some(open_budget_ms) = open_budget_ms {
        assert!(
            open_ms <= open_budget_ms,
            "an idle chat's first open took {open_ms} ms while the other logs loaded (budget {open_budget_ms} ms)"
        );
    }
}

/// Starts a chat whose turn waits on a FIFO and stops the daemon the way an update does (the
/// agent outlives it); the next start holds its log load and adoption 3 s
/// (`ACPMUX_TEST_DELAY_LOAD_LOGS_MS`). Returns the chat and its gate.
pub(super) async fn kept_turn(daemon: &mut Daemon) -> (String, PathBuf) {
    let mut rpc = daemon.rpc().await;
    let created = rpc.call("session/new", json!({"cwd": daemon.home, "mcpServers": []})).await;
    let session = created["sessionId"].as_str().unwrap().to_owned();
    let gate = daemon.home.join(format!("gate-{session}"));
    make_fifo(&gate);
    let text = format!("gate: {}", gate.display());
    rpc.send(
        "session/prompt",
        json!({"sessionId": session, "prompt": [{"type": "text", "text": text}]}),
    )
    .await;
    daemon.wait_event(&session, "before-gate chunk", |e| {
        e["msg"]["params"]["update"]["content"]["text"] == "before-gate"
    });
    daemon.sigterm();
    drop(rpc);
    daemon.env = vec![("ACPMUX_TEST_DELAY_LOAD_LOGS_MS".into(), "3000".into())];
    (session, gate)
}

/// The seq of the first record `pred` accepts.
fn seq_of(events: &[Value], pred: impl Fn(&Value) -> bool) -> Option<u64> {
    events.iter().find(|e| pred(e)).and_then(|e| e["seq"].as_u64())
}

/// A prompt sent to a chat whose agent still runs, while the restarted daemon has not adopted
/// it yet, waits for adoption and queues behind the turn adoption recovers. Read on demand
/// before adoption, its chat's log let it take the turn first, and it went to the agent while
/// the recovered turn still ran (review of the lazy load).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_prompt_sent_before_adoption_queues_behind_the_adopted_turn() {
    let mut daemon = Daemon::new("rq", "approve-all");
    let (session, gate) = kept_turn(&mut daemon).await;
    let cut = daemon
        .events(&session)
        .into_iter()
        .find(|e| e["kind"] == "turn_started")
        .and_then(|e| e["msg"]["turnId"].as_str().map(str::to_owned))
        .expect("the gated turn started");
    daemon.start();
    let mut rpc = daemon.rpc().await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "after adoption"}],
                        "_meta": {"acpmux": {"promptId": "p-after"}}});
    rpc.send("session/prompt", prompt).await;
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    tokio::time::sleep(Duration::from_millis(500)).await;
    std::fs::write(&gate, b"go").unwrap();
    daemon.wait_event(&session, "p-after's turn result", |e| {
        e["kind"] == "turn_result" && e["msg"]["promptId"] == "p-after"
    });
    let events = daemon.events(&session);
    let ended =
        seq_of(&events, |e| e["kind"] == "turn_result" && e["msg"]["turnId"] == cut.as_str())
            .expect("the adopted turn ended");
    let started =
        seq_of(&events, |e| e["kind"] == "turn_started" && e["msg"]["promptId"] == "p-after")
            .expect("p-after started");
    assert!(
        started > ended,
        "p-after started (seq {started}) before the adopted turn ended (seq {ended})"
    );
}

/// A chat whose agent host ran when the restarted daemon read its index, and ended before
/// adoption reached it: the chat does not stay "running" with no agent. Its cut turn settles
/// `outcome_unknown` and its continuation runs, as for any chat whose agent died with the daemon.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_host_that_ends_before_adoption_settles_its_chat() {
    let mut daemon = Daemon::new("rd", "approve-all");
    let (session, _gate) = kept_turn(&mut daemon).await;
    let record: Value = serde_json::from_slice(
        &std::fs::read(daemon.home.join("hosts").join(format!("{session}.json"))).unwrap(),
    )
    .unwrap();
    daemon.start();
    let mut rpc = daemon.rpc().await;
    let listed = rpc.call("_acpmux/sessions", json!({})).await;
    let entry = listed["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["sessionId"] == session.as_str())
        .cloned();
    assert_eq!(entry.as_ref().map(|e| e["status"].clone()), Some(json!("running")), "{entry:?}");
    // The host and its agent end inside the 3 s hold, before adoption.
    for pid in [record["harness_pid"].as_i64(), record["host_pid"].as_i64()].into_iter().flatten() {
        // SAFETY: process groups this test's daemon created.
        unsafe { libc::killpg(pid as i32, libc::SIGKILL) };
    }
    // Its log is read on demand while it still counts as hosted (no cut turn settled then),
    // and a prompt comes before adoption: the settling after adoption still settles the cut
    // turn, and its continuation runs ahead of the prompt.
    rpc.call("_acpmux/info", json!({"sessionId": session})).await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "after the settle"}],
                        "_meta": {"acpmux": {"promptId": "p-new"}}});
    rpc.send("session/prompt", prompt).await;
    daemon.wait_event(&session, "outcome_unknown", |e| {
        e["kind"] == "turn_result" && e["msg"]["detail"] == "outcome_unknown"
    });
    daemon.wait_event(&session, "p-new's turn result", |e| {
        e["kind"] == "turn_result" && e["msg"]["promptId"] == "p-new"
    });
    let events = daemon.events(&session);
    let resumed = |e: &Value| e["msg"]["promptId"].as_str().is_some_and(|p| p.contains("~resume-"));
    let continued = seq_of(&events, |e| e["kind"] == "turn_started" && resumed(e))
        .expect("the continuation started");
    let new = seq_of(&events, |e| e["kind"] == "turn_started" && e["msg"]["promptId"] == "p-new")
        .expect("p-new started");
    assert!(continued < new, "p-new (seq {new}) ran ahead of the continuation (seq {continued})");
}

/// Same workload before/after: 300 stored chats, 25 actual hosted agents. Run explicitly on
/// the Linux pool with `--test durable_agents startup_latency_300_chats -- --ignored --nocapture`.
/// No injected delays: these timings measure filesystem checks, log scans and adoption.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "startup performance harness; run on the Linux pool"]
async fn startup_latency_300_chats() {
    let mut daemon = Daemon::new("latency", "approve-all");
    let mut live_ids = Vec::new();
    let mut clients = Vec::new();
    for _ in 0..25 {
        let mut rpc = daemon.rpc().await;
        let created = rpc.call("session/new", json!({"cwd": daemon.home, "mcpServers": []})).await;
        let id = created["sessionId"].as_str().unwrap().to_owned();
        let gate = daemon.home.join(format!("gate-{id}"));
        make_fifo(&gate);
        rpc.send(
            "session/prompt",
            json!({"sessionId": id, "prompt": [{"type": "text", "text": format!("gate: {}", gate.display())}]}),
        )
        .await;
        daemon.wait_event(&id, "before-gate", |e| chunk(e, "before-gate"));
        live_ids.push(id);
        clients.push(rpc);
    }
    daemon.sigterm();
    drop(clients);
    let mut cfg: Config = serde_json::from_value(json!({})).unwrap();
    cfg.store.mode = StoreMode::Local;
    let store_list_ms = {
        let store = acpmux::store::open(&cfg.store, &daemon.home).unwrap();
        for i in 0..275 {
            let id = format!("01a15800-0000-7000-9000-{i:012}");
            stored_chat(&*store, &id, &daemon.home, "idle", 500);
        }
        store.flush().unwrap();
        let listed = Instant::now();
        assert_eq!(store.list().unwrap().len(), 300);
        listed.elapsed().as_millis()
    };
    let started = Instant::now();
    daemon.start();
    let ready_line_ms = started.elapsed().as_millis();
    let mut rpc = daemon.rpc().await;
    let first_status = rpc.call("_acpmux/status", json!({})).await;
    let status_ms = started.elapsed().as_millis();
    let chosen = live_ids.last().unwrap();
    let attached = rpc.call("_acpmux/attach", json!({"sessionId": chosen, "limit": 0})).await;
    let first_attach_ms = started.elapsed().as_millis();
    assert_eq!(attached["session"]["sessionId"].as_str(), Some(chosen.as_str()));
    // Bounded test observation, not a daemon polling worker: stop once ready or fail in 120 s.
    let (startup_ms, adopted_ms) = tokio::time::timeout(Duration::from_secs(120), async {
        let mut startup_ms = (first_status["ready"] == true).then_some(status_ms);
        let mut adopted_ms = (first_status["liveAgents"] == 25).then_some(status_ms);
        let mut status = first_status;
        let mut ticks = tokio::time::interval(Duration::from_millis(20));
        loop {
            let elapsed = started.elapsed().as_millis();
            if status["ready"] == true {
                startup_ms.get_or_insert(elapsed);
            }
            if status["liveAgents"] == 25 {
                adopted_ms.get_or_insert(elapsed);
            }
            if let (Some(startup), Some(adopted)) = (startup_ms, adopted_ms) {
                break (startup, adopted);
            }
            ticks.tick().await;
            status = rpc.call("_acpmux/status", json!({})).await;
        }
    })
    .await
    .expect("startup completed within the harness deadline");
    println!(
        "acpmux-startup-latency: {}",
        json!({"sessions": 300, "hosted": 25, "idle_records_each": 500,
               "ready_line_ms": ready_line_ms, "status_ms": status_ms,
               "first_attach_ms": first_attach_ms, "startup_ms": startup_ms,
               "adopted_ms": adopted_ms, "store_list_ms": store_list_ms})
    );
    for id in &live_ids {
        std::fs::write(daemon.home.join(format!("gate-{id}")), b"go").unwrap();
    }
    for id in &live_ids {
        daemon.wait_event(id, "completed turn", |e| {
            e["kind"] == "turn_result" && e["msg"]["status"] == "completed"
        });
    }
}

/// The pane reads permission groups alongside attach on restart. Both reads must answer
/// for the chosen chat while the rest of the session index is still loading.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn antigravity_permission_groups_restore_while_the_store_is_loading() {
    let mut daemon = Daemon::new("restore-asks", "ask");
    daemon.sigterm();
    let id = "01a15800-0000-7000-9000-000000000017";
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    {
        let store = acpmux::store::open(&cfg.store, &daemon.home).unwrap();
        stored_chat(&*store, id, &daemon.home, "idle", 5_000);
        let mut meta = store.load(id).unwrap().unwrap();
        meta.harness = "antigravity".into();
        store.save(&meta).unwrap();
        store.flush().unwrap();
    }
    daemon.env = vec![("ACPMUX_TEST_DELAY_LOAD_STORE_MS".into(), "5000".into())];
    let started = Instant::now();
    daemon.start();
    let mut chat = daemon.rpc().await;
    let mut permissions = daemon.rpc().await;
    let status = chat.call("_acpmux/status", json!({})).await;
    assert_eq!(status["loading"]["phase"], "loading-store", "{status}");
    let (attached, groups) = tokio::join!(
        chat.call("_acpmux/attach", json!({"sessionId": id, "waitLogs": false, "limit": 20})),
        permissions.call("_acpmux/permission_groups", json!({"sessionId": id})),
    );
    let restore_ms = started.elapsed().as_millis();
    let status = chat.call("_acpmux/status", json!({})).await;
    println!("antigravity restore: attach and permission groups in {restore_ms} ms");
    assert_eq!(attached["session"]["sessionId"], id);
    assert_eq!(groups["groups"], json!([]));
    assert_eq!(groups["chatAllowance"]["active"], false);
    assert_eq!(status["loading"]["phase"], "loading-store", "restore waited for the index");
}

/// Socket readiness includes serving status and one chosen chat while the bulk metadata
/// reader is deliberately held. The fixture's live agent survives the restart throughout.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn status_and_attach_answer_while_the_session_store_is_loading() {
    let mut daemon = Daemon::new("store-loading", "approve-all");
    let (session, gate) = kept_turn(&mut daemon).await;
    daemon.env = vec![("ACPMUX_TEST_DELAY_LOAD_STORE_MS".into(), "5000".into())];
    let started = Instant::now();
    daemon.start();
    let mut rpc = daemon.rpc().await;
    let status = rpc.call("_acpmux/status", json!({})).await;
    assert!(started.elapsed() < Duration::from_secs(3), "status waited for the whole store");
    assert_eq!(status["loading"]["phase"], "loading-store", "{status:#}");
    let initialized = rpc.call("initialize", json!({"protocolVersion": 1})).await;
    assert_eq!(initialized["protocolVersion"], 1);
    let attached = rpc.call("_acpmux/attach", json!({"sessionId": session, "limit": 20})).await;
    assert_eq!(attached["session"]["sessionId"], session);
    assert!(started.elapsed() < Duration::from_secs(3), "attach waited for unrelated metadata");
    std::fs::write(&gate, b"go").unwrap();
    daemon.wait_event(&session, "completed turn after adoption", |e| {
        e["kind"] == "turn_result" && e["msg"]["status"] == "completed"
    });
}

/// The phases of a restart, for `ACPMUX_PHASES_HOSTED` live chats (their agents outlive the
/// daemon) and `ACPMUX_PHASES_IDLE` stored idle chats of 500 records, restarted
/// `ACPMUX_PHASES_RUNS` times (default 5; the agents keep running through every restart). Each
/// run prints `acpmux-restart-phases: {...}`, in ms from the daemon's spawn: the ready line
/// (socket accepting), the first status, the first attach of a restored live chat and of a
/// stored idle one (with the daemon's own loading phase when each was answered), and when
/// adoption ended (`liveAgents`) and startup ended, with the daemon's own start phases
/// (`gauges.startup`). Run on the Linux pool with
/// `--test durable_agents restart_phases -- --ignored --nocapture`.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "startup performance harness; run on the Linux pool"]
async fn restart_phases() {
    let hosted = env_or("ACPMUX_PHASES_HOSTED", 10) as usize;
    let idle = env_or("ACPMUX_PHASES_IDLE", 0);
    let runs = env_or("ACPMUX_PHASES_RUNS", 5);
    let mut daemon = Daemon::new("phases", "approve-all");
    let mut live_ids = Vec::new();
    for _ in 0..hosted {
        let mut rpc = daemon.rpc().await;
        let created = rpc.call("session/new", json!({"cwd": daemon.home, "mcpServers": []})).await;
        let id = created["sessionId"].as_str().unwrap().to_owned();
        let gate = daemon.home.join(format!("gate-{id}"));
        make_fifo(&gate);
        rpc.send(
            "session/prompt",
            json!({"sessionId": id, "prompt": [{"type": "text", "text": format!("gate: {}", gate.display())}]}),
        )
        .await;
        daemon.wait_event(&id, "before-gate", |e| chunk(e, "before-gate"));
        live_ids.push(id);
    }
    daemon.sigterm();
    let mut cfg: Config = serde_json::from_value(json!({})).unwrap();
    cfg.store.mode = StoreMode::Local;
    let idle_id = format!("01a15800-0000-7000-9000-{:012}", 0);
    {
        let store = acpmux::store::open(&cfg.store, &daemon.home).unwrap();
        for i in 0..idle {
            let id = format!("01a15800-0000-7000-9000-{i:012}");
            stored_chat(&*store, &id, &daemon.home, "idle", 500);
        }
        store.flush().unwrap();
    }
    for run in 0..runs {
        let started = Instant::now();
        daemon.start();
        let ready_line_ms = started.elapsed().as_millis();
        let mut rpc = daemon.rpc().await;
        let first_status = rpc.call("_acpmux/status", json!({})).await;
        let status_ms = started.elapsed().as_millis();
        let mut hosted_attach = Value::Null;
        if let Some(chosen) = live_ids.last() {
            let mut attached =
                rpc.call("_acpmux/attach", json!({"sessionId": chosen, "limit": 20})).await;
            assert_eq!(attached["session"]["sessionId"].as_str(), Some(chosen.as_str()));
            let at = started.elapsed().as_millis();
            let events = attached["events"].as_array().map_or(0, Vec::len);
            let _ = attached.take();
            let during = rpc.call("_acpmux/status", json!({})).await;
            hosted_attach = json!({"ms": at, "events": events,
                "adopted_when_asked": first_status["liveAgents"] == hosted,
                "loading_after": during["loading"]["phase"]});
        }
        let mut idle_attach = Value::Null;
        if idle > 0 {
            let attached =
                rpc.call("_acpmux/attach", json!({"sessionId": idle_id, "limit": 20})).await;
            assert_eq!(attached["session"]["sessionId"].as_str(), Some(idle_id.as_str()));
            idle_attach = json!({"ms": started.elapsed().as_millis(),
                "events": attached["events"].as_array().map_or(0, Vec::len)});
        }
        let (startup_ms, adopted_ms, phases) =
            tokio::time::timeout(Duration::from_secs(300), async {
                let mut startup_ms = None;
                let mut adopted_ms = None;
                let mut status = first_status;
                let mut ticks = tokio::time::interval(Duration::from_millis(10));
                loop {
                    let elapsed = started.elapsed().as_millis();
                    if status["ready"] == true {
                        startup_ms.get_or_insert(elapsed);
                    }
                    if status["liveAgents"] == hosted {
                        adopted_ms.get_or_insert(elapsed);
                    }
                    if let (Some(startup), Some(adopted)) = (startup_ms, adopted_ms) {
                        break (startup, adopted, status["gauges"]["startup"].clone());
                    }
                    ticks.tick().await;
                    status = rpc.call("_acpmux/status", json!({})).await;
                }
            })
            .await
            .expect("startup completed within the harness deadline");
        println!(
            "acpmux-restart-phases: {}",
            json!({"run": run, "hosted": hosted, "idle": idle, "ready_line_ms": ready_line_ms,
                   "status_ms": status_ms, "hosted_attach": hosted_attach,
                   "idle_attach": idle_attach, "adopted_ms": adopted_ms,
                   "startup_ms": startup_ms})
        );
        // The daemon's own start phases, one line apart so a log that cuts long lines keeps both.
        let ends: Vec<String> = phases
            .as_array()
            .into_iter()
            .flatten()
            .map(|p| format!("{}={}", p["name"].as_str().unwrap_or("?"), p["atMs"]))
            .collect();
        println!("acpmux-restart-gauges: run={run} hosted={hosted} idle={idle} {}", ends.join(";"));
        drop(rpc);
        daemon.sigterm();
    }
    for id in &live_ids {
        std::fs::write(daemon.home.join(format!("gate-{id}")), b"go").unwrap();
    }
}
