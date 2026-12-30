//! Ranks between bulk connections ([`Pacer::set_port_rank`], off unless a
//! caller sets them): a caller that runs several streams to one peer gives
//! each stream's port a rank, lower first. Without them every delay window
//! takes about the same share of a slow path.
//!
//! - Ranks up to [`STRICT_RANKS`] are strict. While a connection of such a
//!   rank has a backlog here, every connection of a worse rank sends no
//!   fresh data.
//! - A strict rank past [`ABSOLUTE_RANKS`] leaves the strict ranks after it
//!   [`GUARD_SHARE_PERCENT`] of the bytes (the guard): a long transfer of a better
//!   rank slows what the user looks at and never stops it. The weighted
//!   ranks get none of it.
//! - The weighted ranks (transfers and everything that can wait) have a share of their own
//!   under the same strict ranks: [`TRANSFER_SHARE_PERCENT`] of the bytes, out of the holding
//!   rank's part (the guard's share stays a share of the whole), split among them by weight. A file never stops for as long as a chat or the list is busy. Under a rank
//!   up to [`ABSOLUTE_RANKS`] (keys) they get only the starve rule's packet.
//! - Ranks past [`STRICT_RANKS`] share what the strict ones leave, by weight
//!   ([`weight_of`]: 600 / rank, so ranks 100 and 200 share 6 : 3).
//!   Each has a virtual time, its bytes sent over its weight; the one that
//!   is ahead of another that could send now waits for it. A connection
//!   that had nothing to send banks no credit, and one its own delay window
//!   holds does not hold the others (the path is not left idle for it).
//! - Two things keep every held connection alive: what is not fresh data
//!   (ACKs, resends, probes) still leaves, and after [`STARVE_AFTER`]
//!   without sending data it sends one packet, so its TCP sees progress and
//!   it is never starved forever.

use std::time::Duration;

use tokio::time::Instant;

use super::{Connection, Pacer};

/// The rank of a connection on a port [`Pacer::set_port_rank`] does not name.
pub const UNRANKED: u8 = 100;
/// How long a connection a better rank holds goes without sending data
/// before it sends one packet anyway (about 38 kbit/s at 1200 bytes).
pub(crate) const STARVE_AFTER: Duration = Duration::from_millis(250);
/// How long the last strict rank ([`STRICT_RANKS`], the Workspaces list) goes on holding the
/// weighted ranks after it last had a backlog here, while it still has data unacknowledged.
/// A bulk read has nothing queued here between two windows while it waits for
/// acknowledgements, most of all in its first seconds when the window is small; measured (a
/// 2000 KB list, 8 background chats, no tab open) 144 KB of background left through those
/// gaps and the list's window grew more slowly behind them. Longer than a relay's round
/// trip (300 ms measured), so the hold lasts from one window to the next; short enough
/// that a list that stalls frees the rest in half a second. Only that rank lingers: a tab
/// on screen (a better strict rank) sends as its program writes, and its gaps are idle time
/// the list and the background use. The starve rule still gives each held stream its packet.
pub(crate) const LINGER: Duration = Duration::from_millis(500);
/// Ranks up to this one are strict; the ranks past it share by weight.
pub const STRICT_RANKS: u8 = 50;
/// Strict ranks up to this one hold every worse rank outright. A strict rank past it leaves
/// the strict ranks after it the guard's share.
pub const ABSOLUTE_RANKS: u8 = 25;
/// The guard: of the bytes a strict rank past [`ABSOLUTE_RANKS`] and the strict ranks it
/// holds send together, the held ones' share in percent. With the phone link's ranks it is
/// the floor a full read of the Workspaces list keeps under the tab on screen: a chat or a
/// terminal that never stops sending slows the list and does not stop it. **0 makes the
/// holding rank strictly first** (the held ranks then get only the starve floor).
/// [`GUARD_SHARE_ENV`] overrides it for a process.
pub const GUARD_SHARE_PERCENT: u64 = 20;
/// `CMUX_WG_RANK_GUARD_PERCENT`: [`GUARD_SHARE_PERCENT`] for this process, 0 to 50, read once.
pub const GUARD_SHARE_ENV: &str = "CMUX_WG_RANK_GUARD_PERCENT";
/// The most the held ranks may be given: past a half the holding rank would not be first.
const GUARD_SHARE_MAX: u64 = 50;

/// The guard's share of one tunnel ([`GUARD_SHARE_PERCENT`] unless set).
#[derive(Debug, Clone, Copy)]
pub(super) struct GuardShare(u64);

impl Default for GuardShare {
    fn default() -> Self {
        static FROM_ENV: std::sync::OnceLock<u64> = std::sync::OnceLock::new();
        Self(*FROM_ENV.get_or_init(|| {
            std::env::var(GUARD_SHARE_ENV)
                .ok()
                .and_then(|value| value.trim().parse::<u64>().ok())
                .map_or(GUARD_SHARE_PERCENT, |percent| percent.min(GUARD_SHARE_MAX))
        }))
    }
}

/// What `sent` bytes of the holding strict rank bank for the strict ranks it holds (`guard`,
/// when one waits) and for the weighted ranks (`transfers`, when one waits), in that order.
/// Each share is a percent of the whole link and comes out of the holder's part: with both
/// waiting at 20 and 5 the holder keeps 75, so the list's floor does not shrink when a
/// transfer starts. Rounded up, so a share is never under its percent for the rounding.
pub(super) fn banked(
    sent: u64,
    guard: Option<GuardShare>,
    transfers: Option<TransferShare>,
) -> (u64, u64) {
    let (guard, transfers) =
        (guard.map_or(0, |share| share.0), transfers.map_or(0, |share| share.0));
    let holder = 100u64.saturating_sub(guard).saturating_sub(transfers).max(1);
    (sent.saturating_mul(guard).div_ceil(holder), sent.saturating_mul(transfers).div_ceil(holder))
}
/// The transfers' share: of the bytes the strict ranks past [`ABSOLUTE_RANKS`] and the weighted
/// ranks they hold send together, the weighted ones' part in percent (Aziz, 2026-12-14: media
/// and files are weighted, not strictly last, "we don't want media to forever stall"). Before
/// it a transfer under a busy chat had the starve rule alone: one packet each
/// [`STARVE_AFTER`], 38 kbit/s whatever the link carries. **0 is that again.**
/// [`TRANSFER_SHARE_ENV`] overrides it for a process.
pub(super) const TRANSFER_SHARE_PERCENT: u64 = 5;
/// `CMUX_WG_TRANSFER_SHARE_PERCENT`: [`TRANSFER_SHARE_PERCENT`] for this process, 0 to 20, read once.
pub(super) const TRANSFER_SHARE_ENV: &str = "CMUX_WG_TRANSFER_SHARE_PERCENT";
/// The most the weighted ranks may be given under the strict ones.
const TRANSFER_SHARE_MAX: u64 = 20;

/// The transfers' share of one tunnel ([`TRANSFER_SHARE_PERCENT`] unless set).
#[derive(Debug, Clone, Copy)]
pub(super) struct TransferShare(u64);

impl Default for TransferShare {
    fn default() -> Self {
        static FROM_ENV: std::sync::OnceLock<u64> = std::sync::OnceLock::new();
        Self(*FROM_ENV.get_or_init(|| {
            std::env::var(TRANSFER_SHARE_ENV)
                .ok()
                .and_then(|value| value.trim().parse::<u64>().ok())
                .map_or(TRANSFER_SHARE_PERCENT, |percent| percent.min(TRANSFER_SHARE_MAX))
        }))
    }
}

/// The most the guard banks: two full packets, so the held ranks' share leaves spread out.
pub(super) const GUARD_MAX: u64 = 3000;
/// Virtual time per byte at weight 1.
pub(super) const VTIME_SCALE: u64 = 64;
/// How far ahead in virtual time a connection may be of one that could send: about one
/// packet at the smallest weight in use.
pub(super) const VTIME_SLACK: u64 = 1500 * VTIME_SCALE / 3;

/// The weight of a rank past [`STRICT_RANKS`] among its like.
pub(super) fn weight_of(rank: u8) -> u64 {
    600u64.checked_div(u64::from(rank.max(1))).unwrap_or(1).max(1)
}

/// What may hold a connection for its rank at one moment ([`Pacer::holders`]).
#[derive(Debug, Clone, Copy, Default)]
pub(super) struct Holders {
    /// Bytes the guard has banked for the strict ranks `strict` holds ([`GUARD_SHARE_PERCENT`]).
    pub(super) guard: u64,
    /// Bytes banked for the weighted ranks the strict ranks hold ([`TRANSFER_SHARE_PERCENT`]).
    pub(super) transfers: u64,
    /// Whether a weighted rank has a backlog.
    pub(super) weighted_waits: bool,
    /// Whether a strict rank worse than `strict` has a backlog too.
    pub(super) strict_waits: bool,
    /// The best strict rank with a backlog.
    pub(super) strict: Option<u8>,
    /// The last strict rank is between two windows ([`LINGER`]): it holds the weighted ranks.
    pub(super) lingers: bool,
    /// The least virtual time among the weighted connections with a backlog that could send.
    pub(super) vtime: Option<u64>,
}

impl Connection {
    /// Whether this one's rank has it wait now: a strict rank better than its own has a
    /// backlog, or it shares by weight and is ahead of one that could send.
    pub(super) fn held_by(&self, holders: Holders) -> bool {
        if holders.strict.is_some_and(|strict| self.rank > strict) {
            return !(self.on_guard(holders) || self.on_share(holders));
        }
        self.rank > STRICT_RANKS
            && (self.ahead(holders) || (holders.lingers && !self.on_share(holders)))
    }

    /// Whether this one is ahead, in virtual time, of a weighted connection that could send.
    fn ahead(&self, holders: Holders) -> bool {
        holders.vtime.is_some_and(|least| self.vtime > least.saturating_add(VTIME_SLACK))
    }

    /// Whether the transfers' share lets this one's head leave although a strict rank holds
    /// it (with a backlog, or between two windows of the list): a weighted rank, not ahead of
    /// its like, under a strict rank past [`ABSOLUTE_RANKS`], with the head's bytes banked.
    pub(super) fn on_share(&self, holders: Holders) -> bool {
        let strict_holds = holders.strict.map_or(holders.lingers, |strict| strict > ABSOLUTE_RANKS);
        self.rank > STRICT_RANKS
            && strict_holds
            && !self.ahead(holders)
            && self.queue.front().is_some_and(|head| holders.transfers >= head.len() as u64)
    }

    /// Whether this is the last strict rank between two windows of a read ([`LINGER`]).
    fn lingers(&self, now: Instant) -> bool {
        self.rank == STRICT_RANKS
            && self.flight() > 0
            && self.backlog.is_some_and(|at| now.saturating_duration_since(at) < LINGER)
    }

    /// Whether the guard lets this one's head leave although a better strict rank has a
    /// backlog: a strict rank, held by one past [`ABSOLUTE_RANKS`], with the head's bytes banked.
    pub(super) fn on_guard(&self, holders: Holders) -> bool {
        holders.strict.is_some_and(|strict| strict > ABSOLUTE_RANKS && self.rank > strict)
            && self.rank <= STRICT_RANKS
            && self.queue.front().is_some_and(|head| holders.guard >= head.len() as u64)
    }

    /// Whether its rank holds this one's head now ([`Self::held_by`]): its head is fresh data
    /// and it sent data within [`STARVE_AFTER`].
    pub(super) fn outranked(&self, holders: Holders, now: Instant) -> bool {
        self.held_by(holders)
            && !self.interactive()
            && self.fresh_head().is_some()
            && now.saturating_duration_since(self.data_left) < STARVE_AFTER
    }
}

impl Pacer {
    /// Rank the bulk connections with `port` at either end (lower goes first, a port not
    /// named is [`UNRANKED`]): see the module documentation. A port named again takes the new
    /// rank, and connections open now are ranked again. With no port named (the default)
    /// nothing is held for rank.
    pub(crate) fn set_port_rank(&mut self, port: u16, rank: u8) {
        self.port_ranks.retain(|(named, _)| *named != port);
        self.port_ranks.push((port, rank));
        let ranks = &self.port_ranks;
        for (flow, connection) in &mut self.connections {
            connection.rank = rank_of(ranks, flow.1, flow.3);
        }
    }

    /// The guard's share in percent ([`GUARD_SHARE_PERCENT`]); 0: the holding rank is strictly
    /// first. Tests set it here; a process sets it with [`GUARD_SHARE_ENV`].
    #[cfg(test)]
    pub(crate) fn set_guard_share(&mut self, percent: u64) {
        self.guard_share = GuardShare(percent.min(GUARD_SHARE_MAX));
    }

    /// The transfers' share in percent ([`TRANSFER_SHARE_PERCENT`]); 0: the weighted ranks
    /// have the starve rule alone under a strict rank. Tests set it here; a process sets it
    /// with [`TRANSFER_SHARE_ENV`].
    #[cfg(test)]
    pub(crate) fn set_transfer_share(&mut self, percent: u64) {
        self.transfer_share = TransferShare(percent.min(TRANSFER_SHARE_MAX));
    }

    /// What holds connections for rank now; nothing when no rank is set.
    pub(super) fn holders(&self, now: Instant) -> Holders {
        let mut holders =
            Holders { guard: self.guard, transfers: self.transfers, ..Holders::default() };
        if self.port_ranks.is_empty() {
            return holders;
        }
        let mut worst = None::<u8>;
        for connection in self.connections.values() {
            if connection.queue.is_empty() || connection.interactive() {
                holders.lingers |= connection.lingers(now);
                continue;
            }
            if connection.rank <= STRICT_RANKS {
                holders.strict =
                    Some(holders.strict.map_or(connection.rank, |best| best.min(connection.rank)));
                worst = Some(worst.map_or(connection.rank, |worst| worst.max(connection.rank)));
            } else {
                holders.weighted_waits = true;
                // One its own delay window holds waits for an ACK: the others go on meanwhile.
                if connection.window_open() {
                    holders.vtime = Some(
                        holders.vtime.map_or(connection.vtime, |least| least.min(connection.vtime)),
                    );
                }
            }
        }
        holders.strict_waits = worst > holders.strict;
        holders
    }
}

/// The rank of a connection between `local` and `remote` ports: the better one when both
/// ports are named.
pub(super) fn rank_of(ranks: &[(u16, u8)], local: u16, remote: u16) -> u8 {
    ranks
        .iter()
        .filter(|(port, _)| *port == local || *port == remote)
        .map(|(_, rank)| *rank)
        .min()
        .unwrap_or(UNRANKED)
}
