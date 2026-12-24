//! Part of `Hub`; see `hub/mod.rs`. Idle chats leave this machine on their own while it stays
//! over its budget (Leo: "if my computer is too under load, go distribute the sessions into
//! other vms and whatnot").
//!
//! Off unless `autoEvacuate.enabled` is true (`config/auto_evacuate.rs`). Off runs no timer at
//! all; on runs one ([`Hub::start_auto_evacuate`], at start and on each config reload), which
//! ends at the first tick that reads it off, or when the daemon stops.
//!
//! Every [`TICK`] the timer reads this host's budget ([`crate::host_pressure::Meter`], the
//! sampler `daemon status` reads), turns it into a level that does not flicker
//! ([`crate::host_pressure::Tracker`]) and asks `cmux_host_budget::evacuate::evacuate_plan`
//! which chats go. The chats are listed only when that says so. Each one chosen gets a visible
//! `auto_evacuate` note in its history first (it travels with the chat: why it moved, how to
//! bring it back), then moves through `session move ID --host auto`'s own steps
//! (`cli/run/session_move.rs` `move_auto`, over this daemon's own socket), and one log line
//! says how it went. A move that fails leaves the chat here as it was, with a second note.
//! Moves run one after another inside the tick, so ticks never overlap.

use super::*;
use crate::host_pressure::{Reading, Tracker};
use cmux_host_budget::evacuate::{Candidate, Hysteresis, Plan, Setting, evacuate_plan};
use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;

/// How often the timer looks. The meter samples at most every 3 s; the plan holds two minutes
/// before anything moves, so a tick every 15 s is precise enough and costs one read.
pub(crate) const TICK: std::time::Duration = std::time::Duration::from_secs(15);

/// The longest one automatic move may take before the timer gives it up and goes on.
const MOVE_BOUND: std::time::Duration = std::time::Duration::from_secs(20 * 60);

/// The note's kind in a chat's history.
pub(crate) const NOTE_KIND: &str = "auto_evacuate";

/// Whether the timer runs (one per daemon).
static RUNNING: AtomicBool = AtomicBool::new(false);

type Boxed<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// This host's budget reading, `None` when none was read.
pub(crate) trait BudgetSource: Send + Sync {
    fn read(&self) -> Boxed<'_, Option<Reading>>;
}

/// Moves one chat off this machine; `Ok`: the machine it went to.
pub(crate) trait Mover: Send + Sync {
    fn move_off<'a>(&'a self, id: &'a str) -> Boxed<'a, Result<String, String>>;
}

/// The daemon's budget: the shared meter.
struct MeterSource;

impl BudgetSource for MeterSource {
    fn read(&self) -> Boxed<'_, Option<Reading>> {
        Box::pin(async {
            crate::host_pressure::Meter::shared().current().await.map(|v| Reading::from(&v))
        })
    }
}

/// The daemon's mover: `session move ID --host auto`'s steps, driven over this daemon's own
/// socket, exactly as the CLI drives them.
pub(crate) struct SessionMove;

impl Mover for SessionMove {
    fn move_off<'a>(&'a self, id: &'a str) -> Boxed<'a, Result<String, String>> {
        Box::pin(async move {
            let socket = crate::config::socket_path();
            let client = crate::client::Client::connect_without_caller(&socket)
                .await
                .map_err(|e| format!("this daemon's socket: {e:#}"))?;
            let moved =
                tokio::time::timeout(MOVE_BOUND, crate::cli::run::move_auto(&client, id, false))
                    .await
                    .map_err(|_| {
                        format!("the move took longer than {} min", MOVE_BOUND.as_secs() / 60)
                    })?
                    .map_err(|e| format!("{e:#}"))?;
            Ok(moved.host)
        })
    }
}

/// What the timer keeps between ticks.
#[derive(Default)]
pub(crate) struct Evacuator {
    tracker: Tracker,
    state: Hysteresis,
    /// When each chat (by id and by name, so one brought back under a new id counts) was last
    /// moved or tried, in hub-clock ms. Entries past the cooldown are dropped each tick.
    moved: HashMap<String, u64>,
}

impl Evacuator {
    fn reset_pressure(&mut self) {
        self.tracker = Tracker::default();
        self.state = Hysteresis::default();
    }

    /// One tick: read the level, plan, and carry out the plan's moves.
    pub(crate) async fn tick(
        &mut self,
        hub: &Hub,
        reading: Option<Reading>,
        mover: &dyn Mover,
    ) -> Plan {
        let (setting, keep) = {
            let cfg = hub.config.read().await;
            (cfg.auto_evacuate.setting(), cfg.auto_evacuate.keep.clone())
        };
        let level = reading.map(|r| {
            self.tracker.feed(&r);
            self.tracker.level()
        });
        let now = hub.clock_now() / 1_000_000;
        let cooldown_ms = setting.cooldown_secs.saturating_mul(1000);
        self.moved.retain(|_, at| now.saturating_sub(*at) < cooldown_ms);
        let moved = &self.moved;
        let plan = evacuate_plan(
            &mut self.state,
            level,
            || hub.evacuate_candidates(&keep, moved),
            &setting,
            now,
        );
        for m in &plan.moves {
            self.moved.insert(m.id.clone(), now);
            self.moved.insert(m.name.clone(), now);
            hub.evacuate_one(m, &plan, &setting, mover).await;
        }
        plan
    }
}

impl Hub {
    /// Starts the timer when `autoEvacuate.enabled` is on and none runs (module docs).
    pub(crate) async fn start_auto_evacuate(self: &Arc<Self>) {
        if !self.config.read().await.auto_evacuate.enabled {
            self.live_session_wake.notify_waiters();
            return;
        }
        if RUNNING.swap(true, Ordering::SeqCst) {
            return;
        }
        tracing::info!(
            "autoEvacuate is on: idle chats leave this machine while it stays over budget"
        );
        let weak = Arc::downgrade(self);
        self.scope.spawn_until_cancelled("auto-evacuate", async move {
            auto_evacuate_loop(weak, &MeterSource, &SessionMove).await;
            RUNNING.store(false, Ordering::SeqCst);
        });
    }

    /// The live chats here as the plan reads them: one pass.
    fn evacuate_candidates(&self, keep: &[String], moved: &HashMap<String, u64>) -> Vec<Candidate> {
        self.live_session_handles()
            .iter()
            .filter(|s| s.moving().is_none())
            .filter_map(|s| {
                let (name, gone) = s.read_meta(|m| (m.name.clone(), m.moved_to.is_some()));
                if gone {
                    return None;
                }
                let running = s.turn().is_some() || s.turn_claimed() || s.queued() > 0;
                let moved_at = moved.get(&s.id).or_else(|| moved.get(&name)).copied();
                Some(Candidate {
                    id: s.id.clone(),
                    kept: keep.iter().any(|k| k == &name),
                    name,
                    idle_since_ms: s.last_active.load(Ordering::Relaxed) / 1_000_000,
                    running,
                    attended: self.attended(s),
                    moved_at_ms: moved_at,
                })
            })
            .collect()
    }

    /// The note, the move, and the log line for one chat the plan chose.
    async fn evacuate_one(
        &self,
        m: &cmux_host_budget::evacuate::Move,
        plan: &Plan,
        setting: &Setting,
        mover: &dyn Mover,
    ) {
        let session = self.session_get(&m.id);
        let Some(session) = session else { return };
        let idle_min = m.idle_ms / 60_000;
        let back = format!("cmux move {} --from MACHINE --to here", m.name);
        let text = format!(
            "Moved off this machine automatically: {} and this chat was idle for {idle_min} min. \
             To bring it back, run `{back}` with the machine it runs on now; to keep a chat here, \
             add its name to autoEvacuate.keep.",
            plan.why
        );
        self.append(
            &session,
            "mux",
            NOTE_KIND,
            json!({"text": text, "why": plan.why, "idleMs": m.idle_ms, "back": back,
                   "cooldownSecs": setting.cooldown_secs}),
        );
        // The move's wall time, from the request to the chat running on the other machine
        // (RFD 0072 clause 1: "no move time has been measured"). It goes into the log line (and
        // a failed move's note), so every real move is a measurement.
        let started = std::time::Instant::now();
        let moved = mover.move_off(&m.id).await;
        let move_ms = u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX);
        match moved {
            // No note here: the chat has left, and its history travels in the move's copy.
            Ok(host) => tracing::info!(
                session = %m.id, name = %m.name, to = %host, idle_min, why = %plan.why,
                move_ms,
                back = %format!("cmux move {} --from {host} --to here", m.name),
                "autoEvacuate: moved an idle chat off this over-budget machine"
            ),
            Err(why_not) => {
                tracing::warn!(
                    session = %m.id, name = %m.name, idle_min, why = %plan.why, error = %why_not,
                    move_ms,
                    "autoEvacuate: an idle chat did not move; it stays here"
                );
                self.append(
                    &session,
                    "mux",
                    NOTE_KIND,
                    json!({"text": format!("It stayed on this machine: {why_not}"),
                           "failed": why_not, "moveMs": move_ms}),
                );
            }
        }
    }
}

/// The timer: a tick every [`TICK`] while live sessions exist, parked with zero wakeups and
/// zero pressure reads while none exist, until the setting is off or the daemon stops.
pub(crate) async fn auto_evacuate_loop(
    weak: std::sync::Weak<Hub>,
    source: &dyn BudgetSource,
    mover: &dyn Mover,
) {
    let mut every = tokio::time::interval(TICK);
    every.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut evacuator = Evacuator::default();
    loop {
        let parked_wake = {
            let Some(hub) = weak.upgrade() else { return };
            if hub.stopping.load(Ordering::SeqCst) || !hub.config.read().await.auto_evacuate.enabled
            {
                tracing::info!("autoEvacuate is off: its timer ends");
                return;
            }
            (!hub.has_live_sessions()).then(|| hub.live_session_wake.clone())
        };
        if let Some(wake) = parked_wake {
            let notified = wake.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            let still_idle = {
                let Some(hub) = weak.upgrade() else { return };
                if hub.stopping.load(Ordering::SeqCst)
                    || !hub.config.read().await.auto_evacuate.enabled
                {
                    tracing::info!("autoEvacuate is off: its timer ends");
                    return;
                }
                !hub.has_live_sessions()
            };
            if still_idle {
                evacuator.reset_pressure();
                notified.await;
                every.reset_immediately();
                continue;
            }
        }
        every.tick().await;
        let Some(hub) = weak.upgrade() else { return };
        if hub.stopping.load(Ordering::SeqCst) || !hub.config.read().await.auto_evacuate.enabled {
            tracing::info!("autoEvacuate is off: its timer ends");
            return;
        }
        if !hub.has_live_sessions() {
            continue;
        }
        let reading = source.read().await;
        evacuator.tick(&hub, reading, mover).await;
    }
}

/// A level as the plan reads it, for tests that feed readings.
#[cfg(test)]
pub(crate) fn reading_at(level: crate::host_pressure::Level) -> Reading {
    use crate::host_pressure::Level;
    match level {
        Level::Normal => Reading {
            pressure: "normal".into(),
            over: Vec::new(),
            cpu_busy_pct: Some(10.0),
            cpu_limit_pct: 90.0,
        },
        Level::Warning => Reading {
            pressure: "normal".into(),
            over: vec!["CPU 95% busy >= 90%".into()],
            cpu_busy_pct: Some(95.0),
            cpu_limit_pct: 90.0,
        },
        Level::Critical => Reading {
            pressure: "critical".into(),
            over: vec!["CPU 100% busy >= 90%".into(), "memory pressure critical".into()],
            cpu_busy_pct: Some(100.0),
            cpu_limit_pct: 90.0,
        },
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "auto_evacuate_tests.rs"]
mod tests;
