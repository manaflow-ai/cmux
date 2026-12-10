//! Local Sign in with ChatGPT browser PKCE OAuth for `_acpmux/account/sign_in { family: "codex" }`.
//! Runs on desktop machines where the user's browser reaches `127.0.0.1:1455/auth/callback`
//! (or fallback port 1457), avoiding `--device-auth` failures on org/Business/Enterprise workspaces.

use std::sync::Arc;

use serde_json::{Value, json};

use super::super::agent_login::{error, machine};
use super::{NAME_MAX, Pending, lock_pending, text};
use crate::agent_login::{self as login, Agent, LoginError, reason};
use crate::hub::Hub;
use crate::routes;
use crate::rpc::RpcError;

/// A local ChatGPT browser OAuth sign-in started via `hub.chatgpt.begin`.
pub(super) struct ChatgptPending {
    pub(super) attempt: String,
    pub(super) name: Option<String>,
}

pub(super) fn is_auto_chatgpt_name(name: &str) -> bool {
    let trimmed = name.trim();
    if trimmed.eq_ignore_ascii_case("chatgpt") {
        return true;
    }
    trimmed
        .strip_prefix("ChatGPT ")
        .or_else(|| trimmed.strip_prefix("chatgpt "))
        .is_some_and(|rest| !rest.is_empty() && rest.bytes().all(|b| b.is_ascii_digit()))
}

pub(super) async fn start(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    machine(hub).refuse_shared().map_err(error)?;
    let custom_name = text(params, "name")
        .map(str::trim)
        .filter(|n| !n.is_empty() && !is_auto_chatgpt_name(n))
        .map(|n| n.chars().take(NAME_MAX).collect::<String>());
    let (dir, home) = routes::places(&*hub.config.read().await);
    let places = crate::chatgpt::Places { routes: dir, home };
    let announcer = hub.clone();
    let finished = move |status: &crate::chatgpt::Status| {
        if matches!(status, crate::chatgpt::Status::Done(_)) {
            super::super::connections::announce_later(&announcer);
        }
    };
    let begun = hub.chatgpt.begin(places, None, finished).await.map_err(|f| {
        let why = if f.code == "port_busy" { reason::BUSY } else { reason::FAILED };
        error(LoginError::new(why, f.message))
    })?;
    let login_id = format!("chatgpt:{}", begun.attempt);
    let attempt = begun.attempt.clone();
    lock_pending().insert(
        login_id.clone(),
        Pending {
            agent: Agent::Codex,
            account: Some("codex".into()),
            route: None,
            add: None,
            chatgpt: Some(ChatgptPending { attempt, name: custom_name }),
            busy: false,
        },
    );
    let cleanup_hub = hub.clone();
    let cleanup_id = login_id.clone();
    let _expiry = hub.scope.spawn_until_cancelled("account-sign-in-chatgpt-expiry", async move {
        tokio::time::sleep(login::EXPIRY.saturating_add(std::time::Duration::from_secs(5))).await;
        let stale = {
            let mut table = lock_pending();
            match table.get(&cleanup_id) {
                Some(p) if !p.busy => table.remove(&cleanup_id),
                _ => None,
            }
        };
        if let Some(p) = stale
            && let Some(chatgpt) = p.chatgpt
        {
            let _ = cleanup_hub.chatgpt.cancel(&chatgpt.attempt).await;
        }
    });
    let expires_at_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
        .saturating_add(login::EXPIRY.as_millis() as u64);
    Ok(json!({
        "account": "codex",
        "loginId": login_id,
        "url": begun.url,
        "autoUrl": begun.url,
        "callbackPort": begun.port,
        "pageHosts": ["auth.openai.com"],
        "needsCode": false,
        "expiresAtMs": expires_at_ms,
        "added": true,
    }))
}

pub(super) async fn finish(
    hub: &Arc<Hub>,
    login_id: &str,
    attempt: &str,
    custom_name: Option<String>,
) -> Result<Value, RpcError> {
    let waited = hub.chatgpt.wait(attempt, login::EXPIRY).await;
    let _ = lock_pending().remove(login_id);
    match waited {
        Ok(crate::chatgpt::Status::Done(id)) => {
            let config = hub.config.read().await.clone();
            let (dir, state) = routes::places(&config);
            let route_id = id.clone();
            let _ = tokio::task::spawn_blocking(move || {
                if let Some(name) = custom_name {
                    let _ = routes::edit(dir.as_deref(), &route_id, |file| {
                        file.name = Some(name);
                        Ok(())
                    });
                }
                if !super::super::accounts::has_usable_default(dir.as_deref(), &state, "codex")
                    && let Err(e) =
                        routes::set_default_binding(&config, "family:codex", Some(&route_id))
                {
                    tracing::warn!(
                        account = %route_id,
                        error = %e,
                        "account sign-in: auto-bind default for ChatGPT browser account"
                    );
                }
            })
            .await;
            super::super::connections::announce_later(hub);
            Ok(json!({"signedIn": true, "account": id}))
        }
        Ok(crate::chatgpt::Status::Pending) => {
            let _ = hub.chatgpt.cancel(attempt).await;
            Err(error(LoginError::new(reason::EXPIRED, "the sign-in expired: start again")))
        }
        Ok(crate::chatgpt::Status::Cancelled) => {
            Err(error(LoginError::new("cancelled", "the ChatGPT sign-in was cancelled")))
        }
        Ok(crate::chatgpt::Status::Failed(code)) => {
            let (why, msg) = match code.as_str() {
                "access_denied" => (reason::DENIED, "the ChatGPT sign-in was declined"),
                "timeout" | "expired_token" => {
                    (reason::EXPIRED, "the sign-in expired: start again")
                }
                "port_busy" => (reason::BUSY, "another ChatGPT sign-in holds the callback port"),
                "already_signed_in" => {
                    ("already_signed_in", "this ChatGPT account is already connected")
                }
                "no_chatgpt_account" => {
                    ("no_chatgpt_account", "this OpenAI account has no ChatGPT plan")
                }
                _ => (reason::FAILED, "ChatGPT sign-in did not finish"),
            };
            Err(error(LoginError::new(why, msg)))
        }
        Ok(crate::chatgpt::Status::WrongAccount { .. }) => {
            Err(error(LoginError::new(reason::FAILED, "ChatGPT approved a different account")))
        }
        Err(f) => Err(error(LoginError::new(reason::UNKNOWN_LOGIN, f.message))),
    }
}

pub(super) async fn cancel_for_hub(hub: &Arc<Hub>, login_id: &str) -> bool {
    let chatgpt_attempt = {
        let mut table = lock_pending();
        match table.get(login_id) {
            Some(p) if p.chatgpt.is_some() => {
                let attempt = p.chatgpt.as_ref().map(|c| c.attempt.clone());
                if !p.busy {
                    table.remove(login_id);
                }
                attempt
            }
            _ => None,
        }
    };
    if let Some(attempt) = chatgpt_attempt {
        let _ = hub.chatgpt.cancel(&attempt).await;
        return true;
    }
    super::cancel(login_id)
}
