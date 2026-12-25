//! cmux#84290: a harness whose CLI has no account reads as signed out, never as "No models yet"
//! or a model list no prompt can use. Each case is the answer that harness's own CLI gave with no
//! sign-in (a scratch HOME, no provider keys, 2026-12-14), and the daemon must read it as a
//! sign-in owed: a refusal `probe_wants_sign_in` reads (the picker's Log In, `probeSignIn`), or a
//! refusal before the probe from the files `agent_files::file_auth` reads.

use super::*;
use crate::recovery::probe_wants_sign_in;
use std::collections::BTreeMap;

fn scratch_env(home: &std::path::Path) -> BTreeMap<String, String> {
    BTreeMap::from([
        ("HOME".to_owned(), home.display().to_string()),
        ("XDG_CONFIG_HOME".to_owned(), home.join(".config").display().to_string()),
        ("XDG_DATA_HOME".to_owned(), home.join(".local/share").display().to_string()),
    ])
}

/// Prime Agent signed out: one model, Prime Inference's default.
fn prime_signed_out() -> Value {
    json!({"sessionId": "s1", "configOptions": [
        {"id": "model", "name": "Model", "type": "select", "category": "model",
         "currentValue": "[\"prime-inference\",\"z-ai/glm-5.3\"]",
         "options": [{"value": "[\"prime-inference\",\"z-ai/glm-5.3\"]", "name": "GLM 5.3 (prime-inference)"}]},
        {"id": "thought_level", "name": "Thinking", "type": "select", "category": "thought_level",
         "currentValue": "off", "options": [{"value": "off", "name": "Off"}]},
    ]})
}

/// Refusals the agents' own ACP servers answered `session/new` with, signed out.
#[test]
fn every_refusing_harness_signed_out_reads_as_a_sign_in() {
    for (harness, refusal) in [
        ("muse", "log in to Muse before opening a session (code -32000)"),
        (
            "pi",
            "Authentication required: Configure an API key or log in with an OAuth provider. (code -32000)",
        ),
        ("grok", "Authentication required (code -32000)"),
        ("antigravity", "Authentication required (code -32000)"),
        ("cursor", "Authentication required (code -32000)"),
        (
            "kiro",
            "Authentication required. Not logged in. Set the KIRO_API_KEY environment variable or run `kiro-cli login` first. Then reconnect to start the Kiro agent. (code -32000)",
        ),
    ] {
        assert!(probe_wants_sign_in(refusal), "{harness}: {refusal}");
    }
}

/// Gemini CLI with no login names a key, words the shared reading keeps for a provider's key in
/// Models; from Gemini itself, with no Gemini sign-in on file, its Google sign-in is owed.
#[test]
fn gemini_signed_out_reads_as_its_own_sign_in() {
    let refused = "Gemini API key is missing or not configured. (code -32000)";
    assert!(!probe_wants_sign_in(refused), "another agent's Gemini provider asks for a key");
    for on_file in [Some(false), None] {
        let refusal = signed_out_refusal("gemini", refused, on_file)
            .unwrap_or_else(|| panic!("gemini signed out ({on_file:?}) was not a sign-in"));
        assert!(probe_wants_sign_in(&refusal), "{refusal}");
        assert!(refusal.contains("`gemini`"), "{refusal}");
    }
    assert!(signed_out_refusal("gemini", refused, Some(true)).is_none(), "a sign-in on file");
    assert!(signed_out_refusal("opencode", refused, Some(false)).is_none(), "its Gemini provider");
    assert!(signed_out_refusal("gemini", "the model probe timed out", None).is_none());
}

/// Agents that answer `session/new` signed out with no model, or only a model no prompt can use.
#[test]
fn every_listing_harness_signed_out_reads_as_a_sign_in() {
    let no_model = |mode: &str| {
        json!({"sessionId": "s1", "configOptions": [
            {"id": mode, "name": "Mode", "type": "select", "currentValue": "a", "options": [{"value": "a", "name": "A"}]},
        ]})
    };
    for (family, answer) in [
        ("omp", no_model("mode")),
        ("hermes", no_model("edit_approval_policy")),
        ("prime", prime_signed_out()),
    ] {
        let refusal = no_provider_refusal(family, &answer, Some(false))
            .unwrap_or_else(|| panic!("{family} signed out listed models"));
        assert!(probe_wants_sign_in(&refusal), "{family}: {refusal}");
    }
}

/// A stopped Ollama owes no sign-in (one refuses Send, and the chat is what starts it); a running
/// one with nothing to run does.
#[test]
fn a_stopped_ollama_is_not_a_sign_in_owed() {
    let empty = json!({"sessionId": "s1", "configOptions": []});
    let stopped = no_provider_refusal("ollama", &empty, None).expect("no model listed");
    assert!(!probe_wants_sign_in(&stopped), "{stopped}");
    assert!(!crate::harness_health::names_sign_in(&stopped), "{stopped}");
    let owed = no_provider_refusal("ollama", &empty, Some(false)).expect("no model listed");
    assert!(probe_wants_sign_in(&owed), "{owed}");
}

/// Prime Agent lists Prime Inference's default with or without a sign-in, so its files decide:
/// a Prime sign-in on file, another provider's models, or a wrapper (files say nothing) list.
#[test]
fn prime_lists_its_models_when_signed_in_or_given_another_provider() {
    assert!(no_provider_refusal("prime", &prime_signed_out(), Some(true)).is_none());
    assert!(no_provider_refusal("prime", &prime_signed_out(), None).is_none());
    let anthropic = json!({"sessionId": "s1", "configOptions": [
        {"id": "model", "type": "select", "category": "model",
         "currentValue": "[\"anthropic\",\"claude-opus-4-7\"]",
         "options": [
            {"value": "[\"anthropic\",\"claude-opus-4-7\"]", "name": "Claude Opus 4.7 (anthropic)"},
            {"value": "[\"prime-inference\",\"z-ai/glm-5.3\"]", "name": "GLM 5.3 (prime-inference)"},
         ]},
    ]});
    assert!(no_provider_refusal("prime", &anthropic, Some(false)).is_none());
}

/// Muse and DeepSeek with none of their sign-ins are refused before the probe starts: Muse's own
/// refusal comes only after its launcher runs, and DeepSeek's ACP server lists
/// `deepseek-v4-flash` signed out. A sign-in on file lets the probe run.
#[test]
fn muse_and_deepseek_with_no_sign_in_are_refused_before_the_probe() {
    let home = tempfile::tempdir().unwrap();
    let env = scratch_env(home.path());
    for (family, program) in [("muse", "/opt/bin/muse"), ("deepseek", "/opt/bin/dsh")] {
        let refusal = setup_owed_refusal(family, Some(std::path::Path::new(program)), &env)
            .unwrap_or_else(|| panic!("{family} signed out was probed"));
        assert!(probe_wants_sign_in(&refusal), "{family}: {refusal}");
        assert_eq!(
            signed_in_on_file(family, Some(std::path::Path::new(program)), &env),
            Some(false),
            "{family}"
        );
    }
    let muse = home.path().join(".config/muse/auth.json");
    std::fs::create_dir_all(muse.parent().unwrap()).unwrap();
    std::fs::write(&muse, r#"{"providers": {"meta": {"kind": "oauth"}}}"#).unwrap();
    std::fs::create_dir_all(home.path().join(".dsh")).unwrap();
    std::fs::write(home.path().join(".dsh/.env"), "DEEPSEEK_API_KEY=k\n").unwrap();
    for (family, program) in [("muse", "/opt/bin/muse"), ("deepseek", "/opt/bin/dsh")] {
        let path = std::path::Path::new(program);
        assert!(setup_owed_refusal(family, Some(path), &env).is_none(), "{family}");
        assert_eq!(signed_in_on_file(family, Some(path), &env), Some(true), "{family}");
    }
    // A wrapper's sign-in is its own business.
    let wrapper = std::path::Path::new("/opt/bin/prime-wrapper");
    assert_eq!(signed_in_on_file("prime", Some(wrapper), &env), None);
}

/// Prime Agent with no Prime sign-in but another provider's key lists that provider's models
/// (`OPENAI_API_KEY`: 48, `ANTHROPIC_API_KEY`: 18, prime-agent 0.4, scratch HOME 2026-12-14), so
/// its files never refuse its probe: a key the daemon does not know about must not read signed out.
#[test]
fn prime_with_no_prime_sign_in_is_still_probed() {
    let home = tempfile::tempdir().unwrap();
    let env = scratch_env(home.path());
    let program = std::path::Path::new("/opt/bin/prime-agent");
    assert!(setup_owed_refusal("prime", Some(program), &env).is_none());
    assert_eq!(signed_in_on_file("prime", Some(program), &env), Some(false));
}

/// With `NO_BROWSER=true`, Gemini CLI rejects stale/invalid cached OAuth credentials even while
/// `oauth_creds.json` is still on disk.
#[test]
fn gemini_manual_authorization_required_even_with_stale_creds_reads_as_sign_in() {
    for refused in [
        "Manual authorization is required but the current session is non-interactive. Please run the Gemini CLI in an interactive terminal to log in, provide a GEMINI_API_KEY, or ensure Application Default Credentials are configured. (code -32000)",
        "Failed to authenticate with user code.",
    ] {
        for on_file in [Some(true), Some(false), None] {
            let refusal = signed_out_refusal("gemini", refused, on_file)
                .unwrap_or_else(|| panic!("gemini manual auth ({on_file:?}) was not a sign-in"));
            assert!(probe_wants_sign_in(&refusal), "{refusal}");
            assert!(refusal.contains("`gemini`"), "{refusal}");
        }
        assert!(signed_out_refusal("opencode", refused, Some(false)).is_none());
    }
}
