//! Ultra's spend ceiling: a closed-loop QP ceiling (MaxAllowedFrameQP) that makes the regular
//! hardware encoder spend toward its frame budget. Left to its own rate control, that encoder
//! spends a fraction of the budget whatever the target says: loopback churn at 1080p60 encoded
//! about 20 Mbps against 68-150 Mbps targets, with the frame-size guard on or off. A fixed
//! ceiling overshoots the other way, because the encoder then ignores the target: QP 8 sent
//! about 535 Mbps at 36 fps, and a Quality hint of 1.0 sent about 400 Mbps at 23 fps.
//!
//! So the ceiling follows the rate. Over each window of [`WINDOW`] encoded frames, it compares
//! the bytes sent with the frame budget those frames had:
//!
//! - Under [`UNDER`] of the budget, it lowers the ceiling a step (two when under half of that),
//!   starting at [`START`] from no ceiling, down to [`LOWEST`].
//! - Over [`OVER`] of the budget, or with more than a quarter of the frames slower to encode
//!   than one frame interval (frame rate first), it raises the ceiling a step. Past
//!   [`START`] it lifts the ceiling altogether.
//! - Between the two, it holds.
//!
//! One QP step changes a frame's size by about 12% (+6 QP halves it), and the band between
//! [`UNDER`] and [`OVER`] is about 2.7 steps wide, so at the target it holds instead of hunting.
//!
//! The encoder takes a QP ceiling only when its session starts: MaxAllowedFrameQP set on a
//! running session is accepted (status 0) and then ignored, and so are MinAllowedFrameQP,
//! AverageBitRate and DataRateLimits, before or after a forced keyframe (loopback churn at
//! 1080p60: a ceiling of 20 set at frame 30 left every frame at about 180 KB, while the same
//! ceiling set before the first frame made them about 2.7 MB). So a new ceiling is applied by
//! starting a new session ([`SpendCeiling::due`], [`SpendCeiling::rebuilt`]), which costs a
//! keyframe. To keep that rare:
//!
//! - A changed ceiling waits until [`MIN_GAP`] frames have passed since the last new session.
//! - While a change waits, no window is measured: those frames ran under the old ceiling.
//! - The first [`SETTLE`] frames of a session are not measured: the encoder spends several
//!   times its steady size on them (1.2-1.4 MB against 180 KB on churn) before settling.

/// Frames per decision.
pub const WINDOW: u32 = 8;
/// Under this share of the budget, the ceiling comes down.
pub const UNDER: f64 = 0.8;
/// Over this share of the budget, the ceiling goes up.
pub const OVER: f64 = 1.1;
/// The ceiling's first value from none. The churn scene's default rate is about 27 times under
/// QP 8's, so the encoder's own choice there is in the low 30s; from here two steps a new session
/// reach a 150 Mbps budget in a few seconds.
pub const START: u8 = 30;
/// The lowest ceiling: below QP 8 a frame's size grows faster than its quality.
pub const LOWEST: u8 = 8;
/// Over this share of the budget, a held ceiling goes up. The encoder's spend is not smooth in
/// the ceiling: on the fleet's loopback churn at 1080p60 against 150 Mbps, one ceiling spent
/// about 175 Mbps (over [`OVER`]) and the next one up about 85 (under [`UNDER`]), so the band
/// alone moved between them every second, each a new session. A ceiling whose step up fell
/// under the band is held unless the overshoot passes this, or the frames are slow.
pub const OVER_HELD: f64 = 1.3;
/// Frames of a new session that are not measured.
pub const SETTLE: u32 = 16;
/// Frames between two new sessions for a changed ceiling: about a second at 60 fps.
pub const MIN_GAP: u32 = 60;

/// The spend ceiling's state. Pure: the encoder feeds it each frame's size, budget and
/// whether the frame encoded slower than one frame interval.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct SpendCeiling {
    /// The ceiling decided on.
    ceiling: Option<u8>,
    /// The ceiling the session was started with.
    on_session: Option<u8>,
    /// Frames observed since the session started.
    since_session: u32,
    frames: u32,
    bytes: u64,
    budget: u64,
    slow: u32,
    /// The ceiling the last step up came from, until the next decision.
    raised_from: Option<u8>,
    /// A ceiling whose step up fell under the band ([`OVER_HELD`]).
    held: Option<u8>,
}

impl SpendCeiling {
    /// The ceiling decided on, `None` when there is none.
    pub fn ceiling(&self) -> Option<u8> {
        self.ceiling
    }

    /// The ceiling the session was started with: the one in effect.
    pub fn on_session(&self) -> Option<u8> {
        self.on_session
    }

    /// A changed ceiling is waiting and [`MIN_GAP`] frames have passed since the last new
    /// session: start one now.
    pub fn due(&self) -> bool {
        self.ceiling != self.on_session && self.since_session >= MIN_GAP
    }

    /// A new session started with [`Self::ceiling`]: it is in effect, and the window starts
    /// over after [`SETTLE`] frames.
    pub fn rebuilt(&mut self) {
        self.on_session = self.ceiling;
        self.since_session = 0;
        self.frames = 0;
        self.bytes = 0;
        self.budget = 0;
        self.slow = 0;
    }

    /// Forgets everything: the next session starts with no ceiling.
    pub fn reset(&mut self) {
        *self = Self::default();
    }

    /// One encoded frame: its `bytes`, its frame `budget` in bytes, and whether it took longer
    /// than one frame interval to encode. Returns whether the ceiling changed.
    pub fn observe(&mut self, bytes: usize, budget: usize, slow: bool) -> bool {
        self.since_session = self.since_session.saturating_add(1);
        if self.since_session <= SETTLE || self.ceiling != self.on_session {
            return false;
        }
        self.frames = self.frames.saturating_add(1);
        self.bytes = self.bytes.saturating_add(u64::try_from(bytes).unwrap_or(u64::MAX));
        self.budget = self.budget.saturating_add(u64::try_from(budget.max(1)).unwrap_or(u64::MAX));
        self.slow = self.slow.saturating_add(u32::from(slow));
        if self.frames < WINDOW {
            return false;
        }
        let ratio = self.bytes as f64 / self.budget as f64;
        let too_slow = self.slow.saturating_mul(4) > self.frames;
        let before = self.ceiling;
        // At a ceiling whose step up fell under the band, only a larger overshoot raises it.
        let over =
            if self.ceiling.is_some() && self.ceiling == self.held { OVER_HELD } else { OVER };
        self.ceiling = if too_slow || ratio > over {
            self.raised_from = self.ceiling;
            match self.ceiling {
                Some(c) if c < START => Some(c.saturating_add(1)),
                _ => None,
            }
        } else if ratio < UNDER {
            let step = if ratio < UNDER / 2.0 { 2 } else { 1 };
            match (self.raised_from.take(), self.ceiling) {
                // The step up fell under the band: back to where it came from, and hold there.
                (Some(from), _) => {
                    self.held = Some(from);
                    Some(from)
                }
                (None, None) => Some(START),
                (None, Some(c)) => Some(c.saturating_sub(step).max(LOWEST)),
            }
        } else {
            self.raised_from = None;
            self.ceiling
        };
        self.frames = 0;
        self.bytes = 0;
        self.budget = 0;
        self.slow = 0;
        self.ceiling != before
    }
}

#[cfg(test)]
#[path = "spend_ceiling_tests.rs"]
mod tests;
