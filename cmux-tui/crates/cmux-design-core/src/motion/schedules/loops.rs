//! Motion+Wiggle.swift and Motion+Nudge.swift: edit mode's wiggle and a pointing glyph's bob,
//! loops that stop when loops are off.

use super::super::policy::MotionPolicy;
use super::super::scene::{Timing, Transform, concat, rotation_z, translation};
use super::super::tokens::MotionLoop;
use super::Anim;
use super::scale::Point;
use crate::ops::{OpResult, parse, reply};
use serde::Deserialize;
use serde_json::{Value, json};

/// `wiggleAnimation(center:angle:phase:)`'s default `angle` (Motion+Wiggle.swift:7).
pub const WIGGLE_ANGLE: f64 = 0.022;

/// A turn of `angle` about `center` (Motion+Wiggle.swift:9-13): `CATransform3DRotate(t, a, 0, 0, 1)`
/// is the rotation then `t`, `CATransform3DTranslate(t, x, y, 0)` that translation then `t`.
fn turn(center: Point, angle: f64) -> Transform {
    let t = translation(center.x, center.y, 0.);
    let t = concat(&rotation_z(angle), &t);
    concat(&translation(-center.x, -center.y, 0.), &t)
}

/// `wiggleAnimation(center:angle:phase:)` (Motion+Wiggle.swift:7-22): a turn of `angle`
/// either way about `center`, one back-and-forth per `wiggle` period, `phase` (0...1) into it.
pub fn wiggle(policy: &MotionPolicy, center: Point, angle: f64, phase: f64) -> Option<Anim> {
    let period = policy.period(MotionLoop::Wiggle)?;
    let mut wiggle = Anim::new("keyframe", Some("transform"));
    wiggle.values = [-angle, angle, -angle].iter().map(|&a| json!(turn(center, a))).collect();
    wiggle.timings = vec![Timing::EaseInEaseOut, Timing::EaseInEaseOut];
    wiggle.duration = period;
    wiggle.time_offset = Some(period * phase.max(0.).min(1.));
    wiggle.repeat_forever = true;
    wiggle.removed_on_completion = false;
    Some(wiggle)
}

/// `nudgeAnimation(travel:)` (Motion+Nudge.swift:7-18): `travel` points of vertical bob
/// centered on the rest place, one bob per `nudge` period.
pub fn nudge(policy: &MotionPolicy, travel: f64) -> Option<Anim> {
    let period = policy.period(MotionLoop::Nudge)?;
    if travel <= 0. {
        return None;
    }
    let mut nudge = Anim::new("basic", Some("transform.translation.y"));
    nudge.from = Some(json!(-travel / 2.));
    nudge.to = Some(json!(travel / 2.));
    nudge.duration = period / 2.;
    nudge.autoreverses = true;
    nudge.repeat_forever = true;
    nudge.timing = Some(Timing::EaseInEaseOut);
    nudge.removed_on_completion = false;
    Some(nudge)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct WiggleRequest {
    #[serde(default)]
    policy: MotionPolicy,
    #[serde(default)]
    center: Point,
    angle: Option<f64>,
    #[serde(default)]
    phase: f64,
}

/// `motion.wiggle`: `{policy, center, angle?, phase?}` to `{animation}`.
pub fn wiggle_op(request: &Value) -> OpResult {
    let r: WiggleRequest = parse(request)?;
    reply(
        &json!({"animation": wiggle(&r.policy, r.center, r.angle.unwrap_or(WIGGLE_ANGLE), r.phase)}),
    )
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct NudgeRequest {
    #[serde(default)]
    policy: MotionPolicy,
    travel: f64,
}

/// `motion.nudge`: `{policy, travel}` to `{animation}`.
pub fn nudge_op(request: &Value) -> OpResult {
    let r: NudgeRequest = parse(request)?;
    reply(&json!({"animation": nudge(&r.policy, r.travel)}))
}
