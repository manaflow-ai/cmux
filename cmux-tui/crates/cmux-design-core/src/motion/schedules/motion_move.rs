//! MotionMove.swift: one change of layer model values the render server shows as motion, an
//! additive animation from the old value minus the new to zero, on a tween or a spring.

use super::super::policy::MotionPolicy;
use super::super::scene::Timing;
use super::super::spring::settling_time;
use super::super::tokens::{MotionSpring, MotionTween};
use super::Anim;
use crate::ops::{OpResult, parse, reply};
use cmux_motion::TweenCurve;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// `MotionMove.Curve`.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Curve {
    Tween(MotionTween),
    Spring(MotionSpring),
}

/// `MotionMove`.
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MotionMove {
    pub curve: Curve,
    /// Seconds from the start to rest.
    pub duration: f64,
}

/// `MotionTween.timingFunction` (MotionMove.swift:62-70), by the tween's cmux-motion curve.
pub fn timing_function(token: MotionTween) -> Timing {
    match token.motion().base().curve {
        // EaseOutQuad: this Bezier's x is t and its y is 2t-t^2 exactly.
        TweenCurve::EaseOutQuad => Timing::ControlPoints([1. / 3., 2. / 3., 2. / 3., 1.]),
        TweenCurve::EaseOut => Timing::EaseOut,
        TweenCurve::EaseInOut => Timing::EaseInEaseOut,
        _ => Timing::Linear,
    }
}

impl MotionMove {
    /// `tween(_:in:window:)` (MotionMove.swift:30-33): `policy` is the gate's in the window
    /// (its `liveResize` read from it); nil when the change applies at once.
    pub fn tween(token: MotionTween, policy: &MotionPolicy) -> Option<Self> {
        let duration = policy.tween_duration(token);
        (duration > 0.).then_some(Self { curve: Curve::Tween(token), duration })
    }

    /// `spring(_:in:window:)` (MotionMove.swift:36-39).
    pub fn spring(token: MotionSpring, policy: &MotionPolicy) -> Option<Self> {
        if !policy.animates_movement() {
            return None;
        }
        Some(Self {
            curve: Curve::Spring(token),
            duration: settling_time(policy.spring(token), 0.002),
        })
    }

    /// `additive(_:from:to:)` (MotionMove.swift:43-57); a spring's parameters are `policy`'s
    /// (`springAnimation`, Motion+AppKit.swift:309-319).
    pub fn additive(
        &self,
        policy: &MotionPolicy,
        key_path: &str,
        offset: Value,
        zero: Value,
    ) -> Anim {
        let mut animation = match self.curve {
            Curve::Tween(token) => {
                let mut a = Anim::new("basic", Some(key_path));
                a.duration = self.duration;
                a.timing = Some(timing_function(token));
                a
            }
            Curve::Spring(token) => {
                let spring = policy.spring(token);
                let mut a = Anim::new("spring", Some(key_path));
                a.mass = Some(1.);
                a.stiffness = Some(spring.stiffness());
                a.damping = Some(spring.damping());
                a.duration = settling_time(spring, 0.002);
                a
            }
        };
        animation.from = Some(offset);
        animation.to = Some(zero);
        animation.additive = true;
        animation
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MoveRequest {
    #[serde(default)]
    policy: MotionPolicy,
    curve: Curve,
    key_path: Option<String>,
    #[serde(default)]
    from: Value,
    #[serde(default)]
    to: Value,
}

/// `motion.move`: `{policy, curve: {tween: T} | {spring: S}, keyPath?, from?, to?}` to
/// `{move: {curve, duration} | null, animation?}` (the additive animation when `keyPath` is
/// given and the move animates).
pub fn op(request: &Value) -> OpResult {
    let r: MoveRequest = parse(request)?;
    let motion = match r.curve {
        Curve::Tween(token) => MotionMove::tween(token, &r.policy),
        Curve::Spring(token) => MotionMove::spring(token, &r.policy),
    };
    let animation = match (&motion, &r.key_path) {
        (Some(m), Some(key)) => Some(m.additive(&r.policy, key, r.from, r.to)),
        _ => None,
    };
    reply(&json!({"move": motion, "animation": animation}))
}
