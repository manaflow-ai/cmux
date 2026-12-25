//! The hand's one outbound socket: `wss://<api>/v1/hands/<id>/socket` with
//! `Authorization: Bearer <key>`.
//!
//! Frames are JSON text:
//!   Cloud -> hand  {"t":"req","id","action","params"}        a request
//!                  {"t":"approval","id","allow"}             the owner's answer to an `approve`
//!   hand -> Cloud  {"t":"hello", ...}                        once per connection
//!                  {"t":"res","id","ok":true,"value"} | {"t":"res","id","ok":false,"error"}
//!                  {"t":"approve","id","req","summary"}      mac profile: ask the owner
//!                  {"t":"event","session","seq","event"}     agent session events
//! Requests run at the same time; each answer names its request id.
//! A dropped socket reconnects with backoff; agent sessions keep running
//! in the acpmux daemon, and their events can be paged with agent.events.

use super::agent::{Agents, HARNESSES};
use super::config::HandConfig;
use super::requests::{Ctx, handle};
use super::{HandError, pair};
use anyhow::Result;
use futures_util::{FutureExt, SinkExt, StreamExt};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::{mpsc, oneshot};
use tokio_tungstenite::tungstenite::Message as Ws;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

/// How long an owner approval may take before the request is refused.
const APPROVAL_TIMEOUT: Duration = Duration::from_secs(600);
const MAX_BACKOFF: Duration = Duration::from_secs(60);
const KEEPALIVE: Duration = Duration::from_secs(30);
const KEEPALIVE_DEAD: Duration = Duration::from_secs(95);
/// Close codes the Cloud uses when the key is wrong or the hand was removed.
const CLOSE_REVOKED: [u16; 2] = [4401, 4403];

type Approvals = Arc<Mutex<HashMap<String, oneshot::Sender<bool>>>>;

fn socket_url(cfg: &HandConfig) -> String {
    let ws = cfg.api.replacen("https://", "wss://", 1).replacen("http://", "ws://", 1);
    format!("{ws}/v1/hands/{}/socket", cfg.hand)
}

pub async fn run(cfg: HandConfig) -> Result<()> {
    // Keep machine consent bound to the enrolled machine, not the hand's
    // separate agent-daemon state directory installed below.
    crate::machine_record::retain_machine_consent_home();
    // First: every acpmux path below (gateway routes, the agent daemon) is the hand's own.
    super::daemon::use_hand_home()?;
    // The hand holds a person key in memory: no same-uid agent may read it (Linux).
    #[cfg(unix)]
    if let Err(e) = crate::daemon_parts::not_dumpable() {
        anyhow::bail!("the hand cannot protect its person key: {e}");
    }
    pair::check_api(&cfg.api)?;
    // A sandbox starts its agent daemon now, so the first agent.start does not wait for it (about 1.3 s).
    if cfg.profile == super::config::Profile::Sandbox {
        tokio::spawn(async {
            let _ = super::daemon::connect().await;
        });
    }
    // One running hand per hand home: a second copy (a service plus a manual
    // run) would take turns replacing each other's socket.
    let _lock = single_instance()?;
    // One-run gateway routes whose token expired while the hand was down.
    super::gateway::sweep().await;
    let _ = rustls::crypto::ring::default_provider().install_default();
    let cfg = Arc::new(cfg);
    let agents = Agents::default();
    // Outbound frames survive a reconnect: events queue here while offline.
    let (out_tx, out_rx) = mpsc::channel::<Value>(4096);
    let mut outbox = Outbox { rx: out_rx, pending: None };
    // Pending owner approvals outlive a reconnect: the answer may come on the next socket.
    let approvals: Approvals = Arc::default();
    // The hand's agents run on its own keyed acpmux daemon (daemon.rs), so its
    // connection is the proven person that answers their permission prompts.
    agents.set_ask(owner_ask(&out_tx, &approvals));
    // A supervised task that cannot go on ends the hand, so its service starts it again; its
    // agents keep running in the hand's acpmux daemon (`crate::supervise`).
    let fatal = crate::supervise::Fatal::default();
    let _sweeper = idle_sweeper(agents.clone(), IDLE_SWEEP, &fatal);
    let mut network = crate::peer::network::changes();
    let mut backoff = Duration::from_secs(1);
    loop {
        let mut connected = false;
        let ended = tokio::select! {
            why = fatal.raised() => anyhow::bail!("hand: {why}; exiting so it starts again"),
            ended = serve(&cfg, &agents, &approvals, &out_tx, &mut outbox, &mut network, &mut connected) => ended,
        };
        let retry_on_net = !matches!(ended, Err(Ended::Revoked(_)));
        // A link that came up starts the backoff again (a long-lived hand does not drift to the maximum).
        if connected && retry_on_net {
            backoff = Duration::from_secs(1);
        }
        match ended {
            Ok(()) => backoff = Duration::from_secs(1),
            Err(Ended::Revoked(code)) => {
                eprintln!(
                    "hand: the Cloud refused this hand (close {code}: a removed hand, a wrong key or a profile that does not match its pairing); pair it again. Retrying in 10 min."
                );
                backoff = Duration::from_secs(600);
            }
            Err(Ended::Failed(e)) => {
                eprintln!("hand: connection failed: {e}");
            }
            Err(Ended::Resumed) => {
                // The machine slept (a paused sandbox resumed): reconnect at once.
                eprintln!("hand: the machine was suspended; connecting again");
                continue;
            }
        }
        // A bounded, intentional delay between reconnects (not synchronization); a kernel
        // network change ends a non-revoked backoff early so wake from sleep dials immediately.
        tokio::select! {
            why = fatal.raised() => anyhow::bail!("hand: {why}; exiting so it starts again"),
            () = crate::peer::network::changed(&mut network), if retry_on_net => {
                backoff = Duration::from_secs(1);
                continue;
            }
            () = tokio::time::sleep(backoff) => {}
        }
        backoff = (backoff * 2).min(MAX_BACKOFF).max(Duration::from_secs(1));
    }
}

/// How often the hand stops its agents idle past their limit (`Agents::stop_idle`).
const IDLE_SWEEP: Duration = Duration::from_secs(60);

/// Stops `agents` idle past their limit every `every` while any session is active, parking with
/// zero wakeups while none exist. Supervised: a sweep that panics starts the sweeper again;
/// before, the panic ended it and idle agents ran until the hand restarted.
fn idle_sweeper(
    agents: Agents,
    every: Duration,
    fatal: &crate::supervise::Fatal,
) -> tokio::task::JoinHandle<()> {
    crate::supervise::restarting("hand idle sweep", fatal, move || {
        let idle = agents.clone();
        async move {
            run_idle_sweep_loop(idle, every, true).await;
        }
    })
}

async fn run_idle_sweep_loop(idle: Agents, every: Duration, supervised: bool) {
    let mut tick = tokio::time::interval(every);
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let wake = idle.session_wake();
    loop {
        if !idle.has_sessions() {
            let notified = wake.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if !idle.has_sessions() {
                notified.await;
                tick.reset();
                continue;
            }
        }
        tick.tick().await;
        if !idle.has_sessions() {
            continue;
        }
        if supervised {
            crate::supervise::panic_point("hand idle sweep", "");
        }
        #[cfg(all(test, acpmux_tests_rest))]
        idle.note_sweep_for_test();
        idle.stop_idle().await;
    }
}

/// An agent's permission prompt goes to the owner as an `approve` frame (the
/// Cloud approval flow); no answer before APPROVAL_TIMEOUT is a refusal.
fn owner_ask(out: &mpsc::Sender<Value>, approvals: &Approvals) -> super::agent::Ask {
    let (out, approvals) = (out.clone(), approvals.clone());
    Arc::new(move |summary: Value| {
        let (out, approvals) = (out.clone(), approvals.clone());
        Box::pin(async move {
            let aid = uuid::Uuid::now_v7().to_string();
            let (tx, rx) = oneshot::channel();
            approvals
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .insert(aid.clone(), tx);
            let req = summary.get("session").cloned().unwrap_or(Value::Null);
            if out
                .send(json!({ "t": "approve", "id": aid, "req": req, "summary": summary }))
                .await
                .is_err()
            {
                return false;
            }
            match tokio::time::timeout(APPROVAL_TIMEOUT, rx).await {
                Ok(Ok(allow)) => allow,
                _ => {
                    approvals
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .remove(&aid);
                    // The Cloud closes the row: a later answer would change nothing here.
                    let _ = out.send(json!({ "t": "approval-expired", "id": aid })).await;
                    false
                }
            }
        })
    })
}

/// An exclusive lock on `<hand home>/hand.lock`, held for the process life.
fn single_instance() -> Result<std::fs::File> {
    let path = super::config::home().join("hand.lock");
    let file =
        crate::home_fs::OpenOptions::new().create(true).truncate(false).write(true).open(&path)?;
    #[cfg(unix)]
    {
        use std::os::fd::AsRawFd;
        // SAFETY: flock on a descriptor this function owns.
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            anyhow::bail!(
                "another cmux-hand already runs for {} (lock {})",
                super::config::home().display(),
                path.display()
            );
        }
    }
    Ok(file)
}

#[derive(Debug)]
enum Ended {
    Revoked(u16),
    Failed(String),
    /// The wall clock jumped while the process did not run (the machine was paused): the socket
    /// is gone even when the network did not say so.
    Resumed,
}

/// Whether wall clock moved ahead of monotonic time by at least `SleepWatch::SLACK` (10 s),
/// indicating the machine or VM was suspended/paused since the last check.
fn suspend_jumped(watch: &mut crate::peer_link::SleepWatch) -> bool {
    watch.check().is_some()
}

struct Outbox {
    rx: mpsc::Receiver<Value>,
    /// Unsent `res`/`approve` pulled before a disconnect or suspend jump, kept outside the bounded
    /// channel so a full event queue can never drop it across reconnects.
    pending: Option<Value>,
}

/// Preserves an unsent `res` or `approve` frame across reconnect without depending on a free slot
/// in the bounded outbound channel.
fn stash_reply(pending_out: &mut Option<Value>, frame: Value) {
    if matches!(frame.get("t").and_then(Value::as_str), Some("res" | "approve")) {
        *pending_out = Some(frame);
    }
}

#[derive(Debug)]
enum IncomingAction {
    Continue,
    Reply(Ws),
    End(Ended),
}

struct IncomingCtx<'a> {
    cfg: &'a Arc<HandConfig>,
    agents: &'a Agents,
    out_tx: &'a mpsc::Sender<Value>,
    approvals: &'a Approvals,
}

impl IncomingCtx<'_> {
    fn handle(
        &self,
        last_pong: &mut tokio::time::Instant,
        msg: Option<Result<Ws, tokio_tungstenite::tungstenite::Error>>,
    ) -> IncomingAction {
        match msg {
            None => IncomingAction::End(Ended::Failed("socket closed".into())),
            Some(Err(e)) => IncomingAction::End(Ended::Failed(e.to_string())),
            Some(Ok(Ws::Close(c))) => {
                let code = c.as_ref().map(|c| u16::from(c.code)).unwrap_or(1000);
                if CLOSE_REVOKED.contains(&code) {
                    IncomingAction::End(Ended::Revoked(code))
                } else {
                    IncomingAction::End(Ended::Failed(format!("closed {code}")))
                }
            }
            Some(Ok(Ws::Ping(p))) => IncomingAction::Reply(Ws::Pong(p)),
            Some(Ok(Ws::Text(t))) => {
                *last_pong = tokio::time::Instant::now();
                if t.as_str() != "pong" {
                    on_frame(self.cfg, self.agents, self.out_tx, self.approvals, t.as_str());
                }
                IncomingAction::Continue
            }
            Some(Ok(_)) => IncomingAction::Continue,
        }
    }

    /// Drains already-ready incoming frames before reconnecting on wake so buffered approvals
    /// behind another frame (or when another `select!` branch won) still reach `on_frame` and
    /// `CLOSE_REVOKED` is never masked as `Ended::Resumed`.
    fn drain_ready<S>(&self, source: &mut S, last_pong: &mut tokio::time::Instant) -> Ended
    where
        S: futures_util::Stream<Item = Result<Ws, tokio_tungstenite::tungstenite::Error>> + Unpin,
    {
        for _ in 0..256 {
            let Some(msg) = source.next().now_or_never() else { break };
            match self.handle(last_pong, msg) {
                IncomingAction::Continue | IncomingAction::Reply(_) => {}
                IncomingAction::End(Ended::Revoked(code)) => return Ended::Revoked(code),
                IncomingAction::End(_) => break,
            }
        }
        Ended::Resumed
    }
}

async fn serve(
    cfg: &Arc<HandConfig>,
    agents: &Agents,
    approvals: &Approvals,
    out_tx: &mpsc::Sender<Value>,
    outbox: &mut Outbox,
    network: &mut tokio::sync::watch::Receiver<u64>,
    connected: &mut bool,
) -> Result<(), Ended> {
    let mut req =
        socket_url(cfg).into_client_request().map_err(|e| Ended::Failed(e.to_string()))?;
    req.headers_mut().insert(
        "authorization",
        format!("Bearer {}", cfg.key).parse().map_err(|_| Ended::Failed("bad key".into()))?,
    );
    cmux_build_space::insert(req.headers_mut()).map_err(|e| Ended::Failed(e.to_string()))?;
    let (ws, _) =
        match tokio::time::timeout(Duration::from_secs(20), crate::happy_dial::connect_ws(req))
            .await
        {
            Err(_) => return Err(Ended::Failed("connect timed out".into())),
            Ok(Err(e)) => {
                if let tokio_tungstenite::tungstenite::Error::Http(r) = &e {
                    let status = r.status().as_u16();
                    if matches!(status, 401 | 403) {
                        return Err(Ended::Revoked(status + 4000));
                    }
                }
                return Err(Ended::Failed(e.to_string()));
            }
            Ok(Ok(c)) => c,
        };
    eprintln!("hand: connected as {}", cfg.hand);
    let (mut sink, mut source) = ws.split();
    let hello = json!({
        "t": "hello",
        "version": crate::build_info::VERSION,
        "profile": cfg.profile,
        "roots": cfg.roots,
        "agent_policy": cfg.agent_policy,
        "harnesses": HARNESSES,
        // This hand applies the permission level it gets with each request (policy.rs).
        "caps": ["levels"],
        "os": std::env::consts::OS,
        "arch": std::env::consts::ARCH,
        "hostname": pair::hostname(),
    });
    sink.send(Ws::Text(hello.to_string().into()))
        .await
        .map_err(|e| Ended::Failed(e.to_string()))?;
    // Keepalive: the Cloud answers "ping" with "pong" without waking its object;
    // no pong for KEEPALIVE_DEAD means the path is gone, so reconnect.
    *connected = true;
    if let Some(frame) = outbox.pending.take()
        && let Err(e) = sink.send(Ws::Text(frame.to_string().into())).await
    {
        outbox.pending = Some(frame);
        return Err(Ended::Failed(e.to_string()));
    }
    let mut keepalive = tokio::time::interval(KEEPALIVE);
    keepalive.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut last_pong = tokio::time::Instant::now();
    // Monotonic-vs-wall-clock sleep detection checked on keepalive, I/O, and kernel network
    // change events (`cmux-netwatch`), eliminating the unconditional 2 s suspend-polling timer.
    let mut sleep_watch = crate::peer_link::SleepWatch::now();
    let incoming = IncomingCtx { cfg, agents, out_tx, approvals };
    loop {
        tokio::select! {
            () = crate::peer::network::changed(network) => {
                if suspend_jumped(&mut sleep_watch) {
                    return Err(incoming.drain_ready(&mut source, &mut last_pong));
                }
                keepalive.reset();
                if let Err(e) = sink.send(Ws::Text("ping".into())).await {
                    return Err(Ended::Failed(e.to_string()));
                }
            }
            _ = keepalive.tick() => {
                if suspend_jumped(&mut sleep_watch) {
                    return Err(incoming.drain_ready(&mut source, &mut last_pong));
                }
                if last_pong.elapsed() > KEEPALIVE_DEAD {
                    return Err(Ended::Failed("no keepalive answer".into()));
                }
                if let Err(e) = sink.send(Ws::Text("ping".into())).await {
                    return Err(Ended::Failed(e.to_string()));
                }
            }
            frame = outbox.rx.recv() => {
                let Some(frame) = frame else { return Ok(()) };
                if suspend_jumped(&mut sleep_watch) {
                    stash_reply(&mut outbox.pending, frame);
                    return Err(incoming.drain_ready(&mut source, &mut last_pong));
                }
                if let Err(e) = sink.send(Ws::Text(frame.to_string().into())).await {
                    // Keep the frame for the next connection when it is an answer.
                    stash_reply(&mut outbox.pending, frame);
                    return Err(Ended::Failed(e.to_string()));
                }
            }
            msg = source.next() => {
                let resumed = suspend_jumped(&mut sleep_watch);
                match incoming.handle(&mut last_pong, msg) {
                    IncomingAction::End(Ended::Revoked(code)) => return Err(Ended::Revoked(code)),
                    IncomingAction::End(_) if resumed => return Err(Ended::Resumed),
                    IncomingAction::End(ended) => return Err(ended),
                    IncomingAction::Continue | IncomingAction::Reply(_) if resumed => {
                        return Err(incoming.drain_ready(&mut source, &mut last_pong));
                    }
                    IncomingAction::Continue => {}
                    IncomingAction::Reply(frame) => {
                        let _ = sink.send(frame).await;
                    }
                }
            }
        }
    }
}

fn on_frame(
    cfg: &Arc<HandConfig>,
    agents: &Agents,
    out: &mpsc::Sender<Value>,
    approvals: &Approvals,
    text: &str,
) {
    let Ok(frame) = serde_json::from_str::<Value>(text) else { return };
    match frame.get("t").and_then(Value::as_str) {
        Some("approval") => {
            let id = frame.get("id").and_then(Value::as_str).unwrap_or_default();
            let allow = frame.get("allow") == Some(&Value::Bool(true));
            if let Some(tx) =
                approvals.lock().unwrap_or_else(std::sync::PoisonError::into_inner).remove(id)
            {
                let _ = tx.send(allow);
            }
        }
        Some("req") => {
            let id = frame.get("id").and_then(Value::as_str).unwrap_or_default().to_owned();
            let action = frame.get("action").and_then(Value::as_str).unwrap_or_default().to_owned();
            let params = frame.get("params").cloned().unwrap_or(json!({}));
            let (cfg, agents, out, approvals) =
                (cfg.clone(), agents.clone(), out.clone(), approvals.clone());
            tokio::spawn(async move {
                let ctx = Ctx { cfg: &cfg, agents: &agents, sink: out.clone() };
                let ask_out = out.clone();
                let req_id = id.clone();
                let approve = move |summary: Value| async move {
                    let aid = uuid::Uuid::now_v7().to_string();
                    let (tx, rx) = oneshot::channel();
                    approvals
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .insert(aid.clone(), tx);
                    let q = json!({ "t": "approve", "id": aid, "req": req_id, "summary": summary });
                    if ask_out.send(q).await.is_err() {
                        return Err(HandError::new(
                            "policy.approval_unavailable",
                            "the hand is shutting down",
                        ));
                    }
                    match tokio::time::timeout(APPROVAL_TIMEOUT, rx).await {
                        Ok(Ok(allow)) => Ok(allow),
                        _ => {
                            approvals
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner)
                                .remove(&aid);
                            Ok(false)
                        }
                    }
                };
                let reply = match handle(&ctx, &action, &params, approve).await {
                    Ok(value) => json!({ "t": "res", "id": id, "ok": true, "value": value }),
                    Err(e) => json!({ "t": "res", "id": id, "ok": false, "error": e.to_json() }),
                };
                let _ = out.send(reply).await;
            });
        }
        _ => {}
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "link_sweep_tests.rs"]
mod sweep_tests;
