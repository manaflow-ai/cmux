//! The tunnel's loss repair as a link sees it: its counters for the link's path report, and a
//! local log line each time Auto turns the repair data on or off.
//!
//! The lines stay in this device's log; nothing here is sent anywhere. A Mac's host keeps what
//! `tracing` writes; a phone keeps only what its app logs, so the app gets the same notes
//! through [`crate::Link::repair_feed`]. They say what turned the
//! repair data on (segments sent again, or datagrams lost on the way in) and what it cost
//! (repair bytes beside data bytes), which no other line on either end says.

use std::time::Duration;

use cmux_wg::{RepairWatch, UltraStats, WgNet};
use tokio::time::Instant;

use super::Guard;

/// While the repair data is on, its counters are logged this often: an upload that runs
/// inside one on-period is then read from the lines around it.
const BEAT: Duration = Duration::from_secs(10);

/// The loss repair counters of the tunnel a link's `transport` holds ([`Guard`]), for the link's
/// path report ([`crate::link_proof`]): `None` for another transport, or once the tunnel is gone.
pub(crate) fn repair_of(transport: &(dyn std::any::Any + Send)) -> Option<crate::link_proof::RepairCounts> {
    let net = transport.downcast_ref::<Guard>()?.session.net().ok()?;
    let stats = net.ultra_stats();
    Some(crate::link_proof::RepairCounts { turned_on: stats.auto_on, rebuilt: stats.recovered })
}

/// One line about a tunnel's repair data: a turn of this end's Auto (`why` `resent`, `lost`,
/// `gap`, or `clean` for off), a turn of what this end sends (`sending`; `peer` when the peer
/// asked while this end's Auto is off; `stopped`), or the counters while either stays on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RepairNote {
    /// Auto just turned (on or off); false for the line every [`BEAT`] while it is on.
    pub turned: bool,
    pub on: bool,
    /// What turned it (see above).
    pub why: &'static str,
    /// What the turn counted: segments sent again, counters known lost, counters skipped. On
    /// the line while it stays on: what the tunnel counted since the line before.
    pub resent: u64,
    pub lost: u64,
    pub gaps: u64,
    /// Segments sent again that turned out not to be loss, since the line before.
    pub taken_back: u64,
    /// The connection with the most data waiting behind its delay window now: that window
    /// and its bytes on the wire, and the segments waiting (all zero with none waiting).
    pub window: u64,
    pub flight: u64,
    pub queued: u64,
    /// The tunnel's counters now: times Auto turned on, datagrams rebuilt, repair and data bytes.
    pub turned_on: u64,
    pub rebuilt: u64,
    pub repair_bytes: u64,
    pub data_bytes: u64,
}

impl RepairNote {
    fn new(
        turned: bool,
        on: bool,
        why: &'static str,
        counted: (u64, u64, u64),
        stats: UltraStats,
        before: UltraStats,
    ) -> Self {
        Self {
            turned,
            on,
            why,
            resent: counted.0,
            lost: counted.1,
            gaps: counted.2,
            taken_back: stats.taken_back.saturating_sub(before.taken_back),
            window: stats.held_window,
            flight: stats.held_flight,
            queued: stats.held_queued,
            turned_on: stats.auto_on,
            rebuilt: stats.recovered,
            repair_bytes: stats.overhead_bytes,
            data_bytes: stats.data_bytes,
        }
    }
}

/// The notes of one tunnel, as they happen. Nothing is read per datagram.
pub struct RepairFeed {
    watch: RepairWatch,
    /// While the repair data is on: when the next "still on" note is due.
    beat: Option<Instant>,
    why: &'static str,
    /// This end's own Auto is on; this end sends repair data (also on the peer's ask).
    auto: bool,
    sending: bool,
    /// The tunnel's counters at the note before.
    before: UltraStats,
}

impl RepairFeed {
    fn new(watch: RepairWatch) -> Self {
        let before = watch.stats().unwrap_or_default();
        Self { watch, beat: None, why: "clean", auto: false, sending: false, before }
    }

    /// The next note; `None` once the tunnel is gone. Safe to drop and call again.
    pub async fn next(&mut self) -> Option<RepairNote> {
        let turn = match self.beat {
            Some(at) => tokio::time::timeout_at(at, self.watch.turned()).await,
            None => Ok(self.watch.turned().await),
        };
        match turn {
            Ok(state) => {
                let state = state?;
                if state.why.of_sending() {
                    self.sending = state.on;
                } else {
                    self.auto = state.on;
                }
                // Keep the beat already due while it stays on: a turn must not put it off.
                self.beat =
                    (self.auto || self.sending).then(|| self.beat.unwrap_or_else(|| Instant::now() + BEAT));
                self.why = match state.why {
                    cmux_wg::RepairWhy::Clean => "clean",
                    cmux_wg::RepairWhy::Resent => "resent",
                    cmux_wg::RepairWhy::Lost => "lost",
                    cmux_wg::RepairWhy::Gap => "gap",
                    cmux_wg::RepairWhy::Peer => "peer",
                    cmux_wg::RepairWhy::Sending => "sending",
                    cmux_wg::RepairWhy::Stopped => "stopped",
                };
                let counted = (state.resent, state.lost, state.gaps);
                // A turn's counters are those of its moment; the gauges are read now.
                let now = self.watch.stats().unwrap_or(state.stats);
                let before = std::mem::replace(&mut self.before, now);
                Some(RepairNote::new(true, state.on, self.why, counted, now, before))
            }
            Err(_) => {
                self.beat = Some(Instant::now() + BEAT);
                let now = self.watch.stats()?;
                let before = std::mem::replace(&mut self.before, now);
                let counted = (
                    now.resent.saturating_sub(before.resent),
                    now.lost.saturating_sub(before.lost),
                    now.gaps.saturating_sub(before.gaps),
                );
                Some(RepairNote::new(false, true, self.why, counted, now, before))
            }
        }
    }
}

impl crate::Link {
    /// The tunnel's loss repair counters, while a WireGuard tunnel runs under this link.
    pub(crate) fn repair(&self) -> Option<crate::link_proof::RepairCounts> {
        self.of_transport(repair_of)
    }

    /// The repair notes of the WireGuard tunnel under this link, for the app to log on its own
    /// device; `None` for another transport.
    pub fn repair_feed(&self) -> Option<RepairFeed> {
        self.of_transport(|transport| {
            let net = transport.downcast_ref::<Guard>()?.session.net().ok()?;
            Some(RepairFeed::new(net.repair_watch()))
        })
    }
}

/// `started`, with its repair notes logged for as long as the tunnel lives.
pub(super) fn log<E>(started: Result<WgNet, E>) -> Result<WgNet, E> {
    if let Ok(net) = &started {
        let mut feed = RepairFeed::new(net.repair_watch());
        tokio::spawn(async move {
            while let Some(note) = feed.next().await {
                tracing::info!(
                    on = note.on,
                    why = note.why,
                    resent = note.resent,
                    lost = note.lost,
                    gaps = note.gaps,
                    taken_back = note.taken_back,
                    window = note.window,
                    flight = note.flight,
                    queued = note.queued,
                    turned_on = note.turned_on,
                    rebuilt = note.rebuilt,
                    repair_bytes = note.repair_bytes,
                    data_bytes = note.data_bytes,
                    "{}",
                    if note.turned { "link repair turned" } else { "link repair still on" }
                );
            }
        });
    }
    started
}
