//! Part of `Hub`: writes `crate::turns_file` (`$ACPMUX_HOME/turns.json`) from the live
//! sessions' turns, the count `daemon status` reports as `host_pressure.local_turns`
//! (`hub/views/host_load.rs`), so `acpmux host load` reads it without asking this daemon.
// Only a Linux daemon writes it (`daemon.rs`).
#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

use crate::hub::*;

/// How often the count is taken.
const TICK: std::time::Duration = std::time::Duration::from_secs(1);

impl Hub {
    /// The live sessions running a turn now; no metadata read, no sort.
    pub(crate) fn local_turn_count(&self) -> u64 {
        self.live_session_handles()
            .iter()
            .filter(|s| s.turn.lock().unwrap_or_else(|e| e.into_inner()).is_some())
            .count() as u64
    }

    /// Writes the count when it changes and every `turns_file::HEARTBEAT`, until the scope ends.
    pub(crate) fn start_turns_file(self: &Arc<Self>) {
        let hub = Arc::downgrade(self);
        self.scope.spawn_until_cancelled("turns-file", async move {
            let mut tick = tokio::time::interval(TICK);
            tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            let heartbeat = crate::turns_file::HEARTBEAT.as_millis() as u64;
            let mut last: Option<(u64, u64)> = None;
            loop {
                tick.tick().await;
                let Some(hub) = hub.upgrade() else { return };
                let n = hub.local_turn_count();
                drop(hub);
                let now = crate::store::now_ms();
                if last.is_some_and(|(m, at)| m == n && now.saturating_sub(at) < heartbeat) {
                    continue;
                }
                crate::config::write_atomic_later(
                    &crate::turns_file::path(),
                    crate::turns_file::encode(n, now),
                );
                last = Some((n, now));
            }
        });
    }
}
