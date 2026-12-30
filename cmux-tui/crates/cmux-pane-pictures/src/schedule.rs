//! One tab's thumbnail schedule: a capture is due only after the tab's content changed (damage),
//! never on a timer. The first damage after a quiet spell is due at once (leading edge); after that
//! at most one capture starts per gap, a burst of damage is one trailing capture, and at most one
//! capture is in flight. Nothing is due while no card watches the tab.
//!
//! No clock and no timers: the caller passes `now_ms` (monotonic milliseconds) and arms one timer
//! at [`PictureSchedule::due_at`], then asks [`PictureSchedule::take_due`] when it fires.

/// Default gap for a terminal tab.
pub const TERMINAL_GAP_MS: u64 = 200;
/// Default gap for a page tab (browser, chat, markdown): its capture costs the main thread a
/// Chromium encode.
pub const PAGE_GAP_MS: u64 = 500;

/// The largest backoff multiplier (8x the gap).
const MAX_BACKOFF: u64 = 8;

const FLAG_WATCHED: u8 = 1 << 0;
const FLAG_HAS_CAPTURED: u8 = 1 << 1;
const FLAG_IN_FLIGHT: u8 = 1 << 2;
const FLAG_HAS_LAST_START: u8 = 1 << 3;
const FLAG_HAS_UNAVAILABLE: u8 = 1 << 4;

/// A schedule event, as the C ABI numbers it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u32)]
pub enum Event {
    /// A card shows the tab; clears `unavailable`.
    Watched = 1,
    /// No card shows the tab.
    Unwatched = 2,
    /// The tab's content changed.
    Damaged = 3,
}

impl Event {
    #[inline]
    pub fn from_raw(raw: u32) -> Option<Self> {
        Some(match raw {
            1 => Self::Watched,
            2 => Self::Unwatched,
            3 => Self::Damaged,
            _ => return None,
        })
    }
}

/// How a started capture ended, as the C ABI numbers it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u32)]
pub enum Outcome {
    /// The picture was captured and kept.
    Done = 1,
    /// The capture failed: retried after a backoff.
    Failed = 2,
    /// The engine cannot picture the tab now (a hidden Chromium page): no retry until damage or
    /// a new watch.
    Unavailable = 3,
}

impl Outcome {
    #[inline]
    pub fn from_raw(raw: u32) -> Option<Self> {
        Some(match raw {
            1 => Self::Done,
            2 => Self::Failed,
            3 => Self::Unavailable,
            _ => return None,
        })
    }
}

/// One tab's thumbnail schedule. A new one is unwatched, undamaged and has no picture.
#[derive(Debug, Clone)]
pub struct PictureSchedule {
    gap_ms: u64,
    /// Bumped by each damage.
    generation: u64,
    /// The generation the kept picture shows (valid when `FLAG_HAS_CAPTURED` is set).
    captured: u64,
    /// The generation a started capture is of (valid when `FLAG_IN_FLIGHT` is set).
    in_flight: u64,
    /// Start timestamp of the last capture (valid when `FLAG_HAS_LAST_START` is set).
    last_start_ms: u64,
    /// The generation at which the engine said it cannot picture the tab (valid when
    /// `FLAG_HAS_UNAVAILABLE` is set).
    unavailable: u64,
    /// Consecutive failures.
    failures: u32,
    /// Packed state bitmask (`FLAG_*`) keeping the schedule within a single 64-byte cache line.
    flags: u8,
}

impl PictureSchedule {
    #[inline]
    pub fn new(gap_ms: u64) -> Self {
        Self {
            gap_ms,
            generation: 0,
            captured: 0,
            in_flight: 0,
            last_start_ms: 0,
            unavailable: 0,
            failures: 0,
            flags: 0,
        }
    }

    #[inline]
    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// True when the kept picture shows the current content (a reopened card draws it with no
    /// capture).
    #[inline]
    pub fn is_current(&self) -> bool {
        (self.flags & FLAG_HAS_CAPTURED) != 0 && self.captured == self.generation
    }

    /// The gap before the next start: the gap doubled per consecutive failure, at most 8x.
    #[inline]
    fn backoff_gap(&self) -> u64 {
        let factor = match self.failures {
            0 => 1,
            1 => 2,
            2 => 4,
            _ => MAX_BACKOFF,
        };
        self.gap_ms.saturating_mul(factor)
    }

    #[inline]
    fn next_start_ms(&self) -> u64 {
        if (self.flags & FLAG_HAS_LAST_START) == 0 {
            0
        } else {
            self.last_start_ms.saturating_add(self.backoff_gap())
        }
    }

    /// When the next capture may start, in the caller's clock: 0 (already past) when none ever
    /// started, else the last start plus the gap. `None` when nothing is wanted: unwatched, a
    /// capture in flight, the kept picture is current, or the engine cannot picture this content.
    /// The caller compares it with now.
    #[inline]
    pub fn due_at(&self) -> Option<u64> {
        if (self.flags & (FLAG_WATCHED | FLAG_IN_FLIGHT)) != FLAG_WATCHED
            || self.is_current()
            || ((self.flags & FLAG_HAS_UNAVAILABLE) != 0 && self.unavailable == self.generation)
        {
            return None;
        }
        Some(self.next_start_ms())
    }

    /// Records `event` and returns [`Self::due_at`]. `now_ms` is unused today (kept so every call
    /// carries the clock).
    #[inline]
    pub fn note(&mut self, event: Event, _now_ms: u64) -> Option<u64> {
        match event {
            Event::Watched => {
                self.flags = (self.flags | FLAG_WATCHED) & !FLAG_HAS_UNAVAILABLE;
                if (self.flags & FLAG_IN_FLIGHT) != 0 || self.is_current() {
                    return None;
                }
                Some(self.next_start_ms())
            }
            Event::Unwatched => {
                self.flags &= !FLAG_WATCHED;
                None
            }
            Event::Damaged => {
                self.generation = self.generation.saturating_add(1);
                if (self.flags & (FLAG_WATCHED | FLAG_IN_FLIGHT)) != FLAG_WATCHED {
                    return None;
                }
                if self.is_current()
                    || ((self.flags & FLAG_HAS_UNAVAILABLE) != 0
                        && self.unavailable == self.generation)
                {
                    return None;
                }
                Some(self.next_start_ms())
            }
        }
    }

    /// When a capture is due at `now_ms`: marks it in flight with the current generation and
    /// returns that generation.
    #[inline]
    pub fn take_due(&mut self, now_ms: u64) -> Option<u64> {
        if self.due_at()? > now_ms {
            return None;
        }
        self.in_flight = self.generation;
        self.last_start_ms = now_ms;
        self.flags |= FLAG_IN_FLIGHT | FLAG_HAS_LAST_START;
        Some(self.generation)
    }

    /// A started capture of `generation` ended. A stale finish (an older generation than the
    /// current one) still keeps a Done picture if it is newer than the kept one.
    #[inline]
    pub fn finish(&mut self, generation: u64, outcome: Outcome, _now_ms: u64) -> Option<u64> {
        // Only the capture in flight moves the backoff: a stale or repeated finish must not.
        let current = (self.flags & FLAG_IN_FLIGHT) != 0 && self.in_flight == generation;
        if current {
            self.flags &= !FLAG_IN_FLIGHT;
        }
        match outcome {
            Outcome::Done => {
                if (self.flags & FLAG_HAS_CAPTURED) == 0 || generation > self.captured {
                    self.captured = generation;
                    self.flags |= FLAG_HAS_CAPTURED;
                }
                self.failures = 0;
                if self.captured == self.generation {
                    return None;
                }
            }
            Outcome::Failed if current => self.failures = self.failures.saturating_add(1),
            Outcome::Failed => {}
            Outcome::Unavailable => {
                self.unavailable = generation;
                self.flags |= FLAG_HAS_UNAVAILABLE;
                self.failures = 0;
                if generation == self.generation {
                    return None;
                }
            }
        }
        self.due_at()
    }
}
