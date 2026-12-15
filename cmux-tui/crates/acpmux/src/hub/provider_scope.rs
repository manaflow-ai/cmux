//! GitHub Copilot (OpenCode) and OpenRouter both run `opencode acp`, which lists every provider
//! OpenCode loaded: its own free `opencode/*` models and the person's custom providers beside the
//! harness's own. Each of these harnesses keeps only its own provider's models, so a pick from its
//! tab always runs that provider (the person's Mac, 2026-12-14: OpenCode 1.19.6 loaded no
//! `github-copilot` provider and the Copilot tab listed 87 `opencode/*` and 3 `morph-ultra/*`
//! models as Copilot's).

use serde_json::Value;

/// The model-id prefixes harness family `family` keeps, or None for a family that keeps all.
pub(super) fn prefixes(family: &str) -> Option<&'static [&'static str]> {
    match family {
        "github-copilot" => Some(&["github-copilot/", "github-copilot-enterprise/"]),
        "openrouter" => Some(&["openrouter/"]),
        _ => None,
    }
}

fn kept(prefixes: &[&str], id: &str) -> bool {
    prefixes.iter().any(|prefix| id.starts_with(prefix))
}

/// `config_options` and `models` (a `session/new` answer's or a chat's report) with every model
/// outside `family`'s provider removed: from the `model` option's choices and from
/// `models.availableModels`. Unchanged for a family that keeps all.
pub(super) fn scoped(
    family: &str,
    config_options: Option<&Value>,
    models: Option<&Value>,
) -> (Option<Value>, Option<Value>) {
    let Some(prefixes) = prefixes(family) else {
        return (config_options.cloned(), models.cloned());
    };
    let options = config_options.cloned().map(|mut options| {
        for option in options.as_array_mut().into_iter().flatten() {
            if option.get("id").and_then(Value::as_str) != Some("model") {
                continue;
            }
            if let Some(choices) = option.get_mut("options").and_then(Value::as_array_mut) {
                choices.retain(|choice| {
                    choice.get("value").and_then(Value::as_str).is_some_and(|id| kept(prefixes, id))
                });
            }
        }
        options
    });
    let models = models.cloned().map(|mut models| {
        if let Some(list) = models.get_mut("availableModels").and_then(Value::as_array_mut) {
            list.retain(|m| {
                m.get("modelId").and_then(Value::as_str).is_some_and(|id| kept(prefixes, id))
            });
        }
        models
    });
    (options, models)
}

/// The probe's failure for a `session/new` answer of `family` that lists models but none of its
/// own provider's. Never served as the harness's models.
///
/// GitHub Copilot reaches the probe only with its sign-in present: a signed-out one is refused
/// before it starts (`model_probe_efforts::setup_owed_refusal`). OpenCode 1.19.6 drops the
/// Copilot provider now and then with a valid sign-in (the person's Mac, 2026-12-15: 3 of 5 runs
/// listed 29 Copilot models, later runs "Provider not found"), so a login cannot fix it: the
/// failure is worded as transient (`recovery::probe_needs_person` reads it as no refusal), the
/// probe retry runs again within its bound, and Copilot's models appear once OpenCode loads them.
/// OpenRouter reads as its connection owed.
pub(super) fn none_of_its_own(family: &str, session_new: &Value) -> Option<String> {
    let refusal = match family {
        "github-copilot" => {
            "GitHub Copilot listed no models yet: OpenCode could not load its Copilot provider."
        }
        "openrouter" => "Connect OpenRouter in Models",
        _ => return None,
    };
    let (options, models) =
        scoped(family, session_new.get("configOptions"), session_new.get("models"));
    let has =
        |value: Option<&Value>| value.and_then(Value::as_array).is_some_and(|a| !a.is_empty());
    let option_has = options.as_ref().and_then(Value::as_array).is_some_and(|options| {
        options
            .iter()
            .any(|o| o.get("id").and_then(Value::as_str) == Some("model") && has(o.get("options")))
    });
    let models_has = has(models.as_ref().and_then(|m| m.get("availableModels")));
    (!option_has && !models_has).then(|| refusal.to_owned())
}

/// `agent`'s family from the config when it can be read without waiting, else its own id (the
/// built-in `github-copilot` and `openrouter` harnesses are named for their family).
pub(super) fn family_of(
    config: &tokio::sync::RwLock<crate::config::Config>,
    agent: &str,
) -> String {
    config
        .try_read()
        .ok()
        .and_then(|cfg| cfg.harnesses.get(agent).map(|p| crate::config::derive_family(agent, p)))
        .unwrap_or_else(|| agent.to_owned())
}

/// [`scoped`] for harness `agent`, its family read from `config` ([`family_of`]).
pub(super) fn scope_for(
    config: &tokio::sync::RwLock<crate::config::Config>,
    agent: &str,
    config_options: Option<&Value>,
    models: Option<&Value>,
) -> (Option<Value>, Option<Value>) {
    scoped(&family_of(config, agent), config_options, models)
}

/// A kept list (the disk copy) of a harness of `family` with every model outside its provider
/// removed, with their levels and Speed marks: a copy kept before scoping lists them no more.
pub(super) fn scope_list(family: &str, list: &mut crate::live_models::AcpModelList) {
    let Some(prefixes) = prefixes(family) else { return };
    list.models.retain(|(id, _)| kept(prefixes, id));
    list.efforts.retain(|id, _| kept(prefixes, id));
    list.fast.retain(|id, _| kept(prefixes, id));
}
