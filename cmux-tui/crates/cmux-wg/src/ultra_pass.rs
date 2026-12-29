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
    /// The repair data this end sends turned on while its own Auto is off: the peer asked.
    Peer,
    /// The repair data this end sends turned on, its own Auto being on.
    Sending,
    /// The repair data this end sends turned off.
    Stopped,
}

impl RepairWhy {
    /// A turn of what this end sends ([`RepairState::on`] is then whether it sends repair
    /// data), not of its own Auto.
    pub fn of_sending(self) -> bool {
        matches!(self, Self::Peer | Self::Sending | Self::Stopped)
    }
}

/// One turn of the repair data, with the tunnel's counters at that moment: of this end's own
/// Auto (on or off, and what turned it), or of what this end sends ([`RepairWhy::of_sending`]),
/// which also follows what the peer asked for. Kept for a watch (`WgNet::repair_watch`), so a
/// host can log each one: nothing here is read per datagram.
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

/// How many turns the tunnel keeps for a watcher that has not read them yet.
const KEPT: usize = 16;

/// The tunnel's last turns, numbered: a watch holds only its latest value, and a turn on that
/// a turn off follows before the watcher runs must still reach it.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct RepairTurns {
    /// Turns so far.
    count: u64,
    /// Turn `n` is at `n % KEPT`.
    kept: [RepairState; KEPT],
    /// This end's own Auto.
    auto: bool,
}

impl RepairTurns {
    fn slot(n: u64) -> usize {
        usize::try_from(n.checked_rem(KEPT as u64).unwrap_or(0)).unwrap_or(0)
    }

    fn push(&mut self, turn: RepairState) {
        if let Some(slot) = self.kept.get_mut(Self::slot(self.count)) {
            *slot = turn;
        }
        self.count = self.count.saturating_add(1);
    }

    /// Turn `n`, while it is kept.
    fn turn(&self, n: u64) -> Option<RepairState> {
        (n < self.count && self.count.saturating_sub(n) <= KEPT as u64)
            .then(|| self.kept.get(Self::slot(n)).copied())
            .flatten()
    }
}

/// A host's view of the repair data: each turn as it happens, in order, and the counters on
/// demand. It keeps nothing of the tunnel alive.
pub struct RepairWatch {
    state: tokio::sync::watch::Receiver<RepairTurns>,
    counters: std::sync::Weak<UltraCounters>,
    /// The turns read so far.
    read: u64,
}

impl RepairWatch {
    pub(crate) fn new(counters: &Arc<UltraCounters>) -> Self {
        let state = counters.repair.subscribe();
        // From now on: the turns before the watch are not its to tell.
        let read = state.borrow().count;
        Self { state, counters: Arc::downgrade(counters), read }
    }

    /// A turn that already happened and was not read yet, oldest first; none is skipped while
    /// the watcher is at most [`KEPT`] turns behind.
    pub fn pending(&mut self) -> Option<RepairState> {
        let turns = *self.state.borrow_and_update();
        while self.read < turns.count {
            self.read = self.read.max(turns.count.saturating_sub(KEPT as u64));
            let turn = turns.turn(self.read);
            self.read = self.read.saturating_add(1);
            if turn.is_some() {
                return turn;
            }
        }
        None
    }

    /// The next turn, in order; `None` once the tunnel is gone.
    pub async fn turned(&mut self) -> Option<RepairState> {
        loop {
            if let Some(turn) = self.pending() {
                return Some(turn);
            }
            self.state.changed().await.ok()?;
        }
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
            self.close_group_at(true);
        }
    }

    /// One pass of Auto: what it read (the loss on the way in, the segments sent again and
    /// those taken back), added to the tunnel's counters, and the connection the delay window
    /// holds the most of (`held`: window, bytes on the wire, segments queued). A host reads
    /// them between turns ([`RepairWatch::stats`]): a turn carries only what turned it.
    pub(crate) fn note_pass(
        &self,
        sample: LossSample,
        resent: u64,
        taken_back: u64,
        held: Option<(u32, u32, usize)>,
    ) {
        let counters = &self.counters;
        for (counter, by) in [
            (&counters.resent, resent),
            (&counters.taken_back, taken_back),
            (&counters.lost, sample.lost),
            (&counters.gaps, sample.gaps),
        ] {
            if by > 0 {
                UltraCounters::add(counter, by);
            }
        }
        let (window, flight, queued) = held.unwrap_or_default();
        counters.held_window.store(u64::from(window), Ordering::Relaxed);
        counters.held_flight.store(u64::from(flight), Ordering::Relaxed);
        counters.held_queued.store(queued as u64, Ordering::Relaxed);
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
        self.counters.repair.send_modify(|turns| {
            turns.auto = on;
            turns.push(RepairState {
                on,
                why,
                resent,
                lost: sample.lost,
                gaps: sample.gaps,
                stats,
            });
        });
    }

    /// Send in `mode` from now on; true when that turned the repair data on. A turn of what
    /// this end sends is a turn a watcher is told ([`RepairWhy::of_sending`]): the mode is the
    /// one agreed with the peer, so it turns on a peer's ask while this end's Auto is off.
    pub(crate) fn set_mode(&mut self, mode: UltraMode) -> bool {
        let was = self.mode != UltraMode::Off;
        let turned_on = self.switch_mode(mode);
        let on = self.mode != UltraMode::Off;
        if was != on {
            let stats = self.counters.snapshot();
            self.counters.repair.send_modify(|turns| {
                let why = match (on, turns.auto) {
                    (false, _) => RepairWhy::Stopped,
                    (true, true) => RepairWhy::Sending,
                    (true, false) => RepairWhy::Peer,
                };
                turns.push(RepairState { on, why, resent: 0, lost: 0, gaps: 0, stats });
            });
        }
        turned_on
    }

    /// Measurement only: the parity datagrams `poll_recv` consumed since the
    /// last call, by wire size (empty unless a receive tap is set).
    pub(crate) fn take_tapped_parity(&mut self) -> Vec<usize> {
        std::mem::take(&mut self.tapped_parity)
    }
}
