//! How many unacknowledged bytes the Tunnel lane may have on its carrier.
//!
//! A carrier's buffers (the pipe into ssh, its socket, a proxy) hold whatever the sender
//! writes, and every lane that shares the carrier waits behind those bytes: a forwarded
//! download kept ~0.5 MiB there, and terminal output waited about 25 ms behind it at 5 ms
//! RTT. The writer's own queue holds at most one frame per lane, so the fix is to write
//! less ahead: this window keeps Tunnel bytes near the carrier's bandwidth-delay product.
//!
//! The rule is delay based, per round (one RTT, from a frame's push to its
//! acknowledgement). The smallest sample of a round, minus the smallest sample seen on this
//! carrier, is the standing queue; at the rate the round measured it is a number of bytes.
//! The queue a person feels is time: [`target`] allows 1 ms, or an eighth of the path's own
//! RTT on a long path, where that much more is not felt and a tighter bound only measures
//! jitter. A frame's own transfer time is in every sample, so one frame of queue is normal.
//!
//! Until the first queue over the target the window doubles each round; then it grows by an
//! eighth per round while the queue is under half the target (or one frame) and sheds the
//! excess once it is over the target and two frames. It never goes under [`FLOOR`], so
//! Tunnel always moves. A carrier change starts a new pacer, since its path has another RTT.

use std::time::Duration;

/// The first round's window: enough to start a fast download, small enough that the
/// overshoot on a short RTT drains in one round.
const INITIAL_WINDOW: usize = 512 * 1024;
/// One forwarded copy chunk: the unit of queue.
const FRAME: usize = 32 * 1024;
/// Two frames: Tunnel always has bytes on the carrier.
const FLOOR: usize = 2 * FRAME;
/// Far above any lane's delivery window; only keeps the arithmetic bounded.
const CEILING: usize = 64 * 1024 * 1024;
/// The standing queue the window allows on a short path.
const MIN_TARGET: Duration = Duration::from_millis(1);
/// Rounds at [`FLOOR`] with a large queue before that delay counts as the path's own (the
/// route got longer): the floor cannot have made it.
const ROUNDS_TO_ACCEPT_DELAY: u32 = 4;

/// The window's growth phase.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Phase {
    /// Doubles each round until a queue forms.
    Opening,
    /// Holds the queue near the target.
    Holding,
}

/// What a round's standing queue says about the window.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Queue {
    /// Under half the target, or at most one frame: room to grow.
    Small,
    /// Near the target: keep the window.
    Held,
    /// Over the target and two frames: shed `excess` bytes.
    Large { excess: usize },
}

/// One round: it ends when the frame that was last sent at its start is acknowledged.
#[derive(Clone, Debug)]
struct Round {
    ends_at: u64,
    smallest: Duration,
    /// The most bytes in flight at an acknowledgement of the round.
    peak: usize,
}

#[derive(Clone, Debug)]
pub(crate) struct TunnelPacer {
    window: usize,
    phase: Phase,
    /// The smallest push-to-acknowledgement time on this carrier.
    base: Option<Duration>,
    /// `None` until the first acknowledgement starts the first round.
    round: Option<Round>,
    delayed_at_floor: u32,
}

impl Default for TunnelPacer {
    fn default() -> Self {
        Self {
            window: INITIAL_WINDOW,
            phase: Phase::Opening,
            base: None,
            round: None,
            delayed_at_floor: 0,
        }
    }
}

impl TunnelPacer {
    /// Unacknowledged bytes the lane may have now. A frame always goes when none are.
    pub(crate) fn window(&self) -> usize {
        self.window
    }

    /// An acknowledgement through `acknowledged`, whose newest frame took `sample` from its
    /// push, with `in_flight` bytes unacknowledged before it; `last_sent` is the lane's newest
    /// sequence.
    pub(crate) fn on_ack(
        &mut self,
        sample: Duration,
        in_flight: usize,
        acknowledged: u64,
        last_sent: u64,
    ) {
        let base = self.base.map_or(sample, |base| base.min(sample));
        self.base = Some(base);
        let next = Round { ends_at: last_sent, smallest: Duration::MAX, peak: 0 };
        let Some(round) = self.round.as_mut() else {
            self.round = Some(next);
            return;
        };
        round.smallest = round.smallest.min(sample);
        round.peak = round.peak.max(in_flight);
        if acknowledged < round.ends_at {
            return;
        }
        let Round { smallest, peak, .. } = std::mem::replace(round, next);
        // The bytes that were in flight, not the window, are what made a queue; only a round
        // the window held back says the window is too small.
        let used = peak.min(self.window);
        let filled = peak.saturating_add(FRAME) >= self.window;
        let queue = classify(used, base, smallest);
        self.window = match (self.phase, queue) {
            (Phase::Opening, Queue::Large { excess }) => {
                self.phase = Phase::Holding;
                used.saturating_sub(excess)
            }
            (Phase::Opening, _) if filled => self.window.saturating_mul(2),
            (Phase::Holding, Queue::Large { excess }) => used.saturating_sub(excess),
            (Phase::Holding, Queue::Small) if filled => {
                self.window.saturating_add((self.window / 8).max(FRAME))
            }
            _ => self.window,
        }
        .clamp(FLOOR, CEILING);
        if self.window == FLOOR && matches!(queue, Queue::Large { .. }) {
            self.delayed_at_floor = self.delayed_at_floor.saturating_add(1);
            if self.delayed_at_floor >= ROUNDS_TO_ACCEPT_DELAY {
                self.base = Some(smallest);
                self.delayed_at_floor = 0;
            }
        } else {
            self.delayed_at_floor = 0;
        }
    }
}

/// The standing queue the window allows on a path whose smallest round trip is `base`.
fn target(base: Duration) -> Duration {
    MIN_TARGET.max(base.checked_div(8).unwrap_or_default())
}

/// A round's standing queue, `smallest - base`, in bytes at the round's rate: `used` bytes
/// took `smallest` to be answered.
fn classify(used: usize, base: Duration, smallest: Duration) -> Queue {
    let queue = smallest.saturating_sub(base);
    let rate_time = smallest.as_nanos().max(1);
    let queued =
        (used as u128).saturating_mul(queue.as_nanos()).checked_div(rate_time).unwrap_or(0);
    let queued = usize::try_from(queued).unwrap_or(usize::MAX);
    let target = target(base);
    if queue < target.checked_div(2).unwrap_or_default() || queued <= FRAME {
        Queue::Small
    } else if queue > target && queued > FLOOR {
        Queue::Large { excess: queued.saturating_sub(FRAME) }
    } else {
        Queue::Held
    }
}
