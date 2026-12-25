//! oh-my-pi and Kiro in the model picker (the person's Nightly, 2026-12-14: oh-my-pi read "No
//! models yet" and Kiro read Checking with no models, where omp owed a sign-in and Kiro was signed
//! in).

use super::*;

/// Signed out, Ollama already lists its local models, so its sign-in is what says to probe again
/// for the cloud ones: once, not on every health check after it.
#[tokio::test]
async fn an_ollama_sign_in_is_claimed_once() {
    let hub = hub_with_harnesses(json!({}));
    let lists = &hub.model_lists;
    assert!(!lists.claim_ollama_sign_in("ollama", true), "signed in all along");
    assert!(!lists.claim_ollama_sign_in("ollama", false));
    assert!(lists.claim_ollama_sign_in("ollama", true));
    assert!(!lists.claim_ollama_sign_in("ollama", true));
}

/// `omp login` (omp 19.6.0) writes the provider it signs in to `agent.db` under
/// `<PI_CODING_AGENT_DIR or ~/.omp/agent>` and checkpoints it as it exits: that file is omp's
/// sign-in file, so its list goes stale at once and the picker re-probes, where it waited for the
/// next scheduled probe before.
#[tokio::test]
async fn an_omp_login_turns_its_model_list_stale_once() {
    let home = tempfile::tempdir().unwrap();
    let bin = home.path().join("omp");
    std::fs::write(&bin, b"omp-19.6.0").unwrap();
    let agent = home.path().join(".omp/agent");
    std::fs::create_dir_all(&agent).unwrap();
    std::fs::write(agent.join("agent.db"), b"no provider yet").unwrap();
    let hub = hub_with_harnesses(json!({
        "omp": {"argv": [bin, "acp"], "env": {"HOME": home.path()}},
    }));
    let env = hub.config.read().await.harnesses["omp"].env.clone();
    let read_auth = crate::harness_health::agent_files::auth_fingerprint("omp", &env);
    assert!(read_auth.is_some(), "omp's agent.db is its sign-in file");
    let stamp = hub.model_lists.stamp();
    hub.model_lists.put_acp_with(
        "omp",
        AcpModelList::default(),
        Some((crate::live_models::CacheKey::of(&bin), read_auth)),
        1,
        true,
        stamp,
    );
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "no sign-in yet");

    // `omp login anthropic` adds its provider's row.
    std::fs::write(agent.join("agent.db"), b"no provider yet, then anthropic signed in").unwrap();
    let changed = hub.changed_acp_fingerprints().await;
    assert_eq!(changed, std::collections::BTreeSet::from(["omp".to_owned()]));
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "one probe per sign-in");
}

/// Kiro 3.9.0, signed in, answers `session/new` with no `model` option and no `models`: it names
/// its models in a `config_option_update` it sends just before that answer (checked live
/// 2026-12-14: `auto`, `claude-sonnet-4.5`, … 8 models). The probe reads that update too.
#[tokio::test]
async fn a_kiro_that_names_its_models_in_an_update_before_its_answer_lists_them() {
    let script = r#"
import json, sys
mode = {"id": "mode", "name": "Mode", "category": "mode", "type": "select", "currentValue": "vibe", "options": [{"value": "vibe", "name": "Default"}, {"value": "plan", "name": "Plan"}]}
model = {"id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "auto", "options": [{"value": "auto", "name": "Auto"}, {"value": "claude-sonnet-4.5", "name": "Claude Sonnet 4.5"}, {"value": "glm-5", "name": "GLM 5"}]}
autopilot = {"id": "autopilot", "name": "Autopilot", "type": "select", "currentValue": "on", "options": [{"value": "on", "name": "On"}, {"value": "off", "name": "Off"}]}
for line in sys.stdin:
    msg = json.loads(line)
    m, i = msg.get("method"), msg.get("id")
    if i is None:
        continue
    if m == "initialize":
        result = {"protocolVersion": 1, "agentCapabilities": {"loadSession": True, "_meta": {"kiro": {"sharedModelPicker": True}}}, "authMethods": []}
    elif m == "session/new":
        update = {"sessionUpdate": "config_option_update", "configOptions": [mode, model, autopilot]}
        print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "k1", "update": update}}), flush=True)
        result = {"sessionId": "k1", "configOptions": [mode, autopilot], "modes": {"availableModes": [{"id": "vibe", "name": "Default"}], "currentModeId": "vibe"}}
    else:
        result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": i, "result": result}), flush=True)
"#;
    let hub = hub_with_harnesses(json!({
        "kiro": {"argv": ["python3", "-c", script], "family": "kiro"},
    }));
    let profile = hub.config.read().await.harnesses["kiro"].clone();
    hub.probe_one("kiro", &profile).await.expect("a signed-in Kiro probes");
    let ids: Vec<String> =
        hub.model_lists.acp_list("kiro").unwrap().models.into_iter().map(|(id, _)| id).collect();
    assert_eq!(ids, ["auto", "claude-sonnet-4.5", "glm-5"]);
}

/// Both refusals reach the picker as a sign-in (`probeSignIn`, Log In), never as a key to
/// replace: omp's own wording here, and Kiro 3.9.0's (its binary's text, 2026-12-14), which names
/// `KIRO_API_KEY` beside its login.
#[test]
fn omp_and_kiro_refusals_offer_their_login() {
    let omp = "omp: Authentication required: oh-my-pi has no model provider signed in. Run `omp \
               login`.";
    let kiro = "Not logged in. Set the KIRO_API_KEY environment variable or run `kiro-cli login` \
                first. Authentication required. (code -32000)";
    for message in [omp, kiro] {
        assert!(crate::recovery::probe_wants_sign_in(message), "{message}");
    }
}

/// A harness whose login lives in the OS keychain (no watched file changes on disk) used to sit
/// with its pre-login sign-in refusal and 0 models for `FAILED_REPROBE_AGE` (60 s) even after a
/// health refresh already saw `Auth::SignedIn`. Seeing `SignedIn` against a stale sign-in refusal
/// must re-probe immediately without waiting 60 s.
#[tokio::test]
async fn a_signed_in_health_refresh_reprobes_a_stale_sign_in_refusal_at_once() {
    let script = r#"
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    m, i = msg.get("method"), msg.get("id")
    if i is None:
        continue
    if m == "initialize":
        result = {"protocolVersion": 1, "agentCapabilities": {}, "authMethods": []}
    elif m == "session/new":
        result = {
            "sessionId": "k1",
            "configOptions": [{
                "id": "model",
                "name": "Model",
                "category": "model",
                "type": "select",
                "currentValue": "auto",
                "options": [{"value": "auto", "name": "Auto"}, {"value": "claude-sonnet-4.5", "name": "Claude Sonnet 4.5"}],
            }],
        }
    else:
        result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": i, "result": result}), flush=True)
"#;
    let hub = hub_with_harnesses(json!({
        "kiro": {"argv": ["python3", "-c", script], "family": "kiro"},
    }));
    hub.seed_probe_error("kiro", "Not logged in. Authentication required. (code -32000)");
    let row = crate::harness_health::HarnessHealth {
        id: "kiro".to_owned(),
        program: "python3".to_owned(),
        path: None,
        channel: crate::harness_health::channel::Channel::Native,
        package: None,
        version: None,
        latest: None,
        latest_checked_at: None,
        outdated: false,
        new_codex_models: None,
        auth: crate::harness_health::Auth::SignedIn,
        auth_detail: Some("signed in via keychain".to_owned()),
        login: Some("kiro-cli login".to_owned()),
        update: None,
        problem: None,
        checked_at: 0,
        auto_update: false,
        last_auto_update: None,
        codex_bundle: None,
    };
    hub.refresh_for_sign_in_changes(&[row]).await;
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while hub.model_lists.acp_list("kiro").is_none() && std::time::Instant::now() < deadline {
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
    let ids: Vec<String> = hub
        .model_lists
        .acp_list("kiro")
        .expect("signed-in health refresh must re-probe immediately without waiting 60 s")
        .models
        .into_iter()
        .map(|(id, _)| id)
        .collect();
    assert_eq!(ids, ["auto", "claude-sonnet-4.5"]);
    assert!(!hub.probe_failures_raw().contains_key("kiro"));
}
