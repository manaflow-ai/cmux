//! Fallback default promotion when a family's default account signs out, turns off, or is removed.

use std::path::PathBuf;
use std::sync::Arc;

use crate::agent_login::{self as login, Agent};
use crate::hub::Hub;
use crate::routes;

/// When the family's default account signs out and another enabled, signed-in, usable account
/// for that family exists, promote that account to the family default so new chats stay usable.
pub(in crate::server) async fn fallback_default_after_sign_out(
    hub: &Arc<Hub>,
    family: &str,
    signed_out_id: &str,
) {
    let config = hub.config.read().await.clone();
    let family = family.to_owned();
    let signed_out_id = signed_out_id.to_owned();
    let _ = tokio::task::spawn_blocking(move || {
        fallback_default_in_config(&config, &family, &signed_out_id, false);
    })
    .await;
}

/// Promote the next eligible account for `family` after disabling or removing an account that
/// was previously the family's default (its binding has already been cleared by disable/remove).
pub(in crate::server) async fn fallback_default_after_disable_or_remove(
    hub: &Arc<Hub>,
    family: &str,
    removed_id: &str,
) {
    let config = hub.config.read().await.clone();
    let family = family.to_owned();
    let removed_id = removed_id.to_owned();
    let _ = tokio::task::spawn_blocking(move || {
        fallback_default_in_config(&config, &family, &removed_id, true);
    })
    .await;
}

pub(super) fn fallback_default_in_config(
    config: &crate::config::Config,
    family: &str,
    excluded_id: &str,
    force_was_default: bool,
) {
    let (dir, state) = routes::places(config);
    let bindings = routes::bindings(&state);
    let builtin_excluded = excluded_id == super::super::accounts::CLAUDE_LOGIN_ID
        || excluded_id == routes::CODEX_LOGIN_ROUTE_ID;
    let was_global_default = bindings.global.as_deref() == Some(excluded_id);
    if !force_was_default {
        let builtin_active = if excluded_id == super::super::accounts::CLAUDE_LOGIN_ID {
            super::super::accounts::claude_login_enabled(&bindings)
        } else if excluded_id == routes::CODEX_LOGIN_ROUTE_ID {
            routes::find(dir.as_deref(), excluded_id).is_ok_and(|r| !r.file.disabled)
        } else {
            false
        };
        let was_default =
            super::super::accounts::is_default(&bindings, family, excluded_id, builtin_active);
        if !was_default {
            if was_global_default {
                let _ = routes::set_default_binding(config, "global", None);
            }
            return;
        }
    }
    let now_secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let order = |id: &str| {
        bindings.connection_order.iter().position(|entry| entry == id).unwrap_or(usize::MAX)
    };
    // Sort key: (explicit connection_order position, tier [0 = subscription, 1 = API key], id).
    let mut candidates: Vec<(usize, u8, String, Option<String>)> = Vec::new();
    for route in routes::load(dir.as_deref()).0 {
        if route.id == excluded_id
            || route.id == routes::CODEX_LOGIN_ROUTE_ID
            || route.id == super::super::accounts::CLAUDE_LOGIN_ID
            || route.file.disabled
            || !route.serves(family)
        {
            continue;
        }
        let usable = match route.file.kind {
            routes::RouteKind::DirectSubscription => {
                let folder = route.file.account_home.as_deref().map(PathBuf::from);
                match family {
                    "codex" => folder.as_deref().is_some_and(|p| {
                        login::signed_in_at(Agent::Codex, p)
                            || super::super::accounts::codex_login(p).signed_in
                    }),
                    "claude" => {
                        folder.as_deref().is_some_and(|p| login::signed_in_at(Agent::Claude, p))
                            || super::super::accounts::claude_login(folder.as_deref()).signed_in
                    }
                    _ => false,
                }
            }
            routes::RouteKind::ClaudeToken => {
                route.file.secret.is_some()
                    && !route.file.claude_token_expires_at.is_some_and(|exp| now_secs >= exp)
            }
            routes::RouteKind::ChatgptPlan => {
                crate::chatgpt::store::metadata(&state, &route.id).is_some_and(|r| r.signed_in())
                    && matches!(crate::chatgpt::store::available(&state, &route.id), Ok(true))
            }
            routes::RouteKind::DirectApiKey => route.file.secret.is_some(),
            routes::RouteKind::GrokPlan
            | routes::RouteKind::CopilotPlan
            | routes::RouteKind::KimiPlan => {
                crate::subscriptions::Provider::for_kind(route.file.kind).is_some_and(|provider| {
                    provider.signed_in(&state, &route.id)
                        && matches!(provider.available(&state, &route.id), Ok(true))
                })
            }
            _ => false,
        };
        if !usable {
            continue;
        }
        let tier = if route.file.kind == routes::RouteKind::DirectApiKey { 1 } else { 0 };
        candidates.push((order(&route.id), tier, route.id.clone(), Some(route.id.clone())));
    }
    if family == "codex"
        && excluded_id != routes::CODEX_LOGIN_ROUTE_ID
        && let Ok(builtin) = routes::find(dir.as_deref(), routes::CODEX_LOGIN_ROUTE_ID)
        && !builtin.file.disabled
    {
        let folder = builtin
            .file
            .account_home
            .as_deref()
            .map(PathBuf::from)
            .or_else(crate::route_shadow::codex_base);
        if folder.as_deref().is_some_and(|p| super::super::accounts::codex_login(p).signed_in) {
            candidates.push((
                order(routes::CODEX_LOGIN_ROUTE_ID),
                0,
                routes::CODEX_LOGIN_ROUTE_ID.to_owned(),
                None,
            ));
        }
    }
    if family == "claude"
        && excluded_id != super::super::accounts::CLAUDE_LOGIN_ID
        && super::super::accounts::claude_login_enabled(&bindings)
        && super::super::accounts::claude_login(None).signed_in
    {
        candidates.push((
            order(super::super::accounts::CLAUDE_LOGIN_ID),
            0,
            super::super::accounts::CLAUDE_LOGIN_ID.to_owned(),
            None,
        ));
    }
    candidates
        .sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)).then_with(|| a.2.cmp(&b.2)));
    let scope = format!("family:{family}");
    let mut promoted = false;
    for (_, _, _, next_bound) in candidates {
        if routes::set_default_binding(config, &scope, next_bound.as_deref()).is_ok() {
            promoted = true;
            break;
        }
    }
    if was_global_default {
        let _ = routes::set_default_binding(config, "global", None);
    }
    if !promoted
        && !builtin_excluded
        && bindings.families.get(family).map(String::as_str) == Some(excluded_id)
    {
        let _ = routes::set_default_binding(config, &scope, None);
    }
}
