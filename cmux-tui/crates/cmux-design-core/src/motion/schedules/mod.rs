//! The small motion schedules and descriptors of CmuxNextDesign/Motion: the popup close plan and
//! `PopupFade` (Motion+Popup.swift), the live resize tracker (Motion+LiveResize.swift), the
//! attention ring (Motion+Attention.swift), the wiggle and the nudge (Motion+Wiggle.swift,
//! Motion+Nudge.swift), the scale about a pivot (Motion+Scale.swift), sampled keyframes
//! (Motion+Sampled.swift) and `MotionMove` (MotionMove.swift). Each takes facts the app reads
//! from AppKit (visibility, a window's parent chain, a layer's bounds) and returns the
//! animation or the effects it applies.
//!
//! Ops: `motion.NAME` for the names in [`call`].

pub mod attention;
pub mod live_resize;
pub mod loops;
pub mod motion_move;
pub mod popup;
pub mod sampled;
pub mod scale;

use super::scene::Timing;
use crate::ops::{OpError, OpResult};
use serde::Serialize;
use serde_json::Value;

/// One Core Animation, described: `scene::Animation`'s fields plus the key times, time
/// offset, begin time and repeat duration these schedules set. Empty and unset fields are left
/// out of the JSON.
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Anim {
    /// `basic`, `spring`, `keyframe` or `group`.
    pub kind: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub key_path: Option<String>,
    pub duration: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub from: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub to: Option<Value>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub values: Vec<Value>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub key_times: Vec<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timing: Option<Timing>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub timings: Vec<Timing>,
    pub additive: bool,
    pub autoreverses: bool,
    pub repeat_forever: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub repeat_duration: Option<f64>,
    /// False keeps the end state (`isRemovedOnCompletion = false`).
    pub removed_on_completion: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time_offset: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub begin_time: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mass: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stiffness: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub damping: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub calculation_mode: Option<&'static str>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub animations: Vec<Anim>,
}

impl Anim {
    /// A new `CABasicAnimation`, `CAKeyframeAnimation`, `CASpringAnimation` or
    /// `CAAnimationGroup` (removed on completion, as Core Animation's default).
    pub fn new(kind: &'static str, key_path: Option<&str>) -> Self {
        Self {
            kind,
            key_path: key_path.map(Into::into),
            removed_on_completion: true,
            ..Self::default()
        }
    }
}

/// A Swift `Float` as JSON: the shortest decimal that reads back as the same `Float`
/// (`0.85`, not `0.8500000238418579`).
pub fn float(value: f32) -> f64 {
    value.to_string().parse().unwrap_or(f64::from(value))
}

/// Runs the schedule op `name`.
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "popup" => popup::popup_op(request),
        "popupPivot" => popup::pivot_op(request),
        "popupFade" => popup::fade_op(request),
        "liveResize" => live_resize::op(request),
        "attention" => attention::attention_op(request),
        "attentionDismiss" => attention::dismiss_op(request),
        "attentionGlowHold" => attention::glow_hold_op(request),
        "wiggle" => loops::wiggle_op(request),
        "nudge" => loops::nudge_op(request),
        "scale" => scale::op(request),
        "sampled" => sampled::op(request),
        "move" => motion_move::op(request),
        _ => Err(OpError::Unknown),
    }
}
