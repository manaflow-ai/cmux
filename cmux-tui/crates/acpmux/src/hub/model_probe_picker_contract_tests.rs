//! Contract for the model picker's load state (cmux#84290; Leo, 2026-12-15: "apparently there were
//! some model picker signup regressions/couldnt connect? let's also think ab how we can rapidly
//! test regressions? for things like those. like fast-path functions in milliseconds?").
//!
//! The picker's state for one harness is a function of (the harness's own program or a wrapper,
//! its sign-in on file, the `session/new` reply), read by the daemon's own functions in the order
//! `probe_one_at` reads them: `setup_owed_refusal` before the probe, `signed_out_refusal` on a
//! refused `session/new`, `no_provider_refusal` on an answer, then `probe_wants_sign_in` /
//! `probe_needs_person` on whatever refusal results (the picker's `probeSignIn`). One table, no
//! app, no network, no sleep: it runs in milliseconds.

use super::*;
use crate::recovery::{probe_needs_person, probe_wants_sign_in};
use std::collections::BTreeMap;
use std::path::Path;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Picker {
    /// The harness's own Log In (`probeSignIn`).
    LogIn,
    /// A provider's key to set up in Models.
    SetUpKey,
    /// A transient failure: Checking, then Refresh models.
    Retry,
    /// "No models yet": the agent answered and listed none, and nothing says a sign-in is owed.
    NoModels,
    /// The listed models.
    Models,
}

enum Reply {
    /// `session/new` answered with this result.
    Answer(Value),
    /// `session/new` (or the probe around it) failed with this message.
    Failed(&'static str),
}

fn shown(refusal: &str) -> Picker {
    if probe_wants_sign_in(refusal) {
        Picker::LogIn
    } else if probe_needs_person(refusal) {
        Picker::SetUpKey
    } else {
        Picker::Retry
    }
}

fn lists_models(answer: &Value) -> bool {
    let option = answer.get("configOptions").and_then(Value::as_array).is_some_and(|o| {
        o.iter().any(|o| {
            o.get("id").and_then(Value::as_str) == Some("model")
                && !crate::model_catalog::choices(o).is_empty()
        })
    });
    let models = answer
        .get("models")
        .and_then(|m| m.get("availableModels"))
        .and_then(Value::as_array)
        .is_some_and(|m| !m.is_empty());
    option || models
}

fn picker(family: &str, program: &str, env: &BTreeMap<String, String>, reply: &Reply) -> Picker {
    let program = Path::new(program);
    if let Some(refusal) = setup_owed_refusal(family, Some(program), env) {
        return shown(&refusal);
    }
    let on_file = signed_in_on_file(family, Some(program), env);
    match reply {
        Reply::Failed(message) => {
            shown(&signed_out_refusal(family, message, on_file).unwrap_or((*message).to_owned()))
        }
        Reply::Answer(answer) => match no_provider_refusal(family, answer, on_file) {
            Some(refusal) => shown(&refusal),
            None if lists_models(answer) => Picker::Models,
            None => Picker::NoModels,
        },
    }
}

fn listing(models: &[(&str, &str)]) -> Value {
    let options: Vec<Value> =
        models.iter().map(|(value, name)| json!({"value": value, "name": name})).collect();
    json!({"sessionId": "s1", "configOptions": [
        {"id": "model", "name": "Model", "type": "select", "category": "model",
         "currentValue": models[0].0, "options": options},
    ]})
}

fn empty() -> Value {
    json!({"sessionId": "s1", "configOptions": [
        {"id": "mode", "name": "Mode", "type": "select", "currentValue": "a",
         "options": [{"value": "a", "name": "A"}]},
    ]})
}

fn prime_inference_only() -> Value {
    listing(&[("[\"prime-inference\",\"z-ai/glm-5.3\"]", "GLM 5.3 (prime-inference)")])
}

fn scratch_env(home: &Path, extra: &[(&str, &str)]) -> BTreeMap<String, String> {
    let mut env = BTreeMap::from([
        ("HOME".to_owned(), home.display().to_string()),
        ("XDG_CONFIG_HOME".to_owned(), home.join(".config").display().to_string()),
        ("XDG_DATA_HOME".to_owned(), home.join(".local/share").display().to_string()),
    ]);
    env.extend(extra.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())));
    env
}

fn sign_in_on_file(home: &Path) {
    let muse = home.join(".config/muse/auth.json");
    std::fs::create_dir_all(muse.parent().unwrap()).unwrap();
    std::fs::write(&muse, r#"{"providers": {"meta": {"kind": "oauth"}}}"#).unwrap();
    std::fs::create_dir_all(home.join(".dsh")).unwrap();
    std::fs::write(home.join(".dsh/.env"), "DEEPSEEK_API_KEY=k\n").unwrap();
    // Pi and Grok sign-ins as `file_auth` reads them (cmux#84734).
    std::fs::create_dir_all(home.join(".pi/agent")).unwrap();
    std::fs::write(home.join(".pi/agent/auth.json"), r#"{"anthropic":{"type":"api_key"}}"#)
        .unwrap();
    std::fs::create_dir_all(home.join(".grok")).unwrap();
    std::fs::write(home.join(".grok/auth.json"), r#"{"access_token":"x","refresh_token":"y"}"#)
        .unwrap();
}

#[test]
fn picker_load_state_contract() {
    let started = std::time::Instant::now();
    let out = tempfile::tempdir().unwrap();
    let signed_in = tempfile::tempdir().unwrap();
    sign_in_on_file(signed_in.path());
    let none = scratch_env(out.path(), &[]);
    let on_file = scratch_env(signed_in.path(), &[]);
    let gemini_key = scratch_env(out.path(), &[("GEMINI_API_KEY", "k")]);
    let deepseek = listing(&[("deepseek-v4-flash", "DeepSeek V4 Flash")]);
    let muse = listing(&[("meta/muse-1", "Muse 1")]);
    let free = listing(&[("opencode/free", "Free")]);
    let anthropic = listing(&[
        ("[\"anthropic\",\"claude-opus-4-7\"]", "Claude Opus 4.7 (anthropic)"),
        ("[\"prime-inference\",\"z-ai/glm-5.3\"]", "GLM 5.3 (prime-inference)"),
    ]);
    use Picker::*;
    use Reply::*;
    let cases: Vec<(&str, &str, &str, &BTreeMap<String, String>, Reply, Picker)> = vec![
        // Signed out, the agent's own program: a sign-in, whatever it answers (cmux#84290).
        ("muse signed out", "muse", "/opt/bin/muse", &none, Answer(muse.clone()), LogIn),
        ("muse signed out, empty", "muse", "/opt/bin/muse", &none, Answer(empty()), LogIn),
        (
            "deepseek signed out lists a model",
            "deepseek",
            "/opt/bin/dsh",
            &none,
            Answer(deepseek.clone()),
            LogIn,
        ),
        (
            "prime signed out, Prime Inference only",
            "prime",
            "/opt/bin/prime-agent",
            &none,
            Answer(prime_inference_only()),
            LogIn,
        ),
        ("omp no provider (empty)", "omp", "/opt/bin/omp", &none, Answer(empty()), LogIn),
        ("hermes no provider (empty)", "hermes", "/opt/bin/hermes", &none, Answer(empty()), LogIn),
        (
            "gemini missing key, no login",
            "gemini",
            "/opt/bin/gemini",
            &none,
            Failed("Gemini API key is missing or not configured. (code -32000)"),
            LogIn,
        ),
        (
            "muse's own refusal",
            "muse",
            "/opt/bin/muse",
            &on_file,
            Failed("log in to Muse before opening a session (code -32000)"),
            LogIn,
        ),
        ("401", "pi", "/opt/bin/pi", &none, Failed("Authentication required (code -32000)"), LogIn),
        (
            "401 unauthorized",
            "pi",
            "/opt/bin/pi",
            &none,
            Failed("unexpected status 401 Unauthorized: invalid token"),
            LogIn,
        ),
        // No provider on file: a sign-in before the probe, whatever it answers (cmux#84734).
        (
            "pi signed out lists a model",
            "pi",
            "/opt/bin/pi",
            &none,
            Answer(listing(&[("anthropic/claude", "Claude")])),
            LogIn,
        ),
        (
            "grok signed out lists a model",
            "grok",
            "/opt/bin/grok",
            &none,
            Answer(listing(&[("grok-4", "Grok 4")])),
            LogIn,
        ),
        // Signed in: its models.
        ("muse signed in", "muse", "/opt/bin/muse", &on_file, Answer(muse), Models),
        (
            "deepseek signed in",
            "deepseek",
            "/opt/bin/dsh",
            &on_file,
            Answer(deepseek.clone()),
            Models,
        ),
        (
            "prime on another provider's key",
            "prime",
            "/opt/bin/prime-agent",
            &none,
            Answer(anthropic),
            Models,
        ),
        // A wrapper's sign-in is its own: its files say nothing.
        (
            "deepseek wrapper",
            "deepseek",
            "/opt/bin/my-dsh-wrapper",
            &none,
            Answer(deepseek),
            Models,
        ),
        (
            "prime wrapper",
            "prime",
            "/opt/bin/prime-wrapper",
            &none,
            Answer(prime_inference_only()),
            Models,
        ),
        // A provider's key, not the agent's sign-in.
        (
            "gemini key on file, still refused",
            "gemini",
            "/opt/bin/gemini",
            &gemini_key,
            Failed("Gemini API key is missing or not configured. (code -32000)"),
            SetUpKey,
        ),
        (
            "opencode's gemini provider",
            "opencode",
            "/opt/bin/opencode",
            &none,
            Failed("Gemini API key is missing or not configured."),
            SetUpKey,
        ),
        // Works with no account: an empty or malformed answer is "No models yet", never Log In.
        ("opencode free models", "opencode", "/opt/bin/opencode", &none, Answer(free), Models),
        ("opencode empty", "opencode", "/opt/bin/opencode", &none, Answer(empty()), NoModels),
        (
            "malformed answer",
            "pi",
            "/opt/bin/pi",
            &on_file,
            Answer(json!({"sessionId": "s1", "configOptions": "nope"})),
            NoModels,
        ),
        (
            "malformed model option",
            "opencode",
            "/opt/bin/opencode",
            &none,
            Answer(json!({"sessionId": "s1", "configOptions": [{"id": "model"}]})),
            NoModels,
        ),
        // Timeout and offline, signed in: a retry, never Log In, whatever sign-in words ride along.
        (
            "timeout",
            "pi",
            "/opt/bin/pi",
            &on_file,
            Failed("the model probe timed out after 60 s"),
            Retry,
        ),
        (
            "offline",
            "pi",
            "/opt/bin/pi",
            &on_file,
            Failed("fetch failed: connect ECONNREFUSED 10.0.0.1:443"),
            Retry,
        ),
        (
            "offline with auth words",
            "grok",
            "/opt/bin/grok",
            &on_file,
            Failed("HTTP 503: authentication_failed: stream disconnected"),
            Retry,
        ),
    ];
    let mut wrong = Vec::new();
    for (case, family, program, env, reply, want) in &cases {
        let got = picker(family, program, env, reply);
        if got != *want {
            wrong.push(format!("{case}: {family} ({program}) showed {got:?}, want {want:?}"));
        }
    }
    assert!(wrong.is_empty(), "picker load contract broken:\n{}", wrong.join("\n"));
    assert!(
        started.elapsed() < std::time::Duration::from_secs(1),
        "the contract is a fast-path check: {:?}",
        started.elapsed()
    );
}
