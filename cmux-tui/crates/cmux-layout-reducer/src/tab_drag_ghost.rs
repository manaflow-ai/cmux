//! The tab drag ghost's motion, layout and window pick, and the drag's end
//! contract, moved out of the app's Swift (cmux NEXT `TabDragGhostMotion`,
//! `TabDragGhostLayout`, `TabDragWindowPick` and `TabDragLifecycle`).
//!
//! The app keeps the panel, the window list and the closures; these rules say
//! where the ghost draws each frame, which window a point drops into, and what
//! each end of a drag does. Geometry is f64 in screen space (bottom-left
//! origin), as the app's `CGFloat` is. Float rules follow Swift's `min`/`max`
//! (a NaN on the left passes through), so a value crosses the FFI and back
//! bit for bit.

use cmux_motion::{SpringParameters, advance_spring};

/// A screen-space rect (bottom-left origin).
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    #[must_use]
    pub const fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self { x, y, width, height }
    }

    fn min_x(&self) -> f64 {
        swift_min(self.x, self.x + self.width)
    }

    fn min_y(&self) -> f64 {
        swift_min(self.y, self.y + self.height)
    }

    fn max_x(&self) -> f64 {
        swift_max(self.x, self.x + self.width)
    }

    fn max_y(&self) -> f64 {
        swift_max(self.y, self.y + self.height)
    }

    /// `CGRect.width`/`height` are the standardized (non-negative) extents.
    fn w(&self) -> f64 {
        self.width.abs()
    }

    fn h(&self) -> f64 {
        self.height.abs()
    }

    /// `CGRect.contains(_:)`: min edges inclusive, max edges exclusive; an
    /// empty or null rect contains nothing.
    #[must_use]
    pub fn contains(&self, p: Point) -> bool {
        if self.width == 0. || self.height == 0. || self.x.is_nan() || self.y.is_nan() {
            return false;
        }
        p.x >= self.min_x() && p.x < self.max_x() && p.y >= self.min_y() && p.y < self.max_y()
    }
}

/// A screen-space point or size.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

impl Point {
    #[must_use]
    pub const fn new(x: f64, y: f64) -> Self {
        Self { x, y }
    }
}

/// Swift's `min(x, y)`: `y < x ? y : x`.
#[must_use]
pub fn swift_min(x: f64, y: f64) -> f64 {
    if y < x { y } else { x }
}

/// Swift's `max(x, y)`: `y >= x ? y : x`.
#[must_use]
pub fn swift_max(x: f64, y: f64) -> f64 {
    if y >= x { y } else { x }
}

fn clamp01(v: f64) -> f64 {
    swift_min(swift_max(v, 0.), 1.)
}

/// One scalar on a spring (`SpringValue`).
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct Spring {
    pub value: f64,
    pub velocity: f64,
    pub target: f64,
}

impl Spring {
    #[must_use]
    pub const fn at(value: f64) -> Self {
        Self { value, velocity: 0., target: value }
    }

    pub fn snap(&mut self) {
        self.value = self.target;
        self.velocity = 0.;
    }

    fn settled(&self) -> bool {
        self.value == self.target && self.velocity == 0.
    }

    /// `SpringValue.advance`: admits the velocity, steps, snaps once settled.
    fn advance(&mut self, dt: f64, p: SpringParameters, epsilon: f64) -> bool {
        self.velocity = admitted(p, self.velocity, self.target - self.value);
        self.advance_admitted(dt, p, epsilon)
    }

    /// `SpringValue.advanceAdmitted`: steps with the velocity as it is.
    fn advance_admitted(&mut self, dt: f64, p: SpringParameters, epsilon: f64) -> bool {
        advance_spring(&mut self.value, &mut self.velocity, self.target, dt, p, epsilon)
    }
}

/// `SpringParameters.admitted(velocity:distance:)`: the velocity a value may
/// start a step with, `distance` from its target, that cannot take it past
/// the target (at most omega x |distance|, and only toward the target).
#[must_use]
pub fn admitted(p: SpringParameters, velocity: f64, distance: f64) -> f64 {
    if velocity == 0. {
        return 0.;
    }
    // Swift's `2 * .pi / max(response, 0.001)` (a NaN response stays NaN).
    let omega = 2. * std::f64::consts::PI / swift_max(p.response, 0.001);
    let limit = omega * distance.abs();
    if distance > 0. {
        return swift_min(swift_max(velocity, 0.), limit);
    }
    if distance < 0. {
        return swift_max(swift_min(velocity, 0.), -limit);
    }
    0.
}

/// `SpringParameters.admitEdges(start:extent:)`: `admitted` for both edges of
/// one axis of a rect held as a start and an extent.
pub fn admit_edges(p: SpringParameters, start: &mut Spring, extent: &mut Spring) {
    if start.velocity == 0. && extent.velocity == 0. {
        return;
    }
    let far = start.velocity + extent.velocity;
    let low = admitted(p, start.velocity, start.target - start.value);
    let high = admitted(
        p,
        far,
        (start.target + extent.target) - (start.value + extent.value),
    );
    if low == start.velocity && high == far {
        return;
    }
    start.velocity = low;
    extent.velocity = high - low;
}

/// Motion model of the drag ghost (`TabDragGhostMotion`). The ghost tracks
/// the pointer with zero lag; every discontinuous change (card to inline tab,
/// a new strip slot, spring back, drop) animates as an offset from the target
/// that springs to zero.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GhostMotion {
    /// The tab image's screen rect the ghost is heading to.
    pub target_rect: Rect,
    pub dx: Spring,
    pub dy: Spring,
    pub dw: Spring,
    pub dh: Spring,
    /// 0 = inline tab, 1 = floating preview card.
    pub cardness: Spring,
    pub opacity: Spring,
    pub scale: Spring,
    pub reduce_motion: bool,
    /// The ghost has a content preview; without one the card stays folded.
    pub has_preview: bool,
    /// The cardness the last target asked for, preview or not.
    pub requested_cardness: f64,
    /// Spring for jumps between targets.
    pub rect_spring: SpringParameters,
    /// Spring for card <-> inline morph, opacity and scale.
    pub morph_spring: SpringParameters,
}

impl GhostMotion {
    #[must_use]
    pub fn new(
        rect: Rect,
        cardness: f64,
        reduce_motion: bool,
        rect_spring: SpringParameters,
        morph_spring: SpringParameters,
    ) -> Self {
        Self {
            target_rect: rect,
            dx: Spring::at(0.),
            dy: Spring::at(0.),
            dw: Spring::at(0.),
            dh: Spring::at(0.),
            cardness: Spring::at(cardness),
            opacity: Spring::at(1.),
            scale: Spring::at(1.),
            reduce_motion,
            has_preview: true,
            requested_cardness: cardness,
            rect_spring,
            morph_spring,
        }
    }

    #[must_use]
    pub fn presented_rect(&self) -> Rect {
        let t = &self.target_rect;
        Rect::new(
            t.min_x() + self.dx.value,
            t.min_y() + self.dy.value,
            swift_max(1., t.w() + self.dw.value),
            swift_max(1., t.h() + self.dh.value),
        )
    }

    #[must_use]
    pub fn presented_cardness(&self) -> f64 {
        clamp01(self.cardness.value)
    }

    #[must_use]
    pub fn presented_opacity(&self) -> f64 {
        clamp01(self.opacity.value)
    }

    #[must_use]
    pub fn presented_scale(&self) -> f64 {
        swift_max(self.scale.value, 0.01)
    }

    /// `hasPreview`'s setter: a change retargets the cardness.
    pub fn set_has_preview(&mut self, has_preview: bool) {
        if has_preview == self.has_preview {
            return;
        }
        self.has_preview = has_preview;
        self.cardness.target = if has_preview { self.requested_cardness } else { 0. };
        if self.reduce_motion {
            self.cardness.snap();
        }
    }

    /// Moves the target. `jump` marks a discontinuity: the presented rect
    /// stays where it is and springs over, leaving with `velocity` when it is
    /// non-zero. Without `jump` the ghost follows the target exactly.
    pub fn set_target(
        &mut self,
        rect: Rect,
        cardness: f64,
        opacity: f64,
        scale: f64,
        jump: bool,
        velocity: Point,
    ) {
        if jump {
            let presented = self.presented_rect();
            self.dx.value = presented.min_x() - rect.min_x();
            self.dy.value = presented.min_y() - rect.min_y();
            // `CGVector != .zero`: either component differs from zero.
            if velocity.x != 0. || velocity.y != 0. {
                self.dx.velocity = velocity.x;
                self.dy.velocity = velocity.y;
            }
            self.dw.value = presented.w() - rect.w();
            self.dh.value = presented.h() - rect.h();
        }
        self.target_rect = rect;
        self.requested_cardness = cardness;
        self.cardness.target = if self.has_preview { cardness } else { 0. };
        self.opacity.target = opacity;
        self.scale.target = scale;
        if self.reduce_motion {
            self.snap();
        }
    }

    /// Advances by `dt` seconds. True while anything still moves. No edge of
    /// the ghost passes its target.
    pub fn step(&mut self, dt: f64) -> bool {
        if self.reduce_motion {
            self.snap();
            return false;
        }
        let rect = self.rect_spring;
        let morph = self.morph_spring;
        admit_edges(rect, &mut self.dx, &mut self.dw);
        admit_edges(rect, &mut self.dy, &mut self.dh);
        let mut moving = false;
        for spring in [&mut self.dx, &mut self.dy, &mut self.dw, &mut self.dh] {
            if spring.advance_admitted(dt, rect, 0.25) {
                moving = true;
            }
        }
        for spring in [&mut self.cardness, &mut self.opacity, &mut self.scale] {
            if spring.advance(dt, morph, 0.002) {
                moving = true;
            }
        }
        moving
    }

    #[must_use]
    pub fn is_settled(&self) -> bool {
        [
            self.dx,
            self.dy,
            self.dw,
            self.dh,
            self.cardness,
            self.opacity,
            self.scale,
        ]
        .iter()
        .all(Spring::settled)
    }

    pub fn snap(&mut self) {
        for spring in [
            &mut self.dx,
            &mut self.dy,
            &mut self.dw,
            &mut self.dh,
            &mut self.cardness,
            &mut self.opacity,
            &mut self.scale,
        ] {
            spring.snap();
        }
    }
}

/// Where the ghost draws for one motion frame (`TabDragGhostLayout`): the
/// tab image, the glass card that unfolds around it, and the scale the whole
/// ghost takes about `pivot` (the grabbed point).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GhostLayout {
    pub tab: Rect,
    pub card: Rect,
    pub cardness: f64,
    pub scale: f64,
    pub pivot: Point,
}

impl GhostLayout {
    /// `grab_offset` is the pointer's offset in the tab (y up) when the tab is
    /// `tab_size`; `card_size` and `inset` are the full card's.
    #[must_use]
    pub fn new(
        motion: &GhostMotion,
        card_size: Point,
        inset: f64,
        grab_offset: Point,
        tab_size: Point,
    ) -> Self {
        let tab = motion.presented_rect();
        let c = motion.presented_cardness();
        let full = Rect::new(
            tab.min_x() - inset,
            tab.max_y() + inset - card_size.y,
            card_size.x,
            card_size.y,
        );
        Self {
            tab,
            card: lerp(tab, full, c),
            cardness: c,
            scale: motion.presented_scale(),
            pivot: grab_point(tab, grab_offset, tab_size),
        }
    }

    /// `point` after the scale.
    #[must_use]
    pub fn on_screen_point(&self, p: Point) -> Point {
        Point::new(
            self.pivot.x + (p.x - self.pivot.x) * self.scale,
            self.pivot.y + (p.y - self.pivot.y) * self.scale,
        )
    }

    /// `rect` after the scale.
    #[must_use]
    pub fn on_screen_rect(&self, r: Rect) -> Rect {
        let origin = self.on_screen_point(Point::new(r.x, r.y));
        Rect::new(origin.x, origin.y, r.w() * self.scale, r.h() * self.scale)
    }
}

/// The grabbed point on a tab image drawn at `tab`: the same fraction of it
/// as `grab_offset` is of `tab_size` (0.5 for an empty size).
#[must_use]
pub fn grab_point(tab: Rect, grab_offset: Point, tab_size: Point) -> Point {
    let fx = if tab_size.x > 0. { clamp01(grab_offset.x / tab_size.x) } else { 0.5 };
    let fy = if tab_size.y > 0. { clamp01(grab_offset.y / tab_size.y) } else { 0.5 };
    Point::new(tab.min_x() + fx * tab.w(), tab.min_y() + fy * tab.h())
}

fn lerp(a: Rect, b: Rect, t: f64) -> Rect {
    Rect::new(
        a.min_x() + (b.min_x() - a.min_x()) * t,
        a.min_y() + (b.min_y() - a.min_y()) * t,
        a.w() + (b.w() - a.w()) * t,
        a.h() + (b.h() - a.h()) * t,
    )
}

/// One window at a drag point (`TabDragWindowPick.Candidate`).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct WindowCandidate {
    pub frame: Rect,
    /// A cmux content window (the only kind that takes drops).
    pub is_content: bool,
    pub is_visible: bool,
}

/// `TabDragWindowPick.frontmost`: the index of the frontmost visible content
/// window containing `point`; `ordered` is front to back. Every other window
/// (Chromium page children, the overlay plane, the ghost, panels) is looked
/// through.
#[must_use]
pub fn frontmost_window(point: Point, ordered: &[WindowCandidate]) -> Option<usize> {
    ordered
        .iter()
        .position(|c| c.is_visible && c.is_content && c.frame.contains(point))
}

/// `TabDragLifecycle.Phase`, without the commit's transaction id (the app
/// holds it).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum Phase {
    Dragging = 0,
    Committing = 1,
    /// The move landed and the store holds its result.
    Settled = 2,
    /// The tab was restored to its origin.
    Restored = 3,
}

impl Phase {
    #[must_use]
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            0 => Some(Self::Dragging),
            1 => Some(Self::Committing),
            2 => Some(Self::Settled),
            3 => Some(Self::Restored),
            _ => None,
        }
    }

    #[must_use]
    pub fn is_ended(self) -> bool {
        matches!(self, Self::Settled | Self::Restored)
    }
}

/// An event a drag's lifecycle takes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LifecycleEvent {
    /// Escape, no target, or a lost drag.
    Cancel,
    /// A release over a target starts a commit.
    BeginCommit,
    /// A commit's settle; `current` is whether it names the commit in flight.
    Settle { current: bool, ok: bool },
}

/// What one lifecycle event does: the next phase and the effects the app
/// runs, in order (restore before release).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LifecycleStep {
    pub phase: Phase,
    /// A commit began: the app mints and holds its transaction id.
    pub begins_commit: bool,
    pub restore: bool,
    pub release: bool,
}

/// `TabDragLifecycle`'s contract: a drag ends exactly once; the tab comes
/// back whenever it did not move (cancel or a rejected commit); every end
/// releases the drag's presentation once; late, foreign or repeated events
/// do nothing.
#[must_use]
pub fn lifecycle_step(phase: Phase, event: LifecycleEvent) -> LifecycleStep {
    let none = LifecycleStep { phase, begins_commit: false, restore: false, release: false };
    match (phase, event) {
        (Phase::Dragging, LifecycleEvent::Cancel) => LifecycleStep {
            phase: Phase::Restored,
            begins_commit: false,
            restore: true,
            release: true,
        },
        (Phase::Dragging, LifecycleEvent::BeginCommit) => LifecycleStep {
            phase: Phase::Committing,
            begins_commit: true,
            restore: false,
            release: false,
        },
        (Phase::Committing, LifecycleEvent::Settle { current: true, ok }) => LifecycleStep {
            phase: if ok { Phase::Settled } else { Phase::Restored },
            begins_commit: false,
            restore: !ok,
            release: true,
        },
        _ => none,
    }
}

#[cfg(test)]
#[path = "tab_drag_ghost_tests.rs"]
mod tests;
