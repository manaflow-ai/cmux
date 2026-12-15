//! Part of `Hub`; see `hub/mod.rs`. A background model probe that fails is retried before the
//! failure stands, so a working harness never reads "Unavailable" in the model picker because one
//! probe lost a race (Leo 2026-12-12: "eliminate the sometimes a harness showing as unavailable
//! bug").
//!
//! A probe runs the harness's CLI: on a loaded Mac, right after login or while its update runs, a
//! single try can time out (60 s, `model_probe.rs`), find its program mid-replace or lose its
//! network. Before this, that one failure went straight to `probe_errors`, the picker marked the
//! harness unavailable and hid its models, and nothing tried again until a read 15 min later
//! (`LIVE_MAX_AGE`) or a daemon restart.
//!
//! Now a failure takes up to [`PROBE_RETRY_DELAYS`] more tries first. While one is pending the
//! harness reads as checking (`probeChecking` on `_acpmux/models` and `_acpmux/harnesses`), its
//! kept list still served: never unavailable. Only a failure that outlasts every try is recorded
//! as `probeError`, and a read of the lists (a picker open) probes such a harness again once its
//! last try is [`FAILED_REPROBE_AGE`] old, not 15 min. Any answer, from a probe or a chat that
//! started on it, ends the streak.
//!
//! A probe that fails for a sign-in or a missing provider key (`recovery::probe_needs_person`:
//! Kiro's and Grok's "Authentication required", "Connect OpenRouter in Models") is no transient
//! failure either: the agent answers every try the same way at once. It stands at once, so the
//! picker offers Sign In instead of Checking…, and a picker read probes it again after
//! [`FAILED_REPROBE_AGE`] without reading Checking meanwhile.
//!
//! A sign-in failure of a chat's start (`lifecycle_cold_start.rs`) is no probe: it is recorded at
//! once, as before, so new chats stop routing to a signed-out harness. It is confirmed, not
//! transient: a later probe that fails or times out leaves it standing (no checking), and only an
//! answer (a probe that lists, a chat that starts) clears it. The views mark it
//! `probeErrorConfirmed`, so a pane's stored catalog keeps it unavailable too.

use std::collections::HashMap;
use std::sync::{Arc, PoisonError};
use std::time::Duration;

use super::Hub;

// The reducer is pure (`acpmux-flows`, `tests/picker_load.rs` there plays it on a virtual clock);
// this module runs the probes and the retry timers around it.
pub(crate) use acpmux_flows::probe_retry::{
    AfterFailure, FAILED_REPROBE_AGE, PROBE_RETRY_DELAYS, ProbeKind, ProbeOrigin,
};

/// The pure reducer with this daemon's rule for a failure only the person can clear
/// (`recovery::probe_needs_person`).
#[derive(Debug)]
pub(crate) struct ProbeState(acpmux_flows::probe_retry::ProbeState);

impl Default for ProbeState {
    fn default() -> Self {
        Self(acpmux_flows::probe_retry::ProbeState::new(crate::recovery::probe_needs_person))
    }
}

impl std::ops::Deref for ProbeState {
    type Target = acpmux_flows::probe_retry::ProbeState;

    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl std::ops::DerefMut for ProbeState {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.0
    }
}

/// How old each harness's last probe may be before a read of the lists probes it again: a failed
/// one (a published reason, `Hub::probe_errors`) after [`FAILED_REPROBE_AGE`], any other after
/// `LIVE_MAX_AGE`.
pub(crate) fn reprobe_age(failed: &HashMap<String, String>) -> impl Fn(&str) -> Duration + '_ {
    move |name| {
        if failed.contains_key(name) { FAILED_REPROBE_AGE } else { super::live_ages::LIVE_MAX_AGE }
    }
}

/// The retry's probe as a boxed `Send` future: the probes call `probe_failed`, which starts this, so
/// a plain `async` call here would make each probe's future type contain itself.
fn retry_probe(
    hub: Arc<Hub>,
    name: String,
    kind: ProbeKind,
    token: u64,
) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>> {
    Box::pin(async move {
        let only = Some(std::collections::BTreeSet::from([name]));
        match kind {
            // That kind's probe alone: an ACP retry starts no live probe, so no other kind's
            // answer lands in this episode. Its token makes its start its episode's own.
            ProbeKind::Acp => hub.probe_acp_models(true, false, only, Some(token)).await,
            ProbeKind::Live => hub.probe_live_models_from(false, only, Some(token)).await,
        }
    })
}

/// One probe run, from its ProbeStarted to its end: dropped when the probe's task ends (result,
/// error, timeout or cancellation), it ends the run, so no path leaves a harness Checking.
pub(crate) struct ProbeRun {
    hub: Arc<Hub>,
    harness: String,
    kind: ProbeKind,
    generation: u64,
}

impl ProbeRun {
    pub(crate) fn generation(&self) -> u64 {
        self.generation
    }
}

impl Drop for ProbeRun {
    fn drop(&mut self) {
        let changed = self.hub.probe_state().ended(&self.harness, self.kind);
        // Open pickers re-read (an exhausted episode now shows Unavailable). Not at runtime end.
        if changed && tokio::runtime::Handle::try_current().is_ok() {
            let hub = self.hub.clone();
            self.hub.scope.spawn_named("model-probe-ended", async move {
                hub.announce_harnesses().await;
            });
        }
    }
}

impl Hub {
    /// ProbeStarted: every probe task's first step (`probe_models_kinds`, `probe_live_models_from`),
    /// whatever began it. Hold the returned run until the probe's result is recorded.
    pub(super) async fn probe_started(
        self: &Arc<Self>,
        harness: &str,
        kind: ProbeKind,
        origin: ProbeOrigin,
    ) -> ProbeRun {
        let (changed, generation) =
            self.probe_state().started_with_generation(harness, kind, origin);
        let run = ProbeRun { hub: self.clone(), harness: harness.to_owned(), kind, generation };
        if changed {
            self.announce_harnesses().await;
        }
        run
    }

    /// The probe state's one lock; every transition is one `ProbeState` call under it.
    pub(crate) fn probe_state(&self) -> std::sync::MutexGuard<'_, ProbeState> {
        self.probe_state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn probe_run_is_current(
        &self,
        harness: &str,
        kind: ProbeKind,
        generation: u64,
    ) -> bool {
        self.probe_state().generation(harness, kind) == generation
    }

    /// A background probe of `harness` failed with `reason`: retried after a wait while tries
    /// remain (the harness reads as checking, its last good list still served), else recorded.
    pub(super) async fn probe_failed(
        self: &Arc<Self>,
        harness: &str,
        reason: String,
        kind: ProbeKind,
        generation: u64,
    ) {
        self.probe_failed_after(harness, reason, kind, generation, PROBE_RETRY_DELAYS).await;
    }

    pub(super) async fn probe_failed_after(
        self: &Arc<Self>,
        harness: &str,
        reason: String,
        kind: ProbeKind,
        generation: u64,
        delays: [Duration; 2],
    ) {
        // Decided and written in one step (the guard drops at the end of this statement).
        let Some(after) =
            self.probe_state().failed_for_generation(harness, kind, generation, &reason)
        else {
            return;
        };
        match after {
            AfterFailure::Stands { changed } | AfterFailure::Joined { changed } => {
                if changed {
                    self.announce_harnesses().await;
                }
            }
            AfterFailure::Retry { n, token, announce } => {
                let wait = delays[n];
                tracing::info!(agent = %harness, error = %reason, ?wait, "model probe failed; trying again");
                // Unconfirmed, the harness reads as checking now: open pickers re-read and stop
                // showing any older reason for it. A confirmed refusal stays unavailable.
                if announce {
                    self.announce_harnesses().await;
                }
                let hub = self.clone();
                let name = harness.to_owned();
                // Owned by the hub's scope: its close ends a retry still waiting (check-spawn-owner).
                self.scope.spawn_named("model-probe-retry", async move {
                    tokio::time::sleep(wait).await;
                    // An answer or exhaustion since: this one is stale and does nothing.
                    let fire = hub.probe_state().fire(&name, kind, token);
                    if fire {
                        retry_probe(hub, name, kind, token).await;
                    }
                });
            }
        }
    }

    /// A retry token could not be scheduled because its launch target disappeared or probing was
    /// disabled. Remove it and announce the resulting Unavailable/ready view instead of leaving
    /// a permanent Checking state.
    pub(super) async fn cancel_probe_retry(&self, harness: &str, kind: ProbeKind, token: u64) {
        if self.probe_state().cancel_retry(harness, kind, token) {
            self.announce_harnesses().await;
        }
    }

    /// A chat start of `harness` was refused (sign-in, auth): recorded at once and confirmed, so no
    /// later probe failure or timeout turns it into checking; only an answer clears it.
    pub(super) async fn record_start_refusal(&self, harness: &str, error: String) {
        let changed = self.probe_state().refused(harness, &error);
        if changed {
            self.announce_harnesses().await;
        }
    }

    /// `harness` answered (a probe listed, a chat started). Whether the views change.
    /// `kind`: the probe that answered (its episode ends); None: a chat started (every episode).
    pub(crate) fn probe_answered(&self, harness: &str, kind: Option<ProbeKind>) -> bool {
        self.probe_state().answered(harness, kind)
    }

    pub(crate) fn probe_answered_for_generation(
        &self,
        harness: &str,
        kind: ProbeKind,
        generation: u64,
    ) -> bool {
        self.probe_state().answered_for_generation(harness, kind, generation)
    }

    /// `harness`'s reason, whether it is a confirmed refusal, and whether it is checking.
    pub(crate) fn probe_view(&self, harness: &str) -> (Option<String>, bool, bool) {
        self.probe_state().view(harness)
    }

    /// Whether no background spare of `harness` starts: the base's `probe_errors` has it.
    pub(crate) fn probe_bars_a_spare(&self, harness: &str) -> bool {
        self.probe_state().has_reason(harness)
    }

    /// Every harness's latest raw probe failure or refusal, as the base recorded it: Harness
    /// Health's sign-in evidence, which a pending picker retry does not hide.
    pub(crate) fn probe_failures_raw(&self) -> HashMap<String, String> {
        self.probe_state().base_errors()
    }

    /// The failed probes a read probes again after [`FAILED_REPROBE_AGE`]: not a confirmed
    /// sign-in refusal, which waits the base's `LIVE_MAX_AGE` like any other answer.
    pub(crate) fn probe_failures_to_reprobe(&self) -> HashMap<String, String> {
        self.probe_state().reprobe_soon()
    }

    /// Records `error` as `harness`'s probe reason without an announcement (tests seed state).
    #[doc(hidden)]
    pub fn seed_probe_error(&self, harness: &str, error: &str) {
        self.probe_state().record(harness, error);
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "probe_retry_tests.rs"]
mod tests;
