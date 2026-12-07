//! Motion+Attention.swift: the pane attention ring's resting opacity, its arrival (steady swell,
//! blink, pulse), its dismiss flash and its glow hold. Opacities are Swift `Float`s, worked in
//! `f32` as Swift does.

use super::super::policy::MotionPolicy;
use super::super::scene::Timing;
use super::super::tokens::{MotionFade, MotionLoop, scale};
use super::{Anim, float};
use crate::ops::{OpResult, parse, reply};
use crate::tokens::layout::attention::{
    AttentionSettings, AttentionStyle, BLINK_RANGE, DURATION_RANGE, FocusRingStyle,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// `AttentionHighlightLook` (AttentionHighlightLook.swift): how strong the ring draws.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AttentionHighlightLook {
    /// The default: the steady ring rests clearly visible, a blink or pulse rests faint.
    #[default]
    Subtle,
    /// The ring flashes and rests at full strength.
    Strong,
    /// The ring flashes, then hides.
    Flash,
}

impl AttentionHighlightLook {
    /// `restingOpacity` (AttentionHighlightLook.swift:31-37).
    pub fn resting_opacity(self) -> f32 {
        match self {
            Self::Subtle => 0.4,
            Self::Strong => 1.,
            Self::Flash => 0.,
        }
    }

    /// `steadyOpacity` (AttentionHighlightLook.swift:41-47).
    pub fn steady_opacity(self) -> f32 {
        match self {
            Self::Subtle => 0.75,
            Self::Strong => 1.,
            Self::Flash => 0.,
        }
    }

    /// `peakOpacity` (AttentionHighlightLook.swift:50-55).
    pub fn peak_opacity(self) -> f32 {
        match self {
            Self::Subtle | Self::Flash => 0.85,
            Self::Strong => 1.,
        }
    }
}

/// `Motion.steadyPulseRise` (Motion+Attention.swift:33).
pub const STEADY_PULSE_RISE: f32 = 0.2;
/// `Motion.steadyPulseDuration` (Motion+Attention.swift:34): `MotionScale.large`.
pub const STEADY_PULSE_DURATION: f64 = scale::LARGE;

/// The facts the ring reads besides its settings: the indicators gate's policy and whether the
/// status indicators are static (`DesignSettings.statusIndicator.animation == .static`).
#[derive(Clone, Debug)]
pub struct Ring<'a> {
    pub policy: &'a MotionPolicy,
    pub static_indicator: bool,
    pub look: AttentionHighlightLook,
}

impl Ring<'_> {
    /// `Motion.attentionStyle(_:)` (Motion+Attention.swift:22-28): static indicators and Reduce
    /// Motion turn a blink or pulse into the steady ring.
    pub fn style(&self, settings: &AttentionSettings) -> AttentionStyle {
        if settings.style != AttentionStyle::None
            && (self.static_indicator || !self.policy.animates_loops())
        {
            AttentionStyle::Steady
        } else {
            settings.style
        }
    }

    /// `Motion.attentionRestingOpacity(_:look:)` (Motion+Attention.swift:12-17).
    pub fn resting_opacity(&self, settings: &AttentionSettings) -> f32 {
        let style = self.style(settings);
        if style == AttentionStyle::None
            || settings.ring_style == FocusRingStyle::None
            || !settings.persists
        {
            return 0.;
        }
        if style == AttentionStyle::Steady {
            self.look.steady_opacity()
        } else {
            self.look.resting_opacity()
        }
    }

    /// `attentionAnimation(_:look:)` (Motion+Attention.swift:40-103): the ring turning on.
    pub fn animation(&self, settings: &AttentionSettings) -> Option<Anim> {
        let policy = self.policy;
        if !policy.animates_fades() || !settings.draws_ring() {
            return None;
        }
        let mut settings = settings.clone();
        settings.style = self.style(&settings);
        let rest = self.resting_opacity(&settings);
        let peak = self.look.peak_opacity();
        let fade_in = policy.fade_duration(MotionFade::FadeIn);
        let keyframes = |values: &[f32], duration: f64| {
            let mut a = Anim::new("keyframe", Some("opacity"));
            a.values = values.iter().map(|&v| json!(float(v))).collect();
            a.duration = duration;
            a
        };
        if !policy.animates_loops() {
            // Reduce Motion: the ring shows at once at its rest; a ring that rests invisible
            // fades out once.
            return (rest <= 0.).then(|| keyframes(&[peak, 0.], fade_in));
        }
        match settings.style {
            AttentionStyle::None => None,
            AttentionStyle::Steady => {
                if rest <= 0. {
                    return Some(keyframes(&[0., peak, 0.], fade_in));
                }
                let mut swell = keyframes(
                    &[0., 1f32.min(rest + STEADY_PULSE_RISE), rest],
                    policy.scaled(STEADY_PULSE_DURATION),
                );
                swell.key_times = vec![0., 0.4, 1.];
                swell.timings = vec![Timing::EaseOut, Timing::EaseInEaseOut];
                Some(swell)
            }
            AttentionStyle::Blink => {
                let count = settings.blink_count.clamp(BLINK_RANGE.0, BLINK_RANGE.1);
                let mut values = Vec::new();
                for _ in 0..count {
                    values.extend([peak, 0.]);
                }
                values.push(rest);
                let duration =
                    MotionLoop::Flash.period() / 2. * count as f64 * policy.speed.time_scale();
                Some(keyframes(&values, duration))
            }
            AttentionStyle::Pulse => {
                let mut pulse = Anim::new("basic", Some("opacity"));
                pulse.from = Some(json!(float(peak)));
                pulse.to = Some(json!(float(peak * 0.3)));
                pulse.duration = MotionLoop::Pulse.period() / 2.;
                pulse.autoreverses = true;
                let repeat = settings.duration.max(DURATION_RANGE.0).min(DURATION_RANGE.1);
                pulse.repeat_duration = Some(repeat);
                pulse.timing = Some(Timing::EaseInEaseOut);
                if rest == peak {
                    return Some(pulse);
                }
                // The pulse ends at its peak: settle to the rest instead of jumping to it.
                let mut settle = Anim::new("basic", Some("opacity"));
                settle.from = Some(json!(float(peak)));
                settle.to = Some(json!(float(rest)));
                settle.begin_time = Some(repeat);
                settle.duration = fade_in;
                let mut group = Anim::new("group", None);
                group.duration = repeat + settle.duration;
                group.animations = vec![pulse, settle];
                Some(group)
            }
        }
    }

    /// `attentionDismissAnimation(_:look:)` (Motion+Attention.swift:115-133): the flash a ring
    /// plays as it goes because the person went into its pane, classic's double blink.
    pub fn dismiss(&self, settings: &AttentionSettings) -> Option<Anim> {
        let policy = self.policy;
        if !policy.animates_fades() || !policy.animates_loops() || !settings.draws_ring() {
            return None;
        }
        let mut flash = Anim::new("keyframe", Some("opacity"));
        if self.static_indicator {
            flash.values = vec![json!(float(self.resting_opacity(settings))), json!(0.)];
            flash.duration = policy.fade_duration(MotionFade::FadeIn);
            return Some(flash);
        }
        let count = settings.blink_count.clamp(BLINK_RANGE.0, BLINK_RANGE.1);
        let mut values = vec![0f32];
        for _ in 0..count {
            values.extend([1., 0.]);
        }
        let last = (values.len() - 1) as f64;
        flash.key_times = (0..values.len()).map(|i| i as f64 / last).collect();
        flash.values = values.iter().map(|&v| json!(float(v))).collect();
        flash.timings = (0..count).flat_map(|_| [Timing::EaseOut, Timing::EaseIn]).collect();
        flash.duration = MotionLoop::Flash
            .minimum_period()
            .max(MotionLoop::Flash.period() * policy.speed.time_scale())
            / 2.
            * count as f64;
        Some(flash)
    }
}

/// `attentionGlowHold(opacity:radius:duration:)` (Motion+Attention.swift:138-151): the ring's
/// stronger glow held for the length of its dismiss flash.
pub fn glow_hold(policy: &MotionPolicy, opacity: f32, radius: f64, duration: f64) -> Option<Anim> {
    if !policy.animates_fades() || duration <= 0. {
        return None;
    }
    let hold = |key: &str, value: f64| {
        let mut a = Anim::new("basic", Some(key));
        a.from = Some(json!(value));
        a.to = Some(json!(value));
        a.duration = duration;
        a
    };
    let mut group = Anim::new("group", None);
    // `Double(opacity)`: the Float widened, as Swift does.
    group.animations =
        vec![hold("shadowOpacity", f64::from(opacity)), hold("shadowRadius", radius)];
    group.duration = duration;
    Some(group)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AttentionRequest {
    #[serde(default)]
    policy: MotionPolicy,
    #[serde(default)]
    settings: AttentionSettings,
    #[serde(default)]
    look: AttentionHighlightLook,
    #[serde(default)]
    static_indicator: bool,
}

impl AttentionRequest {
    fn ring(&self) -> Ring<'_> {
        Ring { policy: &self.policy, static_indicator: self.static_indicator, look: self.look }
    }
}

/// `motion.attention`: `{policy, settings, look?, staticIndicator?}` to
/// `{animation, restingOpacity, style}`.
pub fn attention_op(request: &Value) -> OpResult {
    let r: AttentionRequest = parse(request)?;
    let ring = r.ring();
    reply(&json!({
        "animation": ring.animation(&r.settings),
        "restingOpacity": float(ring.resting_opacity(&r.settings)),
        "style": ring.style(&r.settings),
    }))
}

/// `motion.attentionDismiss`: `{policy, settings, look?, staticIndicator?}` to `{animation}`.
pub fn dismiss_op(request: &Value) -> OpResult {
    let r: AttentionRequest = parse(request)?;
    reply(&json!({"animation": r.ring().dismiss(&r.settings)}))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GlowHoldRequest {
    #[serde(default)]
    policy: MotionPolicy,
    opacity: f32,
    radius: f64,
    duration: f64,
}

/// `motion.attentionGlowHold`: `{policy, opacity, radius, duration}` to `{animation}`.
pub fn glow_hold_op(request: &Value) -> OpResult {
    let r: GlowHoldRequest = parse(request)?;
    reply(&json!({"animation": glow_hold(&r.policy, r.opacity, r.radius, r.duration)}))
}
