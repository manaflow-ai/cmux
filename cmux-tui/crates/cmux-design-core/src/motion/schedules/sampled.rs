//! Motion+Sampled.swift: keyframes whose curve is already in their values (the color
//! transition), stepped linearly at even times.

use super::super::color_transition::DEFAULT_DURATION;
use super::super::scene::Timing;
use super::Anim;
use crate::ops::{OpResult, parse, reply};
use serde::Deserialize;
use serde_json::{Value, json};

/// `Motion.sampledKeyframes(_:values:duration:)` (Motion+Sampled.swift:17-26).
pub fn sampled_keyframes(key_path: &str, values: Vec<Value>, duration: f64) -> Anim {
    let mut animation = Anim::new("keyframe", Some(key_path));
    let last = values.len().saturating_sub(1).max(1) as f64;
    animation.key_times = (0..values.len()).map(|i| i as f64 / last).collect();
    animation.values = values;
    animation.calculation_mode = Some("linear");
    animation.timing = Some(Timing::Linear);
    animation.duration = duration;
    animation
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SampledRequest {
    key_path: String,
    #[serde(default)]
    values: Vec<Value>,
    duration: Option<f64>,
}

/// `motion.sampled`: `{keyPath, values, duration?}` to `{animation,
/// colorTransitionDefaultDuration}`; no duration takes `colorTransitionDefaultDuration`
/// (Motion+Sampled.swift:9).
pub fn op(request: &Value) -> OpResult {
    let r: SampledRequest = parse(request)?;
    let duration = r.duration.unwrap_or(DEFAULT_DURATION);
    reply(&json!({
        "animation": sampled_keyframes(&r.key_path, r.values, duration),
        "colorTransitionDefaultDuration": DEFAULT_DURATION,
    }))
}
