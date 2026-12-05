//! [`signed_in_at`]: whether a harness's own sign-in is in its store, split out of
//! `agent_login.rs` (the god-file budget).

use std::collections::BTreeMap;
use std::path::Path;

use serde_json::Value;
use zeroize::Zeroizing;

use super::{Agent, dotenv_value};

/// Whether `agent`'s own sign-in is in `store`, read as `agent-auth.sh`
/// reads it (`cmux_agent_has_own_login`), never the values: Claude's
/// `.credentials.json` with `claudeAiOauth`; Codex's `auth.json` with tokens
/// or an API key; Gemini's `oauth_creds.json`, or a `.env` with a non-empty
/// `GEMINI_API_KEY`; Grok's OAuth entry with a refresh token.
pub fn signed_in_at(agent: Agent, store: &Path) -> bool {
    let read = |name: &str| {
        std::fs::read(store.join(name)).ok().and_then(|b| serde_json::from_slice::<Value>(&b).ok())
    };
    match agent {
        Agent::Claude => read(".credentials.json")
            .and_then(|v| v.get("claudeAiOauth").map(|o| !o.is_null()))
            .unwrap_or(false),
        Agent::Codex => read("auth.json").is_some_and(|v| {
            v.get("tokens").and_then(Value::as_object).is_some_and(|t| !t.is_empty())
                || v.get("OPENAI_API_KEY").and_then(Value::as_str).is_some_and(|k| !k.is_empty())
        }),
        Agent::Gemini => {
            store.join("oauth_creds.json").is_file()
                || std::fs::read(store.join(".env")).ok().is_some_and(|b| {
                    let text = Zeroizing::new(String::from_utf8_lossy(&b).into_owned());
                    dotenv_value(&text, "GEMINI_API_KEY").is_some_and(|v| !v.is_empty())
                })
        }
        Agent::Antigravity => {
            store.join("antigravity-acp/acp_token.json").is_file()
                || store.join("antigravity-cli/antigravity-oauth-token").is_file()
                || std::fs::read(store.join(".env")).ok().is_some_and(|b| {
                    let text = Zeroizing::new(String::from_utf8_lossy(&b).into_owned());
                    dotenv_value(&text, "GEMINI_API_KEY").is_some_and(|v| !v.is_empty())
                })
        }
        Agent::Grok | Agent::Cursor => {
            use serde_json::value::RawValue;
            type Fields<'a> = BTreeMap<String, &'a RawValue>;
            let Ok(bytes) = std::fs::read(store.join("auth.json")) else { return false };
            let bytes = Zeroizing::new(bytes);
            let Ok(fields) = serde_json::from_slice::<Fields<'_>>(&bytes) else { return false };
            // Inspect the JSON shape without decoding or copying any token.
            let nonempty_string =
                |value: &&RawValue| value.get().starts_with('"') && value.get() != "\"\"";
            match agent {
                Agent::Grok => fields.iter().any(|(name, entry)| {
                    name.strip_prefix("https://auth.x.ai::").is_some_and(|id| !id.is_empty())
                        && serde_json::from_str::<Fields<'_>>(entry.get()).is_ok_and(|fields| {
                            fields.get("refresh_token").is_some_and(nonempty_string)
                        })
                }),
                // Cursor's token field names have moved between releases.
                _ => fields.values().any(nonempty_string),
            }
        }

        // OpenCode's `auth.json`: a non-empty object, as `agent-auth.sh` reads it.
        Agent::OpenCode => {
            read("auth.json").is_some_and(|v| v.as_object().is_some_and(|o| !o.is_empty()))
        }
        Agent::Pi => read(super::pi::CREDENTIAL).is_some_and(|v| super::pi::signed_in(&v)),
        // gh's `hosts.yml` holds its tokens: never read. gh's own exit says it (`finish`), and
        // `github::accounts` asks gh which accounts it has.
        Agent::Github => false,
    }
}
