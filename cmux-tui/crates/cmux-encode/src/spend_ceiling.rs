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
//! A frame's own floor (the guard's, a keyframe's) is never clamped by this ceiling: the
//! caller lifts the ceiling to the floor for that frame, so a large change still fits.

/// Frames per decision.
pub const WINDOW: u32 = 8;
/// Under this share of the budget, the ceiling comes down.
pub const UNDER: f64 = 0.8;
/// Over this share of the budget, the ceiling goes up.
pub const OVER: f64 = 1.1;
/// The ceiling's first value from none. The churn scene's default rate is about 27 times under
/// QP 8's, so the encoder's own choice there is in the low 30s; from here two steps a window
/// reach a 150 Mbps budget in about a second.
pub const START: u8 = 30;
/// The lowest ceiling: below QP 8 a frame's size grows faster than its quality.
pub const LOWEST: u8 = 8;

/// The spend ceiling's state. Pure: the encoder feeds it each frame's size, budget and
/// whether the frame encoded slower than one frame interval.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct SpendCeiling {
    ceiling: Option<u8>,
    frames: u32,
    bytes: u64,
    budget: u64,
    slow: u32,
}

impl SpendCeiling {
    /// The ceiling for the next frame, `None` when there is none.
    pub fn ceiling(&self) -> Option<u8> {
        self.ceiling
    }

    /// Forgets everything: a new session starts with no ceiling.
    pub fn reset(&mut self) {
        *self = Self::default();
    }

    /// One encoded frame: its `bytes`, its frame `budget` in bytes, and whether it took longer
    /// than one frame interval to encode. Returns whether the ceiling changed.
    pub fn observe(&mut self, bytes: usize, budget: usize, slow: bool) -> bool {
        self.frames += 1;
        self.bytes += bytes as u64;
        self.budget += budget.max(1) as u64;
        self.slow += u32::from(slow);
        if self.frames < WINDOW {
            return false;
        }
        let ratio = self.bytes as f64 / self.budget as f64;
        let too_slow = self.slow * 4 > self.frames;
        let before = self.ceiling;
        self.ceiling = if too_slow || ratio > OVER {
            match self.ceiling {
                Some(c) if c < START => Some(c + 1),
                _ => None,
            }
        } else if ratio < UNDER {
            let step = if ratio < UNDER / 2.0 { 2 } else { 1 };
            match self.ceiling {
                None => Some(START),
                Some(c) => Some(c.saturating_sub(step).max(LOWEST)),
            }
        } else {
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
