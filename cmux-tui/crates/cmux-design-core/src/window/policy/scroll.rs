//! Scroll rules: `ScrollEdges` and `ScrollEdgeFadeView`'s math (ScrollEdgeFade.swift),
//! `ScrollFitElasticity.vertical` (ScrollFitElasticity.swift), `ThinScrollerTrack`
//! (ThinScrollerTrack.swift), the thin scroller's press tracking (ThinScroller+Tracking.swift),
//! `ThinScrollerProximity` (ThinScrollerProximity.swift) and `ScrollerStylePin`
//! (ScrollerStylePin.swift). The app keeps the layers, the event loop and the defaults.
//!
//! The fade's metrics (`Metrics.scrollEdgeFade`, `scrollEdgeFadeBottom`: 20 and 38 compact, 24 and
//! 44 comfortable) and `ChromeTunables.scrollFadeMaxFraction` (0.4 by default) are inputs.

use crate::ops::OpResult;
use crate::window::{Point, Rect, run};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::clamp;

// MARK: ScrollEdges

/// `ScrollEdges.top`.
pub const EDGE_TOP: u32 = 1;
/// `ScrollEdges.bottom`.
pub const EDGE_BOTTOM: u32 = 1 << 1;
/// `ScrollEdges.slack`: half a point of hidden content counts as none.
pub const EDGE_SLACK: f64 = 0.5;

/// `ScrollEdges.hidden(visible:document:isFlipped:)`: the edges with content past them, as
/// [`EDGE_TOP`] | [`EDGE_BOTTOM`].
pub fn hidden_edges(visible: &Rect, document: &Rect, flipped: bool) -> u32 {
    let range = 0f64.max(document.height - visible.height);
    let offset = if flipped {
        visible.min_y() - document.min_y()
    } else {
        document.max_y() - visible.max_y()
    };
    let above_top = clamp(offset, 0.0, range);
    let below_bottom = range - above_top;
    let mut edges = 0;
    if above_top > EDGE_SLACK {
        edges |= EDGE_TOP;
    }
    if below_bottom > EDGE_SLACK {
        edges |= EDGE_BOTTOM;
    }
    edges
}

/// `NSEdgeInsets`.
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct EdgeInsets {
    pub top: f64,
    pub left: f64,
    pub bottom: f64,
    pub right: f64,
}

/// `ScrollEdges.hidden(clipBounds:insets:document:isFlipped:)`: the clip's bounds less its insets.
pub fn hidden_edges_in_clip(
    clip_bounds: &Rect,
    insets: &EdgeInsets,
    document: &Rect,
    flipped: bool,
) -> u32 {
    let top_inset = if flipped { insets.top } else { insets.bottom };
    let visible = Rect::new(
        clip_bounds.min_x(),
        clip_bounds.min_y() + top_inset,
        clip_bounds.width,
        0f64.max(clip_bounds.height - insets.top - insets.bottom),
    );
    hidden_edges(&visible, document, flipped)
}

// MARK: ScrollEdgeFadeView

/// `ScrollEdgeFadeView.bandSamples`: stops per band.
pub const BAND_SAMPLES: usize = 8;

/// `ScrollEdgeFadeView.ease(_:)`: smoothstep on 0…1.
pub fn ease(t: f64) -> f64 {
    let t = clamp(t, 0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

/// `ScrollEdgeFadeView.alphas(for:)`: the mask's alphas, the top band's 9 then the bottom's 9.
pub fn alphas(edges: u32) -> Vec<f64> {
    let n = BAND_SAMPLES as f64;
    let top =
        (0..=BAND_SAMPLES).map(|i| if edges & EDGE_TOP != 0 { ease(i as f64 / n) } else { 1.0 });
    let bottom = (0..=BAND_SAMPLES)
        .map(|i| if edges & EDGE_BOTTOM != 0 { ease((BAND_SAMPLES - i) as f64 / n) } else { 1.0 });
    top.chain(bottom).collect()
}

/// `ScrollEdgeFadeView.Fractions`: each band's share of the view's height.
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
pub struct Fractions {
    pub top: f64,
    pub bottom: f64,
}

/// `ScrollEdgeFadeView.fadeFractions(height:)`.
pub fn fade_fractions(height: f64, fade: f64, fade_bottom: f64, cap: f64) -> Fractions {
    let h = height.max(1.0);
    Fractions { top: (fade / h).min(cap), bottom: (fade_bottom / h).min(cap) }
}

/// `ScrollEdgeFadeView.locations(height:fractions:topClip:holdsTop:)`: the 18 gradient stops (0 is
/// the list's top on screen).
pub fn locations(height: f64, fractions: Fractions, top_clip: f64, holds_top: bool) -> Vec<f64> {
    let clip = (0f64.max(top_clip) / height.max(1.0))
        .min(0f64.max(1.0 - fractions.top - fractions.bottom));
    let n = BAND_SAMPLES as f64;
    let top_span = if holds_top { 0.0 } else { fractions.top };
    let top = (0..=BAND_SAMPLES).map(|i| clip + top_span * i as f64 / n);
    let bottom =
        (0..=BAND_SAMPLES).map(|i| 1.0 - fractions.bottom + fractions.bottom * i as f64 / n);
    top.chain(bottom).collect()
}

/// `ScrollEdgeFadeView.rendersTopDown(_:)`: `flipped` is `isGeometryFlipped` from the layer up.
pub fn renders_top_down(flipped: &[bool]) -> bool {
    flipped.iter().fold(false, |down, &f| down ^ f)
}

/// `updateEdges`' check: a scroll keeps the mask's geometry when the mask is in place and the
/// size and band fractions are those it was laid out for; otherwise the whole fade updates.
pub fn edge_update_is_full(
    mask_installed: bool,
    size: (f64, f64),
    masked_size: (f64, f64),
    fractions: Fractions,
    masked: Fractions,
) -> bool {
    !(mask_installed && size == masked_size && fractions == masked)
}

// MARK: ScrollFitElasticity

/// `NSScrollView.Elasticity` as `ScrollFitElasticity` sets it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Elasticity {
    Allowed,
    None,
}

/// `ScrollFitElasticity.vertical(documentHeight:visibleHeight:insets:)`: a list that fits does not bounce.
pub fn fit_elasticity(
    document_height: f64,
    visible_height: f64,
    insets: &EdgeInsets,
) -> Elasticity {
    if document_height + insets.top + insets.bottom > visible_height + 0.5 {
        Elasticity::Allowed
    } else {
        Elasticity::None
    }
}

// MARK: ThinScrollerTrack

/// `ThinScrollerTrack.Part`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Part {
    Before,
    Knob,
    After,
}

/// `ThinScrollerTrack` (ThinScrollerTrack.swift): the slot and the knob along the scroller's axis,
/// from its top (a sideways scroller: from its left).
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Track {
    pub slot_start: f64,
    pub slot_length: f64,
    pub knob_start: f64,
    pub knob_length: f64,
}

impl Track {
    /// `ThinScroller.track` (ThinScroller+Tracking.swift:13-20) from the slot and knob rects.
    pub fn from_rects(
        slot: &Rect,
        knob: &Rect,
        horizontal: bool,
        flipped: bool,
        bounds_max_y: f64,
    ) -> Self {
        if horizontal {
            return Self {
                slot_start: slot.min_x(),
                slot_length: slot.width,
                knob_start: knob.min_x(),
                knob_length: knob.width,
            };
        }
        let from_top = |r: &Rect| if flipped { r.min_y() } else { bounds_max_y - r.max_y() };
        Self {
            slot_start: from_top(slot),
            slot_length: slot.height,
            knob_start: from_top(knob),
            knob_length: knob.height,
        }
    }

    /// `travel`.
    pub fn travel(&self) -> f64 {
        0f64.max(self.slot_length - self.knob_length)
    }

    /// `part(at:)`.
    pub fn part(&self, position: f64) -> Part {
        if position < self.knob_start {
            return Part::Before;
        }
        if position < self.knob_start + self.knob_length { Part::Knob } else { Part::After }
    }

    /// `value(knobStart:)`.
    pub fn value_at_knob_start(&self, start: f64) -> f64 {
        let travel = self.travel();
        if travel <= 0.0 {
            return 0.0;
        }
        clamp((start - self.slot_start) / travel, 0.0, 1.0)
    }

    /// `value(centeredAt:)`.
    pub fn value_centered_at(&self, position: f64) -> f64 {
        self.value_at_knob_start(position - self.knob_length / 2.0)
    }
}

// MARK: ThinScroller tracking

/// `ThinScroller.pageRepeatDelay`.
pub const PAGE_REPEAT_DELAY: f64 = 0.5;
/// `ThinScroller.pageRepeatPeriod`.
pub const PAGE_REPEAT_PERIOD: f64 = 0.05;

/// `axisPosition(of:)`: `point` in the scroller's coordinates.
pub fn axis_position(point: Point, horizontal: bool, flipped: bool, bounds_max_y: f64) -> f64 {
    if horizontal {
        return point.x;
    }
    if flipped { point.y } else { bounds_max_y - point.y }
}

/// What a press on the scroller does (`track(from:nextEvent:)`).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Press {
    /// Nothing to scroll: the press waits for its release.
    WaitForRelease,
    /// The knob follows the pointer (`value(knobStart: position - grab)`), after a jump to `jumpTo`.
    Drag { grab: f64, jump_to: Option<f64> },
    /// Pages toward `part` (direction -1 before the knob, 1 after) until the release.
    Page { part: Part, direction: f64 },
}

/// `track(from:nextEvent:)`'s choice. `jumps` is `jumpsToClickedSpot()`, `option` the press's
/// Option key.
pub fn press(overflows: bool, track: &Track, pressed: f64, jumps: bool, option: bool) -> Press {
    if !overflows {
        return Press::WaitForRelease;
    }
    let part = track.part(pressed);
    if part == Part::Knob {
        return Press::Drag { grab: pressed - track.knob_start, jump_to: None };
    }
    if jumps != option {
        return Press::Drag {
            grab: track.knob_length / 2.0,
            jump_to: Some(track.value_centered_at(pressed)),
        };
    }
    Press::Page { part, direction: if part == Part::Before { -1.0 } else { 1.0 } }
}

/// `originEnds(document:clip:)`: the clip origin at value 0 and at value 1.
pub fn origin_ends(
    document: &Rect,
    clip: &Rect,
    insets: &EdgeInsets,
    horizontal: bool,
    clip_flipped: bool,
) -> (f64, f64) {
    if horizontal {
        return (document.min_x() - insets.left, document.max_x() - clip.width + insets.right);
    }
    if clip_flipped {
        return (document.min_y() - insets.top, document.max_y() - clip.height + insets.bottom);
    }
    (document.max_y() - clip.height + insets.top, document.min_y() - insets.bottom)
}

/// `scroll(toValue:)`: the clamped value and the clip origin along the axis.
pub fn scroll_to(value: f64, ends: (f64, f64)) -> (f64, f64) {
    let value = clamp(value, 0.0, 1.0);
    (value, ends.0 + value * (ends.1 - ends.0))
}

/// `pageOnce(_:)`: the value change of one page, `None` when there is nothing to scroll. Without a
/// scroll view the page is `knobProportion`.
pub fn page_delta(
    direction: f64,
    ends: Option<(f64, f64)>,
    visible: f64,
    overlap: f64,
    knob_proportion: f64,
) -> Option<f64> {
    let Some((start, end)) = ends else { return Some(direction * knob_proportion) };
    let range = (end - start).abs();
    if range <= 0.0 {
        return None;
    }
    Some(direction * (1f64.max(visible - overlap) / range))
}

/// The page loop's state (`page(toward:from:_:)`).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PageLoop {
    pub part: Part,
    pub pointer: f64,
    /// How long the next turn waits for an event.
    pub wait: f64,
}

impl PageLoop {
    /// The loop after the press's first page.
    pub fn new(part: Part, pressed: f64) -> Self {
        Self { part, pointer: pressed, wait: PAGE_REPEAT_DELAY }
    }
}

/// A turn of the page loop.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum PageEvent {
    /// A drag at `position` (`axisPosition`).
    Drag { position: f64 },
    /// The wait passed with no event; `track` is the scroller's track now.
    Timeout { track: Track },
    /// The release.
    Up,
}

/// One turn: whether it pages, and whether the loop ends.
pub fn page_tick(state: &mut PageLoop, event: PageEvent) -> (bool, bool) {
    match event {
        PageEvent::Up => (false, true),
        PageEvent::Drag { position } => {
            state.pointer = position;
            (false, false)
        }
        PageEvent::Timeout { track } => {
            let pages = track.part(state.pointer) == state.part;
            state.wait = PAGE_REPEAT_PERIOD;
            (pages, false)
        }
    }
}

// MARK: ThinScrollerProximity

/// What reaches `ThinScrollerProximity`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum ProximityEvent {
    /// `mouseEntered`/`mouseMoved`: `point` in the host's coordinates; `inHost` is
    /// `scroller.superview === host`.
    Moved {
        point: Point,
        in_host: bool,
    },
    Exited,
    /// `didLiveScrollNotification` on the host.
    LiveScroll {
        shows_on_scroll: bool,
    },
}

/// What the scroller does.
#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum ProximityEffect {
    /// Nothing.
    None,
    /// `pointerMoved(to: point)` (`None`: the pointer left).
    PointerMoved { point: Option<Point> },
    /// `flash()`.
    Flash,
}

/// `ThinScrollerProximity`'s answer to one event.
pub fn proximity(event: ProximityEvent) -> ProximityEffect {
    match event {
        ProximityEvent::Moved { point, in_host: true } => {
            ProximityEffect::PointerMoved { point: Some(point) }
        }
        ProximityEvent::Moved { .. } => ProximityEffect::None,
        ProximityEvent::Exited => ProximityEffect::PointerMoved { point: None },
        ProximityEvent::LiveScroll { shows_on_scroll: true } => ProximityEffect::Flash,
        ProximityEvent::LiveScroll { .. } => ProximityEffect::None,
    }
}

// MARK: ScrollerStylePin

/// `ScrollerStylePin.key`.
pub const STYLE_PIN_KEY: &str = "AppleShowScrollBars";
/// `ScrollerStylePin.pinnedValue`.
pub const STYLE_PIN_VALUE: &str = "WhenScrolling";

// MARK: Ops

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EdgesRequest {
    visible: Rect,
    document: Rect,
    #[serde(default)]
    flipped: bool,
}

#[derive(Serialize)]
struct EdgesReply {
    top: bool,
    bottom: bool,
    mask: u32,
}

fn edges_reply(mask: u32) -> EdgesReply {
    EdgesReply { top: mask & EDGE_TOP != 0, bottom: mask & EDGE_BOTTOM != 0, mask }
}

/// `window.scrollEdgesHidden` `{visible, document, flipped}` → `{top, bottom, mask}`. Typed:
/// `cmux_design_scroll_edges_hidden`.
pub(super) fn op_edges_hidden(request: &Value) -> OpResult {
    run(request, |r: EdgesRequest| edges_reply(hidden_edges(&r.visible, &r.document, r.flipped)))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClipEdgesRequest {
    clip_bounds: Rect,
    #[serde(default)]
    insets: EdgeInsets,
    document: Rect,
    #[serde(default)]
    flipped: bool,
}

/// `window.scrollEdgesHiddenInClip` `{clipBounds, insets, document, flipped}` → `{top, bottom, mask}`.
pub(super) fn op_edges_hidden_in_clip(request: &Value) -> OpResult {
    run(request, |r: ClipEdgesRequest| {
        edges_reply(hidden_edges_in_clip(&r.clip_bounds, &r.insets, &r.document, r.flipped))
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AlphasRequest {
    #[serde(default)]
    top: bool,
    #[serde(default)]
    bottom: bool,
}

/// `window.scrollEdgeAlphas` `{top, bottom}` → the 18 mask alphas.
pub(super) fn op_alphas(request: &Value) -> OpResult {
    run(request, |r: AlphasRequest| {
        alphas(if r.top { EDGE_TOP } else { 0 } | if r.bottom { EDGE_BOTTOM } else { 0 })
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FractionsRequest {
    height: f64,
    fade: f64,
    fade_bottom: f64,
    max_fraction: f64,
}

/// `window.scrollEdgeFractions` `{height, fade, fadeBottom, maxFraction}` → `{top, bottom}`.
pub(super) fn op_fractions(request: &Value) -> OpResult {
    run(request, |r: FractionsRequest| {
        fade_fractions(r.height, r.fade, r.fade_bottom, r.max_fraction)
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LocationsRequest {
    height: f64,
    fractions: Fractions,
    #[serde(default)]
    top_clip: f64,
    #[serde(default)]
    holds_top: bool,
}

/// `window.scrollEdgeLocations` `{height, fractions, topClip, holdsTop}` → the 18 stops.
pub(super) fn op_locations(request: &Value) -> OpResult {
    run(request, |r: LocationsRequest| locations(r.height, r.fractions, r.top_clip, r.holds_top))
}

#[derive(Deserialize)]
struct EaseRequest {
    t: f64,
}

/// `window.scrollEdgeEase` `{t}` → number.
pub(super) fn op_ease(request: &Value) -> OpResult {
    run(request, |r: EaseRequest| ease(r.t))
}

#[derive(Deserialize)]
struct TopDownRequest {
    #[serde(default)]
    flipped: Vec<bool>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct TopDownReply {
    renders_top_down: bool,
    /// `fadeMask.startPoint.y` (`endPoint.y` is `1 - startY`).
    start_y: f64,
}

/// `window.scrollRendersTopDown` `{flipped: [bool]}` (the layer first) → `{rendersTopDown, startY}`.
pub(super) fn op_renders_top_down(request: &Value) -> OpResult {
    run(request, |r: TopDownRequest| {
        let down = renders_top_down(&r.flipped);
        TopDownReply { renders_top_down: down, start_y: if down { 0.0 } else { 1.0 } }
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EdgeUpdateRequest {
    #[serde(default)]
    mask_installed: bool,
    size: super::placement::Size,
    masked_size: super::placement::Size,
    fractions: Fractions,
    masked_fractions: Fractions,
}

#[derive(Serialize)]
struct EdgeUpdateReply {
    full: bool,
}

/// `window.scrollEdgeUpdate` `{maskInstalled, size, maskedSize, fractions, maskedFractions}` →
/// `{full}`: a scroll's update is the whole fade (`updateFade`) or only the edges.
pub(super) fn op_edge_update(request: &Value) -> OpResult {
    run(request, |r: EdgeUpdateRequest| EdgeUpdateReply {
        full: edge_update_is_full(
            r.mask_installed,
            (r.size.width, r.size.height),
            (r.masked_size.width, r.masked_size.height),
            r.fractions,
            r.masked_fractions,
        ),
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FitRequest {
    document_height: f64,
    visible_height: f64,
    #[serde(default)]
    insets: EdgeInsets,
}

/// `window.scrollFitElasticity` `{documentHeight, visibleHeight, insets}` → `"allowed"` | `"none"`.
pub(super) fn op_fit_elasticity(request: &Value) -> OpResult {
    run(request, |r: FitRequest| fit_elasticity(r.document_height, r.visible_height, &r.insets))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TrackRequest {
    track: Option<Track>,
    slot: Option<Rect>,
    knob: Option<Rect>,
    #[serde(default)]
    horizontal: bool,
    #[serde(default)]
    flipped: bool,
    #[serde(default)]
    bounds_max_y: f64,
    position: Option<f64>,
    knob_start: Option<f64>,
    centered_at: Option<f64>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct TrackReply {
    track: Track,
    travel: f64,
    part: Option<Part>,
    value_at_knob_start: Option<f64>,
    value_centered_at: Option<f64>,
}

/// `window.thinScrollerTrack` `{track | slot+knob+horizontal+flipped+boundsMaxY, position?,
/// knobStart?, centeredAt?}` → `{track, travel, part, valueAtKnobStart, valueCenteredAt}`.
pub(super) fn op_track(request: &Value) -> OpResult {
    run(request, |r: TrackRequest| {
        let track = r.track.unwrap_or_else(|| {
            Track::from_rects(
                &r.slot.unwrap_or_default(),
                &r.knob.unwrap_or_default(),
                r.horizontal,
                r.flipped,
                r.bounds_max_y,
            )
        });
        TrackReply {
            track,
            travel: track.travel(),
            part: r.position.map(|p| track.part(p)),
            value_at_knob_start: r.knob_start.map(|s| track.value_at_knob_start(s)),
            value_centered_at: r.centered_at.map(|p| track.value_centered_at(p)),
        }
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AxisRequest {
    point: Point,
    #[serde(default)]
    horizontal: bool,
    #[serde(default)]
    flipped: bool,
    #[serde(default)]
    bounds_max_y: f64,
}

/// `window.thinScrollerAxisPosition` `{point, horizontal, flipped, boundsMaxY}` → number.
pub(super) fn op_axis_position(request: &Value) -> OpResult {
    run(request, |r: AxisRequest| axis_position(r.point, r.horizontal, r.flipped, r.bounds_max_y))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PressRequest {
    overflows: bool,
    track: Track,
    pressed: f64,
    #[serde(default)]
    jumps_to_clicked_spot: bool,
    #[serde(default)]
    option: bool,
}

/// `window.thinScrollerPress` `{overflows, track, pressed, jumpsToClickedSpot, option}` →
/// `{kind: "waitForRelease" | "drag" (grab, jumpTo) | "page" (part, direction)}`.
pub(super) fn op_press(request: &Value) -> OpResult {
    run(request, |r: PressRequest| {
        press(r.overflows, &r.track, r.pressed, r.jumps_to_clicked_spot, r.option)
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OriginEndsRequest {
    document: Rect,
    clip: Rect,
    #[serde(default)]
    insets: EdgeInsets,
    #[serde(default)]
    horizontal: bool,
    #[serde(default)]
    clip_flipped: bool,
}

#[derive(Serialize)]
struct Ends {
    start: f64,
    end: f64,
}

/// `window.thinScrollerOriginEnds` `{document, clip, insets, horizontal, clipFlipped}` → `{start, end}`.
pub(super) fn op_origin_ends(request: &Value) -> OpResult {
    run(request, |r: OriginEndsRequest| {
        let (start, end) =
            origin_ends(&r.document, &r.clip, &r.insets, r.horizontal, r.clip_flipped);
        Ends { start, end }
    })
}

#[derive(Deserialize)]
struct EndsIn {
    start: f64,
    end: f64,
}

#[derive(Deserialize)]
struct ScrollToRequest {
    value: f64,
    ends: EndsIn,
}

#[derive(Serialize)]
struct ScrollToReply {
    value: f64,
    along: f64,
}

/// `window.thinScrollerScrollTo` `{value, ends: {start, end}}` → `{value, along}`.
pub(super) fn op_scroll_to(request: &Value) -> OpResult {
    run(request, |r: ScrollToRequest| {
        let (value, along) = scroll_to(r.value, (r.ends.start, r.ends.end));
        ScrollToReply { value, along }
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PageDeltaRequest {
    direction: f64,
    ends: Option<EndsIn>,
    #[serde(default)]
    visible: f64,
    #[serde(default)]
    overlap: f64,
    #[serde(default)]
    knob_proportion: f64,
}

/// `window.thinScrollerPageDelta` `{direction, ends?, visible, overlap, knobProportion}` → number or null.
pub(super) fn op_page_delta(request: &Value) -> OpResult {
    run(request, |r: PageDeltaRequest| {
        page_delta(
            r.direction,
            r.ends.map(|e| (e.start, e.end)),
            r.visible,
            r.overlap,
            r.knob_proportion,
        )
    })
}

#[derive(Deserialize)]
struct PageTickRequest {
    state: PageLoop,
    event: PageEvent,
}

#[derive(Serialize)]
struct PageTickReply {
    state: PageLoop,
    pages: bool,
    ends: bool,
}

/// `window.thinScrollerPageTick` `{state: {part, pointer, wait}, event}` → `{state, pages, ends}`.
/// A press that pages starts at `{part, pointer: pressed, wait: 0.5}` after its first page.
pub(super) fn op_page_tick(request: &Value) -> OpResult {
    run(request, |r: PageTickRequest| {
        let mut state = r.state;
        let (pages, ends) = page_tick(&mut state, r.event);
        PageTickReply { state, pages, ends }
    })
}

/// `window.thinScrollerProximity` `ProximityEvent` → `ProximityEffect`.
pub(super) fn op_proximity(request: &Value) -> OpResult {
    run(request, proximity)
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct StylePinReply {
    key: &'static str,
    pinned_value: &'static str,
}

/// `window.scrollerStylePin` `{}` → `{key, pinnedValue}`.
pub(super) fn op_style_pin(request: &Value) -> OpResult {
    run(request, |_: serde::de::IgnoredAny| StylePinReply {
        key: STYLE_PIN_KEY,
        pinned_value: STYLE_PIN_VALUE,
    })
}
