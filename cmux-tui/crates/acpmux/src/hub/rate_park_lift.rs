//! Part of `rate_hold.rs`: a parked chat takes itself back (`Hub::spawn_park_lift`).

use super::super::*;
use super::{backoff_base, backoff_ms};
use std::time::Duration;

impl Hub {
    /// A chat its strikes parked at `parked_at` takes itself back once its backoff ran out:
    /// [`backoff_ms`] of its strikes from the continuation's minute ([`backoff_base`]), so half
    /// an hour with the default waits. Its continuation then goes on as at a retry
    /// ([`Hub::unpark_rate_hold`]: compacted first past [`COMPACT_BEFORE_TOKENS`], with what
    /// queued as one turn), and a 429 again is the next strike, which parks it again: one request
    /// per half hour, never a dead chat (Leo, 2026-11-24: "didn't we build auto retries for
    /// this? why do they fail instead of waiting it out?"). Until then the park stays: a person's
    /// Stop, retry or prompt, or a new park, ends this lift, and a closed chat is not lifted.
    ///
    /// `at`: when it lifts, when the park named it (a Stop's, `park_at_stop`); else the backoff
    /// of its strikes from `parked_at`.
    pub(super) fn spawn_park_lift(
        self: &Arc<Self>,
        session: &Arc<Session>,
        parked_at: u64,
        at: Option<u64>,
    ) {
        let hub = self.clone();
        let weak = Arc::downgrade(session);
        // One per park; it ends at the lift, with the chat, or with the hub.
        self.scope.spawn_until_cancelled("rate-park-lift", async move {
            hub.park_lift(weak, parked_at, at).await;
        });
    }

    /// [`Hub::spawn_park_lift`] for a chat known by its id (`park_at_stop` holds no `Arc`).
    pub(super) fn spawn_park_lift_of(self: &Arc<Self>, session: String, parked_at: u64, at: u64) {
        let hub = self.clone();
        self.scope.spawn_until_cancelled("rate-park-lift", async move {
            let found =
                hub.sessions.lock().unwrap_or_else(|e| e.into_inner()).get(&session).cloned();
            let Some(found) = found else { return };
            hub.park_lift(Arc::downgrade(&found), parked_at, Some(at)).await;
        });
    }

    async fn park_lift(
        self: &Arc<Self>,
        weak: std::sync::Weak<Session>,
        parked_at: u64,
        at: Option<u64>,
    ) {
        let at = match at {
            Some(at) => at,
            None => {
                let configured = self.config.read().await.auto_resume_delays_ms.clone();
                let base = backoff_base(&super::auto_resume::effective_delays(configured));
                let Some(session) = weak.upgrade() else { return };
                let mut s = session.rate_hold.lock();
                let at = parked_at.saturating_add(backoff_ms(s.strikes, base));
                if s.parked == Some(parked_at) {
                    s.lifts_at = Some(at);
                }
                at
            }
        };
        tokio::time::sleep(Duration::from_millis(at.saturating_sub(now_ms()))).await;
        let Some(session) = weak.upgrade() else { return };
        let (ours, by_stop) = {
            let mut s = session.rate_hold.lock();
            let ours = s.parked == Some(parked_at) && s.lifts_itself;
            // A Stop's park goes on without the cut turn's continuation: the Stop was of it.
            if ours && s.by_stop {
                s.continuation = false;
            }
            (ours, s.by_stop)
        };
        if !ours || session.status() == SessionStatus::Closed {
            return;
        }
        if by_stop {
            self.stop_auto_resume_quietly(&session);
        }
        self.unpark_rate_hold(&session, "backoff");
    }
}
