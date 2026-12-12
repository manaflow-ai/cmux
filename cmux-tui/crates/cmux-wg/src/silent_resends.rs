//! Segments TCP sent again while nothing arrived from the peer: loss, or an outage?
//!
//! Auto turns repair data on when the stack sends a segment again
//! ([`crate::ultra_auto`]). A path that passes nothing for a few seconds (a
//! tunnel, an elevator, a relay that stalls) makes every connection's
//! retransmission timer fire while it lasts, and none of those segments was
//! lost to anything repair data can rebuild. Counted, each outage turned
//! repair on for both ends, and on a slow path the repair bytes and the
//! resends then queued ahead of what the person waited for: over a relay at
//! 1.5 Mbit/s a key's echo stayed near 1 s for some 10 s after each 3 s
//! outage, against 0.34 s with repair off (link_chat_bench, 2026-12-12).
//!
//! So a resend made while the peer is silent waits for its verdict. When the
//! peer is heard again, the silence that ended says which it was: shorter
//! than [`OUTAGE`], the resends count as loss, one silence late; that long
//! or longer, they are dropped (the driver resends what is in flight then
//! anyway, [`crate::pacing::Pacer::path_changed`]).

use std::time::Duration;

use tokio::time::Instant;

/// The peer counts as silent once nothing arrived from it for this long. Under the minimum
/// retransmission timeout (1 s) less a long round trip, so an outage's first resend already
/// finds it silent; over the gap between a busy peer's packets, so loss on a path that
/// still delivers counts at once.
const SILENT: Duration = Duration::from_millis(500);
/// A silence this long was an outage (the driver's `RESUME_GAP`).
const OUTAGE: Duration = Duration::from_secs(2);

#[derive(Debug, Default)]
pub(crate) struct SilentResends {
    /// Resends waiting for their verdict, and when the peer was last heard before them.
    waiting: Option<(u64, Instant)>,
}

impl SilentResends {
    /// `resent` segments were sent again since the last call; `heard` is when the peer's
    /// last data arrived. The number to count as loss now.
    pub(crate) fn count(&mut self, resent: u64, heard: Option<Instant>, now: Instant) -> u64 {
        let Some(heard) = heard else { return resent };
        if now.saturating_duration_since(heard) >= SILENT {
            if resent > 0 {
                let (waiting, since) = self.waiting.unwrap_or((0, heard));
                self.waiting = Some((waiting + resent, since));
            }
            return 0;
        }
        match self.waiting.take() {
            Some((waiting, since)) if heard.saturating_duration_since(since) < OUTAGE => {
                resent + waiting
            }
            _ => resent,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_resend_while_the_peer_is_heard_counts_at_once() {
        let now = Instant::now();
        let mut resends = SilentResends::default();
        assert_eq!(resends.count(2, Some(now - Duration::from_millis(40)), now), 2);
        assert_eq!(resends.count(3, None, now), 3, "before the peer's first data");
    }

    #[test]
    fn resends_during_an_outage_are_not_loss() {
        let start = Instant::now();
        let mut resends = SilentResends::default();
        // Nothing arrives for 3 s; the timers fire at 1 s and 2 s.
        assert_eq!(resends.count(4, Some(start), start + Duration::from_secs(1)), 0);
        assert_eq!(resends.count(4, Some(start), start + Duration::from_secs(2)), 0);
        let back = start + Duration::from_secs(3);
        assert_eq!(resends.count(0, Some(back), back + Duration::from_millis(5)), 0);
        // What is sent again after it, with the peer heard, is loss again.
        assert_eq!(resends.count(1, Some(back), back + Duration::from_millis(50)), 1);
    }

    #[test]
    fn a_resend_answered_within_a_short_silence_counts_when_the_peer_is_heard() {
        let start = Instant::now();
        let mut resends = SilentResends::default();
        // An idle link loses one segment: the timer fires 1 s later, its ACK comes at 1.3 s.
        assert_eq!(resends.count(1, Some(start), start + Duration::from_secs(1)), 0);
        let back = start + Duration::from_millis(1300);
        assert_eq!(resends.count(0, Some(back), back + Duration::from_millis(5)), 1);
        assert_eq!(resends.count(0, Some(back), back + Duration::from_millis(10)), 0, "once");
    }
}
