//! Where a layer's animated geometry is at any media time (Motion/MotionPath.swift,
//! Motion/MotionPath+ValueKind.swift): its model value plus every animation on it, evaluated the
//! way the render server does (perf I7). The app reads the layer's animations once (kind, key
//! path, times, values, timing function) into [`Animation`]s; this module decodes them into a
//! [`MotionPath`] and samples it. Also the keyframe builder's times and values
//! (`MotionPath.keyframes`), the debug recordings' judges (Motion/MotionFrameProgress.swift,
//! Motion/MotionTravelSummary.swift) and which notification a motion change posts
//! (Motion/MotionChanges.swift).

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

/// `Float.ulpOfOne` (`CAAnimation.speed` is a `Float`).
const FLOAT_ULP: f64 = f32::EPSILON as f64;

/// A value as (x, y): a point, a size as (width, height), a number in x.
pub type Point = [f64; 2];

/// What kind of `CAAnimation` it is (a spring is checked before a basic animation, as Swift's
/// `as? CASpringAnimation` is).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum AnimationKind {
    Basic,
    Spring,
    Keyframe,
    /// A group, a transition or anything else: the path cannot evaluate it.
    #[default]
    Other,
}

/// A timing function's control points (`MotionPath.Ease`): `[x1, y1, x2, y2]`.
pub type Ease = [f64; 4];

/// One animation on the layer, as the app reads it.
#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Animation {
    /// The animation's class (the `keys` filter of `offset(of:_:at:keys:)` runs app side).
    pub kind: AnimationKind,
    /// `CAPropertyAnimation.keyPath` ("" for one that is not a property animation).
    pub key_path: String,
    /// The begin time in media time when `beginTime > 0` (`layer.convertTime(_, to: nil)`);
    /// none: it starts at the path's `now`.
    pub begin: Option<f64>,
    pub time_offset: f64,
    /// `speed` (default 1).
    pub speed: Option<f64>,
    /// `duration`.
    pub duration: f64,
    /// A spring's `settlingDuration`: its duration when `duration` is 0 (MotionPath.swift:84).
    pub settling_duration: f64,
    /// `fillMode` is forwards or both.
    pub holds: bool,
    pub additive: bool,
    pub from: Value,
    pub to: Value,
    /// Keyframe values.
    pub values: Option<Vec<Value>>,
    pub key_times: Option<Vec<f64>>,
    /// `calculationMode == .discrete`.
    pub discrete: bool,
    pub timing: Option<Ease>,
    /// The spring's constants (`mass`, `stiffness`, `damping`, `initialVelocity`).
    pub mass: Option<f64>,
    pub stiffness: f64,
    pub damping: f64,
    pub initial_velocity: f64,
}

/// What an animation's values are, read once per value list (`MotionPath.ValueKind`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ValueKind {
    Point,
    Size,
    Number,
}

impl ValueKind {
    /// The kind of `value`: a JSON number, `{x, y}` (an `NSValue` of a `CGPoint`) or
    /// `{width, height}` (of a `CGSize`); none for one the path cannot read.
    pub fn of(value: &Value) -> Option<Self> {
        match value {
            Value::Number(_) => Some(Self::Number),
            Value::Object(map) if map.contains_key("x") && map.contains_key("y") => {
                Some(Self::Point)
            }
            Value::Object(map) if map.contains_key("width") && map.contains_key("height") => {
                Some(Self::Size)
            }
            _ => None,
        }
    }

    /// `value` as (x, y); none when it is not this kind.
    pub fn point(self, value: &Value) -> Option<Point> {
        let pair = |a: &str, b: &str| {
            let map = value.as_object()?;
            Some([map.get(a)?.as_f64()?, map.get(b)?.as_f64()?])
        };
        match self {
            Self::Number => value.as_f64().map(|x| [x, 0.]),
            Self::Point => pair("x", "y"),
            Self::Size => pair("width", "height"),
        }
    }
}

/// A spring's constants (`MotionPath.Spring`).
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PathSpring {
    pub mass: f64,
    pub stiffness: f64,
    pub damping: f64,
    pub velocity: f64,
}

/// An animation's values and timing (`MotionPath.Curve`).
#[derive(Clone, Debug, PartialEq)]
pub enum Curve {
    Spring { from: Point, to: Point, spring: PathSpring },
    Basic { from: Point, to: Point, ease: Option<Ease> },
    Keyframes { values: Vec<Point>, times: Vec<f64>, discrete: bool, ease: Option<Ease> },
}

/// Which part of the value an animation moves (`MotionPath.Component`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Component {
    X,
    Y,
    Both,
}

/// One decoded animation (`MotionPath.Segment`).
#[derive(Clone, Debug, PartialEq)]
pub struct Segment {
    pub begin: f64,
    pub speed: f64,
    pub duration: f64,
    pub holds: bool,
    pub component: Component,
    pub additive: bool,
    pub curve: Option<Curve>,
}

impl Segment {
    /// `end` (MotionPath.swift:26).
    pub fn end(&self) -> f64 {
        self.begin + self.duration / self.speed.max(f64::EPSILON)
    }
}

/// `MotionPath`.
#[derive(Clone, Debug, PartialEq)]
pub struct MotionPath {
    pub model: Point,
    pub segments: Vec<Segment>,
    pub is_exact: bool,
}

impl MotionPath {
    /// The path of `key_path` ("position" or "bounds.size"; MotionPath.swift:70-92). `position`
    /// and `size` are the layer's model values; `now`: the media time an animation with no begin
    /// time starts at. `kind_of` reads a value list's kind (called once per list; tests count it).
    pub fn new(
        position: Point,
        size: Point,
        key_path: &str,
        now: f64,
        animations: &[Animation],
        mut kind_of: impl FnMut(&Value) -> Option<ValueKind>,
    ) -> Self {
        let model = if key_path == "bounds.size" { size } else { position };
        let mut path = Self { model, segments: Vec::new(), is_exact: true };
        let prefix = format!("{key_path}.");
        for animation in animations {
            let p = animation.key_path.as_str();
            if !(p == key_path || p.starts_with(&prefix)) {
                continue;
            }
            if animation.kind == AnimationKind::Other {
                path.is_exact = false;
                continue;
            }
            let begin = animation.begin.filter(|b| *b > 0.).unwrap_or(now);
            let speed = animation.speed.unwrap_or(1.);
            let duration = if animation.kind == AnimationKind::Spring && animation.duration <= 0. {
                animation.settling_duration
            } else {
                animation.duration
            };
            path.segments.push(Segment {
                begin: begin - animation.time_offset / speed.max(FLOAT_ULP),
                speed,
                duration,
                holds: animation.holds,
                component: component(p, key_path),
                additive: animation.additive,
                curve: curve(animation, &mut kind_of),
            });
        }
        path
    }

    /// The latest media time an animation of the path ends; none when nothing moves it.
    pub fn end(&self) -> Option<f64> {
        self.segments.iter().map(Segment::end).reduce(f64::max)
    }

    /// Whether anything moves the path after `time`.
    pub fn moves(&self, after: f64) -> bool {
        self.end().unwrap_or(f64::NEG_INFINITY) > after
    }

    /// The value the render server shows at media time `time` (MotionPath.swift:111-127).
    pub fn value(&self, time: f64) -> Point {
        let mut value = self.model;
        for segment in &self.segments {
            let local = (time - segment.begin) * segment.speed;
            let Some(curve) = &segment.curve else { continue };
            if !(local >= 0. && (local < segment.duration || segment.holds)) {
                continue;
            }
            let shown = sample(curve, local.min(segment.duration), segment.duration);
            let add = segment.additive;
            match segment.component {
                Component::X => value[0] = if add { value[0] + shown[0] } else { shown[0] },
                Component::Y => value[1] = if add { value[1] + shown[0] } else { shown[0] },
                Component::Both => {
                    value[0] = if add { value[0] + shown[0] } else { shown[0] };
                    value[1] = if add { value[1] + shown[1] } else { shown[1] };
                }
            }
        }
        value
    }

    /// What the animations add to the model at `time` (`offset(of:_:at:keys:)`, the path read
    /// with `now` at `time`).
    pub fn offset(&self, time: f64) -> Point {
        let value = self.value(time);
        [value[0] - self.model[0], value[1] - self.model[1]]
    }
}

/// `component(of:under:)` (MotionPath.swift:186-192).
fn component(path: &str, key_path: &str) -> Component {
    match path.get(key_path.len()..).unwrap_or("") {
        ".x" | ".width" => Component::X,
        ".y" | ".height" => Component::Y,
        _ => Component::Both,
    }
}

/// `curve(_:kindOf:)` (MotionPath.swift:196-213).
fn curve(
    animation: &Animation,
    kind_of: &mut impl FnMut(&Value) -> Option<ValueKind>,
) -> Option<Curve> {
    match animation.kind {
        AnimationKind::Spring | AnimationKind::Basic => {
            let kind = kind_of(&animation.from)?;
            let from = kind.point(&animation.from)?;
            let to = kind.point(&animation.to)?;
            Some(if animation.kind == AnimationKind::Spring {
                Curve::Spring {
                    from,
                    to,
                    spring: PathSpring {
                        mass: animation.mass.unwrap_or(1.).max(f64::EPSILON),
                        stiffness: animation.stiffness,
                        damping: animation.damping,
                        velocity: animation.initial_velocity,
                    },
                }
            } else {
                Curve::Basic { from, to, ease: animation.timing }
            })
        }
        AnimationKind::Keyframe => {
            let raw = animation.values.as_ref()?;
            let kind = kind_of(raw.first().unwrap_or(&Value::Null))?;
            let values: Vec<Point> = raw.iter().filter_map(|v| kind.point(v)).collect();
            if values.is_empty() {
                return None;
            }
            let discrete = animation.discrete;
            let times = animation.key_times.clone().unwrap_or_else(|| {
                let n = values.len();
                let count = if discrete { n + 1 } else { n };
                let over = (if discrete { n } else { n - 1 }).max(1) as f64;
                (0..count).map(|i| i as f64 / over).collect()
            });
            Some(Curve::Keyframes { values, times, discrete, ease: animation.timing })
        }
        AnimationKind::Other => None,
    }
}

/// The curve's value `local` seconds into it (MotionPath.swift:216-235).
pub fn sample(curve: &Curve, local: f64, duration: f64) -> Point {
    let lerp = |a: Point, b: Point, t: f64| [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t];
    match curve {
        Curve::Spring { from, to, spring } => lerp(*from, *to, spring_progress(*spring, local)),
        Curve::Basic { from, to, ease: e } => {
            lerp(*from, *to, ease(*e, if duration > 0. { local / duration } else { 1. }))
        }
        Curve::Keyframes { values, times, discrete, ease: e } => {
            let progress = ease(*e, if duration > 0. { local / duration } else { 1. });
            // No values draws nothing to move between: the origin.
            let Some(&last) = values.last() else { return Point::default() };
            let Some(next) = times.iter().position(|t| *t > progress) else { return last };
            let index = next.saturating_sub(1);
            if *discrete {
                return values.get(index).copied().unwrap_or(last);
            }
            let (Some(&from), Some(&to), Some(&start), Some(&end)) =
                (values.get(index), values.get(index + 1), times.get(index), times.get(index + 1))
            else {
                return last;
            };
            let span = end - start;
            let t = if span > 0. { (progress - start) / span } else { 1. };
            lerp(from, to, t)
        }
    }
}

/// The timing function's progress at linear time `t` (MotionPath.swift:238-255; none: linear).
pub fn ease(function: Option<Ease>, t: f64) -> f64 {
    let t = t.clamp(0., 1.);
    let Some([x1, y1, x2, y2]) = function else { return t };
    let bezier = |s: f64, a: f64, b: f64| {
        let u = 1. - s;
        3. * u * u * s * a + 3. * u * s * s * b + s * s * s
    };
    let (mut low, mut high, mut s) = (0., 1., t);
    for _ in 0..40 {
        let x = bezier(s, x1, x2);
        if (x - t).abs() < 1e-7 {
            break;
        }
        if x < t {
            low = s;
        } else {
            high = s;
        }
        s = (low + high) / 2.;
    }
    bezier(s, y1, y2)
}

/// A spring's progress from 0 to 1 at `time` seconds (MotionPath.swift:264-284): the damped
/// harmonic oscillator Core Animation runs.
pub fn spring_progress(spring: PathSpring, time: f64) -> f64 {
    let PathSpring { mass, stiffness, damping, velocity } = spring;
    let omega = (stiffness / mass).sqrt();
    let zeta = damping / (2. * (stiffness * mass).sqrt());
    let t = time.max(0.);
    let left = if zeta < 1. {
        let damped = omega * (1. - zeta * zeta).sqrt();
        (-zeta * omega * t).exp()
            * ((damped * t).cos() + (zeta * omega - velocity) / damped * (damped * t).sin())
    } else if zeta == 1. {
        (-omega * t).exp() * (1. + (omega - velocity) * t)
    } else {
        let root = (zeta * zeta - 1.).sqrt();
        let (r1, r2) = (-omega * (zeta - root), -omega * (zeta + root));
        let a = (-velocity - r2) / (r1 - r2);
        a * (r1 * t).exp() + (1. - a) * (r2 * t).exp()
    };
    1. - left
}

/// `count + 1` media times from `start` to `end` (MotionPath.swift:130-133).
pub fn times(start: f64, end: f64, count: i64) -> Vec<f64> {
    let count = count.max(1);
    (0..=count).map(|i| start + (end - start) * i as f64 / count as f64).collect()
}

/// Samples for a path that runs `seconds` (MotionPath.swift:136-138).
pub fn sample_count(seconds: f64, frames_per_second: f64) -> i64 {
    ((seconds * frames_per_second).ceil() as i64).max(1)
}

/// What `MotionPath.keyframes` sets on its `CAKeyframeAnimation` (MotionPath.swift:145-180).
/// `values` are indices into the caller's values; `begin_time` is in media time (the app
/// converts it to the layer's time).
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Keyframes {
    pub values: Vec<usize>,
    pub key_times: Vec<f64>,
    pub calculation_mode: &'static str,
    pub begin_time: f64,
    pub duration: f64,
}

/// `MotionPath.keyframes(_:values:times:on:discrete:steps:)` for `count` values at `times`.
pub fn keyframes(
    count: usize,
    times: &[f64],
    discrete: bool,
    steps: &[usize],
) -> Option<Keyframes> {
    let (Some(first), Some(last)) = (times.first().copied(), times.last().copied()) else {
        return None;
    };
    if count != times.len() || count <= 1 || last <= first {
        return None;
    }
    let span = last - first;
    let key_times: Vec<f64> = times.iter().map(|t| (t - first) / span).collect();
    let made = |values, key_times, mode| Keyframes {
        values,
        key_times,
        calculation_mode: mode,
        begin_time: first,
        duration: span,
    };
    if !discrete && !steps.is_empty() {
        let (mut stepped, mut step_times) = (Vec::new(), Vec::new());
        for (index, &time) in key_times.iter().enumerate() {
            stepped.push(index);
            step_times.push(time);
            if steps.contains(&index)
                && let Some(&next) = key_times.get(index + 1)
            {
                stepped.push(index);
                step_times.push(next);
            }
        }
        return Some(made(stepped, step_times, "linear"));
    }
    if discrete {
        // One more key time than values: value i holds from time i to time i + 1.
        return Some(made((0..count - 1).collect(), key_times, "discrete"));
    }
    Some(made((0..count).collect(), key_times, "linear"))
}

/// `MotionFrameProgress` (Motion/MotionFrameProgress.swift, debug recordings).
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FrameProgress {
    pub reversals: i64,
    pub jumps: i64,
    pub max_step: f64,
    #[serde(skip)]
    previous: Option<f64>,
    #[serde(skip)]
    peak: f64,
    #[serde(skip)]
    jump: f64,
}

impl FrameProgress {
    /// `init(jump:)`: 0.6 by default.
    pub fn new(jump: Option<f64>) -> Self {
        Self {
            reversals: 0,
            jumps: 0,
            max_step: 0.,
            previous: None,
            peak: 0.,
            jump: jump.unwrap_or(0.6),
        }
    }

    /// `add(outsideBefore:outsideFinal:)` (MotionFrameProgress.swift:24-33).
    pub fn add(&mut self, outside_before: f64, outside_final: f64) {
        let total = outside_before + outside_final;
        let progress = if total > 0. {
            outside_before / total
        } else if outside_before > 0. {
            1.
        } else {
            0.
        };
        if let Some(previous) = self.previous {
            self.max_step = self.max_step.max(progress - previous);
            if progress - previous > self.jump && previous < 0.05 {
                self.jumps += 1;
            }
            if progress < self.peak - 0.05 {
                self.reversals += 1;
            }
        }
        self.peak = self.peak.max(progress);
        self.previous = Some(progress);
    }

    /// `fields(moving:tabs:)` (MotionFrameProgress.swift:38-42).
    pub fn fields(&self, moving: i64, tabs: &TravelSummary) -> BTreeMap<&'static str, f64> {
        BTreeMap::from([
            ("moving", moving as f64),
            ("reversals", self.reversals as f64),
            ("jumps", self.jumps as f64),
            ("max_step", (self.max_step * 1000.).round() / 1000.),
            ("tabs_moving_frames", tabs.moving_frames as f64),
            ("tabs_restarts", tabs.restarts as f64),
            ("tabs_peak_travel", tabs.peak.round()),
        ])
    }
}

/// One `MotionTrace` sample.
#[derive(Clone, Debug, Deserialize)]
pub struct TraceSample {
    pub name: String,
    pub time: f64,
    pub value: f64,
}

/// `MotionTravelSummary` (Motion/MotionTravelSummary.swift).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct TravelSummary {
    pub moving_frames: i64,
    pub restarts: i64,
    pub peak: f64,
}

impl TravelSummary {
    /// `init(_:after:)` over `samples` (MotionTravelSummary.swift:16-29).
    pub fn new(samples: &[TraceSample], name: &str, after: f64) -> Self {
        let mut summary = Self::default();
        let (mut previous, mut falling) = (0., false);
        for sample in samples.iter().filter(|s| s.name == name && s.time >= after) {
            if sample.value > 0.5 {
                summary.moving_frames += 1;
            }
            summary.peak = summary.peak.max(sample.value);
            if summary.peak > 4. && sample.value < previous - 0.5 {
                falling = true;
            }
            if falling && sample.value > previous + 2f64.max(summary.peak * 0.05) {
                summary.restarts += 1;
                falling = false;
            }
            previous = sample.value;
        }
        summary
    }
}

/// `MotionChange`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MotionChange {
    ReduceMotion,
    Speed,
    SystemReduceMotion,
}

/// The notification `MotionChanges.post` posts before it tells every subscriber
/// (MotionChanges.swift:54-61); none for the system's (the workspace posted it).
pub fn change_notification(change: MotionChange) -> Option<&'static str> {
    match change {
        MotionChange::ReduceMotion => Some("Motion.reduceMotionDidChange"),
        MotionChange::Speed => Some("Motion.speedDidChange"),
        MotionChange::SystemReduceMotion => None,
    }
}
