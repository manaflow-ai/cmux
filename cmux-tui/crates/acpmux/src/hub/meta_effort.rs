//! Reasoning levels an agent lists on each model rather than in an effort option.
//!
//! Grok 2.0.15 (`grok agent stdio`) offers no effort config option: every
//! `models.availableModels[]` entry carries its own levels in `_meta.reasoningEfforts`
//! (`[{id, value, label, default}]`) and the level it runs in `_meta.reasoningEffort`. A level
//! is set by repeating `session/set_model` for the running model with `_meta.reasoningEffort`;
//! `session/set_config_option` answers "unknown config option" for every effort id (checked
//! live 2026-12-13: the agent reported `model_changed … reasoning_effort` low, then max).
//! The person, 2026-12-13, on Claude Opus 5.5 under Grok: "why does composer 2.5 and claude
//! opus 5.5 not have thinking here". Composer 2.5 lists no levels, so it keeps none.
use super::*;
use cmux_json::JsonSet as _;

/// The marker on the effort option made up here, never sent back to the agent.
const MARK: &str = "_cmuxModelMetaEffort";

fn levels_of(model: &Value) -> Option<(Vec<(String, String)>, Option<String>)> {
    let meta = model.get("_meta")?;
    let rows = meta.get("reasoningEfforts")?.as_array()?;
    let levels: Vec<(String, String)> = rows
        .iter()
        .filter_map(|r| {
            let value = r.get("value").or_else(|| r.get("id"))?.as_str()?.to_owned();
            let label = r.get("label").and_then(Value::as_str).unwrap_or(&value).to_owned();
            Some((value, label))
        })
        .collect();
    if levels.is_empty() {
        return None;
    }
    let current =
        meta.get("reasoningEffort").and_then(Value::as_str).map(str::to_owned).or_else(|| {
            rows.iter()
                .find(|r| r.get("default").and_then(Value::as_bool) == Some(true))
                .and_then(|r| r.get("value").or_else(|| r.get("id")))
                .and_then(Value::as_str)
                .map(str::to_owned)
        });
    Some((levels, current))
}

fn model_entry<'a>(models: &'a Value, id: &str) -> Option<&'a Value> {
    models
        .get("availableModels")?
        .as_array()?
        .iter()
        .find(|m| m.get("modelId").and_then(Value::as_str) == Some(id))
}

/// Each listed model's levels from its `_meta.reasoningEfforts`, for the model catalog.
pub(super) fn catalog_efforts(
    models: Option<&Value>,
) -> std::collections::HashMap<String, Vec<String>> {
    models
        .and_then(|m| m.get("availableModels"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|m| {
            let id = m.get("modelId")?.as_str()?.to_owned();
            let (levels, _) = levels_of(m)?;
            Some((id, levels.into_iter().map(|(v, _)| v).collect()))
        })
        .collect()
}

/// The running model's levels, when the agent lists them on the model and names no effort
/// option of its own.
fn running(
    meta: &SessionMeta,
    opts: &[Value],
) -> Option<(String, Vec<(String, String)>, Option<String>)> {
    let own: Vec<Value> = opts.iter().filter(|o| !synthetic(o)).cloned().collect();
    if crate::model_catalog::effort_option_id(&own).is_some() {
        return None;
    }
    let models = meta.models.as_ref()?;
    let model = opts
        .iter()
        .find(|o| o["id"] == "model" || o["category"] == "model")
        .and_then(|o| o["currentValue"].as_str())
        .or_else(|| models.get("currentModelId").and_then(Value::as_str))?
        .to_owned();
    let (levels, current) = levels_of(model_entry(models, &model)?)?;
    Some((model, levels, current))
}

/// Adds the running model's levels to `value` (a `configOptions` list) as an effort option.
/// Every effort option cmux adds to a session's own: Muse's (`muse_effort`), then the levels a
/// model lists on itself (Grok, `options`).
pub(super) fn synthetic_options(meta: &SessionMeta, value: &mut Value) {
    super::muse_effort::options(meta, value);
    options(meta, value);
}

pub(super) fn options(meta: &SessionMeta, value: &mut Value) {
    if let Some(opts) = value.as_array_mut() {
        opts.retain(|o| !synthetic(o));
    }
    let own = value.as_array().cloned().unwrap_or_default();
    let Some((_, levels, reported)) = running(meta, &own) else { return };
    if value.is_null() {
        *value = json!([]);
    }
    let Some(opts) = value.as_array_mut() else { return };
    let has = |l: &str| levels.iter().any(|(v, _)| v == l);
    let current = meta
        .effort_request
        .as_deref()
        .filter(|l| has(l))
        .map(str::to_owned)
        .or(reported.filter(|l| has(l)))
        .unwrap_or_else(|| levels[0].0.clone());
    let rows: Vec<_> = levels.iter().map(|(v, n)| json!({"value": v, "name": n})).collect();
    opts.push(json!({"id": "effort", "category": "thought_level", "type": "select",
        "name": "Reasoning", "currentValue": current, "options": rows, (MARK): true}));
}

/// The level the running model runs on, when it lists its levels on itself.
pub(super) fn current(meta: &SessionMeta) -> Option<String> {
    let opts =
        meta.config_options.as_deref().and_then(Value::as_array).cloned().unwrap_or_default();
    let (_, levels, reported) = running(meta, &opts)?;
    let has = |l: &str| levels.iter().any(|(v, _)| v == l);
    meta.effort_request.clone().filter(|l| has(l)).or(reported.filter(|l| has(l)))
}

pub(super) fn synthetic(option: &Value) -> bool {
    option[MARK] == true
}

impl Hub {
    /// Sets a level the running model lists on itself: `session/set_model` for that model with
    /// `_meta.reasoningEffort`. `None` when the agent has an effort option of its own.
    pub(super) async fn set_meta_effort(
        self: &Arc<Self>,
        session: &Arc<Session>,
        value: &Value,
    ) -> Result<Option<Value>, RpcError> {
        let (model, tier) = {
            let meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            let raw = meta
                .config_options
                .as_deref()
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            let Some((model, levels, _)) = running(&meta, &raw) else {
                return Ok(None);
            };
            let tier = value
                .as_str()
                .filter(|v| levels.iter().any(|(l, _)| l == v))
                .ok_or_else(|| {
                    RpcError::invalid_params("Unsupported reasoning effort for this model")
                })?
                .to_owned();
            (model, tier)
        };
        self.forward_as(
            session,
            crate::rpc::method::SESSION_SET_MODEL,
            json!({"modelId": model, "_meta": {"reasoningEffort": tier}}),
            false,
        )
        .await?;
        let options = {
            let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            meta.effort_request = Some(tier);
            let mut options = meta.config_options.as_deref().cloned().unwrap_or(Value::Null);
            self::options(&meta, &mut options);
            options
        };
        self.save_meta_answered(session)?;
        Ok(Some(json!({"configOptions": options})))
    }
}
