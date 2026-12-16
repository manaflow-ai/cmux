//! Which Google account Gemini CLI or Antigravity runs as on this machine (Leo, 2026-11-30:
//! "i have a couple google accounts so idk which one this is supposed to be").
//!
//! Read only, never a token: Antigravity's own token files (`antigravity_token_paths`: the ACP
//! token and the `agy` CLI's `antigravity-cli/antigravity-oauth-token`, whose `id_token_email`
//! names the account), their `email` field or id token `email` claim, else `~/.gemini/google_accounts.json`'s `active` (the Gemini CLI login,
//! which Antigravity shares when it has none of its own). `others` are the accounts that file
//! remembers besides the active one (`old`), so a client can say there are several.

use std::path::Path;

use base64::Engine as _;
use serde_json::Value;

use super::antigravity::antigravity_token_paths;
use super::{Agent, Cli};

#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct GoogleAccount {
    pub(crate) email: Option<String>,
    pub(crate) others: Vec<String>,
}

/// Whether `agent` has its own Google OAuth login in `store`.
pub(crate) fn signed_in(cli: &Cli, agent: Agent, store: &Path) -> bool {
    let has_file = |path: &Path| {
        std::fs::metadata(path).is_ok_and(|metadata| metadata.is_file() && metadata.len() > 0)
    };
    match agent {
        Agent::Antigravity => antigravity_token_paths(cli, store).iter().any(|path| has_file(path)),
        Agent::Gemini => has_file(&store.join("oauth_creds.json")),
        _ => false,
    }
}

/// The account for `agent` with its store at `store` (`~/.gemini` or `$GEMINI_HOME`).
pub(crate) fn read(cli: &Cli, agent: Agent, store: &Path) -> GoogleAccount {
    let listed = std::fs::read_to_string(store.join("google_accounts.json"))
        .ok()
        .and_then(|t| serde_json::from_str::<Value>(&t).ok())
        .unwrap_or(Value::Null);
    let active = text(listed.get("active"));
    let own = match agent {
        Agent::Antigravity => {
            antigravity_token_paths(cli, store).iter().find_map(|f| token_email(f))
        }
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

/// The email of an Antigravity sign-in stored directly under `store`.
pub(crate) fn antigravity_email_at(store: &Path) -> Option<String> {
    [
        store.join("antigravity-acp/acp_token.json"),
        store.join("antigravity-cli/antigravity-oauth-token"),
    ]
    .iter()
    .find_map(|f| token_email(f))
}

/// The `/status` label for a Google OAuth account. A remembered Gemini account cannot label an
/// Antigravity chat after Antigravity itself has signed out.
pub(crate) fn auth_source(cli: &Cli, agent: Agent) -> Option<String> {
    let store = cli.store(agent);
    if !signed_in(cli, agent, &store) {
        return None;
    }
    let account = read(cli, agent, &store);
    let email = account.email?;
    Some(match account.others.len() {
        0 => format!("{email} (Google account)"),
        n => format!("{email} (Google account; {n} more on this machine)"),
    })
}

fn text(v: Option<&Value>) -> Option<String> {
    v.and_then(Value::as_str).map(str::trim).filter(|s| s.contains('@')).map(str::to_owned)
}

/// An OAuth token file's account: its `email` field, else its id token's `email` claim
/// (decoded without verifying: a label, not a credential).
fn token_email(file: &Path) -> Option<String> {
    let v: Value = serde_json::from_str(&std::fs::read_to_string(file).ok()?).ok()?;
    // `agy`'s own token file keeps the account as `id_token_email`.
    if let Some(email) = text(v.get("email")).or_else(|| text(v.get("id_token_email"))) {
        return Some(email);
    }
    let jwt = v.get("id_token").or_else(|| v.pointer("/token/id_token"))?.as_str()?;
    let payload = jwt.split('.').nth(1)?;
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(payload.trim_end_matches('='))
        .ok()?;
    text(serde_json::from_slice::<Value>(&bytes).ok()?.get("email"))
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    /// A CLI whose home is `home`, so the machine's own `~/.gemini` never answers a test.
    fn cli_at(home: &Path) -> Cli {
        let mut cli = Cli::default();
        cli.env.insert("HOME".into(), home.display().to_string());
        cli
    }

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
            read(&cli_at(d.path()), Agent::Antigravity, d.path()),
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
        let got = read(&cli_at(d.path()), Agent::Antigravity, d.path());
        assert_eq!(got.email.as_deref(), Some("work@corp.com"));
        // The shared file's accounts other than the one Antigravity runs as.
        assert_eq!(got.others, vec!["home@gmail.com".to_string()]);
    }

    #[test]
    fn antigravity_reads_the_agy_cli_token_email() {
        // What `agy` writes on a real Mac: `antigravity-cli/antigravity-oauth-token` with the
        // account in `id_token_email` beside the token (no ACP token file).
        let d = tempfile::tempdir().unwrap();
        std::fs::write(
            d.path().join("google_accounts.json"),
            r#"{"active":"home@gmail.com","old":[]}"#,
        )
        .unwrap();
        std::fs::create_dir_all(d.path().join("antigravity-cli")).unwrap();
        std::fs::write(
            d.path().join("antigravity-cli/antigravity-oauth-token"),
            r#"{"token":{"access_token":"x"},"auth_method":"oauth","id_token_email":"work@corp.com"}"#,
        )
        .unwrap();
        let got = read(&cli_at(d.path()), Agent::Antigravity, d.path());
        assert_eq!(got.email.as_deref(), Some("work@corp.com"));
        assert_eq!(got.others, vec!["home@gmail.com".to_string()]);
    }

    #[test]
    fn nothing_signed_in_names_no_account() {
        let d = tempfile::tempdir().unwrap();
        assert_eq!(read(&cli_at(d.path()), Agent::Gemini, d.path()), GoogleAccount::default());
    }

    #[test]
    fn signed_out_antigravity_does_not_use_geminis_remembered_account() {
        let d = tempfile::tempdir().unwrap();
        let mut cli = cli_at(d.path());
        cli.env.insert("GEMINI_HOME".into(), d.path().display().to_string());
        std::fs::write(
            d.path().join("google_accounts.json"),
            r#"{"active":"home@gmail.com","old":["work@corp.com"]}"#,
        )
        .unwrap();
        assert_eq!(auth_source(&cli, Agent::Antigravity), None);
    }
}
