//! The scene motion contract (`cmux.motion/1`, js/ABI.md "Motion"): the typed vocabulary of the
//! props an app declares so the host animates for it (`animation`, `loop`, `transition`,
//! `contentTransition`), and the one normalizer every renderer relies on.
//!
//! The web renderer (`webviews/src/apps/scene/motionProps.ts`) and the native one
//! (`CmuxNextApps/Scene/AppSceneNode+Motion.swift`) each parsed these props on their own and did not
//! agree on the edges: a spring without `dampingFraction` sprang on the web and did not move
//! natively, an unknown `curve` eased out on the web and did not move natively. The app host now
//! runs [`sanitize_scene_ops`] on every scene batch, next to the particles validator: a valid value
//! leaves the VM in its canonical form (defaults filled in, numbers clamped to the contract's
//! ranges), an invalid one as `null` with a log line naming the node and the prop. Both renderers
//! then only ever see a value they read the same way.
//!
//! The tables here are the SDK's too: `cmux_extension_sdk::motion` re-exports this module, so a
//! tool, a test or an agent can check a motion value without running cmux.

#[cfg(test)]
use serde_json::json;
use serde_json::{Map, Number, Value};

/// The contract's name and major version.
pub const SCHEMA: &str = "cmux.motion/1";

/// `animation` tokens: the motion scale's steps (`smooth`, `snappy`, `none`), the chrome's
/// design-token springs (`move`, `appear`, `disappear`), the fade-in curve (`fade`) and the one
/// spring that overshoots (`bouncy`).
pub const MOTION_TOKENS: &[&str] =
    &["smooth", "snappy", "none", "move", "appear", "disappear", "fade", "bouncy"];
/// Timed curves (`{duration, curve}`); the first is the default.
pub const CURVES: &[&str] = &["easeOut", "easeInOut", "linear"];
/// `transition` kinds: in when a render adds the node after the first frame, out when it removes it.
/// A transition is a bare kind (the renderer's own timing) or `{kind, motion}` ([`Transition`]).
pub const TRANSITIONS: &[&str] = &["opacity", "slide", "scale", "move", "pop"];
/// `contentTransition` values on Text.
pub const CONTENT_TRANSITIONS: &[&str] = &["numericText", "opacity"];
/// `loop` effects and their default periods in seconds.
pub const LOOP_EFFECTS: &[(&str, f64)] = &[
    ("pulse", 1.2),
    ("breathe", 3.0),
    ("spin", 2.0),
    ("float", 3.0),
    ("wiggle", 0.6),
    ("bounce", 0.9),
    ("shimmer", 1.6),
];

/// Spring `response` and timed `duration`, seconds.
pub const TIME_RANGE: (f64, f64) = (0.05, 10.0);
/// Spring `dampingFraction` (1 is critically damped, no overshoot; under 1 overshoots).
pub const DAMPING_RANGE: (f64, f64) = (0.3, 1.0);
/// Loop `period`, seconds.
pub const LOOP_PERIOD_RANGE: (f64, f64) = (0.05, 60.0);
/// Loop `amount`, a multiplier on the effect's amplitude (negative turns `spin` counterclockwise).
pub const LOOP_AMOUNT_RANGE: (f64, f64) = (-10.0, 10.0);

/// How a prop change animates.
#[derive(Clone, Debug, PartialEq)]
pub enum Motion {
    /// One of [`MOTION_TOKENS`].
    Token(&'static str),
    /// A spring, both values clamped.
    Spring { response: f64, damping_fraction: f64 },
    /// A timed curve, the duration clamped; `curve` is one of [`CURVES`].
    Timed { duration: f64, curve: &'static str },
}

impl Motion {
    /// Reads an `animation` value; `Err` names what is wrong.
    pub fn parse(value: &Value) -> Result<Self, String> {
        if let Some(name) = value.as_str() {
            return known(MOTION_TOKENS, name).map(Self::Token).ok_or_else(|| {
                format!("unknown motion token {name:?} (one of {})", MOTION_TOKENS.join(" "))
            });
        }
        let fields = value.as_object().ok_or("a motion is a token, {spring} or {duration}")?;
        if let Some(spring) = fields.get("spring") {
            only_keys(fields, &["spring"])?;
            let spring = spring.as_object().ok_or("spring is {response, dampingFraction?}")?;
            only_keys(spring, &["response", "dampingFraction"])?;
            let response = finite(spring.get("response"), "spring.response")?
                .ok_or("spring.response is required")?;
            let damping =
                finite(spring.get("dampingFraction"), "spring.dampingFraction")?.unwrap_or(1.0);
            return Ok(Self::Spring {
                response: clamp(response, TIME_RANGE),
                damping_fraction: clamp(damping, DAMPING_RANGE),
            });
        }
        if fields.contains_key("duration") {
            only_keys(fields, &["duration", "curve"])?;
            let duration =
                finite(fields.get("duration"), "duration")?.ok_or("duration is a number")?;
            let curve = match fields.get("curve") {
                None | Some(Value::Null) => CURVES.first().copied().unwrap_or("easeOut"),
                Some(Value::String(name)) => known(CURVES, name).ok_or_else(|| {
                    format!("unknown curve {name:?} (one of {})", CURVES.join(" "))
                })?,
                Some(_) => return Err("curve is a string".into()),
            };
            return Ok(Self::Timed { duration: clamp(duration, TIME_RANGE), curve });
        }
        Err("a motion object has spring or duration".into())
    }

    /// The canonical wire value.
    pub fn to_value(&self) -> Value {
        match *self {
            Self::Token(name) => Value::String(name.to_owned()),
            Self::Spring { response, damping_fraction } => {
                let mut inner = Map::new();
                inner.insert("response".to_owned(), f64_value(response));
                inner.insert("dampingFraction".to_owned(), f64_value(damping_fraction));
                let mut outer = Map::new();
                outer.insert("spring".to_owned(), Value::Object(inner));
                Value::Object(outer)
            }
            Self::Timed { duration, curve } => {
                let mut map = Map::new();
                map.insert("duration".to_owned(), f64_value(duration));
                map.insert("curve".to_owned(), Value::String(curve.to_owned()));
                Value::Object(map)
            }
        }
    }
}

/// A host-run looping effect.
#[derive(Clone, Debug, PartialEq)]
pub struct Loop {
    /// One of [`LOOP_EFFECTS`].
    pub effect: &'static str,
    /// Seconds; the effect's default when the app gives none.
    pub period: f64,
    pub amount: f64,
}

impl Loop {
    /// Reads a `loop` value; `Err` names what is wrong.
    pub fn parse(value: &Value) -> Result<Self, String> {
        let fields = value.as_object().ok_or("a loop is {effect, period?, amount?}")?;
        only_keys(fields, &["effect", "period", "amount"])?;
        let name = fields.get("effect").and_then(Value::as_str).ok_or("loop.effect is a string")?;
        let &(effect, default_period) =
            LOOP_EFFECTS.iter().find(|(e, _)| *e == name).ok_or_else(|| {
                let names: Vec<&str> = LOOP_EFFECTS.iter().map(|(e, _)| *e).collect();
                format!("unknown loop effect {name:?} (one of {})", names.join(" "))
            })?;
        let period = finite(fields.get("period"), "loop.period")?.unwrap_or(default_period);
        let amount = finite(fields.get("amount"), "loop.amount")?.unwrap_or(1.0);
        Ok(Self {
            effect,
            period: clamp(period, LOOP_PERIOD_RANGE),
            amount: clamp(amount, LOOP_AMOUNT_RANGE),
        })
    }

    /// The canonical wire value.
    pub fn to_value(&self) -> Value {
        let mut map = Map::new();
        map.insert("effect".to_owned(), Value::String(self.effect.to_owned()));
        map.insert("period".to_owned(), f64_value(self.period));
        map.insert("amount".to_owned(), f64_value(self.amount));
        Value::Object(map)
    }
}

/// An enter and exit transition: a kind from [`TRANSITIONS`], timed by `motion` when it has one
/// (`{kind, motion}`), else by the renderer's own springs (the bare kind, as before).
#[derive(Clone, Debug, PartialEq)]
pub struct Transition {
    /// One of [`TRANSITIONS`].
    pub kind: &'static str,
    /// The timing of the move and the fade; `None` keeps the renderer's default.
    pub motion: Option<Motion>,
}

impl Transition {
    /// Reads a `transition` value: a kind, or `{kind, motion?}`; `Err` names what is wrong.
    pub fn parse(value: &Value) -> Result<Self, String> {
        let kind = |name: &str| {
            known(TRANSITIONS, name).ok_or_else(|| {
                format!("unknown transition {name:?} (one of {})", TRANSITIONS.join(" "))
            })
        };
        if let Some(name) = value.as_str() {
            return Ok(Self { kind: kind(name)?, motion: None });
        }
        let fields = value.as_object().ok_or("a transition is a kind or {kind, motion}")?;
        only_keys(fields, &["kind", "motion"])?;
        let name =
            fields.get("kind").and_then(Value::as_str).ok_or("transition.kind is a string")?;
        let motion = match fields.get("motion") {
            None | Some(Value::Null) => None,
            Some(m) => Some(Motion::parse(m).map_err(|e| format!("transition.motion: {e}"))?),
        };
        Ok(Self { kind: kind(name)?, motion })
    }

    /// The canonical wire value: the bare kind without a motion, else `{kind, motion}`.
    pub fn to_value(&self) -> Value {
        match &self.motion {
            None => Value::String(self.kind.to_owned()),
            Some(motion) => {
                let mut map = Map::new();
                map.insert("kind".to_owned(), Value::String(self.kind.to_owned()));
                map.insert("motion".to_owned(), motion.to_value());
                Value::Object(map)
            }
        }
    }
}

/// Checks one motion prop by name and returns its canonical value; `Ok(None)` for a prop this
/// contract does not own.
pub fn normalize_prop(key: &str, value: &Value) -> Option<Result<Value, String>> {
    let token = |table: &[&'static str]| match value.as_str() {
        Some(name) if known(table, name).is_some() => Ok(value.clone()),
        _ => Err(format!("{value} is not one of {}", table.join(" "))),
    };
    Some(match key {
        "animation" => Motion::parse(value).map(|m| m.to_value()),
        "loop" => Loop::parse(value).map(|l| l.to_value()),
        "transition" => Transition::parse(value).map(|t| t.to_value()),
        "contentTransition" => token(CONTENT_TRANSITIONS),
        _ => return None,
    })
}

/// Normalizes the motion props of every op in a scene batch in place: a valid value in its
/// canonical form, an invalid one as `null` (no motion, as an unknown value always drew). `null`
/// stays `null` (an update's delete). Returns one log line per refused prop.
pub fn sanitize_scene_ops(ops: &mut Value) -> Vec<String> {
    let mut refused = Vec::new();
    let Some(list) = ops.as_array_mut() else { return refused };
    let mut op_errors: Vec<(&'static str, String)> = Vec::new();
    for op in list {
        let Some(op_map) = op.as_object_mut() else { continue };
        op_errors.clear();
        if let Some(props) = op_map.get_mut("props").and_then(Value::as_object_mut) {
            for (key, value) in props.iter_mut() {
                if value.is_null() {
                    continue;
                }
                let prop_key = match key.as_str() {
                    "animation" => "animation",
                    "loop" => "loop",
                    "transition" => "transition",
                    "contentTransition" => "contentTransition",
                    _ => continue,
                };
                // Already-canonical string tokens need no allocation or replacement.
                match (prop_key, value.as_str()) {
                    ("animation", Some(name)) if known(MOTION_TOKENS, name).is_some() => continue,
                    ("transition", Some(name)) if known(TRANSITIONS, name).is_some() => continue,
                    ("contentTransition", Some(name))
                        if known(CONTENT_TRANSITIONS, name).is_some() =>
                    {
                        continue;
                    }
                    _ => {}
                }
                if let Some(result) = normalize_prop(prop_key, value) {
                    match result {
                        Ok(canonical) => *value = canonical,
                        Err(error) => {
                            op_errors.push((prop_key, error));
                            *value = Value::Null;
                        }
                    }
                }
            }
        }
        if !op_errors.is_empty() {
            let id = op_map.get("id").and_then(Value::as_str).unwrap_or("?");
            for (key, error) in op_errors.drain(..) {
                refused.push(format!("node {id}: {key} refused ({SCHEMA}): {error}"));
            }
        }
    }
    refused
}

fn f64_value(n: f64) -> Value {
    Number::from_f64(n).map_or(Value::Null, Value::Number)
}

fn known(table: &[&'static str], name: &str) -> Option<&'static str> {
    table.iter().copied().find(|t| *t == name)
}

fn clamp(value: f64, (low, high): (f64, f64)) -> f64 {
    value.clamp(low, high)
}

fn finite(value: Option<&Value>, what: &str) -> Result<Option<f64>, String> {
    match value {
        None | Some(Value::Null) => Ok(None),
        Some(v) => match v.as_f64() {
            Some(n) if n.is_finite() => Ok(Some(n)),
            _ => Err(format!("{what} is a finite number")),
        },
    }
}

fn only_keys(map: &Map<String, Value>, allowed: &[&str]) -> Result<(), String> {
    match map.keys().find(|k| !allowed.contains(&k.as_str())) {
        Some(key) => Err(format!("unknown key {key:?} (allowed: {})", allowed.join(" "))),
        None => Ok(()),
    }
}

#[cfg(test)]
#[path = "motion_tests.rs"]
mod tests;
