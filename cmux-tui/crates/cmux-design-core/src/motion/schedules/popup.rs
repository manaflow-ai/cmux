//! Motion+Popup.swift: the point a popup closes toward, its open, close and reset as effects on
//! the window and its card layer, and `PopupFade`, one popup's open and close, as a state
//! machine (events in, effects out).

use super::super::policy::MotionPolicy;
use super::super::scene::{FADE_CURVE, IDENTITY, Transform};
use super::super::tokens::{MotionFade, MotionSpring};
use super::Anim;
use super::scale::{LayerGeometry, Point, popup_close_scale, scale_about};
use crate::ops::{OpError, OpResult, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// A `CGRect`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    fn min_x(self) -> f64 {
        self.x.min(self.x + self.width)
    }
    fn max_x(self) -> f64 {
        self.x.max(self.x + self.width)
    }
    fn min_y(self) -> f64 {
        self.y.min(self.y + self.height)
    }
    fn max_y(self) -> f64 {
        self.y.max(self.y + self.height)
    }
    fn mid_x(self) -> f64 {
        self.x + self.width / 2.
    }
    fn mid_y(self) -> f64 {
        self.y + self.height / 2.
    }
}

/// `popupPivot(toward:)` (Motion+Popup.swift:20-26): the middle of the content edge nearest
/// `anchor` (screen coordinates), at the anchor's horizontal center when that falls inside the
/// popup. `bounds` is the content view's (nil: the frame's size at the origin).
pub fn popup_pivot(frame: Rect, bounds: Option<Rect>, anchor: Rect) -> Point {
    let bounds = bounds.unwrap_or(Rect { x: 0., y: 0., width: frame.width, height: frame.height });
    let x = (anchor.mid_x() - frame.min_x()).max(bounds.min_x()).min(bounds.max_x());
    // Window content is y-up: an anchor above the popup pivots on its top edge.
    let y = if anchor.mid_y() >= frame.mid_y() { bounds.max_y() } else { bounds.min_y() };
    Point { x, y }
}

/// One change the popup's open, close or reset makes.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum PopupEffect {
    /// `contentView.wantsLayer = true`.
    WantsLayer,
    /// `layer.removeAnimation(forKey:)`.
    RemoveAnimation { key: &'static str },
    /// The card layer's model values, with actions disabled (`setPopupLayer`); an unset value
    /// stays as it is.
    SetLayer { opacity: Option<f64>, sublayer_transform: Option<Transform> },
    /// `window.alphaValue`.
    SetAlpha { value: f64 },
    /// `Motion.setModel`: the layer's model value for `key`.
    SetModel { key: &'static str, value: Value },
    /// The animation added under `key`.
    AddAnimation { key: &'static str, animation: Box<Anim> },
    /// Run the completion: now, or when the transaction the animations were added in ends.
    Complete { at_transaction_end: bool },
}

/// What the popup's window and card layer are.
#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PopupLayer {
    /// The window has a content view.
    pub has_content: bool,
    /// The content view has a layer (open makes one).
    pub has_layer: bool,
    /// `Motion.canAnimate(in: content)`: the window is in sight on an awake display.
    pub can_animate: bool,
    /// The card layer's bounds size and anchor point.
    pub layer: LayerGeometry,
    /// The presentation opacity a close starts from (nil: none, the animation is removed).
    pub opacity: Option<f64>,
    /// The presentation `sublayerTransform` a close starts from.
    pub sublayer_transform: Option<Transform>,
}

impl Default for PopupLayer {
    fn default() -> Self {
        Self {
            has_content: true,
            has_layer: true,
            can_animate: true,
            layer: LayerGeometry::default(),
            opacity: Some(1.),
            sublayer_transform: Some(IDENTITY),
        }
    }
}

/// `showPopupAtOnce()` (`openPopup(pivot:)`, Motion+Popup.swift:30-47): the card at its size
/// and full opacity in this frame, ending any open or close on screen.
pub fn open_popup(window: &PopupLayer) -> Vec<PopupEffect> {
    let mut effects = Vec::new();
    if window.has_content {
        effects.push(PopupEffect::WantsLayer);
        effects.extend(show_at_once());
    }
    effects.push(PopupEffect::SetAlpha { value: 1. });
    effects
}

fn show_at_once() -> [PopupEffect; 3] {
    [
        PopupEffect::RemoveAnimation { key: "opacity" },
        PopupEffect::RemoveAnimation { key: "sublayerTransform" },
        PopupEffect::SetLayer { opacity: Some(1.), sublayer_transform: Some(IDENTITY) },
    ]
}

/// `MotionGate.set(_:_:to:duration:from:)` (Motion+AppKit.swift:368-385): the model value,
/// then a basic animation on the fade curve from the presentation value, or none.
fn set_timed(
    effects: &mut Vec<PopupEffect>,
    key: &'static str,
    start: Option<Value>,
    value: Value,
    duration: f64,
) {
    effects.push(PopupEffect::SetModel { key, value: value.clone() });
    let Some(start) = start.filter(|_| duration > 0.) else {
        effects.push(PopupEffect::RemoveAnimation { key });
        return;
    };
    let mut animation = Anim::new("basic", Some(key));
    animation.duration = duration;
    animation.timing = Some(FADE_CURVE);
    animation.from = Some(start);
    animation.to = Some(value);
    effects.push(PopupEffect::AddAnimation { key, animation: Box::new(animation) });
}

/// `closePopup(pivot:completion:)` (Motion+Popup.swift:51-76): the card fades out while it
/// shrinks toward `pivot` on `popoverClose` (only `fadeOut`'s fade while the window is in a
/// live resize or movement is off), then the completion runs. `policy` is the overlays gate's
/// in this window (its `liveResize` read from the window).
pub fn close_popup(
    policy: &MotionPolicy,
    window: &PopupLayer,
    pivot: Point,
    close_scale: f64,
) -> Vec<PopupEffect> {
    if !(window.has_content && window.has_layer && window.can_animate) {
        return vec![
            PopupEffect::SetAlpha { value: 0. },
            PopupEffect::Complete { at_transaction_end: false },
        ];
    }
    let shrinks = policy.animates_movement();
    let duration = if shrinks {
        policy.spring_duration(MotionSpring::PopoverClose)
    } else {
        policy.fade_duration(MotionFade::FadeOut)
    };
    if duration <= 0. {
        return vec![
            PopupEffect::RemoveAnimation { key: "opacity" },
            PopupEffect::RemoveAnimation { key: "sublayerTransform" },
            PopupEffect::SetLayer { opacity: Some(0.), sublayer_transform: None },
            PopupEffect::Complete { at_transaction_end: false },
        ];
    }
    let mut effects = Vec::new();
    set_timed(&mut effects, "opacity", window.opacity.map(|o| json!(o)), json!(0.), duration);
    if shrinks {
        let to = json!(scale_about(close_scale, pivot, window.layer));
        let start = window.sublayer_transform.map(|t| json!(t));
        set_timed(&mut effects, "sublayerTransform", start, to, duration);
    } else {
        effects.push(PopupEffect::RemoveAnimation { key: "sublayerTransform" });
    }
    effects.push(PopupEffect::Complete { at_transaction_end: true });
    effects
}

/// `resetPopupScale()` (Motion+Popup.swift:79-84): clears a finished close.
pub fn reset_popup_scale(window: &PopupLayer) -> Vec<PopupEffect> {
    if !(window.has_content && window.has_layer) {
        return Vec::new();
    }
    let [a, b, c] = show_at_once();
    vec![b, a, c]
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PopupRequest {
    action: String,
    #[serde(default)]
    policy: MotionPolicy,
    #[serde(default)]
    window: PopupLayer,
    #[serde(default)]
    pivot: Point,
    close_scale: Option<f64>,
}

/// `motion.popup`: `{action: open|close|reset, policy, window, pivot, closeScale?}` to
/// `{effects}`.
pub fn popup_op(request: &Value) -> OpResult {
    let r: PopupRequest = parse(request)?;
    let effects = match r.action.as_str() {
        "open" => open_popup(&r.window),
        "close" => close_popup(
            &r.policy,
            &r.window,
            r.pivot,
            r.close_scale.unwrap_or_else(popup_close_scale),
        ),
        "reset" => reset_popup_scale(&r.window),
        other => return Err(OpError::Invalid(format!("unknown popup action {other:?}"))),
    };
    reply(&json!({"effects": effects}))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PivotRequest {
    frame: Rect,
    bounds: Option<Rect>,
    anchor: Rect,
}

/// `motion.popupPivot`: `{frame, bounds?, anchor}` to `{x, y}`.
pub fn pivot_op(request: &Value) -> OpResult {
    let r: PivotRequest = parse(request)?;
    reply(&popup_pivot(r.frame, r.bounds, r.anchor))
}

/// `PopupFade`'s state (Motion+Popup.swift:100-104).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PopupFade {
    /// A close is fading the popup out; it counts as closed.
    pub is_closing: bool,
    pub generation: i64,
}

/// Where the popup is and the control it opens from or closes toward.
#[derive(Clone, Copy, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Placement {
    pub frame: Rect,
    pub bounds: Option<Rect>,
    pub anchor: Rect,
}

impl Placement {
    fn pivot(self) -> Point {
        popup_pivot(self.frame, self.bounds, self.anchor)
    }
}

/// What `PopupFade` hears.
#[derive(Clone, Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum FadeEvent {
    /// `open(_:over:toward:)`: `visible` is `window.isVisible`, `same_parent` is
    /// `window.parent === parent`, `has_parent` is `window.parent != nil`.
    Open {
        visible: bool,
        same_parent: bool,
        #[serde(default)]
        has_parent: bool,
        #[serde(flatten)]
        placement: Placement,
    },
    /// `close(_:toward:)`: `is_key` is `window.isKeyWindow`, `parent_visible` is a parent that
    /// is visible.
    Close {
        visible: bool,
        #[serde(default)]
        is_key: bool,
        #[serde(default)]
        parent_visible: bool,
        #[serde(flatten)]
        placement: Placement,
    },
    /// The completion of the close `closing` ran.
    CloseEnded { closing: i64 },
}

/// What `PopupFade` does to the window.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum FadeEffect {
    SetIgnoresMouse {
        value: bool,
    },
    SetAlpha {
        value: f64,
    },
    /// `window.parent?.removeChildWindow(window)`.
    RemoveFromParent,
    /// `parent.addChildWindow(window, ordered: .above)`.
    AddToParent,
    OrderFront,
    /// `openPopup(pivot:)` (see `motion.popup` `open`).
    OpenPopup {
        pivot: Point,
    },
    /// `makeFirstResponder(nil)`.
    ClearFirstResponder,
    /// `parent.makeKey()`.
    MakeParentKey,
    /// `closePopup(pivot:)` (see `motion.popup` `close`); its completion is the event
    /// `closeEnded` with this `closing`.
    ClosePopup {
        pivot: Point,
        closing: i64,
    },
    OrderOut,
    /// `resetPopupScale()`.
    ResetPopupScale,
}

impl PopupFade {
    /// Runs one event (Motion+Popup.swift:109-145).
    pub fn apply(&mut self, event: FadeEvent, effects: &mut Vec<FadeEffect>) {
        match event {
            FadeEvent::Open { visible, same_parent, has_parent, placement } => {
                self.generation += 1;
                let opening = !visible || self.is_closing;
                self.is_closing = false;
                effects.push(FadeEffect::SetIgnoresMouse { value: false });
                if !visible {
                    effects.push(FadeEffect::SetAlpha { value: 0. });
                }
                if !same_parent {
                    if has_parent {
                        effects.push(FadeEffect::RemoveFromParent);
                    }
                    effects.push(FadeEffect::AddToParent);
                }
                effects.push(FadeEffect::OrderFront);
                if opening {
                    effects.push(FadeEffect::OpenPopup { pivot: placement.pivot() });
                }
            }
            FadeEvent::Close { visible, is_key, parent_visible, placement } => {
                if !visible || self.is_closing {
                    return;
                }
                effects.push(FadeEffect::SetIgnoresMouse { value: true });
                effects.push(FadeEffect::ClearFirstResponder);
                if is_key && parent_visible {
                    effects.push(FadeEffect::MakeParentKey);
                }
                self.generation += 1;
                self.is_closing = true;
                effects.push(FadeEffect::ClosePopup {
                    pivot: placement.pivot(),
                    closing: self.generation,
                });
            }
            FadeEvent::CloseEnded { closing } => {
                if self.generation != closing {
                    return;
                }
                self.is_closing = false;
                effects.extend([
                    FadeEffect::RemoveFromParent,
                    FadeEffect::OrderOut,
                    FadeEffect::ResetPopupScale,
                ]);
            }
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FadeRequest {
    #[serde(default)]
    state: PopupFade,
    #[serde(default)]
    events: Vec<FadeEvent>,
}

/// `motion.popupFade`: `{state?, events}` to `{state, effects}`.
pub fn fade_op(request: &Value) -> OpResult {
    let mut r: FadeRequest = parse(request)?;
    let mut effects = Vec::new();
    for event in r.events {
        r.state.apply(event, &mut effects);
    }
    reply(&json!({"state": r.state, "effects": effects}))
}
