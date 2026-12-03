//! Where windows go and what stays clear of what: `WindowPlacement` (WindowPlacement.swift),
//! `WindowPlacement+Unpark` (WindowPlacement+Unpark.swift), `WindowPlacementFallback`
//! (Windows/WindowPlacementFallback.swift), `RestingPlacement` (RestingPlacement.swift),
//! `FloatingChatFrames` (FloatingChatFrames.swift), `WindowListTitle` (WindowListTitle.swift),
//! `WindowControlsAvoidance` (Windows/WindowControlsAvoidance.swift), `CmuxToastAvoidance.floor`
//! (Toast/CmuxToastAvoidance.swift) and `PaneMotionHold` (PaneMotionHold.swift). The app reads the
//! screens, the windows and the views; these take what it read.

use crate::ops::OpResult;
use crate::window::{Point, Rect, run};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::{clamp, intersection, intersects, mid_x, mid_y};

/// A width and a height (`CGSize`).
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
pub struct Size {
    pub width: f64,
    pub height: f64,
}

// MARK: WindowPlacement

/// `WindowPlacement.cascadeStep`.
pub const CASCADE_STEP: f64 = 24.0;
/// `present`'s cascade bound.
pub const CASCADE_LIMIT: i64 = 12;

/// `WindowPlacement.TestScreen`: `{"index": n}` or `"last"`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TestScreen {
    Index(i64),
    Last,
}

/// `WindowPlacement.screenIndex(test:parent:count:)`.
pub fn screen_index(test: Option<TestScreen>, parent: Option<i64>, count: i64) -> Option<i64> {
    if count <= 0 {
        return None;
    }
    match test {
        Some(TestScreen::Last) => Some(count - 1),
        Some(TestScreen::Index(index)) => Some(index.max(0).min(count - 1)),
        None => parent.map(|p| p.max(0).min(count - 1)),
    }
}

/// `WindowPlacement.frame(size:parentFrame:visible:cascade:)`: centered on the parent (when it
/// shows on `visible`) or the screen, stepped by the cascade, inside `visible`, on whole points.
pub fn frame(size: Size, parent_frame: Option<&Rect>, visible: &Rect, cascade: i64) -> Rect {
    let width = size.width.min(visible.width);
    let height = size.height.min(visible.height);
    let anchor = parent_frame.filter(|p| intersects(visible, p)).unwrap_or(visible);
    let step = CASCADE_STEP * cascade.max(0) as f64;
    let x = clamp(mid_x(anchor) - width / 2.0 + step, visible.min_x(), visible.max_x() - width);
    let y = clamp(mid_y(anchor) - height / 2.0 - step, visible.min_y(), visible.max_y() - height);
    Rect::new(x.round(), y.round(), width, height)
}

/// `present`'s cascade: steps while another visible window's top-left corner is the frame's.
pub fn cascade(size: Size, parent_frame: Option<&Rect>, visible: &Rect, taken: &[Point]) -> Rect {
    let mut steps = 0;
    let mut placed = frame(size, parent_frame, visible, 0);
    while taken.contains(&Point { x: placed.min_x(), y: placed.max_y() }) && steps < CASCADE_LIMIT {
        steps += 1;
        placed = frame(size, parent_frame, visible, steps);
    }
    placed
}

/// A screen `restoredFrame` reads: its display id and visible frame.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Screen {
    pub id: Option<String>,
    pub visible: Rect,
}

/// `CGRect` area with `CGRect.null` as 0 (`restoredFrame`'s `area`).
fn shown_area(a: &Rect, b: &Rect) -> f64 {
    intersection(a, b).map_or(0.0, |r| r.width * r.height)
}

/// `WindowPlacement.restoredFrame(_:display:screens:)`.
pub fn restored_frame(frame: &Rect, display: Option<&str>, screens: &[Screen]) -> Rect {
    if screens.is_empty() {
        return *frame;
    }
    let saved = display.and_then(|id| screens.iter().find(|s| s.id.as_deref() == Some(id)));
    let display_gone = display.is_some() && saved.is_none();
    if !display_gone && screens.iter().any(|s| can_grab_title_bar(frame, &s.visible)) {
        return *frame;
    }
    let Some((first, rest)) = screens.split_first() else {
        return *frame;
    };
    // `max(by:)` keeps the first of equal areas.
    let mut shown = first;
    for screen in rest {
        if shown_area(&shown.visible, frame) < shown_area(&screen.visible, frame) {
            shown = screen;
        }
    }
    if shown_area(&shown.visible, frame) > 0.0 {
        return contain(frame, &shown.visible);
    }
    let target = saved.unwrap_or(first).visible;
    let (width, height) = (frame.width.min(target.width), frame.height.min(target.height));
    Rect::new(mid_x(&target) - width / 2.0, mid_y(&target) - height / 2.0, width, height)
}

/// `WindowPlacement.canGrabTitleBar(of:on:)`: at least 40×10 of the top 28 points show.
pub fn can_grab_title_bar(frame: &Rect, visible: &Rect) -> bool {
    let title_bar = Rect::new(frame.min_x(), frame.max_y() - 28.0, frame.width, 28.0);
    intersection(visible, &title_bar)
        .is_some_and(|shown| shown.width >= 40.0 && shown.height >= 10.0)
}

/// `WindowPlacement.contain(_:in:)`.
pub fn contain(frame: &Rect, visible: &Rect) -> Rect {
    let width = frame.width.min(visible.width);
    let height = frame.height.min(visible.height);
    let x = clamp(frame.min_x(), visible.min_x(), visible.max_x() - width);
    let y = clamp(frame.min_y(), visible.min_y(), visible.max_y() - height);
    Rect::new(x, y, width, height)
}

/// `WindowPlacement.sideStep(_:clearing:in:)`: the new origin that clears `avoid` most (then moves
/// least), `None` when the window stays.
pub fn side_step(frame: &Rect, avoid: &Rect, visible: &Rect) -> Option<Point> {
    if !intersects(frame, avoid) {
        return None;
    }
    let low = visible.min_x();
    let high = (visible.max_x() - frame.width).max(low);
    let left = clamp(avoid.min_x() - frame.width, low, high);
    let right = clamp(avoid.max_x(), low, high);
    let covered = |x: f64| 0f64.max((x + frame.width).min(avoid.max_x()) - x.max(avoid.min_x()));
    let key = |x: f64| (covered(x), (x - frame.min_x()).abs());
    // `[left, right].min { … }` keeps `left` on a tie.
    let x = if key(right) < key(left) { right } else { left };
    if x.round() == frame.min_x() { None } else { Some(Point { x: x.round(), y: frame.min_y() }) }
}

/// `WindowPlacement.ownerScreen(parent:launch:main:)`.
pub fn owner_screen(parent: Option<i64>, launch: Option<i64>, main: Option<i64>) -> i64 {
    parent.or(launch).or(main).unwrap_or(0)
}

// MARK: Unpark

/// `WindowPlacement.parkDisplayName`.
pub const PARK_DISPLAY_NAME: &str = "cmux parked windows";

/// `WindowPlacement.isParkDisplay(_:)`.
pub fn is_park_display(name: &str) -> bool {
    name == PARK_DISPLAY_NAME
}

/// `WindowPlacement.unparkedFrames(_:parked:visible:)`: each window on the park display moves to
/// `visible`, cascaded; the rest stay (`None`). A park display that shows on `visible` moves none.
pub fn unparked_frames(frames: &[Rect], parked: &Rect, visible: &Rect) -> Vec<Option<Rect>> {
    if intersects(parked, visible) {
        return vec![None; frames.len()];
    }
    let mut moved = 0;
    frames
        .iter()
        .map(|f| {
            if !intersects(f, parked) {
                return None;
            }
            let placed = frame(Size { width: f.width, height: f.height }, None, visible, moved);
            moved += 1;
            Some(placed)
        })
        .collect()
}

/// A window `unparkForPerson` reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct UnparkWindow {
    pub visible: bool,
    pub miniaturized: bool,
    pub titled: bool,
    pub full_screen: bool,
}

/// The windows `unparkForPerson` moves: shown or minimized titled windows, not full screen.
pub fn unpark_windows(windows: &[UnparkWindow]) -> Vec<usize> {
    windows
        .iter()
        .enumerate()
        .filter(|(_, w)| (w.visible || w.miniaturized) && w.titled && !w.full_screen)
        .map(|(i, _)| i)
        .collect()
}

/// `unparkForPerson`'s screens: the park screen (the test screen, when it is the park display)
/// and the first other screen; `None` when the copy does not unpark.
pub fn unpark_screens(test: Option<TestScreen>, names: &[String]) -> Option<(usize, usize)> {
    let park = screen_index(Some(test?), None, names.len() as i64)? as usize;
    if !is_park_display(names.get(park)?) {
        return None;
    }
    let target = (0..names.len()).find(|&i| i != park)?;
    Some((park, target))
}

// MARK: RestingPlacement

/// A `CGVector`.
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
pub struct Vector {
    pub dx: f64,
    pub dy: f64,
}

/// A view up a view's superviews; `placement` is set for a `RestingPlacement`.
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Ancestor {
    pub placement: Option<Placement>,
}

/// What a `RestingPlacement` says.
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Placement {
    pub rest_offset: Vector,
    /// An override of `isOnLayoutSpring` (default: `restOffset != .zero`).
    pub on_layout_spring: Option<bool>,
    pub rest_content_size_change: Option<Size>,
    pub awaits_own_landing: bool,
}

impl Placement {
    /// `isOnLayoutSpring`.
    pub fn is_on_layout_spring(&self) -> bool {
        self.on_layout_spring.unwrap_or(self.rest_offset.dx != 0.0 || self.rest_offset.dy != 0.0)
    }
}

fn nearest(ancestors: &[Ancestor]) -> Option<&Placement> {
    ancestors.iter().find_map(|a| a.placement.as_ref())
}

/// `NSView.enclosingRestSizeChange`: `ancestors` are the superviews, nearest first.
pub fn enclosing_rest_size_change(ancestors: &[Ancestor]) -> Option<Size> {
    nearest(ancestors)
        .and_then(|p| if p.is_on_layout_spring() { p.rest_content_size_change } else { None })
}

/// `NSView.isInPaneMotion`.
pub fn is_in_pane_motion(host_in_motion: bool, ancestors: &[Ancestor]) -> bool {
    host_in_motion || nearest(ancestors).is_some_and(Placement::is_on_layout_spring)
}

/// `PaneMotionAnchor`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PaneMotionAnchor {
    #[default]
    Top,
    Bottom,
}

/// A view in the tree `notifyPaneMotionWillRest` walks.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RestView {
    pub id: u64,
    /// A `PaneMotionTargeting` view's answer.
    pub targets: Option<PaneMotionAnchor>,
    /// A `RestingPlacement` with `awaitsOwnLanding`.
    pub awaits_own_landing: bool,
    /// A `PaneMotionSettling` view.
    pub settles: bool,
    pub subviews: Vec<RestView>,
}

/// `notifyPaneMotionWillRest`: bottom when the view or any view under it says bottom.
pub fn will_rest_anchor(view: &RestView) -> PaneMotionAnchor {
    let mut anchor = view.targets.unwrap_or_default();
    for sub in &view.subviews {
        if will_rest_anchor(sub) == PaneMotionAnchor::Bottom {
            anchor = PaneMotionAnchor::Bottom;
        }
    }
    anchor
}

/// `notifyPaneMotionSettled`: the settling views told, in order; a placement still on its own
/// spring and its subtree hear nothing.
pub fn settled(view: &RestView) -> Vec<u64> {
    let mut told = Vec::new();
    fn walk(view: &RestView, told: &mut Vec<u64>) {
        if view.awaits_own_landing {
            return;
        }
        if view.settles {
            told.push(view.id);
        }
        for sub in &view.subviews {
            walk(sub, told);
        }
    }
    walk(view, &mut told);
    told
}

// MARK: FloatingChatFrames

/// `FloatingChatFrames.key`.
pub const CHAT_FRAMES_KEY: &str = "quickComposer.floatingChatFrames";
/// `FloatingChatFrames.defaultSize`.
pub const CHAT_DEFAULT_SIZE: Size = Size { width: 440.0, height: 620.0 };
/// `FloatingChatFrames.minimumSize`.
pub const CHAT_MINIMUM_SIZE: Size = Size { width: 320.0, height: 200.0 };
/// `FloatingChatFrames.barHeight`.
pub const CHAT_BAR_HEIGHT: f64 = 44.0;

/// `frame(onDisplay:)`'s check: a saved frame needs a size.
pub fn chat_frame_saved(frame: &Rect) -> Option<Rect> {
    (frame.width > 0.0 && frame.height > 0.0).then_some(*frame)
}

/// `FloatingChatFrames.placement(saved:near:in:)`.
pub fn chat_frame_placement(saved: Option<&Rect>, anchor: &Rect, visible: &Rect) -> Rect {
    let mut f = saved.copied().unwrap_or_else(|| {
        Rect::new(
            mid_x(anchor) - CHAT_DEFAULT_SIZE.width / 2.0,
            anchor.max_y() - CHAT_DEFAULT_SIZE.height,
            CHAT_DEFAULT_SIZE.width,
            CHAT_DEFAULT_SIZE.height,
        )
    });
    f.width = f.width.max(CHAT_MINIMUM_SIZE.width).min(visible.width);
    f.height = f.height.max(CHAT_MINIMUM_SIZE.height).min(visible.height);
    f.x = clamp(f.min_x(), visible.min_x(), visible.max_x() - f.width);
    f.y = clamp(f.min_y(), visible.min_y(), visible.max_y() - f.height);
    Rect::new(f.x.round(), f.y.round(), f.width.round(), f.height.round())
}

/// `FloatingChatFrames.summoned(onDisplay:toDisplay:saved:near:in:)`.
pub fn chat_frame_summoned(
    current: Option<&str>,
    display: &str,
    saved: Option<&Rect>,
    composer: &Rect,
    visible: &Rect,
) -> Option<Rect> {
    if current == Some(display) {
        None
    } else {
        Some(chat_frame_placement(saved, composer, visible))
    }
}

// MARK: WindowListTitle

fn non_empty(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|v| !v.is_empty())
}

/// `WindowListTitle.value`.
pub fn list_title(
    space: Option<&str>,
    workspace: Option<&str>,
    incognito: bool,
    fallback: &str,
    incognito_name: &str,
) -> String {
    let space = if incognito { incognito_name } else { non_empty(space).unwrap_or(fallback) };
    match non_empty(workspace) {
        Some(workspace) => format!("{space} — {workspace}"),
        None => space.to_owned(),
    }
}

// MARK: WindowControlsAvoidance

/// `WindowTitlebar.windowControlsMaxX(over:shown:lights:accessory:)`.
pub fn controls_max_x(
    rect: &Rect,
    shown: &Rect,
    lights: Option<&Rect>,
    accessory: Option<&Rect>,
) -> Option<f64> {
    let v = intersection(rect, shown)?;
    [lights, accessory]
        .into_iter()
        .flatten()
        .filter(|f| {
            v.min_y() < f.max_y()
                && v.max_y() > f.min_y()
                && v.min_x() < f.max_x()
                && v.max_x() > f.min_x()
        })
        .map(Rect::max_x)
        .fold(None, |best: Option<f64>, x| Some(best.map_or(x, |b| b.max(x))))
}

/// `WindowControlsAvoiders`' batch state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ControlsBatch {
    pub depth: i64,
    pub batched_update: bool,
}

/// What reaches `WindowControlsAvoiders`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ControlsBatchEvent {
    /// `batching` starts its body.
    Begin,
    /// `batching`'s body returned.
    End,
    /// `update(in:)`.
    Update,
}

impl ControlsBatch {
    /// Whether the avoiders update now.
    pub fn step(&mut self, event: ControlsBatchEvent) -> bool {
        match event {
            ControlsBatchEvent::Begin => {
                self.depth += 1;
                false
            }
            ControlsBatchEvent::End => {
                self.depth -= 1;
                if self.depth == 0 && self.batched_update {
                    self.batched_update = false;
                    return true;
                }
                false
            }
            ControlsBatchEvent::Update => {
                if self.depth != 0 {
                    self.batched_update = true;
                    return false;
                }
                true
            }
        }
    }
}

// MARK: CmuxToastAvoidance

/// `CmuxToastAvoidance.avoidanceGap`.
pub const TOAST_AVOIDANCE_GAP: f64 = 8.0;

/// A view under the content view, as `floor` reads it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ToastView {
    pub hidden: bool,
    pub alpha: f64,
    /// A `CmuxToastAvoiding` view's `toastAvoidanceRect`, in window coordinates.
    pub avoids: Option<Rect>,
    pub subviews: Vec<ToastView>,
}

impl Default for ToastView {
    fn default() -> Self {
        Self { hidden: false, alpha: 1.0, avoids: None, subviews: Vec::new() }
    }
}

/// `CmuxToastAvoidance.floor(width:in:window:)`: `root` is the content view (`None`: no content view).
pub fn toast_avoidance_floor(bounds: &Rect, root: Option<&ToastView>) -> f64 {
    let mut floor = bounds.min_y();
    let mut pending: Vec<&ToastView> = root.into_iter().collect();
    while let Some(view) = pending.pop() {
        if view.hidden || view.alpha <= 0.01 {
            continue;
        }
        if let Some(rect) = view.avoids
            && rect.width != 0.0
            && rect.height != 0.0
            && rect.max_x() > bounds.min_x()
            && rect.min_x() < bounds.max_x()
        {
            floor = floor.max(rect.max_y() + TOAST_AVOIDANCE_GAP);
        }
        pending.extend(view.subviews.iter().rev());
    }
    floor
}

// MARK: PaneMotionHold

/// `PaneMotionHold.producerFrame(_:in:)`.
pub fn producer_frame(trailing: bool, bottom: bool, size: Size, area: &Rect) -> Rect {
    let x = if trailing { area.max_x() - size.width } else { area.min_x() };
    let y = if bottom { area.min_y() } else { area.max_y() - size.height };
    Rect::new(x, y, size.width, size.height)
}

// MARK: Ops

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ScreenIndexRequest {
    test: Option<TestScreen>,
    parent: Option<i64>,
    count: i64,
}

/// `window.placementScreenIndex` `{test?, parent?, count}` → index or null.
pub(super) fn op_screen_index(request: &Value) -> OpResult {
    run(request, |r: ScreenIndexRequest| screen_index(r.test, r.parent, r.count))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FrameRequest {
    size: Size,
    parent_frame: Option<Rect>,
    visible: Rect,
    #[serde(default)]
    cascade: i64,
}

/// `window.placementFrame` `{size, parentFrame?, visible, cascade?}` → rect.
pub(super) fn op_frame(request: &Value) -> OpResult {
    run(request, |r: FrameRequest| frame(r.size, r.parent_frame.as_ref(), &r.visible, r.cascade))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CascadeRequest {
    size: Size,
    parent_frame: Option<Rect>,
    visible: Rect,
    #[serde(default)]
    taken: Vec<Point>,
}

/// `window.placementCascade` `{size, parentFrame?, visible, taken}` → rect.
pub(super) fn op_cascade(request: &Value) -> OpResult {
    run(request, |r: CascadeRequest| cascade(r.size, r.parent_frame.as_ref(), &r.visible, &r.taken))
}

#[derive(Deserialize)]
struct RestoredRequest {
    frame: Rect,
    display: Option<String>,
    #[serde(default)]
    screens: Vec<Screen>,
}

/// `window.placementRestoredFrame` `{frame, display?, screens}` → rect.
pub(super) fn op_restored_frame(request: &Value) -> OpResult {
    run(request, |r: RestoredRequest| restored_frame(&r.frame, r.display.as_deref(), &r.screens))
}

#[derive(Deserialize)]
struct FrameVisibleRequest {
    frame: Rect,
    visible: Rect,
}

/// `window.placementCanGrabTitleBar` `{frame, visible}` → bool.
pub(super) fn op_can_grab_title_bar(request: &Value) -> OpResult {
    run(request, |r: FrameVisibleRequest| can_grab_title_bar(&r.frame, &r.visible))
}

/// `window.placementContain` `{frame, visible}` → rect.
pub(super) fn op_contain(request: &Value) -> OpResult {
    run(request, |r: FrameVisibleRequest| contain(&r.frame, &r.visible))
}

#[derive(Deserialize)]
struct SideStepRequest {
    frame: Rect,
    avoid: Rect,
    visible: Rect,
}

/// `window.placementSideStep` `{frame, avoid, visible}` → point or null.
pub(super) fn op_side_step(request: &Value) -> OpResult {
    run(request, |r: SideStepRequest| side_step(&r.frame, &r.avoid, &r.visible))
}

#[derive(Deserialize)]
struct OwnerRequest {
    parent: Option<i64>,
    launch: Option<i64>,
    main: Option<i64>,
}

/// `window.placementOwnerScreen` `{parent?, launch?, main?}` → index.
pub(super) fn op_owner_screen(request: &Value) -> OpResult {
    run(request, |r: OwnerRequest| owner_screen(r.parent, r.launch, r.main))
}

#[derive(Deserialize)]
struct UnparkedRequest {
    #[serde(default)]
    frames: Vec<Rect>,
    parked: Rect,
    visible: Rect,
}

/// `window.placementUnparkedFrames` `{frames, parked, visible}` → `[rect | null]`.
pub(super) fn op_unparked_frames(request: &Value) -> OpResult {
    run(request, |r: UnparkedRequest| unparked_frames(&r.frames, &r.parked, &r.visible))
}

#[derive(Deserialize)]
struct NameRequest {
    name: String,
}

/// `window.placementIsParkDisplay` `{name}` → bool.
pub(super) fn op_is_park_display(request: &Value) -> OpResult {
    run(request, |r: NameRequest| is_park_display(&r.name))
}

#[derive(Deserialize)]
struct UnparkTargetsRequest {
    test: Option<TestScreen>,
    #[serde(default)]
    screens: Vec<String>,
    #[serde(default)]
    windows: Vec<UnparkWindow>,
}

#[derive(Serialize)]
struct UnparkTargetsReply {
    park: usize,
    target: usize,
    windows: Vec<usize>,
}

/// `window.placementUnparkTargets` `{test?, screens: [name], windows}` → `{park, target, windows}`
/// or null when the copy does not unpark.
pub(super) fn op_unpark_targets(request: &Value) -> OpResult {
    run(request, |r: UnparkTargetsRequest| {
        unpark_screens(r.test, &r.screens).map(|(park, target)| UnparkTargetsReply {
            park,
            target,
            windows: unpark_windows(&r.windows),
        })
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RestingRequest {
    #[serde(default)]
    host_in_motion: bool,
    #[serde(default)]
    ancestors: Vec<Ancestor>,
    placement: Option<Placement>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct RestingReply {
    enclosing_rest_size_change: Option<Size>,
    is_in_pane_motion: bool,
    is_on_layout_spring: Option<bool>,
}

/// `window.restingPlacement` `{hostInMotion, ancestors, placement?}` → `{enclosingRestSizeChange,
/// isInPaneMotion, isOnLayoutSpring}` (the last for `placement`).
pub(super) fn op_resting(request: &Value) -> OpResult {
    run(request, |r: RestingRequest| RestingReply {
        enclosing_rest_size_change: enclosing_rest_size_change(&r.ancestors),
        is_in_pane_motion: is_in_pane_motion(r.host_in_motion, &r.ancestors),
        is_on_layout_spring: r.placement.as_ref().map(Placement::is_on_layout_spring),
    })
}

/// `window.restingPlacementWillRest` `RestView` → `"top"` | `"bottom"`.
pub(super) fn op_resting_will_rest(request: &Value) -> OpResult {
    run(request, |v: RestView| will_rest_anchor(&v))
}

/// `window.restingPlacementSettled` `RestView` → the ids told, in order.
pub(super) fn op_resting_settled(request: &Value) -> OpResult {
    run(request, |v: RestView| settled(&v))
}

#[derive(Deserialize)]
struct ChatPlacementRequest {
    saved: Option<Rect>,
    anchor: Rect,
    visible: Rect,
}

/// `window.chatFramePlacement` `{saved?, anchor, visible}` → rect.
pub(super) fn op_chat_frame_placement(request: &Value) -> OpResult {
    run(request, |r: ChatPlacementRequest| {
        chat_frame_placement(r.saved.as_ref(), &r.anchor, &r.visible)
    })
}

#[derive(Deserialize)]
struct ChatSummonedRequest {
    current: Option<String>,
    display: String,
    saved: Option<Rect>,
    composer: Rect,
    visible: Rect,
}

/// `window.chatFrameSummoned` `{current?, display, saved?, composer, visible}` → rect or null.
pub(super) fn op_chat_frame_summoned(request: &Value) -> OpResult {
    run(request, |r: ChatSummonedRequest| {
        chat_frame_summoned(
            r.current.as_deref(),
            &r.display,
            r.saved.as_ref(),
            &r.composer,
            &r.visible,
        )
    })
}

#[derive(Deserialize)]
struct ChatSavedRequest {
    frame: Rect,
}

/// `window.chatFrameSaved` `{frame}` → the frame, or null without a size.
pub(super) fn op_chat_frame_saved(request: &Value) -> OpResult {
    run(request, |r: ChatSavedRequest| chat_frame_saved(&r.frame))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ListTitleRequest {
    space_name: Option<String>,
    workspace_name: Option<String>,
    #[serde(default)]
    incognito: bool,
    fallback_name: String,
    incognito_name: String,
}

/// `window.listTitle` `{spaceName?, workspaceName?, incognito, fallbackName, incognitoName}` → string.
pub(super) fn op_list_title(request: &Value) -> OpResult {
    run(request, |r: ListTitleRequest| {
        list_title(
            r.space_name.as_deref(),
            r.workspace_name.as_deref(),
            r.incognito,
            &r.fallback_name,
            &r.incognito_name,
        )
    })
}

#[derive(Deserialize)]
struct ControlsRequest {
    rect: Rect,
    shown: Rect,
    lights: Option<Rect>,
    accessory: Option<Rect>,
}

/// `window.controlsMaxX` `{rect, shown, lights?, accessory?}` → number or null.
pub(super) fn op_controls_max_x(request: &Value) -> OpResult {
    run(request, |r: ControlsRequest| {
        controls_max_x(&r.rect, &r.shown, r.lights.as_ref(), r.accessory.as_ref())
    })
}

#[derive(Deserialize)]
struct BatchRequest {
    #[serde(default)]
    state: ControlsBatch,
    event: ControlsBatchEvent,
}

#[derive(Serialize)]
struct BatchReply {
    state: ControlsBatch,
    update: bool,
}

/// `window.controlsBatchStep` `{state?, event: "begin" | "end" | "update"}` → `{state, update}`.
pub(super) fn op_controls_batch_step(request: &Value) -> OpResult {
    run(request, |r: BatchRequest| {
        let mut state = r.state;
        let update = state.step(r.event);
        BatchReply { state, update }
    })
}

#[derive(Deserialize)]
struct ToastFloorRequest {
    bounds: Rect,
    root: Option<ToastView>,
}

/// `window.toastAvoidanceFloor` `{bounds, root?}` → number.
pub(super) fn op_toast_avoidance_floor(request: &Value) -> OpResult {
    run(request, |r: ToastFloorRequest| toast_avoidance_floor(&r.bounds, r.root.as_ref()))
}

#[derive(Deserialize)]
struct ProducerRequest {
    #[serde(default)]
    trailing: bool,
    #[serde(default)]
    bottom: bool,
    size: Size,
    area: Rect,
}

/// `window.paneProducerFrame` `{trailing, bottom, size, area}` → rect.
pub(super) fn op_pane_producer_frame(request: &Value) -> OpResult {
    run(request, |r: ProducerRequest| producer_frame(r.trailing, r.bottom, r.size, &r.area))
}
