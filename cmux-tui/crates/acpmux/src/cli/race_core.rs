//! Pure race candidate builders and text formatting shared between `acpmux_mcp_race` and
//! `acpmux-cli`'s `race`.

use crate::cli::errors::AppError;
use crate::cli::session_key::split_target;
use anyhow::Result;
use cmux_json::JsonSet as _;
use serde_json::{Value, json};

/// The most attempts of one model a race asks for: each is a sub-session with its own worktree.
pub const MAX_ATTEMPTS: u32 = 16;

pub fn target(spec: &str, effort: Option<&str>) -> Result<Value> {
    let (harness, model) = split_target(spec);
    if harness.trim().is_empty()
        || spec.split_once('/').is_some_and(|(_, model)| model.trim().is_empty())
    {
        return Err(AppError::usage("a model needs HARNESS or HARNESS/MODEL").into());
    }
    let mut value = json!({"harness": harness});
    if let Some(model) = model {
        value.set("model", json!(model));
    }
    if let Some(effort) = effort {
        value.set("effort", json!(effort));
    }
    Ok(value)
}

/// Put `hints[i]` on candidate `i`; an empty hint is none. More hints than candidates is a usage error.
pub fn with_hints(mut candidates: Vec<Value>, hints: &[String]) -> Result<Vec<Value>> {
    if hints.len() > candidates.len() {
        return Err(AppError::usage(format!(
            "{} hints for {} candidates: give at most one --hint per candidate",
            hints.len(),
            candidates.len()
        ))
        .into());
    }
    for (candidate, hint) in candidates.iter_mut().zip(hints) {
        if !hint.trim().is_empty() {
            candidate.set("hint", json!(hint));
        }
    }
    Ok(candidates)
}

/// Each model's target `attempts` times, models in the order given (`-m a -m b -n 2`: a, a, b, b).
pub fn attempts(models: &[String], attempts: u32, effort: Option<&str>) -> Result<Vec<Value>> {
    let mut out = Vec::with_capacity(models.len() * attempts as usize);
    for model in models {
        let one = target(model, effort)?;
        out.extend(std::iter::repeat_n(one, attempts as usize));
    }
    Ok(out)
}

fn text<'a>(value: &'a Value, key: &str) -> &'a str {
    value.get(key).and_then(Value::as_str).unwrap_or("")
}

pub fn target_name(value: &Value) -> String {
    let harness = text(value, "harness");
    match value.get("model").and_then(Value::as_str) {
        Some(model) => format!("{harness}/{model}"),
        None => harness.to_owned(),
    }
}

/// A race as `race show` prints it.
pub fn race_text(race: &Value) -> String {
    use std::fmt::Write as _;
    let mut out = String::new();
    let _ = writeln!(out, "{}  {}", text(race, "id"), text(race, "state"));
    let winner = race.get("winnerId").and_then(Value::as_str);
    for candidate in race.get("candidates").and_then(Value::as_array).into_iter().flatten() {
        let name = candidate.get("target").map(target_name).unwrap_or_default();
        let mark = if winner == candidate.get("id").and_then(Value::as_str) && winner.is_some() {
            " *"
        } else {
            ""
        };
        let _ =
            writeln!(out, "  {} {name}  {}{mark}", text(candidate, "id"), text(candidate, "state"));
        for key in ["cwd", "reply", "error"] {
            if let Some(value) = candidate.get(key).and_then(Value::as_str) {
                let _ = writeln!(out, "    {value}");
            }
        }
    }
    if let Some(reason) = race.get("reason").and_then(Value::as_str) {
        let _ = writeln!(out, "{reason}");
    }
    out
}
