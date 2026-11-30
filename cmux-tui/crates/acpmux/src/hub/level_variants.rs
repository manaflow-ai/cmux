//! Reasoning levels for a harness that names them in its model ids instead of a `thought_level`
//! option (Antigravity: model option `gemini-3.8-flash`, `availableModels`
//! `gemini-3.8-flash-low`, `-medium`, `-high`; `model_catalog::variant_efforts`). Such a chat
//! gets one option of acpmux's own, category `thought_level`, so every client's Reasoning
//! column lists the running model's levels; picking one switches the agent to that level's model
//! id with `session/set_model` (`Hub::forward_as`).
//!
//! Leo, 2026-11-30 (ask-7704d8ac60), of the Antigravity composer's model picker: "and then i
//! cant pick any reasoning levels".

use serde_json::{Value, json};

/// The id of the option acpmux adds. No harness answers to it: `forward_as` turns a set of it
/// into `session/set_model`, and the cold-start replay leaves it out.
pub(crate) const LEVEL_ID: &str = "acpmux_level_variant";

fn is_ours(option: &Value) -> bool {
    option.get("id").and_then(Value::as_str) == Some(LEVEL_ID)
}

fn is_model_option(option: &Value) -> bool {
    option.get("category").and_then(Value::as_str) == Some("model")
        || option.get("id").and_then(Value::as_str) == Some("model")
}

fn has_own_levels(options: &[Value]) -> bool {
    options.iter().any(|o| {
        o.get("category").and_then(Value::as_str) == Some("thought_level")
            || matches!(o.get("id").and_then(Value::as_str), Some("effort" | "reasoning_effort"))
    })
}

/// The running model, as its base id with level variants, and its level: the model option's
/// value with the legacy `currentModelId`'s suffix (`gemini-3.8-flash-high`), else that id alone.
fn running(
    options: &[Value],
    models: Option<&Value>,
    efforts: &std::collections::HashMap<String, Vec<String>>,
) -> Option<(String, Option<String>)> {
    let current = models.and_then(|m| m.get("currentModelId")).and_then(Value::as_str);
    let level_of = |base: &str| {
        let level = current?.strip_prefix(base)?.strip_prefix('-')?;
        efforts.get(base)?.iter().any(|l| l == level).then(|| level.to_owned())
    };
    let value = options
        .iter()
        .find(|o| is_model_option(o))
        .and_then(|o| o.get("currentValue"))
        .and_then(Value::as_str);
    if let Some(value) = value.filter(|v| efforts.contains_key(*v)) {
        return Some((value.to_owned(), level_of(value)));
    }
    let current = current?;
    if efforts.contains_key(current) {
        return Some((current.to_owned(), None));
    }
    efforts.keys().find_map(|base| level_of(base).map(|level| (base.clone(), Some(level))))
}

/// The model choices the level variants are read against: the model option's, else the legacy
/// list's base ids (each `availableModels` id with a level suffix cut).
fn model_choices(options: &[Value], models: Option<&Value>) -> Vec<(String, String)> {
    if let Some(option) = options.iter().find(|o| is_model_option(o)) {
        let choices = crate::model_catalog::choices(option);
        if !choices.is_empty() {
            return choices;
        }
    }
    let mut bases: Vec<(String, String)> = Vec::new();
    let ids = models
        .and_then(|m| m.get("availableModels"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|m| m.get("modelId").and_then(Value::as_str));
    for id in ids {
        if let Some((base, _)) = id.rsplit_once('-')
            && !bases.iter().any(|(b, _)| b == base)
        {
            bases.push((base.to_owned(), base.to_owned()));
        }
    }
    bases
}

/// `options` with acpmux's level option fresh: dropped, then added again when the agent has no
/// level option of its own and its model list names the running model's levels.
pub(crate) fn with_levels(options: Value, models: Option<&Value>) -> Value {
    let Value::Array(mut list) = options else { return options };
    list.retain(|o| !is_ours(o));
    if has_own_levels(&list) {
        return Value::Array(list);
    }
    let choices = model_choices(&list, models);
    let efforts = crate::model_catalog::variant_efforts(&choices, models);
    if let Some((base, level)) = running(&list, models, &efforts)
        && let Some(levels) = efforts.get(&base)
    {
        let mut option = json!({
            "id": LEVEL_ID,
            "name": "Reasoning",
            "category": "thought_level",
            "type": "select",
            "options": levels.iter().map(|l| json!({"value": l, "name": l})).collect::<Vec<_>>(),
            "_meta": {"acpmux": {"levelVariants": base}},
        });
        if let Some(level) = level {
            option["currentValue"] = Value::String(level);
        }
        list.push(option);
    }
    Value::Array(list)
}

/// The model id that runs `level` of the chat's running model, when `level` is one of its
/// variants.
pub(crate) fn model_for(options: Option<&Value>, level: &str) -> Option<String> {
    let option = options?.as_array()?.iter().find(|o| is_ours(o))?;
    let base = option.pointer("/_meta/acpmux/levelVariants")?.as_str()?;
    crate::model_catalog::choices(option)
        .iter()
        .any(|(value, _)| value == level)
        .then(|| format!("{base}-{level}"))
}

#[cfg(test)]
#[path = "level_variants_tests.rs"]
mod tests;
