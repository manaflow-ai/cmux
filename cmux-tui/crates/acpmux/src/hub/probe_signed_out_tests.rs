//! Agents a model probe finds signed out or not set up, which answer `session/new` with no refusal
//! at all (Hermes with no provider lists no model) or never start (OpenClaw before `openclaw
//! onboard`): the probe stands as the agent's own sign-in (`recovery::probe_wants_sign_in`), so the
//! picker offers its Sign In instead of "Checking" or an empty list (the person's Nightly,
//! 2026-12-14: "it says checking for models but the problem is that the user isn't logged in").

use super::*;
use crate::config::StoreMode;

fn hub_for(name: &str, harness: Value) -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({"harnesses": {name: harness}})).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

/// An ACP server that answers `initialize` and then `session/new` with `session_new`.
fn agent_answering(session_new: &Value) -> String {
    format!(
        r#"
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    m, i = msg.get("method"), msg.get("id")
    if i is None:
        continue
    if m == "initialize":
        result = {{"protocolVersion": 1, "authMethods": []}}
    elif m == "session/new":
        result = json.loads({session_new:?})
    else:
        result = {{}}
    print(json.dumps({{"jsonrpc": "2.0", "id": i, "result": result}}), flush=True)
"#,
        session_new = session_new.to_string()
    )
}

/// Hermes Agent 1.0.4 with no provider set up (scratch HOME, 2026-12-14): `session/new` answers in
/// about 12 s with only its edit-approval and reasoning options, no `model` option and no `models`
/// (its `acp_adapter` lists models only for a configured provider). That is `hermes model` owed.
#[tokio::test]
async fn a_hermes_with_no_provider_lists_no_model_and_stands_as_a_sign_in() {
    let answer = json!({"sessionId": "h1", "configOptions": [
        {"id": "edit_approval_policy", "name": "Edits", "type": "select", "currentValue": "ask", "options": [{"value": "ask", "name": "Ask"}]},
        {"id": "reasoning_effort", "name": "Reasoning", "category": "thought_level", "type": "select", "currentValue": "medium", "options": [{"value": "medium", "name": "Medium"}]},
    ]});
    let hub = hub_for(
        "hermes",
        json!({"argv": ["python3", "-c", agent_answering(&answer)], "family": "hermes"}),
    );
    let profile = hub.config.read().await.harnesses["hermes"].clone();
    let refused =
        hub.probe_one("hermes", &profile).await.expect_err("no model is no working hermes");
    let message = refused.to_string();
    assert!(crate::recovery::probe_wants_sign_in(&message), "{message}");
    assert!(message.contains("hermes model"), "{message}");
}

/// A Hermes with a provider lists its models (`models.availableModels`): never refused.
#[tokio::test]
async fn a_hermes_listing_its_models_is_not_refused() {
    let answer = json!({"sessionId": "h1", "models": {"currentModelId": "anthropic/claude-opus-5-5",
        "availableModels": [{"modelId": "anthropic/claude-opus-5-5", "name": "Claude Opus 5.5"}]}});
    let hub = hub_for(
        "hermes",
        json!({"argv": ["python3", "-c", agent_answering(&answer)], "family": "hermes"}),
    );
    let profile = hub.config.read().await.harnesses["hermes"].clone();
    hub.probe_one("hermes", &profile).await.expect("a Hermes with models probes");
}

/// OpenClaw before `openclaw onboard` (no `openclaw.json`): `openclaw acp` only bridges to a local
/// Gateway nothing started, so it exits at once (`ACP bridge failed: connect ECONNREFUSED
/// 127.0.0.1:18789`, on stderr only, scratch HOME 2026-12-14) and the probe read that exit as a
/// transient failure to retry. Not set up, it is refused before it starts, as its onboarding owed.
#[cfg(unix)]
#[tokio::test]
async fn an_openclaw_not_set_up_stands_as_its_onboarding_without_starting() {
    use std::os::unix::fs::PermissionsExt as _;
    let home = tempfile::tempdir().unwrap();
    let ran = home.path().join("ran");
    let program = home.path().join("openclaw");
    std::fs::write(
        &program,
        format!(
            "#!/bin/sh\ntouch {ran:?}\necho 'ACP bridge failed: connect ECONNREFUSED 127.0.0.1:18789' >&2\nexit 1\n"
        ),
    )
    .unwrap();
    std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
    let hub = hub_for(
        "openclaw",
        json!({"argv": [program, "acp"], "family": "openclaw",
            "env": {"HOME": home.path(), "OPENCLAW_STATE_DIR": home.path().join(".openclaw")}}),
    );
    let profile = hub.config.read().await.harnesses["openclaw"].clone();
    let refused = hub.probe_one("openclaw", &profile).await.expect_err("not set up");
    let message = refused.to_string();
    assert!(crate::recovery::probe_wants_sign_in(&message), "{message}");
    assert!(message.contains("openclaw onboard"), "{message}");
    assert!(!ran.exists(), "an OpenClaw not set up is never started to probe");
}
