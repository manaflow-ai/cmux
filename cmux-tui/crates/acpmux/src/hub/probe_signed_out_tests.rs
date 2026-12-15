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

#[cfg(unix)]
#[tokio::test]
async fn signed_out_github_copilot_and_native_copilot_refuse_before_spawning_and_reprobe_on_login()
{
    use std::os::unix::fs::PermissionsExt as _;
    let home = tempfile::tempdir().unwrap();
    let ran = home.path().join("ran");
    let opencode = home.path().join("opencode");
    let copilot = home.path().join("copilot");
    for bin in [&opencode, &copilot] {
        std::fs::write(bin, format!("#!/bin/sh\ntouch {ran:?}\nexit 1\n")).unwrap();
        std::fs::set_permissions(bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let clean_env = json!({
        "HOME": home.path(),
        "XDG_DATA_HOME": home.path().join("xdg-data"),
        "XDG_CONFIG_HOME": home.path().join("xdg-config"),
        "COPILOT_HOME": home.path().join(".copilot"),
        "COPILOT_GITHUB_TOKEN": "",
        "GH_TOKEN": "",
        "GITHUB_TOKEN": "",
        "OPENCODE_AUTH_CONTENT": "",
    });
    let hub = hub_for(
        "github-copilot",
        json!({"argv": [opencode, "acp"], "family": "github-copilot", "env": clean_env}),
    );
    let profile = hub.config.read().await.harnesses["github-copilot"].clone();
    let refused = hub.probe_one("github-copilot", &profile).await.expect_err("signed out");
    assert!(crate::recovery::probe_wants_sign_in(&refused.to_string()), "{refused}");
    assert!(!ran.exists(), "signed-out github-copilot should not spawn opencode");
    assert!(hub.changed_acp_fingerprints().await.is_empty());

    // Writing github-copilot into opencode/auth.json triggers a fingerprint change.
    let auth_json = home.path().join("xdg-data/opencode/auth.json");
    std::fs::create_dir_all(auth_json.parent().unwrap()).unwrap();
    std::fs::write(&auth_json, r#"{"github-copilot":{"type":"oauth"}}"#).unwrap();
    let changed = hub.changed_acp_fingerprints().await;
    assert!(
        changed.contains("github-copilot"),
        "expected reprobe after auth.json write: {changed:?}"
    );

    // Native Copilot CLI behaves the same way with ~/.copilot/config.json.
    let copilot_hub = hub_for(
        "github-copilot-cli",
        json!({"argv": [copilot, "--acp"], "family": "github-copilot-cli", "env": clean_env}),
    );
    let copilot_profile = copilot_hub.config.read().await.harnesses["github-copilot-cli"].clone();
    let refused = copilot_hub
        .probe_one("github-copilot-cli", &copilot_profile)
        .await
        .expect_err("signed out");
    assert!(crate::recovery::probe_wants_sign_in(&refused.to_string()), "{refused}");
    assert!(!ran.exists(), "signed-out copilot should not spawn copilot");
    let config_json = home.path().join(".copilot/config.json");
    std::fs::create_dir_all(config_json.parent().unwrap()).unwrap();
    std::fs::write(&config_json, r#"{"lastLoggedInUser":{"login":"octocat"}}"#).unwrap();
    let changed = copilot_hub.changed_acp_fingerprints().await;
    assert!(
        changed.contains("github-copilot-cli"),
        "expected reprobe after copilot config.json write: {changed:?}"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn signed_out_remaining_harnesses_refuse_probe_before_spawning_and_reprobe_on_login() {
    use std::os::unix::fs::PermissionsExt as _;
    let home = tempfile::tempdir().unwrap();
    let ran = home.path().join("ran");
    let clean_env = json!({
        "HOME": home.path(),
        "XDG_CONFIG_HOME": home.path().join(".config"),
        "XDG_DATA_HOME": home.path().join(".local/share"),
        "KIRO_API_KEY": "",
        "GROK_API_KEY": "",
        "XAI_API_KEY": "",
        "GROK_BUILD_API_KEY": "",
        "ANTHROPIC_API_KEY": "",
        "ANTHROPIC_OAUTH_TOKEN": "",
        "ANTHROPIC_BASE_URL": "",
        "OPENAI_API_KEY": "",
        "GEMINI_API_KEY": "",
        "GOOGLE_API_KEY": "",
        "OPENROUTER_API_KEY": "",
        "OPENAI_BASE_URL": "",
        "OMP_AUTH_BROKER": "",
        "PI_CODING_AGENT_DIR": "",
        "GITHUB_TOKEN": "",
        "COPILOT_GITHUB_TOKEN": "",
        "AWS_ACCESS_KEY_ID": "",
        "AWS_PROFILE": "",
        "AWS_BEARER_TOKEN_BEDROCK": "",
        "GOOGLE_CLOUD_PROJECT": "",
        "GOOGLE_APPLICATION_CREDENTIALS": "",
    });
    // Explicitly cleared Gemini account triggers SignedOut refusal before spawning.
    let gemini_accounts = home.path().join(".gemini/google_accounts.json");
    std::fs::create_dir_all(gemini_accounts.parent().unwrap()).unwrap();
    std::fs::write(&gemini_accounts, r#"{"active": null, "old": ["a@example.com"]}"#).unwrap();

    for (id, bin_name, family, args) in [
        ("omp", "omp", "omp", vec!["acp"]),
        ("kiro", "kiro-cli", "kiro", vec!["acp"]),
        ("pi", "pi-acp", "pi", vec![]),
        ("grok", "grok", "grok", vec!["agent", "stdio"]),
        ("gemini", "gemini", "gemini", vec!["--experimental-acp"]),
    ] {
        let bin = home.path().join(bin_name);
        std::fs::write(
            &bin,
            format!(
                "#!/bin/sh\ntouch {ran:?}\n\
                 echo 'the {id} host ended before it could serve this request' >&2\nexit 1\n"
            ),
        )
        .unwrap();
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
        let mut argv = vec![bin.display().to_string()];
        argv.extend(args.into_iter().map(str::to_owned));
        let hub = hub_for(id, json!({"argv": argv, "family": family, "env": clean_env}));
        let profile = hub.config.read().await.harnesses[id].clone();
        let Err(refused) = hub.probe_one(id, &profile).await else {
            panic!("signed-out {id} must refuse before spawning");
        };
        let message = refused.to_string();
        assert!(crate::recovery::probe_wants_sign_in(&message), "{id}: {message}");
        assert!(!ran.exists(), "signed-out {id} should not spawn {bin_name}");
    }

    // Writing Kiro's data.sqlite3 triggers a fingerprint change for immediate re-probe.
    let kiro_bin = home.path().join("kiro-cli");
    let kiro_hub =
        hub_for("kiro", json!({"argv": [kiro_bin, "acp"], "family": "kiro", "env": clean_env}));
    let kiro_profile = kiro_hub.config.read().await.harnesses["kiro"].clone();
    assert!(kiro_hub.probe_one("kiro", &kiro_profile).await.is_err());
    assert!(kiro_hub.changed_acp_fingerprints().await.is_empty());
    let kiro_db = if cfg!(target_os = "macos") {
        home.path().join("Library/Application Support/kiro-cli/data.sqlite3")
    } else {
        home.path().join(".local/share/kiro-cli/data.sqlite3")
    };
    std::fs::create_dir_all(kiro_db.parent().unwrap()).unwrap();
    let conn = rusqlite::Connection::open(&kiro_db).unwrap();
    conn.execute_batch(
        "CREATE TABLE auth_kv (key TEXT PRIMARY KEY, value TEXT);\
         INSERT INTO auth_kv (key, value) VALUES ('kirocli:social:token', '{\"access\":\"x\"}');",
    )
    .unwrap();
    drop(conn);
    let changed = kiro_hub.changed_acp_fingerprints().await;
    assert!(
        changed.contains("kiro"),
        "expected reprobe after kiro data.sqlite3 write: {changed:?}"
    );
}
