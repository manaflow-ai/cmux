//! Trackpad mode: one finger on the screen read as a laptop trackpad reads
//! it, the cursor's acceleration, and double-tap snapping.

use super::Point;

/// What the view sends the Mac for a touch.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum TrackpadAction {
    /// Move the cursor by the finger's travel (points) over `dt` seconds.
    Move {
        dx: f64,
        dy: f64,
        dt: f64,
    },
    Press,
    Release,
}

/// Inline stack buffer for the at-most-3 actions a single [`TrackpadGesture`] step emits.
#[derive(Clone, Copy, Debug)]
pub(crate) struct TrackpadActions {
    items: [TrackpadAction; 3],
    len: u8,
}

impl TrackpadActions {
    const fn empty() -> Self {
        Self { items: [TrackpadAction::Release; 3], len: 0 }
    }

    const fn one(action: TrackpadAction) -> Self {
        Self { items: [action, TrackpadAction::Release, TrackpadAction::Release], len: 1 }
    }

    const fn three(a: TrackpadAction, b: TrackpadAction, c: TrackpadAction) -> Self {
        Self { items: [a, b, c], len: 3 }
    }

    pub(crate) fn as_slice(&self) -> &[TrackpadAction] {
        self.items.get(..usize::from(self.len)).unwrap_or_default()
    }

    fn into_vec(self) -> Vec<TrackpadAction> {
        self.as_slice().to_vec()
    }
}

#[derive(Clone, Copy, Debug)]
struct Touch {
    start: f64,
    last_move: f64,
    travel: f64,
    pending: (f64, f64),
    moved: bool,
    /// This touch began inside a tap's drag window (the button is down).
    after_tap: bool,
    /// A long press pressed the button.
    long_pressed: bool,
}

impl Touch {
    fn new(time: f64, after_tap: bool) -> Self {
        Self {
            start: time,
            last_move: time,
            travel: 0.0,
            pending: (0.0, 0.0),
            moved: false,
            after_tap,
            long_pressed: false,
        }
    }

    fn holds(&self) -> bool {
        self.after_tap || self.long_pressed
    }

    fn may_long_press(&self) -> bool {
        !self.moved && !self.after_tap && !self.long_pressed
    }
}

#[derive(Clone, Copy, Debug)]
enum State {
    Idle,
    Touching(Touch),
    /// A tap pressed the button; it releases at `until` unless a touch begins.
    TapHeld {
        until: f64,
    },
}

/// One finger in trackpad mode: moving moves the cursor, a tap clicks, tap
/// then touch again and drag (tap-and-a-half) drags, and a long press
/// without moving drags too.
///
/// A tap presses the button at once and releases it only after
/// `drag_window`, so a second touch inside the window continues the same
/// press as a drag. A second quick tap releases, then clicks again: the Mac
/// counts a double click.
#[derive(Clone, Copy, Debug)]
pub struct TrackpadGesture {
    /// Longest touch that counts as a tap.
    pub tap_duration: f64,
    /// Travel (points) before a touch moves the cursor instead of tapping.
    pub slop: f64,
    /// A still touch held this long starts a drag.
    pub long_press_duration: f64,
    /// After a tap, how long a new touch may start to continue it.
    pub drag_window: f64,
    state: State,
}

impl Default for TrackpadGesture {
    fn default() -> Self {
        Self {
            tap_duration: 0.3,
            slop: 8.0,
            long_press_duration: 0.45,
            drag_window: 0.25,
            state: State::Idle,
        }
    }
}

impl TrackpadGesture {
    pub fn new() -> Self {
        Self::default()
    }

    /// The button is down (a tap's window, a drag).
    pub fn button_held(&self) -> bool {
        match self.state {
            State::Idle => false,
            State::TapHeld { .. } => true,
            State::Touching(touch) => touch.holds(),
        }
    }

    /// When [`Self::advance`] next has something to do (a long press, the
    /// end of a tap's window); `None` when nothing is waiting.
    pub fn deadline(&self) -> Option<f64> {
        match self.state {
            State::Idle => None,
            State::TapHeld { until } => Some(until),
            State::Touching(touch) => {
                touch.may_long_press().then_some(touch.start + self.long_press_duration)
            }
        }
    }

    pub(crate) fn touch_down_inline(&mut self, time: f64) -> TrackpadActions {
        let mut actions = TrackpadActions::empty();
        let mut after_tap = false;
        match self.state {
            State::TapHeld { until } => {
                if time <= until {
                    after_tap = true;
                } else {
                    actions = TrackpadActions::one(TrackpadAction::Release);
                }
            }
            State::Touching(touch) if touch.holds() => {
                actions = TrackpadActions::one(TrackpadAction::Release);
            }
            _ => {}
        }
        self.state = State::Touching(Touch::new(time, after_tap));
        actions
    }

    pub fn touch_down(&mut self, time: f64) -> Vec<TrackpadAction> {
        self.touch_down_inline(time).into_vec()
    }

    pub(crate) fn touch_moved_inline(&mut self, dx: f64, dy: f64, time: f64) -> TrackpadActions {
        let State::Touching(mut touch) = self.state else { return TrackpadActions::empty() };
        touch.travel += (dx * dx + dy * dy).sqrt();
        let actions = if touch.moved {
            let dt = time - touch.last_move;
            touch.last_move = time;
            TrackpadActions::one(TrackpadAction::Move { dx, dy, dt })
        } else {
            touch.pending.0 += dx;
            touch.pending.1 += dy;
            if touch.travel > self.slop {
                // Past the slop: the cursor catches up with the whole stroke so far.
                touch.moved = true;
                let dt = time - touch.start;
                touch.last_move = time;
                TrackpadActions::one(TrackpadAction::Move {
                    dx: touch.pending.0,
                    dy: touch.pending.1,
                    dt,
                })
            } else {
                TrackpadActions::empty()
            }
        };
        self.state = State::Touching(touch);
        actions
    }

    pub fn touch_moved(&mut self, dx: f64, dy: f64, time: f64) -> Vec<TrackpadAction> {
        self.touch_moved_inline(dx, dy, time).into_vec()
    }

    pub(crate) fn touch_up_inline(&mut self, time: f64) -> TrackpadActions {
        use TrackpadAction::{Press, Release};
        let State::Touching(touch) = self.state else { return TrackpadActions::empty() };
        let is_tap = !touch.moved && time - touch.start <= self.tap_duration;
        if touch.after_tap {
            self.state = State::Idle;
            // A second tap: finish the first click and click again (a double
            // click); anything else was a drag that ends here.
            return if is_tap {
                TrackpadActions::three(Release, Press, Release)
            } else {
                TrackpadActions::one(Release)
            };
        }
        if touch.long_pressed {
            self.state = State::Idle;
            return TrackpadActions::one(Release);
        }
        if is_tap {
            self.state = State::TapHeld { until: time + self.drag_window };
            return TrackpadActions::one(Press);
        }
        self.state = State::Idle;
        TrackpadActions::empty()
    }

    pub fn touch_up(&mut self, time: f64) -> Vec<TrackpadAction> {
        self.touch_up_inline(time).into_vec()
    }

    pub(crate) fn cancel_inline(&mut self) -> TrackpadActions {
        let held = self.button_held();
        self.state = State::Idle;
        if held { TrackpadActions::one(TrackpadAction::Release) } else { TrackpadActions::empty() }
    }

    /// The touch ended without a gesture (a second finger arrived, the
    /// system took it): a held button releases.
    pub fn cancel(&mut self) -> Vec<TrackpadAction> {
        self.cancel_inline().into_vec()
    }

    pub(crate) fn advance_inline(&mut self, time: f64) -> TrackpadActions {
        match self.state {
            State::TapHeld { until } if time >= until => {
                self.state = State::Idle;
                TrackpadActions::one(TrackpadAction::Release)
            }
            State::Touching(mut touch)
                if touch.may_long_press() && time - touch.start >= self.long_press_duration =>
            {
                touch.long_pressed = true;
                self.state = State::Touching(touch);
                TrackpadActions::one(TrackpadAction::Press)
            }
            _ => TrackpadActions::empty(),
        }
    }

    /// Time passed: a still touch becomes a long-press drag, and a tap
    /// whose window ran out releases its click.
    pub fn advance(&mut self, time: f64) -> Vec<TrackpadAction> {
        self.advance_inline(time).into_vec()
    }
}

/// Pointer acceleration for trackpad mode: slow strokes move the cursor as
/// far as the finger went (precise), fast ones up to `maximum_gain` times
/// further, eased in between.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PointerAcceleration {
    pub minimum_gain: f64,
    pub maximum_gain: f64,
    /// At or below this speed (points per second) the gain is the minimum.
    pub slow_speed: f64,
    /// At or above this speed the gain is the maximum.
    pub fast_speed: f64,
}

impl Default for PointerAcceleration {
    fn default() -> Self {
        Self { minimum_gain: 1.0, maximum_gain: 3.0, slow_speed: 120.0, fast_speed: 1400.0 }
    }
}

impl PointerAcceleration {
    pub fn gain(&self, speed: f64) -> f64 {
        let t = ((speed - self.slow_speed) / (self.fast_speed - self.slow_speed)).clamp(0.0, 1.0);
        let eased = t * t * (3.0 - 2.0 * t);
        self.minimum_gain + (self.maximum_gain - self.minimum_gain) * eased
    }

    /// The cursor's travel in framebuffer pixels for a finger's travel in
    /// points over `dt` seconds, with `pixels_per_point` framebuffer pixels
    /// under one point of the view (1 / zoom scale).
    pub fn delta(&self, dx: f64, dy: f64, dt: f64, pixels_per_point: f64) -> (f64, f64) {
        let speed = (dx * dx + dy * dy).sqrt() / dt.max(1.0 / 240.0);
        let scale = self.gain(speed) * pixels_per_point;
        (dx * scale, dy * scale)
    }
}

/// Makes a double tap a double click at one point: a tap soon after the
/// last one and close to it clicks exactly where that one did.
#[derive(Clone, Copy, Debug)]
pub struct ClickSnap {
    /// The Mac's default double-click interval.
    pub interval: f64,
    last: Option<(Point, f64)>,
}

impl Default for ClickSnap {
    fn default() -> Self {
        Self { interval: 0.5, last: None }
    }
}

impl ClickSnap {
    pub fn new() -> Self {
        Self::default()
    }

    /// Where a tap at `point` (at `time`) clicks; `radius` is in the point's units.
    pub fn point(&mut self, point: Point, time: f64, radius: f64) -> Point {
        if let Some((last, last_time)) = self.last
            && time - last_time <= self.interval
            && (point.x - last.x).hypot(point.y - last.y) <= radius
        {
            self.last = Some((last, time));
            return last;
        }
        self.last = Some((point, time));
        point
    }
}

#[cfg(test)]
#[path = "trackpad_tests.rs"]
mod tests;
