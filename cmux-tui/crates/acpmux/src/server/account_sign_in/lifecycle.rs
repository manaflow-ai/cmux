//! The account lifecycle (`account_lifecycle.rs`) recorded around `account_sign_in::handle`, and
//! the methods that read it (`_acpmux/accounts/state`, `_acpmux/accounts/models`,
//! `_acpmux/chat/select`, `state.rs`).
//!
//! It wraps the sign-in methods rather than living in them, so the sign-in code stays as it
//! was and a branch that reworks it (another sign-in flow, a new family) merges with this one
//! without a conflict: each method's own params and reply say what happened. A start's reply
//! names its login, link and expiry; a finish's reply says whether it signed in; a cancel names
//! its login. A switch is `switching` while it runs; a sign-out first ends a sign-in of the same
//! account that still runs.

use std::sync::Arc;

use serde_json::{Value, json};

use super::{GITHUB_PREFIX, accounts, cancel, field, flag, github_rows, state};
use crate::account_lifecycle::{Event, Registry, SignIn};
use crate::hub::Hub;
use crate::rpc::{RpcError, method};
use crate::server::Conn;

/// The methods that only read or set through the lifecycle, served by [`handle`] itself.
pub(in crate::server) const METHODS: &[&str] =
    &[method::MUX_ACCOUNTS_STATE, method::MUX_ACCOUNTS_MODELS, method::MUX_CHAT_SELECT];

/// Whether `m` is answered here: the sign-in methods (recorded around them) and [`METHODS`].
pub(in crate::server) fn handles(m: &str) -> bool {
    METHODS.contains(&m) || super::METHODS.contains(&m)
}

fn text<'a>(params: &'a Value, key: &str) -> Option<&'a str> {
    params.get(key).and_then(Value::as_str).filter(|v| !v.is_empty())
}

/// A failed reply's reason (its `data.reason`), else `failed`.
pub fn reason_of(e: &RpcError) -> String {
    e.data
        .as_ref()
        .and_then(|d| d.get("reason"))
        .and_then(Value::as_str)
        .unwrap_or("failed")
        .to_owned()
}

/// The account and family a `sign_in`'s params name before it runs: a listed account, else the
/// family (an add's id is known only from its reply).
fn sign_in_target(params: &Value, rows: &[Value]) -> Option<(String, String)> {
    if let Some(id) = text(params, "account") {
        let family = if id.starts_with(GITHUB_PREFIX) {
            "github".to_owned()
        } else {
            field(rows.iter().find(|r| field(r, "id") == Some(id))?, "family")?.to_owned()
        };
        return Some((id.to_owned(), family));
    }
    let family = text(params, "family")?;
    Some((family.to_owned(), family.to_owned()))
}

/// The sign-in card a start's reply describes.
pub fn started(reply: &Value) -> Option<SignIn> {
    Some(SignIn {
        login_id: text(reply, "loginId")?.to_owned(),
        url: text(reply, "url").unwrap_or_default().to_owned(),
        user_code: text(reply, "userCode").map(str::to_owned),
        auto_url: text(reply, "autoUrl").map(str::to_owned),
        needs_code: reply.get("needsCode").and_then(Value::as_bool).unwrap_or(false),
        expires_at_ms: reply.get("expiresAtMs").and_then(Value::as_u64).unwrap_or(0),
    })
}

fn signed_in(rows: &[Value], id: &str) -> bool {
    rows.iter().any(|r| field(r, "id") == Some(id) && flag(r, "signedIn"))
}

fn family_of(rows: &[Value], id: &str) -> String {
    if id.starts_with(GITHUB_PREFIX) {
        return "github".into();
    }
    rows.iter()
        .find(|r| field(r, "id") == Some(id))
        .and_then(|r| field(r, "family"))
        .unwrap_or(id)
        .to_owned()
}

/// Records that sign-in `login_id` ended with nobody finishing it (cancelled or expired).
async fn ended(hub: &Arc<Hub>, login_id: &str) {
    if let Some((account, family)) = Registry::global().account_of_login(login_id) {
        let files = signed_in(&accounts(hub).await.unwrap_or_default(), &account);
        state::note(hub, &account, &family, Event::SignInEnded, files);
    }
}

/// `account_sign_in::handle` with each transition recorded, and [`METHODS`].
pub(in crate::server) async fn handle(
    hub: &Arc<Hub>,
    conn: &Conn,
    m: &str,
    params: &Value,
) -> Result<Value, RpcError> {
    if m == method::MUX_ACCOUNT_READINESS && params.get("peer").is_some() {
        return crate::server::accounts::peer::forward(hub, conn, m, params, false).await;
    }
    if m == method::MUX_ACCOUNT_READINESS
        && conn.origin == crate::server::Origin::Peer
        && !crate::server::accounts::peer::peer_allowed(conn, params)
    {
        return Err(crate::server::accounts::peer::origin_refused());
    }
    if METHODS.contains(&m) {
        if !super::allowed(conn.origin, conn.auth, params) {
            return Err(super::refused());
        }
        return match m {
            method::MUX_ACCOUNTS_STATE => state::state(hub, params).await,
            method::MUX_ACCOUNTS_MODELS => state::models(hub, params).await,
            _ => state::select(hub, conn.origin == crate::server::Origin::LocalApp, params).await,
        };
    }
    match m {
        method::MUX_ACCOUNT_SIGN_IN => {
            let rows = accounts(hub).await.unwrap_or_default();
            let target = sign_in_target(params, &rows);
            let reply = super::handle(hub, conn, m, params).await;
            let Some((id, family)) = target else { return reply };
            let files = signed_in(&rows, &id);
            match &reply {
                Ok(r) => {
                    // An add's own id, from its reply.
                    let id = text(r, "account").map_or(id, str::to_owned);
                    if let Some(card) = started(r) {
                        let expires = card.expires_at_ms;
                        let login = card.login_id.clone();
                        state::note(hub, &id, &family, Event::SignInStarted(card), files);
                        expire_later(hub, login, expires);
                    }
                }
                Err(e) => {
                    let failed =
                        Event::SignInFailed { reason: reason_of(e), message: e.message.clone() };
                    state::note(hub, &id, &family, failed, files);
                }
            }
            reply
        }
        method::MUX_ACCOUNT_SIGN_IN_FINISH => {
            let login = text(params, "loginId").map(str::to_owned);
            let target = login.as_deref().and_then(|l| Registry::global().account_of_login(l));
            let reply = super::handle(hub, conn, m, params).await;
            let Some((id, family)) = target else { return reply };
            let event = match &reply {
                Ok(r) if r.get("signedIn").and_then(Value::as_bool) == Some(true) => {
                    Event::SignInSucceeded
                }
                Ok(_) => Event::SignInFailed {
                    reason: "notSignedIn".into(),
                    message: "the sign-in ended without signing in".into(),
                },
                // Already finishing, or refused before it waited (no code yet): it still runs.
                Err(e)
                    if reason_of(e) == crate::agent_login::reason::BUSY
                        || crate::agent_login::running(login.as_deref().unwrap_or_default()) =>
                {
                    return reply;
                }
                Err(e) => Event::SignInFailed { reason: reason_of(e), message: e.message.clone() },
            };
            let files = matches!(event, Event::SignInSucceeded);
            state::note(hub, &id, &family, event, files);
            reply
        }
        method::MUX_ACCOUNT_SIGN_IN_CANCEL => {
            // Recorded first: the cancel removes the sign-in the record looks up.
            if let Some(login) = text(params, "loginId") {
                ended(hub, login).await;
            }
            super::handle(hub, conn, m, params).await
        }
        method::MUX_ACCOUNT_SWITCH => {
            let Some(id) = text(params, "account").map(str::to_owned) else {
                return super::handle(hub, conn, m, params).await;
            };
            let mut rows = accounts(hub).await.unwrap_or_default();
            if id.starts_with(GITHUB_PREFIX) {
                rows.extend(github_rows(hub).await);
            }
            let (family, files) = (family_of(&rows, &id), signed_in(&rows, &id));
            if let Err(r) = state::record(hub, &id, &family, Event::SwitchStarted, files) {
                return Err(RpcError::new(-32000, r.message).with_data(json!({"reason": r.reason})));
            }
            let reply = super::handle(hub, conn, m, params).await;
            let event = match &reply {
                Ok(_) => Event::Switched,
                Err(e) => Event::SwitchFailed { reason: reason_of(e), message: e.message.clone() },
            };
            state::note(hub, &id, &family, event, files);
            reply
        }
        method::MUX_ACCOUNT_SIGN_OUT => {
            let Some(id) = text(params, "account").map(str::to_owned) else {
                return super::handle(hub, conn, m, params).await;
            };
            // A sign-in of this account that still runs ends first: signing out is the newer wish.
            if let Some(running) = Registry::global().mark(&id).and_then(|m| m.sign_in) {
                cancel(&running.login_id);
                ended(hub, &running.login_id).await;
            }
            let family = family_of(&accounts(hub).await.unwrap_or_default(), &id);
            let reply = super::handle(hub, conn, m, params).await;
            match &reply {
                Ok(_) => state::note(hub, &id, &family, Event::SignedOut, false),
                Err(e) => {
                    let failed =
                        Event::SignOutFailed { reason: reason_of(e), message: e.message.clone() };
                    state::note(hub, &id, &family, failed, true);
                }
            }
            reply
        }
        _ => super::handle(hub, conn, m, params).await,
    }
}

/// A sign-in nobody finishes or cancels ends at its expiry: the account shows its files again.
fn expire_later(hub: &Arc<Hub>, login: String, expires_at_ms: u64) {
    let wait =
        expires_at_ms.saturating_sub(crate::account_lifecycle::now_ms()).saturating_add(5_000);
    let owner = hub.clone();
    let _expiry = hub.scope.spawn_until_cancelled("account-lifecycle-expiry", async move {
        tokio::time::sleep(std::time::Duration::from_millis(wait)).await;
        let still = Registry::global()
            .account_of_login(&login)
            .is_some_and(|_| !crate::agent_login::running(&login));
        if still {
            ended(&owner, &login).await;
        }
    });
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "lifecycle_tests.rs"]
mod tests;
