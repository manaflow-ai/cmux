//! Viewer scroll as wheel steps on hosts whose input takes whole wheel clicks (X11 XTest, the
//! portal's NotifyPointerAxisDiscrete) or wheel units (Windows `SendInput`).
//!
//! On the wire (cmux-rd-proto `InputEvent::Scroll`) a scroll is hundredths of a line, or of a
//! point with `precise` (a trackpad), in AppKit's sign: positive moves the content down or
//! right, that is scrolls up or left (the Mac viewer sends `scrollingDeltaY` as is, with the
//! person's natural-scrolling setting already applied; the macOS host posts it unchanged).
//!
//! A trackpad point is not a wheel click: one X wheel click moves a Chrome or GTK page about
//! 50 pixels and a terminal 3 lines, so each trackpad point as a click (what the hosts did)
//! made a short swipe jump whole pages. [`HUNDREDTHS_PER_PRECISE_STEP`] points make one step,
//! the remainder carries to the next event, so a slow swipe still moves and a fast one moves
//! about as far as on the Mac.

/// Hundredths per wheel step for line deltas (a mouse wheel: one notch is one line).
pub const HUNDREDTHS_PER_LINE: f64 = 100.0;
/// Hundredths of a trackpad point per wheel step: 25 points, about half of what one wheel
/// click moves a page, so a swipe moves a page about as far as the fingers did.
pub const HUNDREDTHS_PER_PRECISE_STEP: f64 = 2500.0;
/// Most steps one event sends per axis (a wild delta never floods the host).
pub const MAX_STEPS: i32 = 20;
/// Windows' units per wheel notch (`WHEEL_DELTA`).
#[cfg_attr(not(windows), allow(dead_code))]
pub const WHEEL_DELTA: f64 = 120.0;

/// Carries the part of a step one event did not fill to the next event, per axis.
#[derive(Debug, Default, Clone, Copy, PartialEq)]
pub struct WheelSteps {
    rest: (f64, f64),
    precise: bool,
}

impl WheelSteps {
    /// The whole steps of one scroll, in X's sign: positive scrolls down or right (buttons
    /// 5 and 7, the portal's positive axis), each axis at most [`MAX_STEPS`].
    pub fn add(&mut self, dx: i32, dy: i32, precise: bool) -> (i32, i32) {
        let unit = if precise { HUNDREDTHS_PER_PRECISE_STEP } else { HUNDREDTHS_PER_LINE };
        let (x, y) = self.carry(dx, dy, precise, unit);
        let (sx, sy) = (x.trunc(), y.trunc());
        self.rest = (x - sx, y - sy);
        // AppKit's positive (content down) is X's negative (scroll up).
        (-(sx as i32).clamp(-MAX_STEPS, MAX_STEPS), -(sy as i32).clamp(-MAX_STEPS, MAX_STEPS))
    }

    /// One scroll in Windows wheel units: positive scrolls up or left as a wheel turned away
    /// does (`MOUSEEVENTF_WHEEL`'s sign is AppKit's for the vertical axis). Applications read
    /// partial notches, so a trackpad's fraction is sent, not held for a whole notch.
    #[cfg_attr(not(windows), allow(dead_code))]
    pub fn windows_units(&mut self, dx: i32, dy: i32, precise: bool) -> (i32, i32) {
        let unit = if precise { HUNDREDTHS_PER_PRECISE_STEP } else { HUNDREDTHS_PER_LINE };
        let (x, y) = self.carry(dx, dy, precise, unit);
        let (ux, uy) = ((x * WHEEL_DELTA).trunc(), (y * WHEEL_DELTA).trunc());
        self.rest = (x - ux / WHEEL_DELTA, y - uy / WHEEL_DELTA);
        let most = f64::from(MAX_STEPS) * WHEEL_DELTA;
        // MOUSEEVENTF_HWHEEL: positive scrolls right, so the horizontal axis flips.
        (-(ux.clamp(-most, most) as i32), uy.clamp(-most, most) as i32)
    }

    /// The deltas in steps plus what the last event left, dropping it when the kind of
    /// device changed (a mouse notch after a swipe starts from zero).
    fn carry(&mut self, dx: i32, dy: i32, precise: bool, unit: f64) -> (f64, f64) {
        if precise != self.precise {
            self.rest = (0.0, 0.0);
            self.precise = precise;
        }
        (self.rest.0 + f64::from(dx) / unit, self.rest.1 + f64::from(dy) / unit)
    }
}

#[cfg(test)]
#[path = "scroll_steps_tests.rs"]
mod tests;
