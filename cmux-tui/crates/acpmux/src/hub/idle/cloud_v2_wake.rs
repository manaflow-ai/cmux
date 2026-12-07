//! Waking a `cloud-v2` chat's remote Cloud machine as soon as the person views, focuses or types
//! into the chat (cmux#76271).
//!
//! Runs directly from the daemon on `_acpmux/attach` (`view::attach_shows`), `_acpmux/view`
//! (`view::view_shows_person`) and `_acpmux/typing`, so focusing a workspace needs no pane gesture
//! ticket and works on Mac, phone and Web alike.

use super::super::*;

/// At most one `cloud_wake` ask per `cloud-v2` chat in this window (matches `cloudV2TypeWake.ts`).
const CLOUD_V2_WAKE_EVERY_NS: u64 = 30 * 1_000_000_000;
/// Bound on the background `cloud_wake` RPC so `session.harness_use` can never be held indefinitely.
const CLOUD_V2_WAKE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);

impl Hub {
    /// Wakes a `cloud-v2` chat's bridge (if hibernated) and sends `cloud_wake` so its remote Cloud
    /// machine starts waking before the next prompt.
    pub(super) fn wake_cloud_v2(
        self: &Arc<Self>,
        session: &Arc<Session>,
        web: bool,
        cause: &'static str,
    ) {
        if session.status() == SessionStatus::Closed
            || self.stopping.load(Ordering::SeqCst)
            || session.moving().is_some()
            || session.read_meta(|m| m.watching.is_some() || m.agent_session_id.is_none())
        {
            return;
        }
        let hibernated = session.hibernated_at.load(Ordering::SeqCst) != 0;
        let now = self.clock_now();
        let in_cooldown = session
            .idle_rhythm
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .cloud_wake_in_cooldown(now, CLOUD_V2_WAKE_EVERY_NS);
        if !hibernated && in_cooldown {
            return;
        }
        let stops = session.stops.load(Ordering::SeqCst);
        let hub = self.clone();
        let session = session.clone();
        self.scope.spawn_until_cancelled("wake-cloud-v2", async move {
            if !hub.folder_trusted(&session, web).await
                || session.stops.load(Ordering::SeqCst) != stops
                || session.status() == SessionStatus::Closed
                || session.moving().is_some()
            {
                return;
            }
            if session.hibernated_at.load(Ordering::SeqCst) != 0 {
                hub.wake_cause(&session, cause);
            }
            // Always go through `child_for_since` so we never touch an uninitialized child while
            // `spawn_lock` is held, and so a hibernated or freshly exited bridge wakes cleanly.
            let child = match hub.child_for_since(&session, stops).await {
                Ok(child) => child,
                Err(e) => {
                    tracing::debug!(
                        session = %session.id,
                        cause,
                        "cloud-v2 wake: bridge unavailable: {}",
                        e.message
                    );
                    return;
                }
            };
            if session.stops.load(Ordering::SeqCst) != stops
                || session.status() == SessionStatus::Closed
                || session.moving().is_some()
            {
                return;
            }
            let Some(agent_sid) = session.read_meta(|m| m.agent_session_id.clone()) else {
                return;
            };
            // Take `harness_use.read()` after `child_for_since` (never across it, to avoid
            // re-entrant deadlock with `ensure_child`), then confirm `child` is still attached.
            let _use = session.harness_use.read().await;
            let attached =
                session.child.lock().await.as_ref().is_some_and(|c| Arc::ptr_eq(c, &child));
            if !attached {
                return;
            }
            // Stamp the 30 s cooldown only once trust, spawn, and live attachment have all passed.
            let at = hub.clock_now();
            let claimed = session
                .idle_rhythm
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .try_claim_cloud_wake(at, CLOUD_V2_WAKE_EVERY_NS);
            if !claimed {
                return;
            }
            let params = json!({
                "sessionId": agent_sid,
                "configId": "cloud_wake",
                "value": cause,
            });
            match child
                .request_within(method::SESSION_SET_CONFIG_OPTION, params, CLOUD_V2_WAKE_TIMEOUT)
                .await
            {
                Some(Ok(_)) => {}
                Some(Err(e)) => {
                    tracing::debug!(session = %session.id, cause, "cloud-v2 wake: {}", e.message)
                }
                None => tracing::debug!(session = %session.id, cause, "cloud-v2 wake timed out"),
            }
        });
    }
}
