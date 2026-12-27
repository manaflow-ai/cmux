//! Event-driven parking helpers for peer path probes and dual-send checks (`peer_carriers.rs`).

use super::Peer;
use crate::peer_paths::Via;
use std::time::Duration;

impl Peer {
    /// Wake parked probe and dual-send loops after path, serving, or capability transitions.
    pub(super) fn wake_probes(&self) {
        self.paths_changed.send_modify(|n| *n = n.wrapping_add(1));
    }

    pub(super) async fn wait_probe_idle(
        &self,
        via: Via,
        now: u64,
        stopped: &mut tokio::sync::watch::Receiver<bool>,
        paths_changed: &mut tokio::sync::watch::Receiver<u64>,
    ) -> Option<bool> {
        // A paused machine is not probed: the dial would wake it.
        if self.far_resting() {
            return Some(tokio::select! {
                _ = self.far_rest_turned(true) => true,
                _ = stopped.changed() => false,
            });
        }
        if via == Via::Ssh && self.ssh_standing_by() {
            return Some(wait_change_or_stop(paths_changed, stopped).await);
        }
        if self.serving() == Some(via) {
            return Some(wait_change_or_stop(paths_changed, stopped).await);
        }
        if !self.with_paths(|paths| paths.recovery_due(via, now)) {
            let wait = self
                .with_paths(|paths| paths.recover_at(via))
                .map(|at| Duration::from_millis(at.saturating_sub(now)));
            return Some(match wait {
                Some(dur) => tokio::select! {
                    () = tokio::time::sleep(dur) => true,
                    _ = paths_changed.changed() => true,
                    _ = stopped.changed() => false,
                },
                None => wait_change_or_stop(paths_changed, stopped).await,
            });
        }
        None
    }
}

async fn wait_change_or_stop(
    paths_changed: &mut tokio::sync::watch::Receiver<u64>,
    stopped: &mut tokio::sync::watch::Receiver<bool>,
) -> bool {
    tokio::select! {
        _ = paths_changed.changed() => true,
        _ = stopped.changed() => false,
    }
}

/// The probe's next dual-send check:
/// - While a shadow is active, ticks every `DOUBT_CHECK` (or immediately on `paths_changed`).
/// - Without a shadow, fires immediately when `dual_now` is true, sleeps until exact `doubt_at`
///   (or `paths_changed`), or parks on `paths_changed` with zero timer wakeups when no doubt is ahead.
pub(super) async fn doubt_or_check(
    check: &mut Option<tokio::time::Interval>,
    paths_changed: &mut tokio::sync::watch::Receiver<u64>,
    shadow_active: bool,
    dual_now: bool,
    doubt_at: Option<u64>,
) {
    if shadow_active {
        let interval = check.get_or_insert_with(|| {
            let mut iv = tokio::time::interval_at(
                tokio::time::Instant::now() + super::dual::DOUBT_CHECK,
                super::dual::DOUBT_CHECK,
            );
            iv.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            iv
        });
        tokio::select! {
            _ = interval.tick() => {}
            _ = paths_changed.changed() => {}
        }
        return;
    }
    *check = None;
    if dual_now {
        return;
    }
    match doubt_at {
        Some(at) => {
            let wait = Duration::from_millis(at.saturating_sub(crate::store::now_ms()));
            tokio::select! {
                () = tokio::time::sleep(wait) => {}
                _ = paths_changed.changed() => {}
            }
        }
        None => {
            let _ = paths_changed.changed().await;
        }
    }
}

pub(super) async fn next_copy(shadow: &mut Option<super::dual::ShadowRun>) -> Option<String> {
    match shadow.as_mut() {
        Some(run) => run.rx.recv().await,
        None => std::future::pending().await,
    }
}
