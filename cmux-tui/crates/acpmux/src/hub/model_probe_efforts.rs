//! Part of `Hub`; see `hub/mod.rs`. The reasoning levels of every model a probe's harness lists,
//! for a harness that names a model's levels only once that model is selected.
//!
//! OpenCode 1.19 lists every model in one `model` config option and adds its `effort` option
//! (category `thought_level`) for the selected model alone: its default (`opencode/big-pickle`)
//! has none, so a probe that read only `session/new` showed no levels for any OpenCode model
//! (the person, 2026-12-13: "model evfforts don't show up for some rason for opencode"). The probe
//! selects each listed model on its own throwaway session and keeps the levels the answer names.
//! Selecting a model there runs nothing and writes nothing of the person's (checked on
//! `opencode acp` 1.19.6 with its state in a temporary home). Pi (pi-acp 0.0.36) names the levels
//! of its running model alone the same way: Opus 5.5 low to max, Opus 4.x and Haiku 4.5 `off` and
//! `minimal` besides.

use serde_json::{Value, json};
use std::collections::{HashMap, HashSet, VecDeque};
use std::time::Duration;
use tokio::time::Instant;

use super::early_options::EarlyOptions;

/// The agent programs whose effort option follows the selected model and whose model switch is
/// only that session's: OpenCode (and every provider harness it runs: GitHub Copilot, OpenRouter,
/// whatever family their profile declares), Pi through pi-acp (whose RPC `set_model` saves no
/// default), the bundled Ollama agent (`ollama/agent.rs`), and DeepSeek (`dsh acp`, whose `session/set_config_option` is per-session and writes
/// no saved default). Another agent's switch may be the person's saved default, so an agent is
/// added here only once that is checked.
const PER_MODEL_FAMILIES: [&str; 4] = ["opencode", "pi", "deepseek", "ollama"];

/// The longest the walk runs, inside the probe's own 50 s bound: about 60 selections a second
/// were measured, so a few hundred models fit with room for a slow machine.
// timeout: a bounded background walk; past it the probe keeps the levels read so far.
const WALK_BUDGET: Duration = Duration::from_secs(20);

/// The longest one selection waits for its answer.
// timeout: one unanswered selection must not hold the whole walk; the model keeps no levels.
const STEP_TIMEOUT: Duration = Duration::from_secs(5);

/// Whether `family` names a model's levels only once that model is selected.
pub(super) fn walks_models(family: &str) -> bool {
    PER_MODEL_FAMILIES.contains(&family)
}

/// Whether the probe of harness `name` running `profile` walks its models: what the profile runs
/// decides, not the family it declares (OpenRouter's is `openrouter` and runs `opencode acp`; the
/// 2026-12-13 live sweep found its 217 models with levels all shown without any).
pub(super) fn probe_walks(name: &str, profile: &crate::config::HarnessProfile) -> bool {
    walks_models(&crate::config::base_agent(name, profile))
}

/// The probe's refusal for an agent of `family` whose `session/new` answer lists no model: oh-my-pi
/// (omp 19.6.0) with no provider signed in answers with only its mode and thinking options, and
/// its "use existing local credentials" method makes it look signed in (a Nightly read "No models
/// yet" with nothing to press, 2026-12-14). Worded as a sign-in refusal (`probe_needs_person`), so
/// the picker offers its Sign In (`omp login`). Hermes Agent 1.0.4 with no provider set up answers
/// the same way (only its edit-approval and reasoning options, scratch HOME 2026-12-14): its
/// `hermes model` is owed. Prime Agent (prime-agent 0.4, scratch HOME 2026-12-14) with no provider
/// lists one model, Prime Inference's default, whose every prompt is refused: with no Prime sign-in
/// on file (`signed_in_on_file`, its own `prime-agent` only) and nothing but Prime Inference
/// listed, its `/login` is owed (another provider's key in its environment lists that provider's
/// models too). Only these and Muse: another agent may list its models later or not at all.
pub(super) fn no_provider_refusal(
    family: &str,
    session_new: &Value,
    signed_in_on_file: Option<bool>,
) -> Option<String> {
    if family == "prime" {
        let signed_out = signed_in_on_file == Some(false);
        return (signed_out && lists_only_prime_inference(session_new)).then(|| {
            "Authentication required: Prime Agent has no model provider signed in. Run \
             `prime-agent` and sign in with /login."
                .to_owned()
        });
    }
    let refusal = match family {
        "omp" => "oh-my-pi has no model provider signed in. Run `omp login`.",
        "hermes" => "Hermes has no model provider set up. Run `hermes model`.",
        "muse" | "muse-code" => "Muse Code is not signed in. Run `muse login`.",
        // Not running is no sign-in owed: read as one, it refuses the chat that starts Ollama.
        "ollama" if signed_in_on_file != Some(false) => {
            return (!session_new_has_models(session_new))
                .then(|| "Ollama is not running. A chat starts it.".to_owned());
        }
        "ollama" => "Ollama has no model that can use tools. Sign in to use its cloud models.",
        _ => return None,
    };
    (!session_new_has_models(session_new)).then(|| format!("Authentication required: {refusal}"))
}

/// Whether a probe's `session/new` answer reported at least one model in either `configOptions`
/// (`id == "model"`) or `models.availableModels`.
fn session_new_has_models(session_new: &Value) -> bool {
    let options = session_new.get("configOptions").and_then(Value::as_array);
    let has_model_option = options.is_some_and(|o| {
        o.iter().any(|o| {
            o.get("id").and_then(Value::as_str) == Some("model")
                && !crate::model_catalog::choices(o).is_empty()
        })
    });
    let has_models = session_new
        .get("models")
        .and_then(|m| m.get("availableModels"))
        .and_then(Value::as_array)
        .is_some_and(|m| !m.is_empty());
    has_model_option || has_models
}

/// A signed-in Antigravity probe that returned zero models (e.g. `agy` answered before its
/// keychain/network check completed) is a transient failure that should retry via `probe_retry`,
/// never be treated as a completed empty probe stuck on "No models yet".
pub(super) fn antigravity_empty_retryable(
    family: &str,
    session_new: &Value,
    signed_in_on_file: Option<bool>,
) -> Option<&'static str> {
    (family == "antigravity"
        && signed_in_on_file == Some(true)
        && !session_new_has_models(session_new))
    .then_some("Antigravity returned no models yet")
}

/// The probe's refusal for an agent of `family` whose `session/new` was refused with `message`,
/// when that refusal is its own sign-in in words the shared reading (`probe_wants_sign_in`) keeps
/// for a provider's key: Gemini CLI with no login answers "Gemini API key is missing or not
/// configured." (gemini 0.x, scratch HOME 2026-12-14), which `gemini`'s own Google sign-in clears,
/// where the same words from another agent's Gemini provider ask for a key in Models. Only with no
/// Gemini sign-in on file (`signed_in_on_file`: none, or a wrapper's own).
pub(super) fn signed_out_refusal(
    family: &str,
    message: &str,
    signed_in_on_file: Option<bool>,
) -> Option<String> {
    let lower = message.to_ascii_lowercase();
    // With `NO_BROWSER=true`, Gemini CLI rejects stale/invalid cached OAuth creds with
    // "Manual authorization is required..." or "Failed to authenticate with user code."
    // even while `oauth_creds.json` is still on disk (`signed_in_on_file == Some(true)`).
    let gemini_manual_auth = family == "gemini"
        && (lower.contains("manual authorization is required")
            || lower.contains("failed to authenticate with user code"));
    let gemini_missing_key = family == "gemini"
        && signed_in_on_file != Some(true)
        && lower.contains("gemini api key is missing");
    (gemini_manual_auth || gemini_missing_key).then(|| {
        "Authentication required: Gemini CLI is not signed in. Run `gemini` and sign in with \
         Google."
            .to_owned()
    })
}

/// Whether Prime Agent's `session/new` answer lists models of Prime Inference alone (each choice
/// a `["provider","model"]` pair), or none: what it offers with no provider signed in.
fn lists_only_prime_inference(session_new: &Value) -> bool {
    let Some(option) = session_new
        .get("configOptions")
        .and_then(Value::as_array)
        .and_then(|o| o.iter().find(|o| o.get("id").and_then(Value::as_str) == Some("model")))
    else {
        return true;
    };
    crate::model_catalog::choices(option).into_iter().all(|(id, _)| {
        serde_json::from_str::<Vec<String>>(&id)
            .is_ok_and(|pair| pair.first().map(String::as_str) == Some("prime-inference"))
    })
}

/// Whether harness `family` running `program` (its profile's environment `env`) is signed in by
/// the files and keys acpmux reads (`agent_files::file_auth`). None: `program` is not the agent's
/// own (a wrapper may sign it in elsewhere), so the files say nothing.
pub(super) fn signed_in_on_file(
    family: &str,
    program: Option<&std::path::Path>,
    env: &std::collections::BTreeMap<String, String>,
) -> Option<bool> {
    use crate::harness_health::agent_files;
    if family == crate::ollama::PROFILE {
        // Its server says, not a file: signed out only when it runs with nothing to run.
        let env = crate::login_env::effective_for(Some(family), env);
        return match crate::ollama::auth(&env)?.0 {
            crate::harness_health::Auth::SignedIn => Some(true),
            crate::harness_health::Auth::SignedOut => Some(false),
            _ => None,
        };
    }
    let program = program?.file_name()?.to_string_lossy().to_lowercase();
    if !agent_files::own_program(family, &program) {
        return None;
    }
    let env = crate::login_env::effective_for(Some(family), env);
    Some(
        agent_files::file_auth(family, &program, &env)
            .is_some_and(|(auth, _)| auth == crate::harness_health::Auth::SignedIn),
    )
}

/// OpenClaw before `openclaw onboard` (no `openclaw.json`), GitHub Copilot (OpenCode) without a
/// `github-copilot` sign-in, native Copilot CLI without a Copilot sign-in, and Muse or DeepSeek with
/// none of their sign-ins (cmux#84290: Muse read "No models yet", DeepSeek listed a model no
/// prompt could use): refused before the
/// probe starts, as the setup/sign-in owed, so the picker offers Log In immediately instead of
/// retrying as Checking. `program`: the harness's own program; `env`: its profile's environment.
pub(super) fn setup_owed_refusal(
    family: &str,
    program: Option<&std::path::Path>,
    env: &std::collections::BTreeMap<String, String>,
) -> Option<String> {
    let refusal = match family {
        "openclaw" => {
            "Authentication required: OpenClaw is not set up yet. Run `openclaw onboard`."
        }
        "github-copilot" => {
            "Authentication required: GitHub Copilot is not signed in. Run `opencode auth login --provider github-copilot`."
        }
        "copilot" | "github-copilot-cli" => {
            "Authentication required: GitHub Copilot CLI is not signed in. Run `copilot login`."
        }
        // Muse, DeepSeek and Hermes keep every sign-in where `file_auth` reads it (its module
        // docs). Prime Agent does not (another provider's key lists its models): its probe answer
        // decides (`no_provider_refusal`).
        "muse" | "muse-code" => {
            "Authentication required: Muse Code is not signed in. Run `muse login`."
        }
        "omp" => {
            "Authentication required: oh-my-pi has no model provider signed in. Run `omp login`."
        }
        "kiro" => "Authentication required: Kiro is not signed in. Run `kiro-cli login`.",
        "pi" => {
            "Authentication required: Pi has no model provider signed in. Run `pi-acp --terminal-login`."
        }
        "grok" => "Authentication required: Grok is not signed in. Run `grok login --device-auth`.",
        "deepseek" => {
            "Authentication required: DeepSeek is not signed in. Run `dsh web` and sign in."
        }
        "hermes" => {
            "Authentication required: Hermes has no model provider set up. Run `hermes model`."
        }
        "gemini" => {
            "Authentication required: Gemini CLI is not signed in. Run `gemini` and sign in with \
             Google."
        }
        _ => return None,
    };
    let program = program?.file_name()?.to_string_lossy().to_lowercase();
    let env = crate::login_env::effective_for(Some(family), env);
    let (auth, _) = crate::harness_health::agent_files::file_auth(family, &program, &env)?;
    (auth == crate::harness_health::Auth::SignedOut).then(|| refusal.to_owned())
}

/// The model ids `session/new` lists in its `model` option, except the one it runs now (its
/// levels are already in the answer).
fn listed_models(config_options: &[Value]) -> Vec<String> {
    let Some(option) =
        config_options.iter().find(|o| o.get("id").and_then(Value::as_str) == Some("model"))
    else {
        return Vec::new();
    };
    let current = option.get("currentValue").and_then(Value::as_str);
    crate::model_catalog::choices(option)
        .into_iter()
        .map(|(id, _)| id)
        .filter(|id| Some(id.as_str()) != current)
        .collect()
}

/// OpenCode can discover providers after answering session/new. Take a
/// complete expansion from this probe, never a union of different lists.
/// Keep the opening selection, its effort and all other options unchanged.
fn discovered_models(initial: &mut Value, options: &[Value]) -> Vec<String> {
    let Some(latest) = options.iter().find(|o| o["id"] == "model") else {
        return Vec::new();
    };
    let Some(original) = initial
        .get_mut("configOptions")
        .and_then(Value::as_array_mut)
        .and_then(|opts| opts.iter_mut().find(|o| o["id"] == "model"))
    else {
        return Vec::new();
    };
    if original.get("options") == latest.get("options") {
        return Vec::new();
    }
    let ids = |o: &Value| crate::model_catalog::choices(o).into_iter().map(|(id, _)| id);
    let known: HashSet<_> = ids(original).collect();
    let next: Vec<_> = ids(latest).collect();
    let all: HashSet<_> = next.iter().collect();
    if known.is_empty()
        || all.len() <= known.len()
        || all.len() != next.len()
        || !known.iter().all(|id| all.contains(id))
    {
        return Vec::new();
    }
    let Some(choices) = latest.get("options").filter(|v| v.is_array()) else {
        return Vec::new();
    };
    let Some(old) = original.as_object_mut() else { return Vec::new() };
    old.insert("options".into(), choices.clone());
    next.into_iter().filter(|id| !known.contains(id)).collect()
}

/// Check each model at most once, including any discovered during the
/// walk. An unavailable effort never discards the models already listed.
async fn walk(
    child: &crate::agent::ChildAgent,
    session_new: &mut Value,
    updates: Option<&EarlyOptions>,
    deadline: Instant,
) -> HashMap<String, Vec<String>> {
    let mut out = HashMap::new();
    let Some(session) = session_new.get("sessionId").and_then(Value::as_str).map(str::to_owned)
    else {
        return out;
    };
    let Some(options) = session_new.get("configOptions").and_then(Value::as_array) else {
        return out;
    };
    let mut pending: VecDeque<_> = listed_models(options).into();
    let until = deadline.min(Instant::now() + WALK_BUDGET);
    loop {
        if let Some(options) = updates.and_then(|u| u.take_for(&session)) {
            pending.extend(discovered_models(session_new, &options));
        }
        let Some(model) = pending.pop_front() else { break };
        let now = Instant::now();
        if now >= until {
            tracing::debug!(learned = out.len(), "model effort walk stopped at its budget");
            break;
        }
        let asked = child.request(
            crate::rpc::method::SESSION_SET_CONFIG_OPTION,
            json!({"sessionId": session, "configId": "model", "value": model}),
        );
        let Ok(Ok(answer)) = tokio::time::timeout_at(until.min(now + STEP_TIMEOUT), asked).await
        else {
            continue;
        };
        let Some(answered) = answer.get("configOptions").and_then(Value::as_array) else {
            continue;
        };
        if updates.is_some()
            && answered.iter().any(|o| o["id"] == "model" && o["currentValue"] == model)
        {
            pending.extend(discovered_models(session_new, answered));
        }
        if let Some((selected, levels)) =
            crate::model_catalog::option_efforts(answered, answer.get("models"))
            && selected == model
        {
            out.insert(model, levels);
        }
    }
    out
}

/// Per-model reasoning levels and Fast switches beyond `session/new`: Cursor returns every model's
/// `configOptions` in one read-only `cursor/list_available_models` RPC (never calling
/// `session/set_config_option`, which persists to `cli-config.json`); OpenCode and Pi walk each
/// listed model on the throwaway session.
pub(super) async fn collect(
    family: &str,
    walks: bool,
    child: &crate::agent::ChildAgent,
    session_new: &mut Value,
    updates: Option<&EarlyOptions>,
    deadline: Instant,
) -> (HashMap<String, Vec<String>>, HashMap<String, bool>) {
    if family == "cursor" {
        return cursor_catalog(child).await;
    }
    if walks {
        return (walk(child, session_new, updates, deadline).await, Default::default());
    }
    Default::default()
}

/// Each Cursor model's reasoning levels and Fast switch from `cursor/list_available_models`
/// (cursor-agent 2026.12.10, signed in, 2026-12-14). One read-only RPC returns every model's
/// `configOptions` without calling `session/set_config_option` (which would overwrite the
/// person's saved default in `cli-config.json`).
pub(super) async fn cursor_catalog(
    child: &crate::agent::ChildAgent,
) -> (HashMap<String, Vec<String>>, HashMap<String, bool>) {
    let asked = child.request("cursor/list_available_models", json!({}));
    let Ok(Ok(answer)) = tokio::time::timeout(STEP_TIMEOUT, asked).await else {
        return Default::default();
    };
    parse_cursor_catalog(&answer)
}

fn parse_cursor_catalog(response: &Value) -> (HashMap<String, Vec<String>>, HashMap<String, bool>) {
    let Some(models) = response.get("models").and_then(Value::as_array) else {
        return Default::default();
    };
    let mut efforts = HashMap::new();
    let mut fast_rows = Vec::with_capacity(models.len());
    for model in models {
        let Some(id) = model.get("value").and_then(Value::as_str).filter(|s| !s.is_empty()) else {
            continue;
        };
        let opts =
            model.get("configOptions").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
        if let Some(effort_id) = crate::model_catalog::effort_option_id(opts)
            && let Some(option) = opts
                .iter()
                .find(|o| o.get("id").and_then(Value::as_str) == Some(effort_id.as_str()))
        {
            let levels: Vec<String> =
                crate::model_catalog::choices(option).into_iter().map(|(value, _)| value).collect();
            if !levels.is_empty() {
                efforts.insert(id.to_owned(), levels);
            }
        }
        fast_rows.push((id.to_owned(), opts.iter().any(super::meta_fast::is_speed)));
    }
    let fast = if fast_rows.iter().any(|(_, has)| *has) {
        fast_rows.into_iter().collect()
    } else {
        HashMap::new()
    };
    (efforts, fast)
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "model_probe_efforts_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "model_probe_signed_out_tests.rs"]
mod signed_out_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "model_probe_picker_contract_tests.rs"]
mod picker_contract_tests;
