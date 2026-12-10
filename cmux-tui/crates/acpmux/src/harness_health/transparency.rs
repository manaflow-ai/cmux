//! What a harness health row says about where its sign-in comes from and where its requests go
//! (`auth_source`, `endpoint`): text for the surfaces that show it (Meet Chief, Chief Settings).

use super::{Auth, Subject, codex_login_in_file};
use std::path::Path;

/// Human-readable `(auth_source, endpoint)` for transparency surfaces (Meet Chief, Chief Settings),
/// computed without prompting the macOS login keychain or exposing credential values.
pub(super) fn transparency_for(
    s: &Subject,
    installed: bool,
    auth: Auth,
) -> (Option<String>, Option<String>) {
    let program = Path::new(&s.program)
        .file_name()
        .map(|n| n.to_string_lossy().to_lowercase())
        .unwrap_or_default();
    if s.id == crate::config::CMUX_MODELS_PROFILE {
        let endpoint = s
            .env
            .get("ANTHROPIC_BASE_URL")
            .and_then(|raw| {
                let trimmed = raw.trim().trim_end_matches('/');
                let stripped = trimmed
                    .strip_prefix("https://")
                    .or_else(|| trimmed.strip_prefix("http://"))
                    .unwrap_or(trimmed);
                (!stripped.is_empty()).then(|| stripped.to_owned())
            })
            .unwrap_or_else(|| "cmux.com/v1/inference".to_owned());
        let auth_source = if !installed {
            None
        } else if auth == Auth::SignedOut {
            Some("Sign in to cmux".to_owned())
        } else if auth == Auth::Expired {
            Some("cmux sign-in expired".to_owned())
        } else {
            Some("cmux account (Free, Non-ZDR)".to_owned())
        };
        return (auth_source, Some(endpoint));
    }
    match s.family.as_str() {
        "claude" => {
            if program == "sr2" || crate::sr2_priority::is_sr2_launcher(&program) {
                return (
                    installed.then(|| "SR2 account pool".to_owned()),
                    Some("SR2 gateway".to_owned()),
                );
            }
            let env = crate::login_env::effective_for(Some("claude"), &s.env);
            let found = crate::claude_auth::find(&env);
            let endpoint = if let Some(host) = found.endpoint.as_deref() {
                let base_url = env.get("ANTHROPIC_BASE_URL").map(String::as_str);
                if base_url.is_some_and(crate::sr2_cost_labels::is_sr2_gateway) {
                    format!("SR2 gateway ({host})")
                } else {
                    host.to_owned()
                }
            } else if found.env_keys.iter().any(|k| k == "CLAUDE_CODE_USE_BEDROCK") {
                "Amazon Bedrock".to_owned()
            } else if found.env_keys.iter().any(|k| k == "CLAUDE_CODE_USE_VERTEX") {
                "Google Vertex AI".to_owned()
            } else if found.env_keys.iter().any(|k| k == "CLAUDE_CODE_USE_FOUNDRY") {
                "Microsoft Foundry".to_owned()
            } else {
                "api.anthropic.com".to_owned()
            };
            let auth_source = if !installed {
                None
            } else if auth == Auth::SignedOut {
                Some("Not signed in".to_owned())
            } else if auth == Auth::Expired {
                Some("Sign-in expired".to_owned())
            } else {
                Some(crate::session_status::auth_label(&found, |key| {
                    if s.env.contains_key(key) { "profile".to_owned() } else { "env".to_owned() }
                }))
            };
            (auth_source, Some(endpoint))
        }
        "codex" => {
            let env = crate::login_env::effective_for(Some("codex"), &s.env);
            let login_in_file = codex_login_in_file(&env);
            let (source, endpoint) = super::codex_provider::transparency(&env, auth, login_in_file);
            (installed.then_some(source), Some(endpoint))
        }
        "antigravity" => {
            let env = crate::login_env::effective_for(Some("antigravity"), &s.env);
            let auth_source = if !installed {
                None
            } else if auth == Auth::SignedOut {
                Some("Not signed in (agy acp --login)".to_owned())
            } else if auth == Auth::Expired {
                Some("Google sign-in expired".to_owned())
            } else if env.get("GEMINI_API_KEY").is_some_and(|v| !v.is_empty()) {
                Some("GEMINI_API_KEY".to_owned())
            } else {
                Some("Google account (agy)".to_owned())
            };
            (auth_source, Some("antigravity.google".to_owned()))
        }
        _ => (None, None),
    }
}
