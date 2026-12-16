//! Trackpad scroll phases on a host that posts scroll-wheel events (the viewer's
//! [`InputEvent::ScrollPhased`](cmux_rd_proto::InputEvent::ScrollPhased), cap
//! `input.scroll_phase`): AppKit `NSEvent.Phase` bits as the CGEvent scroll-wheel fields, which
//! events are posted, and the sub-unit remainder a gesture carries. Pure, so the macOS host's
//! rules are tested on every platform.
//!
//! Apps end rubber-banding, stop inertia and start their own momentum on the phase events, so
//! a begin, an end, a cancel, a may-begin and a momentum begin or end are posted even with no
//! whole line or point to scroll; a change with nothing whole is not.

use cmux_rd_proto::scroll_phase::{BEGAN, CANCELLED, CHANGED, ENDED, MAY_BEGIN, STATIONARY};

/// `kCGScrollWheelEventIsContinuous`: 1 for pixel-precise (trackpad) deltas.
pub const FIELD_IS_CONTINUOUS: u32 = 88;
/// `kCGScrollWheelEventScrollPhase`: a [`cg_phase`] value.
pub const FIELD_SCROLL_PHASE: u32 = 99;
/// `kCGScrollWheelEventMomentumPhase`: a [`cg_momentum`] value.
pub const FIELD_MOMENTUM_PHASE: u32 = 123;

/// `CGScrollPhase` values (field [`FIELD_SCROLL_PHASE`]); 0 is no gesture (a wheel).
pub mod cg_scroll {
    /// No gesture phase.
    pub const NONE: i64 = 0;
    /// `kCGScrollPhaseBegan`.
    pub const BEGAN: i64 = 1;
    /// `kCGScrollPhaseChanged`.
    pub const CHANGED: i64 = 2;
    /// `kCGScrollPhaseEnded`.
    pub const ENDED: i64 = 4;
    /// `kCGScrollPhaseCancelled`.
    pub const CANCELLED: i64 = 8;
    /// `kCGScrollPhaseMayBegin`.
    pub const MAY_BEGIN: i64 = 128;
}

/// `CGMomentumScrollPhase` values (field [`FIELD_MOMENTUM_PHASE`]).
pub mod cg_momentum {
    /// `kCGMomentumScrollPhaseNone`.
    pub const NONE: i64 = 0;
    /// `kCGMomentumScrollPhaseBegin`.
    pub const BEGIN: i64 = 1;
    /// `kCGMomentumScrollPhaseContinue`.
    pub const CONTINUE: i64 = 2;
    /// `kCGMomentumScrollPhaseEnd`.
    pub const END: i64 = 3;
}

/// The `CGScrollPhase` of AppKit gesture bits `phase`. AppKit sets one bit per event; with
/// several, the one that ends a gesture wins, then the one that starts it. Stationary fingers
/// count as a change (CGScrollPhase has no stationary).
pub fn cg_phase(phase: u8) -> i64 {
    if phase & CANCELLED != 0 {
        cg_scroll::CANCELLED
    } else if phase & ENDED != 0 {
        cg_scroll::ENDED
    } else if phase & BEGAN != 0 {
        cg_scroll::BEGAN
    } else if phase & MAY_BEGIN != 0 {
        cg_scroll::MAY_BEGIN
    } else if phase & (CHANGED | STATIONARY) != 0 {
        cg_scroll::CHANGED
    } else {
        cg_scroll::NONE
    }
}

/// The `CGMomentumScrollPhase` of AppKit momentum bits `momentum`: a cancelled momentum ends
/// like an ended one.
pub fn cg_momentum(momentum: u8) -> i64 {
    if momentum & (ENDED | CANCELLED) != 0 {
        cg_momentum::END
    } else if momentum & BEGAN != 0 {
        cg_momentum::BEGIN
    } else if momentum & (CHANGED | STATIONARY) != 0 {
        cg_momentum::CONTINUE
    } else {
        cg_momentum::NONE
    }
}

/// Whether the event starts a gesture: the gesture began or may begin, or its momentum began.
/// The remainder of the last gesture is dropped first.
pub fn starts(phase: u8, momentum: u8) -> bool {
    phase & (BEGAN | MAY_BEGIN) != 0 || momentum & BEGAN != 0
}

/// Whether the event ends a gesture or its momentum (ended or cancelled). Its remainder is
/// dropped after it, and the viewer repeats it until acknowledged, like a key release
/// (cmux-rd-core `input`): a lost end leaves the app rubber-banding.
pub fn ends(phase: u8, momentum: u8) -> bool {
    phase & (ENDED | CANCELLED) != 0 || momentum & (ENDED | CANCELLED) != 0
}

/// One scroll-wheel CGEvent to post: whole lines (or points when precise) in AppKit's sign,
/// and the values of its phase fields.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScrollPost {
    /// Whole lines or points, horizontal (wheel 2).
    pub x: i32,
    /// Whole lines or points, vertical (wheel 1).
    pub y: i32,
    /// [`FIELD_SCROLL_PHASE`].
    pub scroll_phase: i64,
    /// [`FIELD_MOMENTUM_PHASE`].
    pub momentum_phase: i64,
    /// [`FIELD_IS_CONTINUOUS`]: 1 for precise deltas, else 0.
    pub continuous: i64,
}

/// The host's state for phased scrolls: the hundredths not yet posted.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct PhasedScroll {
    rest: (i32, i32),
}

impl PhasedScroll {
    /// No remainder.
    pub fn new() -> Self {
        Self::default()
    }

    /// One viewer event: hundredths of a line, or of a point when `precise`, with its AppKit
    /// `phase` and `momentum` bits. The event to post, or None when it has nothing whole to
    /// scroll and starts or ends nothing.
    pub fn step(
        &mut self,
        dx: i32,
        dy: i32,
        precise: bool,
        phase: u8,
        momentum: u8,
    ) -> Option<ScrollPost> {
        if starts(phase, momentum) {
            self.rest = (0, 0);
        }
        let x = self.rest.0.saturating_add(dx);
        let y = self.rest.1.saturating_add(dy);
        self.rest = (x % 100, y % 100);
        if ends(phase, momentum) {
            self.rest = (0, 0);
        }
        let (whole_x, whole_y) = (x / 100, y / 100);
        let transition = starts(phase, momentum) || ends(phase, momentum);
        if whole_x == 0 && whole_y == 0 && !transition {
            return None;
        }
        Some(ScrollPost {
            x: whole_x,
            y: whole_y,
            scroll_phase: cg_phase(phase),
            momentum_phase: cg_momentum(momentum),
            continuous: i64::from(precise),
        })
    }
}

#[cfg(test)]
#[path = "scroll_phase_tests.rs"]
mod tests;
