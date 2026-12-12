use super::*;
use crate::cli::harness_login::auth_methods;
use serde_json::json;

/// Gemini CLI's `initialize` auth methods, as its ACP mode lists them.
fn gemini_methods() -> Vec<AuthMethod> {
    auth_methods(&json!({"authMethods": [
        {"id": "oauth-personal", "name": "Log in with Google"},
        {"id": "gemini-api-key", "name": "Use Gemini API key"},
        {"id": "vertex-ai", "name": "Vertex AI"},
        {"id": "cloud-shell", "name": "Cloud Shell"},
        {"id": "compute-default-credentials", "name": "Default credentials"},
    ]}))
}

fn ids(methods: &[AuthMethod]) -> Vec<&str> {
    methods.iter().map(|m| m.id.as_str()).collect()
}

#[test]
fn gemini_on_a_cloud_machine_with_auto_cloud_on_offers_a_key_or_a_cloud_project_only() {
    let kept = offered(gemini_methods(), key_only(Some("gemini"), true, true));
    assert_eq!(ids(&kept), ["gemini-api-key", "vertex-ai"]);
    assert!(kept.iter().all(|m| !m.name.contains("Google")), "{kept:?}");
}

#[test]
fn with_auto_cloud_off_gemini_keeps_every_method() {
    let all = gemini_methods();
    assert!(!key_only(Some("gemini"), false, true));
    assert_eq!(offered(all.clone(), key_only(Some("gemini"), false, true)), all);
}

#[test]
fn on_a_mac_gemini_keeps_every_method_even_with_auto_cloud_on() {
    assert!(!key_only(Some("gemini"), true, false));
    assert_eq!(offered(gemini_methods(), false).len(), 5);
}

#[test]
fn other_harnesses_keep_their_sign_ins_on_a_cloud_machine() {
    for family in [Some("antigravity"), Some("qwen"), Some("codex"), None] {
        assert!(!key_only(family, true, true), "{family:?}");
    }
}

#[test]
fn the_cloud_line_reads_as_the_setup_card_says_it() {
    assert_eq!(CLOUD_LINE, "Use a Gemini API key to run Gemini in Cloud");
}

#[test]
fn harness_login_lists_and_chooses_from_the_filtered_methods() {
    // Both the listing (`auth_state`) and the login (`login`) read the methods through the filter,
    // and a key-only login with no method starts no sign-in.
    let src = include_str!("harness_login.rs");
    assert!(
        !src.contains("let methods = auth_methods(&started.init);"),
        "an unfiltered read is left"
    );
    assert_eq!(
        src.matches("let methods = offered(cfg, id, auth_methods(&started.init));").count(),
        2
    );
    assert!(src.contains("None if key_only => bail!("));
}
