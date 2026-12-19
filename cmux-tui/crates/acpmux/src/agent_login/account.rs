//! Account login metadata used by account rows and account sign-in routes.
//!
//! The module lives below `agent_login` so the server can depend on it without a hub dependency.

use base64::Engine as _;
use serde_json::Value;
use std::path::{Path, PathBuf};

/// The folder a new account's login lives in: `<home>/.cmux/accounts/<id>`.
pub fn account_home(user_home: &Path, id: &str) -> PathBuf {
    user_home.join(".cmux/accounts").join(id)
}

#[derive(Default)]
pub(crate) struct Login {
    pub(crate) signed_in: bool,
    pub(crate) plan: Option<String>,
    pub(crate) email: Option<String>,
    /// The organization or workspace the login signs in to, as its provider names it;
    /// `Personal` for a person's own one. One email can sign in to more than one.
    pub(crate) org: Option<String>,
    /// That organization's own id (Claude's `organizationUuid`, ChatGPT's account id): two logins
    /// with one email and one org id are the same account.
    pub(crate) org_id: Option<String>,
}

/// What [`Login::org`] says for a person's own organization.
pub(crate) const PERSONAL_ORG: &str = "Personal";

/// An organization name as a row shows it: Claude names a person's own one
/// "<name>'s Organization", which reads as `Personal`.
fn org_name(name: Option<String>) -> Option<String> {
    let name = name?;
    let personal =
        ["'s Organization", "\u{2019}s Organization"].iter().any(|end| name.ends_with(end));
    Some(if personal { PERSONAL_ORG.to_owned() } else { name })
}

/// A Codex login folder's sign-in: its `auth.json`, and the plan and email
/// its id token names.
pub(crate) fn codex_login(folder: &Path) -> Login {
    let Ok(text) = std::fs::read_to_string(folder.join("auth.json")) else {
        return Login::default();
    };
    let auth: Value = serde_json::from_str(&text).unwrap_or(Value::Null);
    let claims = auth
        .pointer("/tokens/id_token")
        .and_then(Value::as_str)
        .and_then(|jwt| jwt.split('.').nth(1))
        .and_then(|payload| {
            base64::engine::general_purpose::URL_SAFE_NO_PAD
                .decode(payload.trim_end_matches('='))
                .ok()
        })
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .unwrap_or(Value::Null);
    let text_at = |v: &Value, pointer: &str| {
        v.pointer(pointer).and_then(Value::as_str).filter(|s| !s.is_empty()).map(str::to_owned)
    };
    Login {
        signed_in: crate::agent_login::signed_in_at(crate::agent_login::Agent::Codex, folder),
        plan: text_at(&claims, "/https:~1~1api.openai.com~1auth/chatgpt_plan_type"),
        email: text_at(&claims, "/email"),
        org: claims
            .pointer("/https:~1~1api.openai.com~1auth/organizations")
            .and_then(Value::as_array)
            .and_then(|orgs| {
                orgs.iter().find(|o| o.get("is_default").and_then(Value::as_bool) == Some(true))
            })
            .and_then(|o| text_at(o, "/title")),
        org_id: text_at(&claims, "/https:~1~1api.openai.com~1auth/chatgpt_account_id"),
    }
}

/// A Claude Code login in `folder` (`CLAUDE_CONFIG_DIR`), else the default
/// one: its `.credentials.json` OAuth login where the CLI keeps one in a file,
/// or the OAuth account `.claude.json` names (macOS keeps the token in the
/// Keychain, so the file is all there is to read). The email comes from
/// `.claude.json`.
pub(crate) fn claude_login(folder: Option<&Path>) -> Login {
    let Some(home) = dirs::home_dir() else { return Login::default() };
    let (store, file) = match folder {
        Some(folder) => (folder.to_path_buf(), folder.join(".claude.json")),
        None => (home.join(".claude"), home.join(".claude.json")),
    };
    let credentials = crate::agent_login::signed_in_at(crate::agent_login::Agent::Claude, &store);
    let Ok(text) = std::fs::read_to_string(file) else {
        return Login { signed_in: credentials, ..Login::default() };
    };
    let v: Value = serde_json::from_str(&text).unwrap_or(Value::Null);
    let account = v.get("oauthAccount");
    let text_at = |key: &str| {
        account
            .and_then(|a| a.get(key))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
    };
    let plan_tier = |obj: Option<&Value>| -> Option<String> {
        let tier = obj
            .and_then(|o| {
                o.get("planTier")
                    .or_else(|| o.get("rateLimitTier"))
                    .or_else(|| o.get("subscriptionType"))
            })
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())?;
        let lower = tier.to_ascii_lowercase();
        if lower.contains("ultra") || lower.contains("max_20x") || lower.contains("max20x") {
            Some("ultra".to_owned())
        } else if lower.contains("max_5x") || lower == "max" || lower.contains("claude_max") {
            Some("max".to_owned())
        } else if lower == "pro" || lower.contains("claude_pro") {
            Some("pro".to_owned())
        } else if lower == "team" || lower == "enterprise" || lower == "free" {
            Some(lower)
        } else {
            None
        }
    };
    Login {
        signed_in: credentials || account.is_some_and(|a| !a.is_null()),
        plan: plan_tier(account).or_else(|| plan_tier(Some(&v))),
        email: text_at("emailAddress"),
        org: org_name(text_at("organizationName")),
        org_id: text_at("organizationUuid"),
    }
}
