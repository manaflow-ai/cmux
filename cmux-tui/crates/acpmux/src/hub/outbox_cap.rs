//! The count bound on the settled deliveries an outbox keeps (see [`MAX_SETTLED`]).

use super::*;

/// At most this many settled deliveries kept at once, besides the team receipts: past it
/// ([`Book::cap_settled`]) the ones settled longest ago leave first, before [`KEEP_SETTLED_MS`]
/// if they must. One a peer still holds open (`open_on_peer`) and one not settled never leave
/// this way. A daemon that sent 17 a minute held 25,000 of them a day, each a whole request tree
/// in memory and rewritten in every snapshot (`outbox.json` 59 MB, every change walking every
/// record; 2026-11-28, the daemon on a control-plane host held 4 GB RSS at 160% CPU).
///
/// Measured: 97,000 settled deliveries held 337 MB over an empty outbox at start (about 3.4 KB
/// each in memory, 100,000 of them in the daemon test), and 24,500 plain ones were settled in a day
/// at the busiest daemon; `send --status` reads one by id, and 5,000 covers its last few hours.
pub const MAX_SETTLED: usize = 5_000;

/// The same for the team receipts (`is_team_receipt`), which live seven days: bookkeeping of a
/// message posted to the hub, about 400 bytes on disk each.
///
/// Measured: 73,000 receipts were 26 MB on disk, so 20,000 are about 7 MB.
pub const MAX_SETTLED_RECEIPTS: usize = 20_000;

/// At most this many deliveries open on their peer (`open_on_peer`: the peer took the message and
/// its journal was not seen to hold it yet) kept at once. Each is a whole request tree in memory
/// and in every snapshot, for up to 30 days, and nothing else bounded them: a daemon held 4,875 of
/// them (18 MB of `outbox.json`) beside its 5,000 settled ones, 3,000 of them from the last day
/// (2026-12-01). Past it ([`Book::cap_settled`]) the ones handed over longest ago stop being open:
/// they stay `delivered` (the peer did take them) and leave with the settled ones, giving up only
/// the resend a peer that lost its disk would get.
pub const MAX_OPEN_ON_PEER: usize = 5_000;

impl Book {
    /// Drops the settled deliveries past [`MAX_SETTLED`] (and the team receipts past
    /// [`MAX_SETTLED_RECEIPTS`]), the ones settled longest ago first. It runs only once a class is
    /// a tenth over its bound and then cuts to the bound, so a busy daemon does not sort on every
    /// change. Returns how many it dropped.
    pub(super) fn cap_settled(&mut self) -> usize {
        let mut dropped = 0;
        if self.deliveries.len() <= MAX_SETTLED + MAX_SETTLED / 10 {
            return dropped;
        }
        self.cap_open();
        for (receipts, cap) in [(false, MAX_SETTLED), (true, MAX_SETTLED_RECEIPTS)] {
            let mut kept: Vec<(u64, &String)> = self
                .deliveries
                .iter()
                .filter(|(_, d)| d.settled() && !d.open_on_peer && d.is_team_receipt() == receipts)
                .map(|(id, d)| (d.updated_at, id))
                .collect();
            if kept.len() <= cap + cap / 10 {
                continue;
            }
            kept.sort_unstable();
            let drop: Vec<String> = kept
                .iter()
                .take(kept.len().saturating_sub(cap))
                .map(|(_, id)| (*id).clone())
                .collect();
            dropped += drop.len();
            for id in drop {
                self.deliveries.remove(&id);
                self.dirty.remove(&id);
            }
        }
        dropped
    }

    /// Closes the open deliveries past [`MAX_OPEN_ON_PEER`], the ones handed over longest ago
    /// first, once the class is a tenth over; they become plain settled ones for the count bound.
    fn cap_open(&mut self) {
        let mut open: Vec<(u64, &String)> = self
            .deliveries
            .iter()
            .filter(|(_, d)| d.open_on_peer && d.settled())
            .map(|(id, d)| (d.created_at, id))
            .collect();
        if open.len() <= MAX_OPEN_ON_PEER + MAX_OPEN_ON_PEER / 10 {
            return;
        }
        open.sort_unstable();
        let close: Vec<String> =
            open.iter().take(open.len() - MAX_OPEN_ON_PEER).map(|(_, id)| (*id).clone()).collect();
        tracing::warn!(
            closed = close.len(),
            "open deliveries past their bound; no longer kept open"
        );
        for id in close {
            if let Some(d) = self.deliveries.get_mut(&id) {
                d.open_on_peer = false;
                d.proof = None;
            }
            self.dirty.insert(id);
        }
    }

    /// How many changes that leave a delivery settled can pass before [`Self::cap_settled`]
    /// has anything to drop: it drops only from a class past its bound, and each such change
    /// grows a class by at most one. A busy daemon holding up to 20,000 receipts is always
    /// past the count gate, so the classes' room is what spares it a walk on every change.
    pub(super) fn cap_room(&self) -> usize {
        let room = |count: usize, cap: usize| (cap + cap / 10 + 1).saturating_sub(count);
        let (mut settled, mut receipts) = (0usize, 0usize);
        for d in self.deliveries.values().filter(|d| d.settled() && !d.open_on_peer) {
            let count = if d.is_team_receipt() { &mut receipts } else { &mut settled };
            *count = count.saturating_add(1);
        }
        let open = self.deliveries.values().filter(|d| d.open_on_peer && d.settled()).count();
        room(settled, MAX_SETTLED)
            .min(room(receipts, MAX_SETTLED_RECEIPTS))
            .min(room(open, MAX_OPEN_ON_PEER))
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "outbox_cap_tests.rs"]
mod tests;
