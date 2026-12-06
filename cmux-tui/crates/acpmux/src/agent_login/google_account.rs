//! Which Google account Gemini CLI or Antigravity runs as on this machine (Leo, 2026-11-30:
//! "i have a couple google accounts so idk which one this is supposed to be").
//!
//! Read only, never a token: Antigravity's own token file's id token `email` claim (or an
//! `email` field), else `~/.gemini/google_accounts.json`'s `active` (the Gemini CLI login,
//! which Antigravity shares when it has none of its own). `others` are the accounts that file
//! remembers besides the active one (`old`), so a client can say there are several.

use std::path::Path;

use base64::Engine as _;
use serde_json::Value;

use super::Agent;

#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct GoogleAccount {
    pub(crate) email: Option<String>,
    pub(crate) others: Vec<String>,
}

/// The account for `agent` with its store at `store` (`~/.gemini` or `$GEMINI_HOME`).
pub(crate) fn read(agent: Agent, store: &Path) -> GoogleAccount {
    let listed = std::fs::read_to_string(store.join("google_accounts.json"))
        .ok()
        .and_then(|t| serde_json::from_str::<Value>(&t).ok())
        .unwrap_or(Value::Null);
    let active = text(listed.get("active"));
    let own = match agent {
        Agent::Antigravity => token_email(&store.join("antigravity-acp/acp_token.json")),
        _ => token_email(&store.join("oauth_creds.json")),
    };
    let email = own.or_else(|| active.clone());
    let mut others: Vec<String> = Vec::new();
    let old = listed.get("old").and_then(Value::as_array).into_iter().flatten();
    for other in active.into_iter().chain(old.filter_map(|v| text(Some(v)))) {
        if Some(&other) != email.as_ref() && !others.contains(&other) {
            others.push(other);
        }
    }
    GoogleAccount { email, others }
}

fn text(v: Option<&Value>) -> Option<String> {
    v.and_then(Value::as_str).map(str::trim).filter(|s| s.contains('@')).map(str::to_owned)
}

/// An OAuth token file's account: its `email` field, else its id token's `email` claim
/// (decoded without verifying: a label, not a credential).
fn token_email(file: &Path) -> Option<String> {
    let v: Value = serde_json::from_str(&std::fs::read_to_string(file).ok()?).ok()?;
    if let Some(email) = text(v.get("email")) {
        return Some(email);
    }
    let jwt = v.get("id_token").or_else(|| v.pointer("/token/id_token"))?.as_str()?;
    let payload = jwt.split('.').nth(1)?;
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(payload.trim_end_matches('='))
        .ok()?;
    text(serde_json::from_slice::<Value>(&bytes).ok()?.get("email"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn jwt(claims: &str) -> String {
        let enc = base64::engine::general_purpose::URL_SAFE_NO_PAD;
        format!("{}.{}.sig", enc.encode("{}"), enc.encode(claims))
    }

    #[test]
    fn antigravity_prefers_its_own_token_then_the_shared_active_account() {
        let d = tempfile::tempdir().unwrap();
        std::fs::write(
            d.path().join("google_accounts.json"),
            r#"{"active":"home@gmail.com","old":["work@corp.com","home@gmail.com"]}"#,
        )
        .unwrap();
        assert_eq!(
            read(Agent::Antigravity, d.path()),
            GoogleAccount {
                email: Some("home@gmail.com".into()),
                others: vec!["work@corp.com".into()]
            }
        );
        std::fs::create_dir_all(d.path().join("antigravity-acp")).unwrap();
        std::fs::write(
            d.path().join("antigravity-acp/acp_token.json"),
            format!(r#"{{"id_token":"{}"}}"#, jwt(r#"{"email":"work@corp.com"}"#)),
        )
        .unwrap();
        let got = read(Agent::Antigravity, d.path());
        assert_eq!(got.email.as_deref(), Some("work@corp.com"));
        // The shared file's accounts other than the one Antigravity runs as.
        assert_eq!(got.others, vec!["home@gmail.com".to_string()]);
    }

    #[test]
    fn nothing_signed_in_names_no_account() {
        let d = tempfile::tempdir().unwrap();
        assert_eq!(read(Agent::Gemini, d.path()), GoogleAccount::default());
    }
}
