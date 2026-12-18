//! Part of `Hub`; see `hub/mod.rs`. A lane on a peer that died tells the session here that
//! started it, once per death (`lane_death_watch.rs` has the rules and why).
//!
//! On unless `ACPMUX_LANE_DEATH_WATCH=0`. A pass runs when the peer rows change (a write to
//! `remote_sessions` wakes it, with passes at most one [`TICK`] apart), when the first row's grace
//! ends (`Watch::next_due`: a row reads dead with no change of its own only then), and one
//! [`TICK`] after a pass that left a notice unsent. With no peers it never wakes: a pass every
//! [`TICK`] woke the idle daemon (daemon_idle, 2026-11-29). One pass reads this daemon's peer rows
//! (`remote_sessions`, kept live by every peer's list stream, and marked `unreachable` when a
//! peer's link drops) and this daemon's live sessions. A machine whose rows read `unreachable`
//! is down only when no other route hears it either (`Hub::answers_elsewhere`: the mesh hub's
//! heartbeat; `Watch::pass`: another row of it that reads alive). A dead row whose starter tag names a
//! session here (its id, its name, or `HOST/NAME` with this machine's name) puts one hub-set
//! prompt in that session's chat, steered into a running turn: `{kind: "lane_death", from,
//! fromName, to, host, why, since, route}`, with the step the product's recovery decision
//! takes next (`death_route::route`) and the command that runs it. Its prompt id is the same
//! for every try of one death, so a resend never doubles it. Rows of this machine's own
//! sessions are not read: a dead lane here is the local reports' (`hub/lane_reports.rs`).
//!
//! Restart intensity (RFD 0181 B8): a lane's [`MAX_DEATHS`]th death within [`WINDOW_MS`] logs
//! `restart-intensity` at warn on every daemon. With `ACPMUX_RESTART_INTENSITY=1` its notice
//! also says to take the work over instead of restarting it; off (the default) the notice is
//! what it was.

use super::*;
use crate::lane_death_watch::{GRACE_MS, KIND, MAX_DEATHS, Notice, WINDOW_MS, Watch};
use std::collections::HashMap;

/// The least time between two passes (a pass reads two in-memory lists), and a retry's wait.
pub(crate) const TICK: std::time::Duration = std::time::Duration::from_secs(60);

/// Notices one pass sends at most; the rest go next pass.
const MAX_PER_PASS: usize = 20;

/// Whether the watch is on (`ACPMUX_LANE_DEATH_WATCH=0` turns it off).
fn enabled() -> bool {
    std::env::var("ACPMUX_LANE_DEATH_WATCH").map_or(true, |v| v.trim() != "0")
}

/// Whether restart intensity hands a looping lane over (`ACPMUX_RESTART_INTENSITY=1`); off,
/// it is counted and logged only.
fn intensity_on() -> bool {
    std::env::var("ACPMUX_RESTART_INTENSITY").is_ok_and(|v| v.trim() == "1")
}

/// The local sessions a starter tag can name: id, name and `HOST/NAME` for this machine's
/// names, each to its session.
fn local_idents(sessions: &[Arc<Session>], hosts: &[String]) -> HashMap<String, Arc<Session>> {
    let mut out = HashMap::new();
    for s in sessions {
        let name = s.read_meta(|m| m.name.clone());
        for h in hosts {
            out.insert(format!("{h}/{name}"), s.clone());
        }
        out.insert(s.id.clone(), s.clone());
        out.insert(name, s.clone());
    }
    out
}

impl Session {
    pub(crate) fn turn_progress_at(&self, now: u64) -> Option<u64> {
        if self.has_pending_permissions() || self.waits_below() {
            return None;
        }
        let guard = self.turn.lock().unwrap_or_else(|error| error.into_inner());
        let turn = guard.as_ref().filter(|turn| turn.started_at > 0)?;
        let mut latest = turn
            .started_at
            .max(self.last_model_at.load(Ordering::Relaxed))
            .max(self.last_progress_at.load(Ordering::SeqCst));
        if turn.doing.tool_in_flight() {
            latest = latest.max(turn.doing.past_bound_since(now)?);
        }
        Some(latest)
    }
}

impl Hub {
    /// Starts the watch once per daemon (module docs).
    pub(crate) fn start_lane_death_watch(self: &Arc<Self>) {
        static RUNNING: AtomicBool = AtomicBool::new(false);
        if !enabled() || RUNNING.swap(true, Ordering::SeqCst) {
            return;
        }
        let weak = Arc::downgrade(self);
        let changes = self.remote_sessions.changes();
        let health_changes = crate::peer_health::changes();
        self.scope.spawn_until_cancelled("lane-death-watch", async move {
            // A machine is down for this daemon from its start, not from a cached `lastSeen`.
            let mut watch = Watch::new(if intensity_on() { MAX_DEATHS } else { 0 })
                .born_at(crate::store::now_ms());
            let mut due: Option<u64> = None;
            let mut last: Option<tokio::time::Instant> = None;
            loop {
                if let Some(last) = last {
                    let wait = due.map(|at| {
                        tokio::time::Instant::now()
                            + std::time::Duration::from_millis(
                                at.saturating_sub(crate::store::now_ms()),
                            )
                    });
                    match wait {
                        Some(at) => tokio::select! {
                            () = changes.notified() => {}
                            () = health_changes.notified() => {}
                            () = tokio::time::sleep_until(at) => {}
                        },
                        None => tokio::select! {
                            () = changes.notified() => {}
                            () = health_changes.notified() => {}
                        },
                    }
                    // A burst of peer writes is one pass a `TICK`, as the timer's passes were;
                    // the wait is only after a change, so an idle daemon has no deadline.
                    if last.elapsed() < TICK {
                        tokio::time::sleep_until(last + TICK).await;
                    }
                }
                last = Some(tokio::time::Instant::now());
                let Some(hub) = weak.upgrade() else { break };
                if hub.stopping.load(Ordering::SeqCst) {
                    break;
                }
                due = hub.lane_death_pass(&mut watch, crate::store::now_ms()).await;
            }
            RUNNING.store(false, Ordering::SeqCst);
        });
    }

    /// One pass: each new death of a lane started here, told to its starter. Answers when the next
    /// pass is due with no change of the rows (ms since the epoch): the first grace to end, or a
    /// `TICK` on when a notice is left to send.
    pub(crate) async fn lane_death_pass(
        self: &Arc<Self>,
        watch: &mut Watch,
        now_ms: u64,
    ) -> Option<u64> {
        let hosts = {
            let mut h = vec![crate::pairing::machine_name(), crate::pairing::host_label()];
            h.dedup();
            h
        };
        let local = local_idents(&self.live_session_handles(), &hosts);
        let rows = self.remote_sessions.snapshot();
        let values: Vec<(String, String, Value)> =
            rows.iter().map(|(key, r)| (key.clone(), r.peer.clone(), r.summary.value())).collect();
        let values = self.annotate_no_progress(values, now_ms);
        let notices = watch.pass(
            values.iter().map(|(k, h, v)| (k.as_str(), h.as_str(), v)),
            now_ms,
            GRACE_MS,
            |p| local.contains_key(p),
            |host| self.answers_elsewhere(host, now_ms),
        );
        if let Some((down, held)) = watch.outage_began() {
            tracing::warn!(
                down,
                held,
                min = crate::lane_death_watch::OUTAGE_MIN_HOSTS,
                "lane-death-outage: {down} of {held} machines read down at once; these are this \
                 daemon's own links, not that many dead machines, so no lane death is told until \
                 fewer are"
            );
        }
        let mut notices = self.without_link_only_deaths(notices).await;
        self.overloaded_not_dead(&mut notices);
        for n in notices.iter().filter(|n| n.deaths >= MAX_DEATHS) {
            tracing::warn!(lane = %n.key, host = %n.host, parent = %n.parent, deaths = n.deaths,
                window_min = WINDOW_MS / 60_000, max = MAX_DEATHS, handed_over = intensity_on(),
                "restart-intensity: a lane died {} times within {} min", n.deaths,
                WINDOW_MS / 60_000);
        }
        let due = watch.next_due(values.iter().map(|(_, _, v)| v), now_ms, GRACE_MS);
        let mut left = notices.len() > MAX_PER_PASS;
        for n in notices.into_iter().take(MAX_PER_PASS) {
            let Some(parent) = local.get(&n.parent).cloned() else { continue };
            match self.lane_death_to_parent(parent, &n, now_ms).await {
                Ok(()) => {
                    tracing::info!(lane = %n.key, host = %n.host, parent = %n.parent,
                        why = n.why(), "lane death told to its starter");
                    watch.told(&n);
                }
                Err(e) => {
                    left = true;
                    tracing::warn!(lane = %n.key, parent = %n.parent,
                        "lane death notice not sent; next pass tries again: {}", e.message);
                }
            }
        }
        let retry = left.then(|| now_ms + TICK.as_millis() as u64);
        due.into_iter().chain(retry).min()
    }

    pub(super) fn annotate_no_progress(
        &self,
        values: Vec<(String, String, Value)>,
        now_ms: u64,
    ) -> Vec<(String, String, Value)> {
        values
            .into_iter()
            .map(|(key, host, mut row)| {
                if let Some(stalled) = crate::lane_death_watch::stalled_turn_since(&row)
                    && let Some((at, health)) = self.latest_health(&host)
                    && at.saturating_sub(stalled) >= GRACE_MS
                    && let Some(since) = crate::lane_death_watch::no_progress_since(
                        &health,
                        at,
                        now_ms,
                        crate::peer_health::HEALTH_FRESH_MS,
                        GRACE_MS,
                    )
                {
                    row["stuckReason"] = json!("host_no_progress");
                    row["stuckSince"] = json!(since.max(stalled));
                }
                (key, host, row)
            })
            .collect()
    }

    fn latest_health(&self, host: &str) -> Option<(u64, Value)> {
        let direct = self.peer_by_name(host).map(|p| p.summary()).and_then(|r| {
            let at = r.get("healthAt").and_then(Value::as_u64)?;
            let health = r.get("health").filter(|h| !h.is_null())?;
            Some((at, health.clone()))
        });
        let hub = self.mesh_book_last_health(host);
        match (direct, hub) {
            (Some(a), Some(b)) => Some(if b.0 > a.0 { b } else { a }),
            (a, b) => a.or(b),
        }
    }

    /// `notices` without the deaths of lanes whose machine answers a second route.
    ///
    /// An `unreachable` row is this daemon's link gone stale. Before its lane is told dead, each
    /// machine is read over a fresh ssh login (`Peer::second_route_answers`). One that answers is
    /// up (degraded): the peer is asked to reconnect now and no death is told. One the probe ran
    /// against and found silent is dead. One with no probe (no ssh route, a timeout, no data)
    /// is unknown and told as unknown, never as a dead machine
    /// (`lane_death_watch::second_route_verdict`).
    async fn without_link_only_deaths(self: &Arc<Self>, notices: Vec<Notice>) -> Vec<Notice> {
        use crate::lane_death_watch::SecondRoute;
        let mut hosts: Vec<String> =
            notices.iter().filter(|n| n.dead.host_down).map(|n| n.host.clone()).collect();
        hosts.sort();
        hosts.dedup();
        if hosts.is_empty() {
            return notices;
        }
        let mut probes = tokio::task::JoinSet::new();
        for host in hosts {
            let Some(peer) = self.peer_by_name(&host) else { continue };
            probes.spawn(async move {
                let read = match peer.second_route_answers().await {
                    Some(true) => SecondRoute::Answers,
                    Some(false) => SecondRoute::Silent,
                    None => SecondRoute::Unknown,
                };
                if read == SecondRoute::Answers {
                    peer.want();
                }
                (host, read)
            });
        }
        let mut read = HashMap::new();
        while let Some(joined) = probes.join_next().await {
            if let Ok((host, r)) = joined {
                read.insert(host, r);
            }
        }
        crate::lane_death_watch::second_route_verdict(notices, |host| {
            let r = read.get(host).copied().unwrap_or(SecondRoute::Unknown);
            match r {
                SecondRoute::Answers => tracing::info!(host = %host,
                    "lane-death-false: its machine answers a second route (degraded); this \
                     daemon's link is down, not the machine; reconnecting, no death told"),
                SecondRoute::Unknown => tracing::info!(host = %host,
                    "lane-death-unknown: no second route to its machine could be read; told as \
                     unknown, not dead"),
                SecondRoute::Silent => {}
            }
            r
        })
    }

    /// Each notice whose machine does not answer, told overloaded instead when that machine's last
    /// health reading, through its direct link or the mesh hub, was at or past its cores
    /// (`lane_death_watch::overloaded_why`).
    fn overloaded_not_dead(&self, notices: &mut [Notice]) {
        for n in notices.iter_mut().filter(|n| n.dead.host_down) {
            n.overloaded = self.latest_health(&n.host).and_then(|(at, health)| {
                crate::lane_death_watch::overloaded_why(&health, Some(at))
            });
        }
    }

    /// Whether machine `host`, whose rows here read `unreachable`, answers on a route other than
    /// this daemon's direct link: the link was closed for disuse (`idle_parked`), or the mesh hub
    /// heard its heartbeat within `peer_link::BEAT_FRESH_MS` (`mesh_book_beat`, ssh peers too).
    /// The same second signal `peer_link::offline_verdict` asks for before calling a peer offline.
    fn answers_elsewhere(&self, host: &str, now_ms: u64) -> bool {
        self.peer_by_name(host).is_some_and(|peer| peer.idle_parked())
            || self
                .mesh_book_beat(host)
                .is_some_and(|at| now_ms.saturating_sub(at) <= crate::peer_link::BEAT_FRESH_MS)
    }

    /// Puts notice `n` in its starter `p`'s chat as a hub-set prompt; done once it is accepted.
    async fn lane_death_to_parent(
        self: &Arc<Self>,
        p: Arc<Session>,
        n: &Notice,
        now_ms: u64,
    ) -> Result<(), RpcError> {
        let provenance = json!({
            "kind": KIND, "from": n.key, "fromName": n.name, "to": p.id, "host": n.host,
            "why": n.why(), "since": n.dead.since_ms, "route": n.route,
        });
        let blocks = vec![json!({"type": "text", "text": n.text(now_ms)})];
        let (tx, rx) = oneshot::channel();
        let opts = PromptOptions {
            prompt_id: Some(n.prompt_id()),
            resend: true,
            provenance: Some(provenance),
            agent: Some(n.name.clone()),
            class: Some(crate::prompt_class::PromptClass::Result),
            on_accepted: Some(Box::new(move |v| {
                let _ = tx.send(v);
            })),
            ..PromptOptions::default()
        };
        let hub = self.clone();
        // The hub's scope owns the prompt: it ends with the daemon.
        let run = self.scope.spawn_named("lane-death-notice", async move {
            hub.prompt_with(&p, blocks, "acpmux", true, opts).await
        });
        if rx.await.is_ok() {
            return Ok(());
        }
        match run.await {
            Ok(Ok(_)) => Ok(()),
            Ok(Err(e)) if e.data.as_ref().is_some_and(|d| d["held"] == true) => Ok(()),
            Ok(Err(e)) => Err(e),
            Err(e) => Err(RpcError::internal(e.to_string())),
        }
    }
}
