//! The inference route chosen for a cmux model belongs to the chat. In particular, resuming
//! a trial must never turn its history into a shared-data request after the trial expires.
//! A local Claude process takes the header at spawn. The Cloud bridge takes ACP metadata.

use super::{BTreeMap, RpcError, Value};
use crate::byo_endpoint::{Kind, cmux_models_helper, is_cmux_models_url};
use crate::claude_cloud_auth::{HEADERS, TEAM_CLEARS, settings_args, team_settings_map};
use crate::config::{CLOUD_V2_PROFILE, CMUX_MODELS_PROFILE, HarnessKind, HarnessProfile};

/// Private session state, never a client-supplied env key or a child process variable.
/// Its presence also keeps the session out of a pool started without a selected route.
pub(crate) const KEY: &str = "ACPMUX_INFERENCE_MODE";
pub(crate) const FIELD: &str = "inferenceMode";
/// A fork through a non-cmux harness still carries the original chat's history. Keep the
/// selection private there and restore it if that history returns to a cmux model.
pub(crate) const HISTORY: &str = "ACPMUX_INFERENCE_HISTORY";

pub(crate) fn local_harness(harness: &str) -> bool {
    matches!(harness, CMUX_MODELS_PROFILE | "cmux-models")
}

fn cmux_harness(harness: &str) -> bool {
    local_harness(harness) || harness == CLOUD_V2_PROFILE
}

type Env = BTreeMap<String, String>;

fn checked(value: Option<&str>) -> Result<&str, RpcError> {
    match value {
        Some(mode @ ("free" | "free_zdr" | "zdr")) => Ok(mode),
        _ => Err(RpcError::invalid_params("invalid cmux inference mode")),
    }
}

pub(crate) fn requested(meta: Option<&Value>) -> Result<Option<&str>, RpcError> {
    meta.and_then(|m| m.get(FIELD)).map(|v| checked(v.as_str())).transpose()
}

pub(crate) fn record(
    env: &mut Env,
    harness: Option<&str>,
    meta: Option<&Value>,
) -> Result<(), RpcError> {
    if let Some(mode) = requested(meta)? {
        if !harness.is_some_and(cmux_harness) {
            return Err(RpcError::invalid_params("inferenceMode requires a cmux model"));
        }
        env.insert(KEY.to_owned(), mode.to_owned());
    }
    Ok(())
}

pub(crate) fn stored(env: &Env) -> Option<&str> {
    env.get(KEY).or_else(|| env.get(HISTORY)).map(String::as_str)
}

/// A local process already has its route in the launch settings. Cloud expects the same
/// choice in ACP, including for older pickers that only send the new model id.
pub(crate) fn model_change<'a>(
    env: &'a Env,
    harness: &str,
    requested: Option<&'a str>,
) -> Result<Option<&'a str>, RpcError> {
    let prior = stored(env);
    if let Some(mode) = requested {
        checked(Some(mode))?;
        if !cmux_harness(harness)
            || prior.is_some_and(|saved| saved != mode)
            || (prior.is_none() && harness != CLOUD_V2_PROFILE)
        {
            return Err(RpcError::invalid_params("Start a new chat to change the inference mode."));
        }
    }
    if harness == CLOUD_V2_PROFILE {
        return prior.or(requested).map(|mode| checked(Some(mode))).transpose();
    }
    Ok(None)
}

/// A guarded receive discards all process variables. Rebuild only the typed choice.
pub(crate) fn for_transfer(env: &Env, harness: &str) -> Result<Env, RpcError> {
    if let Some(mode) = stored(env) {
        checked(Some(mode))?;
        if env.contains_key(KEY) != cmux_harness(harness)
            || (env.contains_key(HISTORY) && env.contains_key(KEY))
        {
            return Err(RpcError::invalid_params("invalid inference mode for the moved chat"));
        }
    }
    Ok(inherited(env, harness))
}

/// Keep only this choice. No other session env (workspace, credentials or one-shot
/// hooks) is copied here. Only a cmux harness ever gets the corresponding header.
pub(crate) fn inherited(parent: &Env, to: &str) -> Env {
    stored(parent).map(|mode| for_harness(mode, to)).unwrap_or_default()
}

/// A validated selection from a chat summary or a scrubbed move carries no launch settings.
pub(crate) fn for_harness(mode: &str, harness: &str) -> Env {
    let key = if cmux_harness(harness) { KEY } else { HISTORY };
    Env::from([(key.to_owned(), mode.to_owned())])
}

/// No pick may relabel a conversation's history, even after an intermediate fork
/// to another provider. An unmarked parent may contain older ZDR turns.
pub(crate) fn fork(parent: &Env, to: &str, env: &mut Env) -> Result<(), RpcError> {
    if let Some(request) = stored(env)
        && (!cmux_harness(to) || stored(parent).map_or(request == "free", |prior| prior != request))
    {
        return Err(RpcError::invalid_params("Start a new chat to change the inference mode."));
    }
    env.extend(inherited(parent, to));
    Ok(())
}

/// The picker and the spawn check must agree even when a custom endpoint uses a builtin name.
pub(crate) fn local_router<'a>(harness: &str, profile: &'a HarnessProfile) -> Option<&'a str> {
    if !local_harness(harness) {
        return None;
    }
    profile.env.get("ANTHROPIC_BASE_URL").map(String::as_str).filter(|url| is_cmux_models_url(url))
}

pub(crate) fn apply(
    env: &Env,
    harness: &str,
    profile: &mut HarnessProfile,
) -> Result<(), RpcError> {
    // Check the resolved destination after applying account, chat and workspace routes.
    // A custom profile may have the same name as the builtin one.
    let unavailable =
        || RpcError::invalid_params("the selected cmux inference route is unavailable");
    let router = local_router(harness, profile);
    // prepare_chief_route clears this marker before binding a built-in Chief or
    // compactor to its owning app. Ordinary profiles cannot opt into that path.
    let owner_bound =
        cfg!(unix) && profile.env.contains_key(crate::config::chief_builtins::cloud::OWNER_MODEL);
    let Some(mode) = env.get(KEY) else {
        // A Chief using its existing owner route has no interactive picker.
        if owner_bound {
            return Ok(());
        }
        // A missing choice must never inherit a server default with different billing or privacy.
        if router.is_some() {
            return Err(RpcError::invalid_params(
                "Choose an inference mode for this cmux model. In the CLI, pass --inference-mode free, free_zdr, or zdr.",
            ));
        }
        return Ok(());
    };
    let mode = checked(Some(mode))?;
    if harness == CLOUD_V2_PROFILE {
        return Ok(());
    }
    if profile.kind != HarnessKind::ClaudeStdio
        || Kind::of_env(&profile.env) != Some(Kind::Anthropic)
    {
        return Err(unavailable());
    }
    let base = router.ok_or_else(unavailable)?;
    let headers = format!("x-cmux-inference-mode: {mode}");
    // Claude reads settings files over its environment. Pin the same route in its final
    // inline flag so a saved gateway, personal key or project header cannot override it.
    // Do not read a settings file into argv. cmux profiles always have an inline helper.
    let (mut rest, flag) = settings_args(&profile.argv);
    let flag: serde_json::Map<String, Value> =
        flag.and_then(|raw| serde_json::from_str(&raw).ok()).ok_or_else(unavailable)?;
    let helper = flag.get("apiKeyHelper").and_then(Value::as_str).ok_or_else(unavailable)?;
    // An interactive chat after daemon handoff still requires a mode above, even though
    // the restored endpoint uses the owning app's socket and issuer like a Chief launch.
    #[cfg(unix)]
    let owner_bound = owner_bound
        || (harness == CMUX_MODELS_PROFILE
            && crate::config::chief_builtins::handoff::matches_restored_model(base, helper));
    let helper = if owner_bound {
        // Preserve the app socket and issuer when switching the mint's purpose.
        format!("{helper} --inference")
    } else {
        inference_helper(helper).ok_or_else(unavailable)?
    };
    // Only the pinned endpoint requires a mode. Older routers ignore the header on
    // /v1/messages and could silently retain a private chat. They must return 404 here.
    let base = format!("{}/pinned", base.trim().trim_end_matches('/'));
    let pair =
        [("ANTHROPIC_BASE_URL".into(), base.clone()), ("ANTHROPIC_API_KEY".into(), String::new())];
    let mut settings = team_settings_map(Some(&flag), &pair, &headers);
    settings.insert("apiKeyHelper".into(), Value::String(helper));
    let at = rest.iter().position(|a| a == "--").unwrap_or(rest.len());
    rest.splice(at..at, ["--settings".into(), Value::Object(settings).to_string()]);
    profile.argv = rest;
    // The command builder removes inherited credentials, except those the resolved
    // profile still sets. Remove account/family defaults before that pass.
    for name in TEAM_CLEARS.into_iter().chain(["ANTHROPIC_API_KEY"]) {
        profile.env.remove(name);
    }
    profile.env.insert("ANTHROPIC_BASE_URL".into(), base);
    profile.env.insert(HEADERS.into(), headers);
    Ok(())
}

/// The exact command generated by cmux (including its shell quoting). Upgrade an older
/// Settings profile in memory, without editing its file or accepting a custom command.
fn inference_helper(command: &str) -> Option<String> {
    let old = command.strip_suffix(" --inference").unwrap_or(command);
    let path = old.strip_prefix('\'')?.strip_suffix("' auth token")?.replace("'\\''", "'");
    let helper = cmux_models_helper(&path);
    (helper.strip_suffix(" --inference") == Some(old)
        && (std::path::Path::new(&path).file_name()? == "cmux"
            || std::ffi::OsStr::new(&path) == crate::login_env::cmux_cli()))
    .then_some(helper)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "session_env_inference_tests.rs"]
mod tests;
