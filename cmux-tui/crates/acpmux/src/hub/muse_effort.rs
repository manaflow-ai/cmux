//! Muse Code 1.4 exposes mode and model over ACP, but takes reasoning effort
//! only as a host setting. Keep this fallback scoped to the native CLI.
use super::*;
use cmux_json::JsonSet as _;

const LEVELS: &[&str] = &["minimal", "low", "medium", "high", "xhigh", "max"];

// Muse's model catalog reasoning_effort_variants, ordered for the picker.
// Unknown models and a future native ACP effort option stay agent-owned.
fn levels(model: &str) -> Option<&'static [&'static str]> {
    match model {
        "muse-wonder-1.0"
        | "muse-wonder-full-1.0"
        | "muse-ember-1.1"
        | "muse-ember-1.0"
        | "muse-spark-1.3" => Some(LEVELS),
        "muse-spark-1.2" => LEVELS.get(..5),
        _ => None,
    }
}

pub(super) fn native(argv: &[String]) -> bool {
    argv.first().and_then(|p| std::path::Path::new(p).file_name()).is_some_and(|p| p == "muse")
        && argv.get(1).is_some_and(|s| s == "acp")
        && !argv.iter().any(|s| s.contains("reasoning_effort=") || s == "--no-session-log")
}

pub(super) fn catalog(models: &mut [Value]) {
    for model in models {
        if model.get("efforts").is_none()
            && let Some(choices) = model["id"].as_str().and_then(levels)
        {
            model.set("efforts", json!(choices));
            model.set("defaultEffort", json!("high"));
        }
    }
}

pub(super) fn start(argv: &[String], model: Option<&str>, tier: &str) -> bool {
    native(argv) && model.and_then(levels).is_some_and(|choices| choices.contains(&tier))
}

pub(super) fn at_spawn(argv: &mut Vec<String>, meta: &SessionMeta) {
    if native(argv)
        && let Some(tier) = meta.effort_request.as_deref()
        && LEVELS.contains(&tier)
        && current_model(meta).is_none_or(|model| levels(&model).is_some_and(|l| l.contains(&tier)))
    {
        argv.extend(["--config".into(), format!("reasoning_effort=\"{tier}\"")]);
    }
}

pub(super) fn options(meta: &SessionMeta, value: &mut Value) {
    if !native(meta.spawn_argv.as_deref().unwrap_or(&meta.harness_argv)) {
        return;
    }
    let Some(opts) = value.as_array_mut() else { return };
    if crate::model_catalog::effort_option_id(opts).is_some() {
        return;
    }
    let Some(choices) = opts
        .iter()
        .find(|o| o["id"] == "model")
        .and_then(|o| o["currentValue"].as_str())
        .and_then(levels)
    else {
        return;
    };
    let current =
        meta.effort_request.as_deref().filter(|tier| choices.contains(tier)).unwrap_or("high");
    let rows: Vec<_> = choices.iter().map(|tier| json!({"value":tier,"name":tier})).collect();
    opts.push(json!({"id":"effort","category":"thought_level","type":"select",
        "name":"Reasoning","currentValue":current,"options":rows,"_cmuxMuseStart":true}));
}

pub(super) fn synthetic(option: &Value) -> bool {
    option["id"] == "effort" && option["_cmuxMuseStart"] == true
}

impl Hub {
    pub(super) async fn set_muse_effort(
        self: &Arc<Self>,
        session: &Arc<Session>,
        value: &Value,
    ) -> Result<Option<Value>, RpcError> {
        let (options, changed) = {
            let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            if !native(meta.spawn_argv.as_deref().unwrap_or(&meta.harness_argv)) {
                return Ok(None);
            }
            let Some(mut options) = meta.config_options.as_deref().cloned() else {
                return Ok(None);
            };
            // Saved chats may predate the launch option.
            self::options(&meta, &mut options);
            let Some(option) =
                options.as_array_mut().and_then(|opts| opts.iter_mut().find(|o| synthetic(o)))
            else {
                return Ok(None);
            };
            let tier = value
                .as_str()
                .filter(|v| {
                    LEVELS.contains(v)
                        && option["options"]
                            .as_array()
                            .is_some_and(|rows| rows.iter().any(|r| r["value"] == *v))
                })
                .ok_or_else(|| RpcError::invalid_params("Unsupported Muse reasoning effort"))?;
            let changed = meta.effort_request.as_deref() != Some(tier);
            option.set("currentValue", value.clone());
            meta.effort_request = Some(tier.to_owned());
            meta.config_options = Some(options.clone().into());
            (options, changed)
        };
        self.save_meta_answered(session)?;
        let applied = if changed { self.apply_spawn_change(session).await } else { "now" };
        Ok(Some(json!({"configOptions":options,"applied":applied})))
    }
}
