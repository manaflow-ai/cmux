//! Window, pointer and scroll policy (inventory slice 7): the decisions of CmuxNextDesign's
//! HoverReveal, PointerHover, KeyWindowObserver, FirstClickPolicy, TitlebarDragPolicy,
//! WindowDrawPolicy, ChildWindowPolicy, ActiveAppKeyPanel, WindowPlacement (+Unpark, Fallback),
//! RestingPlacement, FloatingChatFrames, WindowListTitle, WindowControlsAvoidance,
//! CmuxToastAvoidance, ScrollEdgeFade, ScrollFitElasticity, ThinScroller+Tracking,
//! ThinScrollerProximity, PaneMotionHold and ScrollerStylePin. The app keeps the views, the
//! tracking areas and the notices; it hands these the facts it read and applies the answer.
//!
//! The rules a pointer move or a scroll runs (the hover reveal step, the pointer hover check, the
//! hidden scroll edges) are plain functions here and typed C functions in [`crate::ffi`], so a
//! mouse move costs no JSON.

pub mod first_click;
pub mod hover_reveal;
pub mod placement;
pub mod pointer;
pub mod scroll;

use super::Rect;
use crate::ops::{OpError, OpResult};
use serde_json::Value;

/// `CGRect.intersection(_:)`: `None` where CoreGraphics gives `CGRect.null`, which is also the
/// case for two rectangles that only touch (swift-corelibs-foundation CGRect.intersection).
pub fn intersection(a: &Rect, b: &Rect) -> Option<Rect> {
    if a.max_x() <= b.min_x()
        || b.max_x() <= a.min_x()
        || a.max_y() <= b.min_y()
        || b.max_y() <= a.min_y()
    {
        return None;
    }
    let (x, y) = (a.min_x().max(b.min_x()), a.min_y().max(b.min_y()));
    Some(Rect::new(x, y, a.max_x().min(b.max_x()) - x, a.max_y().min(b.max_y()) - y))
}

/// `CGRect.intersects(_:)`.
pub fn intersects(a: &Rect, b: &Rect) -> bool {
    intersection(a, b).is_some()
}

/// `CGRect.midX`.
pub fn mid_x(r: &Rect) -> f64 {
    r.x + r.width / 2.0
}

/// `CGRect.midY`.
pub fn mid_y(r: &Rect) -> f64 {
    r.y + r.height / 2.0
}

/// Swift's `min(max(value, low), high)`: `high` wins when `low > high` (no panic, unlike
/// `f64::clamp`).
pub fn clamp(value: f64, low: f64, high: f64) -> f64 {
    value.max(low).min(high)
}

/// The `window.*` ops of this slice.
pub const OPS: &[&str] = &[
    // HoverReveal
    "hoverRevealStep",
    "hoverRevealFocusRoute",
    // PointerHover and KeyWindowObserver
    "pointerHovers",
    "pointerTopmostWindow",
    "pointerCandidates",
    "keyObserverStep",
    // FirstClickPolicy, TitlebarDragPolicy, WindowDrawPolicy, ChildWindowPolicy, ActiveAppKeyPanel
    "firstClick",
    "titlebarBand",
    "titlebarTopRowContains",
    "titlebarPress",
    "surfacePause",
    "surfaceDrawable",
    "automationLaunch",
    "childWindowAllows",
    "childWindowStrict",
    "activeKeyPanelStep",
    // WindowPlacement, +Unpark, Fallback, FloatingChatFrames, WindowListTitle, controls, toasts, holds
    "placementScreenIndex",
    "placementFrame",
    "placementRestoredFrame",
    "placementCanGrabTitleBar",
    "placementContain",
    "placementSideStep",
    "placementOwnerScreen",
    "placementCascade",
    "placementUnparkedFrames",
    "placementIsParkDisplay",
    "placementUnparkTargets",
    "restingPlacement",
    "restingPlacementWillRest",
    "restingPlacementSettled",
    "chatFramePlacement",
    "chatFrameSummoned",
    "chatFrameSaved",
    "listTitle",
    "controlsMaxX",
    "controlsBatchStep",
    "toastAvoidanceFloor",
    "paneProducerFrame",
    // ScrollEdgeFade, ScrollFitElasticity, ThinScroller, ScrollerStylePin
    "scrollEdgesHidden",
    "scrollEdgesHiddenInClip",
    "scrollEdgeAlphas",
    "scrollEdgeFractions",
    "scrollEdgeLocations",
    "scrollEdgeEase",
    "scrollRendersTopDown",
    "scrollEdgeUpdate",
    "scrollFitElasticity",
    "thinScrollerTrack",
    "thinScrollerAxisPosition",
    "thinScrollerPress",
    "thinScrollerOriginEnds",
    "thinScrollerScrollTo",
    "thinScrollerPageDelta",
    "thinScrollerPageTick",
    "thinScrollerProximity",
    "scrollerStylePin",
];

/// Runs `window.NAME` for a name in [`OPS`].
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "hoverRevealStep" => hover_reveal::op_step(request),
        "hoverRevealFocusRoute" => hover_reveal::op_focus_route(request),
        "pointerHovers" => pointer::op_hovers(request),
        "pointerTopmostWindow" => pointer::op_topmost_window(request),
        "pointerCandidates" => pointer::op_candidates(request),
        "keyObserverStep" => pointer::op_key_observer_step(request),
        "firstClick" => first_click::op_first_click(request),
        "titlebarBand" => first_click::op_titlebar_band(request),
        "titlebarTopRowContains" => first_click::op_titlebar_top_row_contains(request),
        "titlebarPress" => first_click::op_titlebar_press(request),
        "surfacePause" => first_click::op_surface_pause(request),
        "surfaceDrawable" => first_click::op_surface_drawable(request),
        "automationLaunch" => first_click::op_automation_launch(request),
        "childWindowAllows" => first_click::op_child_window_allows(request),
        "childWindowStrict" => first_click::op_child_window_strict(request),
        "activeKeyPanelStep" => first_click::op_active_key_panel_step(request),
        "placementScreenIndex" => placement::op_screen_index(request),
        "placementFrame" => placement::op_frame(request),
        "placementRestoredFrame" => placement::op_restored_frame(request),
        "placementCanGrabTitleBar" => placement::op_can_grab_title_bar(request),
        "placementContain" => placement::op_contain(request),
        "placementSideStep" => placement::op_side_step(request),
        "placementOwnerScreen" => placement::op_owner_screen(request),
        "placementCascade" => placement::op_cascade(request),
        "placementUnparkedFrames" => placement::op_unparked_frames(request),
        "placementIsParkDisplay" => placement::op_is_park_display(request),
        "placementUnparkTargets" => placement::op_unpark_targets(request),
        "restingPlacement" => placement::op_resting(request),
        "restingPlacementWillRest" => placement::op_resting_will_rest(request),
        "restingPlacementSettled" => placement::op_resting_settled(request),
        "chatFramePlacement" => placement::op_chat_frame_placement(request),
        "chatFrameSummoned" => placement::op_chat_frame_summoned(request),
        "chatFrameSaved" => placement::op_chat_frame_saved(request),
        "listTitle" => placement::op_list_title(request),
        "controlsMaxX" => placement::op_controls_max_x(request),
        "controlsBatchStep" => placement::op_controls_batch_step(request),
        "toastAvoidanceFloor" => placement::op_toast_avoidance_floor(request),
        "paneProducerFrame" => placement::op_pane_producer_frame(request),
        "scrollEdgesHidden" => scroll::op_edges_hidden(request),
        "scrollEdgesHiddenInClip" => scroll::op_edges_hidden_in_clip(request),
        "scrollEdgeAlphas" => scroll::op_alphas(request),
        "scrollEdgeFractions" => scroll::op_fractions(request),
        "scrollEdgeLocations" => scroll::op_locations(request),
        "scrollEdgeEase" => scroll::op_ease(request),
        "scrollRendersTopDown" => scroll::op_renders_top_down(request),
        "scrollEdgeUpdate" => scroll::op_edge_update(request),
        "scrollFitElasticity" => scroll::op_fit_elasticity(request),
        "thinScrollerTrack" => scroll::op_track(request),
        "thinScrollerAxisPosition" => scroll::op_axis_position(request),
        "thinScrollerPress" => scroll::op_press(request),
        "thinScrollerOriginEnds" => scroll::op_origin_ends(request),
        "thinScrollerScrollTo" => scroll::op_scroll_to(request),
        "thinScrollerPageDelta" => scroll::op_page_delta(request),
        "thinScrollerPageTick" => scroll::op_page_tick(request),
        "thinScrollerProximity" => scroll::op_proximity(request),
        "scrollerStylePin" => scroll::op_style_pin(request),
        _ => Err(OpError::Unknown),
    }
}
