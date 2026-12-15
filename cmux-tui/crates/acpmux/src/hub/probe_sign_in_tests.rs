//! A probe refused for the agent's own sign-in is marked `probeSignIn` on both picker lists
//! (`_acpmux/models`, `_acpmux/harnesses`), so the picker offers that harness's login on this
//! daemon's own reading of the refusal (`recovery::probe_wants_sign_in`), never on its own copy of
//! the words. The person's Nightly, 2026-12-14: Cursor's tab read "Unavailable" with a Refresh
//! models row that could not help, where a sign-in was the only fix.

use super::*;
use crate::config::StoreMode;

async fn rows(h: &Hub) -> (Value, Value) {
    let models = h.models_catalog().await;
    let model_row = models["harnesses"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| entry["harness"] == "acme")
        .cloned()
        .unwrap();
    let harnesses = h.harnesses_view().await;
    (model_row, harnesses["harnesses"]["acme"].clone())
}

#[tokio::test]
async fn a_probe_refused_for_a_sign_in_is_marked_for_the_picker() {
    for reason in [
        "Authentication required (code -32000)",
        "Authentication required. Please run 'agent login' first, then call authenticate() with \
         methodId 'cursor_login'. (code -32000)",
        // Words the daemon reads as a sign-in that the picker's own pattern never matched.
        "OAuth token has expired",
        "Not logged in · Please run /login",
        "authentication_failed",
        // Muse Code's native ACP server, signed out (muse 1.4.28, 2026-12-14).
        "log in to Muse before opening a session (code -32000)",
    ] {
        let h = hub(&["acme-acp"]);
        h.record_probe_error("acme", reason.into()).await;
        let (model_row, harness_row) = rows(&h).await;
        assert_eq!(model_row["probeError"], json!(reason), "{reason}");
        assert_eq!(model_row["probeSignIn"], json!(true), "_acpmux/models: {reason}");
        assert_eq!(harness_row["probeSignIn"], json!(true), "_acpmux/harnesses: {reason}");
    }
}

#[tokio::test]
async fn a_probe_failure_no_login_clears_is_not_marked() {
    for reason in [
        "the model probe timed out after 60 s",
        // A provider key or connection is set up elsewhere (Models), not by the agent's login.
        "Gemini API key is missing or not configured.",
        "Connect OpenRouter in Models",
        "HTTP 503: authentication_failed",
    ] {
        let h = hub(&["acme-acp"]);
        h.record_probe_error("acme", reason.into()).await;
        let (model_row, harness_row) = rows(&h).await;
        assert!(model_row.get("probeSignIn").is_none(), "_acpmux/models: {reason}");
        assert!(harness_row.get("probeSignIn").is_none(), "_acpmux/harnesses: {reason}");
    }
}

/// oh-my-pi with no model provider signed in (omp 19.6.0 on a Nightly, 2026-12-14): its ACP server
/// answers `session/new` with only its mode and thinking options, no `model` option and no
/// `models`, and the picker read "No models yet" with nothing to press. Its own "use existing local
/// credentials" method makes it look signed in, so the probe is what learns it is not: it stands as
/// a sign-in refusal (`probe_needs_person`), whose Sign In runs `omp login`.
#[tokio::test]
async fn an_omp_with_no_provider_lists_no_model_and_stands_as_a_sign_in() {
    let script = r#"
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    m, i = msg.get("method"), msg.get("id")
    if i is None:
        continue
    if m == "initialize":
        result = {"protocolVersion": 1, "agentInfo": {"name": "omp", "version": "19.6.0"}, "authMethods": [{"id": "agent", "name": "Use existing local credentials"}]}
    elif m == "session/new":
        result = {"sessionId": "s1", "configOptions": [
            {"id": "mode", "name": "Mode", "category": "mode", "type": "select", "currentValue": "default", "options": [{"value": "default", "name": "Default"}, {"value": "plan", "name": "Plan"}]},
            {"id": "thinking", "name": "Thinking", "category": "thought_level", "type": "select", "currentValue": "off", "options": [{"value": "off", "name": "Off"}, {"value": "auto", "name": "Auto"}]},
        ], "modes": {"availableModes": [{"id": "default", "name": "Default"}], "currentModeId": "default"}}
    else:
        result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": i, "result": result}), flush=True)
"#;
    let mut cfg: Config = serde_json::from_value(json!({"harnesses": {"omp": {
        "argv": ["python3", "-c", script], "family": "omp",
    }}}))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let profile = hub.config.read().await.harnesses["omp"].clone();
    let refused = hub.probe_one("omp", &profile).await.expect_err("no model is no working omp");
    let message = refused.to_string();
    assert!(crate::recovery::probe_needs_person(&message), "{message}");
    assert!(message.contains("omp login"), "{message}");
}

/// Gemini CLI with no sign-in (0.73.0, this Mac and a scratch HOME, 2026-12-14) answers every
/// `session/new` with "Gemini API key is missing or not configured." although its login is
/// `gemini`'s own Google sign-in, which picks the auth method too. For a Gemini-family harness that
/// refusal is a sign-in owed (Log In runs `gemini`); for any other family it stays a provider key
/// set up elsewhere ([`a_probe_failure_no_login_clears_is_not_marked`]).
#[tokio::test]
async fn geminis_own_missing_key_refusal_is_its_sign_in() {
    let mut cfg: Config = serde_json::from_value(json!({"harnesses": {"acme": {
        "argv": ["gemini", "--experimental-acp"], "family": "gemini",
    }}}))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let h = Hub::new(cfg, store);
    h.record_probe_error("acme", "Gemini API key is missing or not configured. (code -32000)".into())
        .await;
    let (model_row, harness_row) = rows(&h).await;
    assert_eq!(model_row["probeSignIn"], json!(true), "_acpmux/models");
    assert_eq!(harness_row["probeSignIn"], json!(true), "_acpmux/harnesses");
}
