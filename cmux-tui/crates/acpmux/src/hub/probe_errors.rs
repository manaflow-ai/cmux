//! Part of `Hub`; see `hub/mod.rs`. A probe's recorded failure per harness: set when a probe or a
//! sign-in fails to start, cleared when one answers (`ProbeState::answered`).

use crate::hub::Hub;
use crate::hub::probe_retry::ProbeKind;

impl Hub {
    /// Records a probe or sign-in start failure for `harness` and notifies watchers if the error
    /// changed so pickers stop routing new chats or forks to a signed-out harness immediately.
    #[cfg(all(test, acpmux_tests_hub))]
    pub(in crate::hub) async fn record_probe_error(&self, harness: &str, error: String) {
        let changed = self.probe_state().record(harness, &error);
        if changed {
            self.announce_harnesses().await;
        }
    }

    /// Clears a recorded probe or sign-in failure for `harness` and notifies watchers if one was
    /// present. A successful probe also proves that the configured launcher can start, so clear
    /// a stale launcher refusal left by an earlier startup PATH check. This matters when a CLI is
    /// installed or becomes visible after the daemon starts (for example `agy` in ~/.local/bin).
    /// It answered, so a retry streak (`probe_retry.rs`) ends too, and a checking harness is ready.
    pub(in crate::hub) async fn clear_probe_error(&self, harness: &str) {
        self.clear_probe_error_for(harness, None).await;
    }

    /// `kind`: the probe that answered, whose episode alone ends; None: a chat started.
    pub(in crate::hub) async fn clear_probe_error_for(
        &self,
        harness: &str,
        kind: Option<ProbeKind>,
    ) {
        // One locked step (`ProbeState::answered`): streak, retry, reason and confirmation end.
        let changed = self.probe_answered(harness, kind);
        let launcher_removed = self.config.write().await.unavailable.remove(harness).is_some();
        if changed || launcher_removed {
            self.announce_harnesses().await;
        }
    }

    /// Clears a probe result only while that run is still the latest overlapping run.
    pub(in crate::hub) async fn clear_probe_error_for_run(
        &self,
        harness: &str,
        kind: ProbeKind,
        generation: u64,
    ) {
        if !self.probe_run_is_current(harness, kind, generation) {
            return;
        }
        let changed = self.probe_answered_for_generation(harness, kind, generation);
        let launcher_removed = self.config.write().await.unavailable.remove(harness).is_some();
        if changed || launcher_removed {
            self.announce_harnesses().await;
        }
    }
}
