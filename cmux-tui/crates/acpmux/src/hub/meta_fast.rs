//! A Speed (Fast) switch an agent lists on each model rather than for the whole session.
//!
//! Grok 2.0.15 (`grok agent stdio`, signed in, live 2026-12-13) lists a Speed switch on 23 of its
//! 56 models in `models.availableModels[]._meta.modelOptions`
//! (`[{id: "fast", name: "Speed", kind: "boolean", values: [{value: "false"}, {value: "true"}]}]`);
//! the others list none. The running model's switch is also the session's `fast` config option,
//! set with `session/set_config_option` and a string value, which the existing Fast row already
//! drives. Before a chat opens only the catalog can say which models have it, so the probe marks
//! each model here: `fast: true` where it lists the switch, `false` where another model of the
//! same answer does and it does not. An answer where no model lists one says nothing.
use super::*;

/// Whether `option` is a two-valued Speed/Fast switch.
pub(super) fn is_speed(option: &Value) -> bool {
    let id = option.get("id").and_then(Value::as_str).unwrap_or("");
    let name = option.get("name").and_then(Value::as_str).unwrap_or("");
    let named = crate::web_modes::speed_id(id)
        || name.eq_ignore_ascii_case("speed")
        || name.to_ascii_lowercase().contains("fast mode");
    let values = option.get("values").or_else(|| option.get("options")).and_then(Value::as_array);
    named && values.is_some_and(|v| v.len() >= 2)
}

fn lists_speed(model: &Value) -> bool {
    model
        .get("_meta")
        .and_then(|m| m.get("modelOptions"))
        .and_then(Value::as_array)
        .is_some_and(|options| options.iter().any(is_speed))
}

/// Each listed model's Speed switch, when at least one model of the answer lists one.
pub(super) fn catalog_fast(models: Option<&Value>) -> std::collections::HashMap<String, bool> {
    let listed: Vec<(String, bool)> = models
        .and_then(|m| m.get("availableModels"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|m| Some((m.get("modelId")?.as_str()?.to_owned(), lists_speed(m))))
        .collect();
    if !listed.iter().any(|(_, fast)| *fast) {
        return Default::default();
    }
    listed.into_iter().collect()
}

/// Adds each model's mark to `models` (the catalog's rows) unless the row already says.
pub(super) fn add_fast(models: &mut [Value], fast: &std::collections::HashMap<String, bool>) {
    use cmux_json::JsonSet as _;
    for model in models {
        let Some(found) = model["id"].as_str().and_then(|id| fast.get(id)) else { continue };
        if model.get("fast").is_none() {
            model.set("fast", json!(found));
        }
    }
}

/// Resolve a portable speed pick after model selection. Never use an option's display
/// name for routing: the CLI may only write known speed ids, even on a custom harness.
pub(super) fn speed_pick(
    meta: &SessionMeta,
    requested: &str,
    value: &Value,
) -> Result<(String, Value), RpcError> {
    let options = meta.config_options.as_deref().and_then(Value::as_array);
    let speed = |row: &&Value| row["id"].as_str().is_some_and(crate::web_modes::speed_id);
    let option = options.and_then(|rows| {
        rows.iter().find(|row| row["id"] == requested).or_else(|| rows.iter().find(speed))
    });
    let Some(option) = option else {
        // Codex can still be paging model/list. Its bridge holds and validates the pick.
        if meta.family.as_deref().unwrap_or(&meta.harness) == "codex" {
            let tier = match value.as_str() {
                Some("on" | "true" | "enabled") => json!("fast"),
                Some("off" | "false" | "disabled") => json!("default"),
                _ => value.clone(),
            };
            return Ok(("service_tier".into(), tier));
        }
        return Err(RpcError::invalid_params("this model does not offer a speed option"));
    };
    let id = option["id"].as_str().unwrap_or(requested);
    let choices = option.get("options").or_else(|| option.get("values")).and_then(Value::as_array);
    let offered = |v: &str| choices.is_some_and(|rows| rows.iter().any(|r| r["value"] == v));
    let pick = value.as_str().unwrap_or_default();
    let aliases: &[&str] = match pick {
        "fast" | "priority" | "on" | "true" | "enabled" => {
            &["priority", "fast", "on", "true", "enabled"]
        }
        "default" | "standard" | "off" | "false" | "disabled" => {
            &["default", "standard", "off", "false", "disabled"]
        }
        _ => &[],
    };
    let resolved = if offered(pick) {
        pick
    } else {
        aliases.iter().copied().find(|v| offered(v)).ok_or_else(|| {
            RpcError::invalid_params("this model does not offer the requested speed")
        })?
    };
    Ok((id.to_owned(), json!(resolved)))
}
