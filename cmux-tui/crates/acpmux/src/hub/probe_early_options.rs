//! Part of `Hub`; see `hub/mod.rs`. Config options an agent names in a `config_option_update`
//! while its session starts, kept for the probe's `session/new` answer.
//!
//! Kiro 3.9.0, signed in, answers `session/new` with its mode and settings options but no `model`
//! option and no `models`: it names its models in a `config_option_update` it sends just before
//! that answer (checked live 2026-12-14: `auto`, `claude-sonnet-4.5`, … 8 models). The probe read
//! only the answer, so the picker had no Kiro model at all. An option the update names and the
//! answer lacks joins the answer; one the answer names keeps the answer's own definition.

use cmux_tui_util::sort::SliceSortErased as _;
use serde_json::Value;
use std::sync::{Arc, Mutex};

/// The options of the last `config_option_update` the probe's agent sent, shared with its tap.
#[derive(Clone, Default)]
pub(super) struct EarlyOptions(Arc<Mutex<Option<ReportedOptions>>>);

struct ReportedOptions {
    session: Option<String>,
    options: Vec<Value>,
}

impl EarlyOptions {
    /// Notes one `session/update` notification's `params`.
    pub(super) fn note(&self, params: &Value) {
        let update = &params["update"];
        if update["sessionUpdate"].as_str() != Some("config_option_update") {
            return;
        }
        if let Some(options) = update["configOptions"].as_array() {
            *self.0.lock().unwrap_or_else(|e| e.into_inner()) = Some(ReportedOptions {
                session: params.get("sessionId").and_then(Value::as_str).map(str::to_owned),
                options: options.clone(),
            });
        }
    }

    /// A provider discovered after session/new may send its options while
    /// the probe is checking effort levels. Only take this session's update.
    pub(super) fn take_for(&self, session: &str) -> Option<Vec<Value>> {
        let update = self.0.lock().unwrap_or_else(|e| e.into_inner()).take()?;
        (update.session.as_deref() == Some(session)).then_some(update.options)
    }

    /// `session_new` with each option the agent named in an update and its answer lacks.
    pub(super) fn into_answer(&self, mut session_new: Value) -> Value {
        // The reader can already have tapped the notification that follows
        // session/new. Leave it available for the first effort walk step,
        // even when both messages carry a model option.
        let early = {
            let seen = self.0.lock().unwrap_or_else(|e| e.into_inner());
            let Some(update) = seen.as_ref() else { return session_new };
            if let Some(id) = update.session.as_deref()
                && session_new.get("sessionId").and_then(Value::as_str) != Some(id)
            {
                return session_new;
            }
            update.options.clone()
        };
        if early.is_empty() {
            return session_new;
        }
        let Some(answer) = session_new.as_object_mut() else {
            return session_new;
        };
        let id = |o: &Value| o.get("id").and_then(Value::as_str).map(str::to_owned);
        let entry = answer.entry("configOptions").or_insert_with(|| Value::Array(Vec::new()));
        if entry.is_null() {
            *entry = Value::Array(Vec::new());
        }
        let Some(options) = entry.as_array_mut() else {
            return session_new;
        };
        let named: Vec<String> = options.iter().filter_map(id).collect();
        options.extend(early.into_iter().filter(|o| id(o).is_some_and(|i| !named.contains(&i))));
        session_new
    }
}

/// SIGKILL to a probe's process group (its agent leads one, `agent/command.rs`) when the probe
/// is dropped before it ended its agent itself.
#[cfg(unix)]
pub(in crate::hub) struct EndGroupOnDrop(pub(in crate::hub) Option<i32>);

#[cfg(unix)]
impl EndGroupOnDrop {
    /// The probe ended its agent: nothing is left to signal, and the group id may be reused.
    pub(in crate::hub) fn disarm(&mut self) {
        self.0 = None;
    }
}

#[cfg(unix)]
impl Drop for EndGroupOnDrop {
    fn drop(&mut self) {
        // Never group 0 or 1: those name this daemon's own group and every process.
        if let Some(group) = self.0.filter(|g| *g > 1) {
            // SAFETY: killpg takes a process group id and a signal; the group is the probe's
            // agent's, which the probe has not ended (or this was disarmed).
            unsafe {
                libc::killpg(group, libc::SIGKILL);
            }
        }
    }
}

/// Injects the active cmux Models OpenRouter connection's `OPENROUTER_API_KEY` into a probe's
/// environment when the profile itself does not carry one, matching `route_switch.rs`.
/// Without this, `agent::harness_command` refuses every `openrouter` probe with
/// "Connect OpenRouter in Models" even after the user connects OpenRouter in Settings > Models.
pub(super) fn apply_openrouter_route_env(
    dir: Option<&std::path::Path>,
    state: &std::path::Path,
    env: &mut std::collections::BTreeMap<String, String>,
) {
    if env.contains_key("OPENROUTER_API_KEY") {
        return;
    }
    let bindings = crate::routes::bindings(state);
    let Some(id) = crate::routes::automatic_connection(dir, &bindings, "openrouter") else {
        return;
    };
    let Ok(route) = crate::routes::find(dir, &id) else {
        return;
    };
    if let Ok(route_env) = crate::routes::env_for(&route, "openrouter", state) {
        crate::routes::apply(env, &route_env);
    }
}

/// Returns the active added Antigravity account home (`GEMINI_HOME`) that a model probe should
/// query when the profile itself does not pin `GEMINI_HOME`: the explicit family/global default
/// subscription route if enabled, else the first enabled signed-in Antigravity subscription route
/// when the native `~/.gemini` store has no OAuth token or API key on file.
pub(super) fn active_antigravity_account_home(
    dir: Option<&std::path::Path>,
    state: &std::path::Path,
    env: &std::collections::BTreeMap<String, String>,
) -> Option<String> {
    if env.get("GEMINI_HOME").is_some_and(|v| !v.is_empty()) {
        return None;
    }
    let bindings = crate::routes::bindings(state);
    if let Some(id) = bindings.families.get("antigravity").or(bindings.global.as_ref())
        && let Ok(route) = crate::routes::find(dir, id)
        && !route.file.disabled
        && route.file.kind == crate::routes::RouteKind::DirectSubscription
        && route.serves("antigravity")
        && let Some(home) = route.file.account_home.filter(|h| !h.is_empty())
    {
        return Some(home);
    }
    let native_env = crate::login_env::effective_for(Some("antigravity"), env);
    let has_native_key = native_env.get("GEMINI_API_KEY").is_some_and(|v| !v.trim().is_empty());
    if has_native_key || crate::server::accounts::antigravity_login(None).signed_in {
        return None;
    }
    let order = |id: &str| {
        bindings.connection_order.iter().position(|entry| entry == id).unwrap_or(usize::MAX)
    };
    let mut candidates: Vec<(usize, String, String)> = crate::routes::load(dir)
        .0
        .into_iter()
        .filter(|route| {
            !route.file.disabled
                && route.file.kind == crate::routes::RouteKind::DirectSubscription
                && route.serves("antigravity")
        })
        .filter_map(|route| {
            let home = route.file.account_home.filter(|h| !h.is_empty())?;
            crate::server::accounts::antigravity_login(Some(std::path::Path::new(&home)))
                .signed_in
                .then(|| (order(&route.id), route.id, home))
        })
        .collect();
    candidates.sort_by_erased(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    candidates.into_iter().next().map(|(_, _, home)| home)
}

/// Applies the active Antigravity account home to `env` (`GEMINI_HOME`) for fingerprinting and
/// probe setup without creating directories.
pub(super) fn apply_antigravity_route_env(
    dir: Option<&std::path::Path>,
    state: &std::path::Path,
    env: &mut std::collections::BTreeMap<String, String>,
) -> Option<String> {
    let store = active_antigravity_account_home(dir, state, env)?;
    env.insert("GEMINI_HOME".into(), store.clone());
    Some(store)
}

/// Shapes a probe's spawn environment for an added Antigravity account home, matching
/// `hub/spawn.rs`: private `HOME` (so `agy` never reads the person's macOS keychain instead of
/// `--gemini-dir`) and cleared machine-wide Gemini API keys.
pub(super) fn apply_antigravity_spawn_env(
    store: &std::path::Path,
    env: &mut std::collections::BTreeMap<String, String>,
) {
    if let Ok(private) = crate::agent_login::antigravity_home::private_home(store) {
        env.insert("HOME".into(), private.display().to_string());
    }
    let (name, value) = crate::agent_login::antigravity_home::FILE_TOKENS;
    env.insert(name.into(), value.into());
    env.insert("GEMINI_API_KEY".into(), String::new());
    env.insert("GOOGLE_API_KEY".into(), String::new());
}

/// Applies route-backed probe environment overrides (`openrouter` API key or added `antigravity`
/// account home + private `HOME`) before spawning a probe child.
pub(super) fn apply_probe_route_env(
    family: &str,
    dir: Option<&std::path::Path>,
    state: &std::path::Path,
    env: &mut std::collections::BTreeMap<String, String>,
) {
    match family {
        "openrouter" => apply_openrouter_route_env(dir, state, env),
        "antigravity" => {
            if let Some(store) = apply_antigravity_route_env(dir, state, env) {
                apply_antigravity_spawn_env(std::path::Path::new(&store), env);
            }
        }
        _ => {}
    }
}

/// Applies route-backed environment overrides relevant to auth fingerprinting (`GEMINI_HOME` for
/// Antigravity, `OPENROUTER_API_KEY` for OpenRouter) without mutating unrelated families.
pub(super) fn apply_fingerprint_route_env(
    family: &str,
    places: Option<&(Option<std::path::PathBuf>, std::path::PathBuf)>,
    env: &mut std::collections::BTreeMap<String, String>,
) {
    let Some((dir, state)) = places else { return };
    match family {
        "antigravity" => {
            apply_antigravity_route_env(dir.as_deref(), state, env);
        }
        "openrouter" => apply_openrouter_route_env(dir.as_deref(), state, env),
        _ => {}
    }
}

/// Computes a harness's auth-file fingerprint for model probing, applying the active Antigravity
/// account route (`GEMINI_HOME`) or OpenRouter Models route (`OPENROUTER_API_KEY`).
pub(super) fn probe_auth_fingerprint(
    family: &str,
    dir: Option<&std::path::Path>,
    state: &std::path::Path,
    env: &std::collections::BTreeMap<String, String>,
) -> Option<crate::harness_health::agent_files::AuthFingerprint> {
    if matches!(family, "antigravity" | "openrouter") {
        let mut scoped = env.clone();
        let places = (dir.map(std::path::Path::to_path_buf), state.to_path_buf());
        apply_fingerprint_route_env(family, Some(&places), &mut scoped);
        return crate::harness_health::agent_files::auth_fingerprint(family, &scoped);
    }
    crate::harness_health::agent_files::auth_fingerprint(family, env)
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;
    use serde_json::json;

    fn update(options: Value) -> Value {
        let update = json!({"sessionUpdate": "config_option_update", "configOptions": options});
        json!({"sessionId": "k1", "update": update})
    }

    #[test]
    fn an_option_only_the_update_names_joins_the_answer_and_the_answers_own_wins() {
        let early = EarlyOptions::default();
        early.note(&update(json!([
            {"id": "mode", "currentValue": "plan"},
            {"id": "model", "currentValue": "auto", "options": [{"value": "auto"}]},
        ])));
        let answer = early.into_answer(
            json!({"sessionId": "k1", "configOptions": [{"id": "mode", "currentValue": "vibe"}]}),
        );
        assert_eq!(
            answer["configOptions"],
            json!([
                {"id": "mode", "currentValue": "vibe"},
                {"id": "model", "currentValue": "auto", "options": [{"value": "auto"}]},
            ])
        );
    }

    #[test]
    fn no_update_leaves_the_answer_as_it_came() {
        let answer = json!({"sessionId": "s1", "configOptions": null});
        assert_eq!(EarlyOptions::default().into_answer(answer.clone()), answer);
    }

    #[test]
    fn openrouter_probe_reads_key_from_cmux_models_connection_route() {
        let root = tempfile::tempdir().unwrap();
        let routes_dir = root.path().join("routes");
        std::fs::create_dir_all(&routes_dir).unwrap();
        let secret = root.path().join("or-key");
        std::fs::write(&secret, "sk-or-v1-test").unwrap();
        crate::private_file::owner_only(&secret);
        let toml = format!(
            "kind = \"direct-api-key\"\nprovider = \"openrouter\"\nfamilies = [\"openrouter\"]\nopenai_base_url = \"https://openrouter.ai/api/v1\"\nsecret = \"file:{}\"\n",
            secret.display()
        );
        std::fs::write(routes_dir.join("openrouter-models.toml"), toml).unwrap();
        let mut env = std::collections::BTreeMap::new();
        apply_openrouter_route_env(Some(&routes_dir), root.path(), &mut env);
        let profile: crate::config::HarnessProfile = serde_json::from_value(json!({
            "argv": ["opencode", "acp"],
            "family": "openrouter",
            "env": env,
        }))
        .unwrap();
        let cmd =
            crate::agent::harness_command("openrouter", &profile, root.path(), None, None).unwrap();
        let resolved: std::collections::BTreeMap<_, _> =
            crate::agent::command_env(&cmd).into_iter().collect();
        assert_eq!(
            resolved.get("OPENROUTER_API_KEY").map(String::as_str),
            Some("sk-or-v1-test"),
            "probe must inject OPENROUTER_API_KEY from the saved Models connection route"
        );
    }

    #[test]
    fn antigravity_probe_uses_bound_account_home_and_passes_gemini_dir() {
        let root = tempfile::tempdir().unwrap();
        let routes_dir = root.path().join("routes");
        let state_dir = root.path().join("state");
        let account_home = root.path().join("antigravity-2");
        std::fs::create_dir_all(&routes_dir).unwrap();
        std::fs::create_dir_all(&state_dir).unwrap();
        std::fs::create_dir_all(account_home.join("antigravity-cli")).unwrap();
        std::fs::write(
            account_home.join("antigravity-cli/antigravity-oauth-token"),
            r#"{"token":{"access_token":"x"},"id_token_email":"second@example.com"}"#,
        )
        .unwrap();
        let toml = format!(
            "kind = \"direct-subscription\"\nfamilies = [\"antigravity\"]\nname = \"Antigravity 2\"\naccount_home = \"{}\"\n",
            account_home.display()
        );
        std::fs::write(routes_dir.join("antigravity-2.toml"), toml).unwrap();
        crate::routes::update_bindings(&state_dir, |b| {
            b.families.insert("antigravity".into(), "antigravity-2".into());
        })
        .unwrap();

        let mut env = std::collections::BTreeMap::new();
        let store = apply_antigravity_route_env(Some(&routes_dir), &state_dir, &mut env);
        assert_eq!(store.as_deref(), Some(account_home.to_string_lossy().as_ref()));
        assert_eq!(
            env.get("GEMINI_HOME").map(String::as_str),
            Some(account_home.to_string_lossy().as_ref())
        );

        let profile: crate::config::HarnessProfile = serde_json::from_value(json!({
            "argv": ["agy", "acp"],
            "family": "antigravity",
            "env": env,
        }))
        .unwrap();
        let cmd = crate::agent::harness_command("antigravity", &profile, root.path(), None, None)
            .unwrap();
        let argv: Vec<String> =
            cmd.as_std().get_args().map(|a| a.to_string_lossy().into_owned()).collect();
        assert_eq!(argv, vec!["acp", "--gemini-dir", account_home.to_string_lossy().as_ref()]);
    }
}
