//! The DEV build's dev knobs ([`crate::dev_knobs`]) for the app's Debug Settings page, HUD and
//! palette. The app holds `dev-knobs.json`'s text; these ops read, edit and plan it, so the
//! catalog, the presets, validation and what each knob does live here once.
//!
//! - `devKnobs.catalog {}` answers `{version, sections: [{id, title, knobs}], presets}`.
//! - `devKnobs.read {source}` answers `{values, changed, preset, active, problems}`: every
//!   knob's value (defaults included), the changed ones, the preset they match (or null).
//! - `devKnobs.set {source, key, value}` (null `value` resets the knob) and
//!   `devKnobs.preset {source?, preset}` answer `{text}` (the file to write) and the `read` reply
//!   for it; an unknown key, an invalid value or an unknown preset is an `Invalid` error.
//! - `devKnobs.plan {source, cmux_bin?, app_socket?, profiles_root?}` answers the [`Plan`] for
//!   the file, and its `problems`.
//! - `devKnobs.fresh_profile {unix_seconds}` answers `{profile}`, the name "Reset to Fresh
//!   Install" switches to.
//!
//! [`Plan`]: crate::dev_knobs::Plan

use serde_json::{Value, json};

use super::{OpError, string};
use crate::dev_knobs::{self, PlanContext, Problem, Values};

/// The ops this area answers; `None` for an op of another area.
pub fn call(op: &str, request: &Value) -> Option<Result<Value, OpError>> {
    match op {
        "devKnobs.catalog" => Some(Ok(dev_knobs::catalog_json())),
        "devKnobs.read" => Some(read(request)),
        "devKnobs.set" => Some(set(request)),
        "devKnobs.preset" => Some(apply_preset(request)),
        "devKnobs.plan" => Some(plan(request)),
        "devKnobs.fresh_profile" => Some(fresh_profile(request)),
        _ => None,
    }
}

/// The file's text in `source`; a missing `source` is an empty file.
fn source(request: &Value) -> Result<&str, OpError> {
    match request.get("source") {
        None | Some(Value::Null) => Ok(""),
        Some(_) => string(request, "source"),
    }
}

fn reply(values: &Values, problems: &[Problem]) -> Value {
    json!({
        "values": values.all(),
        "changed": values.changed(),
        "preset": values.preset(),
        "active": values.is_active(),
        "problems": problems.iter().map(Problem::to_json).collect::<Vec<_>>(),
    })
}

fn with_text(values: &Values) -> Value {
    let mut out = reply(values, &[]);
    out["text"] = json!(values.to_text());
    out
}

fn read(request: &Value) -> Result<Value, OpError> {
    let (values, problems) = Values::parse(source(request)?);
    Ok(reply(&values, &problems))
}

fn set(request: &Value) -> Result<Value, OpError> {
    let key = string(request, "key")?;
    // An edit starts from what the file holds that is valid; its problems drop away on write.
    let (mut values, _) = Values::parse(source(request)?);
    values.set(key, request.get("value")).map_err(OpError::Invalid)?;
    Ok(with_text(&values))
}

fn apply_preset(request: &Value) -> Result<Value, OpError> {
    let id = string(request, "preset")?;
    let preset =
        dev_knobs::preset(id).ok_or_else(|| OpError::Invalid(format!("no preset named {id}")))?;
    Ok(with_text(&Values::from_preset(&preset)))
}

fn plan(request: &Value) -> Result<Value, OpError> {
    let (values, problems) = Values::parse(source(request)?);
    let text = |key: &str| {
        request.get(key).and_then(Value::as_str).filter(|s| !s.is_empty()).map(str::to_owned)
    };
    let ctx = PlanContext {
        cmux_bin: text("cmux_bin"),
        app_socket: text("app_socket"),
        profiles_root: text("profiles_root"),
    };
    let mut out = values.plan(&ctx).to_json();
    out["problems"] = json!(problems.iter().map(Problem::to_json).collect::<Vec<_>>());
    Ok(out)
}

fn fresh_profile(request: &Value) -> Result<Value, OpError> {
    let seconds = request
        .get("unix_seconds")
        .and_then(Value::as_u64)
        .ok_or_else(|| OpError::Invalid("expected a whole number `unix_seconds`".to_owned()))?;
    Ok(json!({"profile": dev_knobs::fresh_profile_name(seconds)}))
}

#[cfg(test)]
#[path = "dev_knobs_tests.rs"]
mod tests;
