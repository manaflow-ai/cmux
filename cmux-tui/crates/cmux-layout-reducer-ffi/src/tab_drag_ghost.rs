//! The tab drag ghost's motion and layout, the drag's window pick and its
//! lifecycle over a typed C ABI (`cmux_tab_drag_ghost_*`,
//! `cmux_tab_drag_window_pick`, `cmux_tab_drag_lifecycle_step`;
//! `cmux_layout_reducer::tab_drag_ghost`).
//!
//! The app holds a `CmuxTabDragGhostMotion` by value and passes it by
//! pointer every display frame: scalars only, no allocation, no JSON.

use std::panic::{AssertUnwindSafe, catch_unwind};

use cmux_layout_reducer::tab_drag_ghost::{
    self as ghost, GhostLayout, GhostMotion, LifecycleEvent, Phase, Point, Rect, Spring,
    SpringParameters, WindowCandidate,
};

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub struct CmuxTabDragRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub struct CmuxTabDragPoint {
    pub x: f64,
    pub y: f64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub struct CmuxTabDragSpring {
    pub value: f64,
    pub velocity: f64,
    pub target: f64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub struct CmuxTabDragSpringParameters {
    pub response: f64,
    pub damping_fraction: f64,
}

/// `TabDragGhostMotion`'s whole state.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub struct CmuxTabDragGhostMotion {
    pub target_rect: CmuxTabDragRect,
    pub dx: CmuxTabDragSpring,
    pub dy: CmuxTabDragSpring,
    pub dw: CmuxTabDragSpring,
    pub dh: CmuxTabDragSpring,
    pub cardness: CmuxTabDragSpring,
    pub opacity: CmuxTabDragSpring,
    pub scale: CmuxTabDragSpring,
    pub requested_cardness: f64,
    pub rect_spring: CmuxTabDragSpringParameters,
    pub morph_spring: CmuxTabDragSpringParameters,
    pub reduce_motion: u8,
    pub has_preview: u8,
}

/// What a motion frame presents.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub struct CmuxTabDragGhostPresented {
    pub rect: CmuxTabDragRect,
    pub cardness: f64,
    pub opacity: f64,
    pub scale: f64,
    pub settled: u8,
}

/// `TabDragGhostLayout`.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub struct CmuxTabDragGhostLayout {
    pub tab: CmuxTabDragRect,
    pub card: CmuxTabDragRect,
    pub cardness: f64,
    pub scale: f64,
    pub pivot: CmuxTabDragPoint,
}

/// `TabDragWindowPick.Candidate`.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub struct CmuxTabDragWindowCandidate {
    pub frame: CmuxTabDragRect,
    pub is_content: u8,
    pub is_visible: u8,
}

/// One lifecycle step: the next phase and the effects to run (restore before
/// release).
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct CmuxTabDragLifecycleStep {
    pub phase: u8,
    pub begins_commit: u8,
    pub restore: u8,
    pub release: u8,
}

pub const TAB_DRAG_LIFECYCLE_CANCEL: u8 = 0;
pub const TAB_DRAG_LIFECYCLE_BEGIN_COMMIT: u8 = 1;
pub const TAB_DRAG_LIFECYCLE_SETTLE: u8 = 2;

impl From<CmuxTabDragRect> for Rect {
    fn from(r: CmuxTabDragRect) -> Self {
        Rect::new(r.x, r.y, r.width, r.height)
    }
}

impl From<Rect> for CmuxTabDragRect {
    fn from(r: Rect) -> Self {
        Self { x: r.x, y: r.y, width: r.width, height: r.height }
    }
}

impl From<CmuxTabDragPoint> for Point {
    fn from(p: CmuxTabDragPoint) -> Self {
        Point::new(p.x, p.y)
    }
}

impl From<Point> for CmuxTabDragPoint {
    fn from(p: Point) -> Self {
        Self { x: p.x, y: p.y }
    }
}

impl From<CmuxTabDragSpring> for Spring {
    fn from(s: CmuxTabDragSpring) -> Self {
        Spring { value: s.value, velocity: s.velocity, target: s.target }
    }
}

impl From<Spring> for CmuxTabDragSpring {
    fn from(s: Spring) -> Self {
        Self { value: s.value, velocity: s.velocity, target: s.target }
    }
}

impl From<CmuxTabDragSpringParameters> for SpringParameters {
    fn from(p: CmuxTabDragSpringParameters) -> Self {
        SpringParameters::new(p.response, p.damping_fraction)
    }
}

impl From<SpringParameters> for CmuxTabDragSpringParameters {
    fn from(p: SpringParameters) -> Self {
        Self { response: p.response, damping_fraction: p.damping_fraction }
    }
}

impl From<&CmuxTabDragGhostMotion> for GhostMotion {
    fn from(m: &CmuxTabDragGhostMotion) -> Self {
        GhostMotion {
            target_rect: m.target_rect.into(),
            dx: m.dx.into(),
            dy: m.dy.into(),
            dw: m.dw.into(),
            dh: m.dh.into(),
            cardness: m.cardness.into(),
            opacity: m.opacity.into(),
            scale: m.scale.into(),
            reduce_motion: m.reduce_motion != 0,
            has_preview: m.has_preview != 0,
            requested_cardness: m.requested_cardness,
            rect_spring: m.rect_spring.into(),
            morph_spring: m.morph_spring.into(),
        }
    }
}

impl From<&GhostMotion> for CmuxTabDragGhostMotion {
    fn from(m: &GhostMotion) -> Self {
        Self {
            target_rect: m.target_rect.into(),
            dx: m.dx.into(),
            dy: m.dy.into(),
            dw: m.dw.into(),
            dh: m.dh.into(),
            cardness: m.cardness.into(),
            opacity: m.opacity.into(),
            scale: m.scale.into(),
            requested_cardness: m.requested_cardness,
            rect_spring: m.rect_spring.into(),
            morph_spring: m.morph_spring.into(),
            reduce_motion: u8::from(m.reduce_motion),
            has_preview: u8::from(m.has_preview),
        }
    }
}

/// Runs `f` on the motion `state` points to and writes it back; `None` for a
/// null `state`.
///
/// # Safety
/// `state` is null or points to a valid, writable `CmuxTabDragGhostMotion`.
unsafe fn with_motion<T>(
    state: *mut CmuxTabDragGhostMotion,
    f: impl FnOnce(&mut GhostMotion) -> T,
) -> Option<T> {
    if state.is_null() {
        return None;
    }
    // SAFETY: non-null, valid and writable per the contract above.
    let raw = unsafe { &mut *state };
    let mut motion = GhostMotion::from(&*raw);
    let out = f(&mut motion);
    *raw = CmuxTabDragGhostMotion::from(&motion);
    Some(out)
}

/// A ghost at `rect` with `cardness`, preview on, at rest.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_tab_drag_ghost_motion_new(
    rect: CmuxTabDragRect,
    cardness: f64,
    reduce_motion: u8,
    rect_spring: CmuxTabDragSpringParameters,
    morph_spring: CmuxTabDragSpringParameters,
) -> CmuxTabDragGhostMotion {
    catch_unwind(AssertUnwindSafe(|| {
        let m = GhostMotion::new(
            rect.into(),
            cardness,
            reduce_motion != 0,
            rect_spring.into(),
            morph_spring.into(),
        );
        CmuxTabDragGhostMotion::from(&m)
    }))
    .unwrap_or_default()
}

/// Moves the target (`TabDragGhostMotion.setTarget`).
///
/// # Safety
/// `state` is null or points to a valid, writable `CmuxTabDragGhostMotion`.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn cmux_tab_drag_ghost_motion_set_target(
    state: *mut CmuxTabDragGhostMotion,
    rect: CmuxTabDragRect,
    cardness: f64,
    opacity: f64,
    scale: f64,
    jump: u8,
    velocity: CmuxTabDragPoint,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: forwarded contract.
        unsafe {
            with_motion(state, |m| {
                m.set_target(rect.into(), cardness, opacity, scale, jump != 0, velocity.into());
            })
        };
    }));
}

/// `hasPreview`'s setter.
///
/// # Safety
/// `state` is null or points to a valid, writable `CmuxTabDragGhostMotion`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_tab_drag_ghost_motion_set_has_preview(
    state: *mut CmuxTabDragGhostMotion,
    has_preview: u8,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: forwarded contract.
        unsafe { with_motion(state, |m| m.set_has_preview(has_preview != 0)) };
    }));
}

/// Advances by `dt` seconds; 1 while anything still moves (0 for a
/// null `state`).
///
/// # Safety
/// `state` is null or points to a valid, writable `CmuxTabDragGhostMotion`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_tab_drag_ghost_motion_step(
    state: *mut CmuxTabDragGhostMotion,
    dt: f64,
) -> u8 {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: forwarded contract.
        u8::from(unsafe { with_motion(state, |m| m.step(dt)) }.unwrap_or(false))
    }))
    .unwrap_or(0)
}

/// Jumps every spring to its target.
///
/// # Safety
/// `state` is null or points to a valid, writable `CmuxTabDragGhostMotion`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_tab_drag_ghost_motion_snap(state: *mut CmuxTabDragGhostMotion) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: forwarded contract.
        unsafe { with_motion(state, GhostMotion::snap) };
    }));
}

/// The presented rect, cardness, opacity and scale, and whether every spring
/// rests.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_tab_drag_ghost_motion_presented(
    state: CmuxTabDragGhostMotion,
) -> CmuxTabDragGhostPresented {
    catch_unwind(AssertUnwindSafe(|| {
        let m = GhostMotion::from(&state);
        CmuxTabDragGhostPresented {
            rect: m.presented_rect().into(),
            cardness: m.presented_cardness(),
            opacity: m.presented_opacity(),
            scale: m.presented_scale(),
            settled: u8::from(m.is_settled()),
        }
    }))
    .unwrap_or_default()
}

/// `TabDragGhostLayout(motion:cardSize:inset:grabOffset:tabSize:)`.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_tab_drag_ghost_layout(
    state: CmuxTabDragGhostMotion,
    card_size: CmuxTabDragPoint,
    inset: f64,
    grab_offset: CmuxTabDragPoint,
    tab_size: CmuxTabDragPoint,
) -> CmuxTabDragGhostLayout {
    catch_unwind(AssertUnwindSafe(|| {
        let m = GhostMotion::from(&state);
        layout_out(GhostLayout::new(
            &m,
            card_size.into(),
            inset,
            grab_offset.into(),
            tab_size.into(),
        ))
    }))
    .unwrap_or_default()
}

fn layout_out(l: GhostLayout) -> CmuxTabDragGhostLayout {
    CmuxTabDragGhostLayout {
        tab: l.tab.into(),
        card: l.card.into(),
        cardness: l.cardness,
        scale: l.scale,
        pivot: l.pivot.into(),
    }
}

fn layout_in(l: CmuxTabDragGhostLayout) -> GhostLayout {
    GhostLayout {
        tab: l.tab.into(),
        card: l.card.into(),
        cardness: l.cardness,
        scale: l.scale,
        pivot: l.pivot.into(),
    }
}

/// `TabDragGhostLayout.grabPoint(in:grabOffset:tabSize:)`.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_tab_drag_ghost_grab_point(
    tab: CmuxTabDragRect,
    grab_offset: CmuxTabDragPoint,
    tab_size: CmuxTabDragPoint,
) -> CmuxTabDragPoint {
    catch_unwind(AssertUnwindSafe(|| {
        ghost::grab_point(tab.into(), grab_offset.into(), tab_size.into()).into()
    }))
    .unwrap_or_default()
}

/// `point` after `layout`'s scale about its pivot.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_tab_drag_ghost_on_screen_point(
    layout: CmuxTabDragGhostLayout,
    point: CmuxTabDragPoint,
) -> CmuxTabDragPoint {
    catch_unwind(AssertUnwindSafe(|| layout_in(layout).on_screen_point(point.into()).into()))
        .unwrap_or_default()
}

/// `rect` after `layout`'s scale about its pivot.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_tab_drag_ghost_on_screen_rect(
    layout: CmuxTabDragGhostLayout,
    rect: CmuxTabDragRect,
) -> CmuxTabDragRect {
    catch_unwind(AssertUnwindSafe(|| layout_in(layout).on_screen_rect(rect.into()).into()))
        .unwrap_or_default()
}

/// The index of the frontmost visible content window containing `point`
/// (`candidates` front to back), or -1.
///
/// # Safety
/// `candidates` is null (with `count` 0) or points to `count` readable
/// `CmuxTabDragWindowCandidate`s.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_tab_drag_window_pick(
    point: CmuxTabDragPoint,
    candidates: *const CmuxTabDragWindowCandidate,
    count: usize,
) -> i64 {
    catch_unwind(AssertUnwindSafe(|| {
        if candidates.is_null() || count == 0 {
            return -1;
        }
        // SAFETY: `count` readable candidates per the contract above.
        let raw = unsafe { std::slice::from_raw_parts(candidates, count) };
        raw.iter()
            .position(|c| {
                let c = WindowCandidate {
                    frame: c.frame.into(),
                    is_content: c.is_content != 0,
                    is_visible: c.is_visible != 0,
                };
                ghost::frontmost_window(point.into(), &[c]).is_some()
            })
            .map_or(-1, |i| i64::try_from(i).unwrap_or(-1))
    }))
    .unwrap_or(-1)
}

/// One `TabDragLifecycle` event on `phase` (dragging 0, committing 1,
/// settled 2, restored 3): `event` is cancel 0, begin commit 1 or settle 2,
/// `current` whether a settle names the commit in flight, `ok` its result.
/// An unknown phase or event changes nothing.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_tab_drag_lifecycle_step(
    phase: u8,
    event: u8,
    current: u8,
    ok: u8,
) -> CmuxTabDragLifecycleStep {
    let unchanged = CmuxTabDragLifecycleStep { phase, ..Default::default() };
    catch_unwind(AssertUnwindSafe(|| {
        let Some(p) = Phase::from_u8(phase) else { return unchanged };
        let e = match event {
            TAB_DRAG_LIFECYCLE_CANCEL => LifecycleEvent::Cancel,
            TAB_DRAG_LIFECYCLE_BEGIN_COMMIT => LifecycleEvent::BeginCommit,
            TAB_DRAG_LIFECYCLE_SETTLE => {
                LifecycleEvent::Settle { current: current != 0, ok: ok != 0 }
            }
            _ => return unchanged,
        };
        let s = ghost::lifecycle_step(p, e);
        CmuxTabDragLifecycleStep {
            phase: s.phase as u8,
            begins_commit: u8::from(s.begins_commit),
            restore: u8::from(s.restore),
            release: u8::from(s.release),
        }
    }))
    .unwrap_or(unchanged)
}
