//! What the driver tells the repair layer at the end of a pass and when Auto turns the repair
//! data on or off, and what a host can watch of it ([`RepairState`]).

use super::*;

/// Why Auto's repair data turned on.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum RepairWhy {
    /// Nothing turned it on: it is off, or was turned off after a clean stretch.
    #[default]
    Clean,
    /// The stack sent a segment again and counted it as loss.
    Resent,
    /// A datagram's counter was skipped on the way in and is known lost.
    Lost,
    /// A datagram's counter was skipped on the way in and has not arrived yet.
    Gap,
}

/// Auto's repair data as it last turned on or off, with the tunnel's counters at that moment.
/// Sent on a watch (`WgNet::repair_watch`), so a host can log it: nothing here is read per
/// datagram.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct RepairState {
    pub on: bool,
    pub why: RepairWhy,
    /// Segments sent again that the turn counted.
    pub resent: u64,
    /// Counters known lost, and skipped, in the sample that turned it.
    pub lost: u64,
    pub gaps: u64,
    pub stats: UltraStats,
}

/// A host's view of Auto's repair data: each turn as it happens, and the counters on demand.
/// It keeps nothing of the tunnel alive.
pub struct RepairWatch {
    state: tokio::sync::watch::Receiver<RepairState>,
    counters: std::sync::Weak<UltraCounters>,
}

impl RepairWatch {
    pub(crate) fn new(counters: &Arc<UltraCounters>) -> Self {
        Self { state: counters.repair.subscribe(), counters: Arc::downgrade(counters) }
    }

    /// The next turn of Auto's repair data; `None` once the tunnel is gone.
    pub async fn turned(&mut self) -> Option<RepairState> {
        self.state.changed().await.ok()?;
        Some(*self.state.borrow_and_update())
    }

    /// The tunnel's counters now; `None` once the tunnel is gone.
    pub fn stats(&self) -> Option<UltraStats> {
        Some(self.counters.upgrade()?.snapshot())
    }
}

impl UltraUnderlay {
    /// Whether the pacer still holds data. While it does, a bulk group short of its size
    /// stays open over a pass's end: a paced flow on a link it fills sends one datagram a
    /// pass, and a group of one costs two parities (three times the bytes) where a full
    /// group costs half as much again.
    pub(crate) fn hold_bulk(&mut self, hold: bool) {
        self.holding = hold;
    }

    /// The end of a driver pass: the open group's parity leaves, except a bulk group's
    /// while the pacer holds its next datagrams ([`Self::hold_bulk`]).
    pub(super) fn end_pass(&mut self) {
        let bulk = self.group.as_ref().is_some_and(|group| group.priority == Some(Priority::Bulk));
        if !(self.holding && bulk) {
            self.close_group();
        }
    }

    /// Auto turned the repair data on or off, on this sample and count of resent segments.
    pub(crate) fn note_auto(&self, on: bool, sample: LossSample, resent: u64) {
        if on {
            UltraCounters::add(&self.counters.auto_on, 1);
        }
        let why = match (on, resent > 0, sample.lost > 0) {
            (false, ..) => RepairWhy::Clean,
            (true, true, _) => RepairWhy::Resent,
            (true, false, true) => RepairWhy::Lost,
            (true, false, false) => RepairWhy::Gap,
        };
        let stats = self.counters.snapshot();
        self.counters.repair.send_replace(RepairState {
            on,
            why,
            resent,
            lost: sample.lost,
            gaps: sample.gaps,
            stats,
        });
    }

    /// Measurement only: the parity datagrams `poll_recv` consumed since the
    /// last call, by wire size (empty unless a receive tap is set).
    pub(crate) fn take_tapped_parity(&mut self) -> Vec<usize> {
        std::mem::take(&mut self.tapped_parity)
    }
}
