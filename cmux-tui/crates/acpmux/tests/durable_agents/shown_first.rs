//! A start adopts what a person looks at first (`hub/adopt_order.rs`).
//!
//! On a Mac with 324 running agents (2026-12-06, an app update's relaunch) the start read their
//! logs for 3.6 s and then adopted their hosts for 16 s in the order the records came out of the
//! folder. The chat on screen was reached wherever that order put it.
//!
//! Counts, never times: how many other hosts were adopted before the one on screen, with 2
//! running agents and with `ACPMUX_REATTACH_LIVE` (12 here; a bench run sets 200). The test
//! prints `acpmux-shown-first: {...}` per size.

use super::*;

fn live() -> usize {
    std::env::var("ACPMUX_REATTACH_LIVE").ok().and_then(|v| v.parse().ok()).unwrap_or(12)
}

/// `count` chats, each in a turn that waits on its gate, with the clients that started them.
async fn gated_chats(daemon: &Daemon, count: usize) -> (Vec<String>, Vec<Rpc>) {
    let (mut sessions, mut clients) = (Vec::new(), Vec::new());
    for _ in 0..count {
        let mut rpc = daemon.rpc().await;
        let created = rpc.call("session/new", json!({"cwd": daemon.home, "mcpServers": []})).await;
        let session = created["sessionId"].as_str().unwrap().to_owned();
        let gate = daemon.home.join(format!("gate-{session}"));
        make_fifo(&gate);
        rpc.send(
            "session/prompt",
            json!({"sessionId": session,
            "prompt": [{"type": "text", "text": format!("gate: {}", gate.display())}]}),
        )
        .await;
        daemon.wait_event(&session, "before-gate", |event| chunk(event, "before-gate"));
        sessions.push(session);
        clients.push(rpc);
    }
    (sessions, clients)
}

fn adopted_at(daemon: &Daemon, session: &str) -> Option<u64> {
    daemon
        .events(session)
        .iter()
        .find(|e| e["kind"] == "host_adopted")
        .and_then(|e| e["at"].as_u64())
}

fn open_gates(daemon: &Daemon, sessions: &[String]) {
    for session in sessions {
        std::fs::write(daemon.home.join(format!("gate-{session}")), b"go").unwrap();
    }
}

/// The chat a person's client shows is adopted while the start has not begun its pass (held
/// here at the boundary before the live chats' logs), and no other host is: 0 others before it,
/// beside 2 running agents or beside many. Debug builds only: the hold is a debug seam.
#[cfg(debug_assertions)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_chat_on_screen_is_adopted_before_the_pass_begins() {
    for size in [2, live()] {
        let mut daemon = Daemon::new(&format!("shown-now-{size}"), "approve-all");
        let (sessions, clients) = gated_chats(&daemon, size).await;
        daemon.sigterm();
        drop(clients);
        let hold = daemon.home.join("startup-hold");
        std::fs::write(&hold, b"").unwrap();
        daemon.env = vec![("ACPMUX_TEST_HOLD_STARTUP".into(), hold.display().to_string())];
        daemon.start();
        // The middle one: neither the first nor the last the folder or the list would give.
        let chosen = &sessions[size / 2];
        let mut pane = daemon.rpc().await;
        let attached = pane
            .call("_acpmux/attach", json!({"sessionId": chosen, "visible": true, "limit": 0}))
            .await;
        assert_eq!(attached["session"]["sessionId"].as_str(), Some(chosen.as_str()));
        daemon.wait_event(chosen, "the chat on screen adopted while the start is held", |event| {
            event["kind"] == "host_adopted"
        });
        let others = sessions
            .iter()
            .filter(|session| *session != chosen && adopted_at(&daemon, session).is_some())
            .count();
        println!(
            "acpmux-shown-first: {}",
            json!({"case": "on-screen", "live": size, "others_adopted_before": others})
        );
        assert_eq!(others, 0, "{others} other hosts were adopted before the chat on screen");
        std::fs::remove_file(&hold).unwrap();
        for session in &sessions {
            daemon.wait_event(session, "every host adopted once the start goes on", |event| {
                event["kind"] == "host_adopted"
            });
        }
        // Its stream is live again: the turn the host kept ends on this daemon.
        open_gates(&daemon, &sessions);
        daemon.wait_event(chosen, "the kept turn ends", |event| {
            event["kind"] == "turn_result" && event["msg"]["status"] == "completed"
        });
    }
}

/// With no client connected at all, the start's pass takes the chat a person showed last under
/// the daemon before it first: fewer than the pass's eight others are adopted before it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_pass_begins_with_the_chat_shown_last() {
    let size = live();
    let mut daemon = Daemon::new("shown-last", "approve-all");
    let (sessions, clients) = gated_chats(&daemon, size).await;
    let chosen = &sessions[size / 2];
    let mut pane = daemon.rpc().await;
    pane.call("_acpmux/attach", json!({"sessionId": chosen, "visible": true, "limit": 0})).await;
    daemon.sigterm();
    drop((clients, pane));
    daemon.env.clear();
    daemon.start();
    for session in &sessions {
        daemon.wait_event(session, "every host adopted", |event| event["kind"] == "host_adopted");
    }
    let at = adopted_at(&daemon, chosen).unwrap();
    let before =
        sessions.iter().filter(|s| adopted_at(&daemon, s).is_some_and(|other| other < at)).count();
    println!(
        "acpmux-shown-first: {}",
        json!({"case": "shown-last", "live": size, "others_adopted_before": before})
    );
    assert!(before < 8, "{before} hosts were adopted before the chat shown last");
    open_gates(&daemon, &sessions);
}

/// What a start tells a list watcher: the rows of the chats it changed, counted by chat and by
/// what changed. Prints `acpmux-start-rows: {...}`.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_start_tells_a_watcher_the_rows_it_changed() {
    use acpmux::config::{Config, StoreMode};
    let env = |name: &str, default: usize| {
        std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
    };
    let (live, stored) =
        (env("ACPMUX_REATTACH_LIVE", 12).min(24), env("ACPMUX_REATTACH_IDLE", 120));
    let mut daemon = Daemon::new("start-rows", "approve-all");
    let (sessions, clients) = gated_chats(&daemon, live).await;
    daemon.sigterm();
    drop(clients);
    let mut cfg: Config = serde_json::from_value(json!({})).unwrap();
    cfg.store.mode = StoreMode::Local;
    {
        let store = acpmux::store::open(&cfg.store, &daemon.home).unwrap();
        for i in 0..stored {
            let (kind, status) = if i % 2 == 0 { (8, "closed") } else { (9, "idle") };
            let id = format!("01a15800-0000-7000-{kind}000-{i:012}");
            restart_reattach::stored_chat(&*store, &id, &daemon.home, status, 20);
        }
        store.flush().unwrap();
    }
    daemon.env.clear();
    daemon.start();
    let mut watcher = daemon.rpc().await;
    watcher.send("_acpmux/watch", json!({"enabled": true, "limit": 50})).await;
    let mut status = daemon.rpc().await;
    let mut methods = std::collections::BTreeMap::<String, u64>::new();
    let mut kinds = std::collections::BTreeMap::<String, u64>::new();
    let mut chats = std::collections::BTreeMap::<String, u64>::new();
    let mut bytes = 0usize;
    let deadline = Instant::now() + Duration::from_secs(90);
    let mut ready_since: Option<Instant> = None;
    loop {
        match tokio::time::timeout(Duration::from_millis(200), watcher.lines.next_line()).await {
            Ok(Ok(Some(line))) => {
                let v: Value = serde_json::from_str(&line).unwrap();
                let Some(method) = v["method"].as_str() else { continue };
                *methods.entry(method.to_owned()).or_default() += 1;
                bytes += line.len();
                if method == "_acpmux/session_changed" {
                    let p = &v["params"];
                    *kinds.entry(p["kind"].as_str().unwrap_or("?").to_owned()).or_default() += 1;
                    let id = p["sessionId"].as_str().or(p["session"]["sessionId"].as_str());
                    *chats.entry(id.unwrap_or("?").to_owned()).or_default() += 1;
                }
            }
            Ok(_) => panic!("the watcher's connection closed"),
            Err(_) => {
                let phase =
                    status.call("_acpmux/status", json!({})).await["loading"]["phase"].clone();
                if phase == "ready" {
                    // Two quiet seconds after the start is done.
                    if ready_since.get_or_insert_with(Instant::now).elapsed()
                        > Duration::from_secs(2)
                    {
                        break;
                    }
                } else {
                    ready_since = None;
                }
                assert!(Instant::now() < deadline, "the start did not end: {phase}");
            }
        }
    }
    let not_live = chats.keys().filter(|id| !sessions.contains(id)).count();
    println!(
        "acpmux-start-rows: {}",
        json!({"live": live, "stored": stored, "methods": methods, "kinds": kinds,
               "chats_told": chats.len(), "chats_told_not_live": not_live, "bytes": bytes})
    );
    open_gates(&daemon, &sessions);
}
