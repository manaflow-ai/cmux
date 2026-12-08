//! Part of `Hub`; see `hub/mod.rs`. A message a peer's session took (open on its peer,
//! `hub/open_delivery.rs`) whose session then ended there bounces as soon as this daemon reads
//! that the session is gone, not at its next resend.
//!
//! An open delivery is sent again only when its peer's link is ready again, at most once per
//! doubling wait (`open_delivery::resend_due`: 1 min, 2, 4, ... 16 times). A resend to a session
//! that is gone is refused, and only then did the delivery fail and bounce to its sender. NOW
//! escalations sent on 2026-12-07 to `cmux21/chief` (session `01a222cf`) and
//! `cmux34/ci-scheduler-v3-2` (`01a251f8`) were taken by those sessions, which then ended; they
//! bounced 19 to 25 hours later (2026-12-08 18:32 to 19:17Z), and the reds they carried reached
//! nobody meanwhile.
//!
//! Ended, as opposed to asleep: the peer's link is up and this link's whole list is applied
//! (`Peer::rows_ready`), and the pinned session is not on it (the peer purged it, or its list no
//! longer has it). A hibernating session (`idle`: no process, a prompt starts it again) and a
//! closed one are still listed and keep their messages. A peer that is down or has not listed
//! since it came back proves nothing: its open deliveries keep waiting as before, bounded by
//! `outbox::OPEN_ON_PEER_FOR_MS`. This is the same evidence a resend's refusal reads (the
//! hub's rows: `no session matches`), read when it changes instead of on the next resend.
//!
//! The delivery fails with a `no_session: ` error, so `acpmux send --status` says
//! `reason: no_session` and the sender reroutes, as for a send to a name its machine never had
//! (`hub/no_session.rs`).

use std::collections::HashSet;

use super::Hub;
use super::no_session::NO_SESSION_PREFIX;
use super::outbox::Pin;

/// The error of an open delivery whose pinned session ended on its peer.
pub(crate) fn ended_error(pin: &Pin) -> String {
    format!(
        "{NO_SESSION_PREFIX}no session {session} on {peer} any more: it ended there after it took \
         this message, which may never have been read; send it to another session",
        session = pin.session,
        peer = pin.peer,
    )
}

impl Hub {
    /// Fails, and so bounces to their senders, the deliveries open on peer `peer` whose pinned
    /// session is not on its list, once that list is the link's whole one. Answers their ids;
    /// none while the peer is down or has not listed yet.
    pub(super) fn bounce_open_to_ended(&self, peer: &str) -> Vec<String> {
        let Some(p) = self.peer(peer) else { return Vec::new() };
        if !p.rows_ready.load(std::sync::atomic::Ordering::SeqCst) {
            return Vec::new();
        }
        let listed: HashSet<String> = {
            let map = self.remote_sessions.read();
            map.values()
                .filter(|r| r.peer == peer)
                .map(|r| r.receipt.mux_session_id.clone())
                .collect()
        };
        let failed =
            self.outbox.fail_open_to(peer, |pin| !listed.contains(&pin.session), ended_error);
        if !failed.is_empty() {
            tracing::warn!(
                peer = %peer,
                count = failed.len(),
                "messages to sessions that ended on their peer bounced"
            );
        }
        failed
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "open_ended_tests.rs"]
mod tests;
