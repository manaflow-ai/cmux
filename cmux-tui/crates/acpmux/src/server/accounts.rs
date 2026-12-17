//! `_acpmux/accounts` and `_acpmux/account/set` (and `_acpmux/account/usage`,
//! `accounts/usage.rs`): the subscription logins a
//! chat can run on, each with its sign-in, plan and whether routing may move a
//! chat onto it (Leo, 2026-11-05: "we have code router, but we don't have the
//! codex signed account, like auto routing permission", and T3 Code's
//! Providers page: "Authenticated · ChatGPT Pro Subscription").
//!
//! An account is the Codex CLI's own login (`codex-login`, built in), the
//! Claude Code login (`claude-login`, listed only), a direct-subscription
//! route with an account home, or a direct API-key route (`key`: its key is
//! a reference, never resolved here). Each says whether it is its family's
//! `default`: the family binding (`_acpmux/route/default.set`
//! `family:<family>`), else the global one, else the CLI's own login. The
//! plan and email come from the login's own
//! files and are only read here: no token leaves this module. Settings shows
//! them, so only the unix socket and the local app may ask; `set` writes a
//! route file, so only the unix socket.
//!
//! The list also carries gh's github.com accounts (`github:<login>`, family
//! `github`), read by `account_sign_in::github_rows` from `gh auth status`:
//! login, signed in and active only, never a token.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use base64::Engine as _;
use serde_json::{Value, json};

use super::Origin;
use crate::hub::Hub;
use crate::routes::{self, Route, RouteKind};
use crate::rpc::{RpcError, method};

mod usage;

/// The listed id of the Claude Code CLI's own login (not a route).
pub(super) const CLAUDE_LOGIN_ID: &str = "claude-login";
/// The listed id of the Antigravity CLI's own login (not a route).
pub(super) const ANTIGRAVITY_LOGIN_ID: &str = "antigravity-login";

pub(super) async fn handle(
    hub: &Arc<Hub>,
    origin: Origin,
    m: &str,
    params: &Value,
) -> Result<Value, RpcError> {
    if m == method::MUX_ACCOUNT_USAGE {
        return usage::handle(hub, origin, params).await;
    }
    if origin.web_class() {
        return Err(RpcError::invalid_params(
            "accounts are read only from the local app or the unix socket",
        ));
    }
    let (dir, state) = routes::places(&*hub.config.read().await);
    match m {
        method::MUX_ACCOUNTS => {
            let family = params.get("family").and_then(Value::as_str).map(str::to_owned);
            let wants = |f: &str| family.as_deref().is_none_or(|want| want == f);
            // gh's accounts (at most `github::ACCOUNTS_WAIT`) while the routes are read.
            let github = async {
                if wants("github") {
                    super::account_sign_in::github_rows(hub).await
                } else {
                    Vec::new()
                }
            };
            let filter = family.clone();
            let config = hub.config.read().await.clone();
            let listed = tokio::task::spawn_blocking(move || {
                with_native(&config, dir.as_deref(), &state)
                    .into_iter()
                    .filter(|a| {
                        filter
                            .as_deref()
                            .is_none_or(|f| a.get("family").and_then(Value::as_str) == Some(f))
                    })
                    .collect::<Vec<_>>()
            });
            let (listed, github) = tokio::join!(listed, github);
            let mut list = listed.map_err(|e| RpcError::internal(e.to_string()))?;
            list.extend(github);
            Ok(json!({"accounts": list}))
        }
        _ => {
            if origin != Origin::Local {
                return Err(RpcError::invalid_params(
                    "turning an account on or off changes where chats go: only the unix socket may ask",
                ));
            }
            let id = params
                .get("id")
                .and_then(Value::as_str)
                .ok_or_else(|| RpcError::invalid_params("id is required"))?
                .to_owned();
            let enabled = params.get("enabled").and_then(Value::as_bool);
            let name = params.get("name").and_then(Value::as_str).map(str::to_owned);
            let instance = params
                .get("instance")
                .map(|value| match value {
                    Value::Null => Ok(None),
                    Value::String(id) if !id.is_empty() => Ok(Some(id.clone())),
                    _ => Err(RpcError::invalid_params(
                        "instance must be a connection instance or null",
                    )),
                })
                .transpose()?;
            // Only a daemon that understands cloudUse can apply the revision-checked change.
            if params.get("servesCloud").is_some() {
                return Err(RpcError::invalid_params("the connection changed while it was open"));
            }
            let cloud_use = params
                .get("cloudUse")
                .map(|value| {
                    let on = value
                        .as_bool()
                        .ok_or_else(|| RpcError::invalid_params("servesCloud must be a boolean"))?;
                    let revision = params["keyRevision"]
                        .as_str()
                        .filter(|revision| !revision.is_empty())
                        .ok_or_else(|| {
                            RpcError::invalid_params("the connection changed while it was open")
                        })?;
                    Ok::<_, RpcError>((on, revision.to_owned()))
                })
                .transpose()?;
            let id_for_fallback = id.clone();
            let disable = enabled == Some(false);
            let (result, was_default_families) = tokio::task::spawn_blocking(move || {
                let was_default = if disable {
                    default_families_for(dir.as_deref(), &state, &id)
                } else {
                    Vec::new()
                };
                let value = set(dir.as_deref(), &state, &id, enabled, name, cloud_use, instance)?;
                Ok::<_, RpcError>((value, was_default))
            })
            .await
            .map_err(|e| RpcError::internal(e.to_string()))??;
            if !was_default_families.is_empty() {
                for family in was_default_families {
                    super::account_sign_in::fallback_default_after_disable_or_remove(
                        hub,
                        &family,
                        &id_for_fallback,
                    )
                    .await;
                }
                super::connections::announce_later(hub);
            }
            Ok(result)
        }
    }
}

/// Every account: the Codex CLI's own login first, then the account routes by
/// id, then the Claude Code login, each with whether it is its family's default.
pub(super) fn list(dir: Option<&Path>, state: &Path, bindings: &routes::Bindings) -> Vec<Value> {
    let mut out = listed(dir, state);
    for account in &mut out {
        let mut builtin = account["builtin"].as_bool().unwrap_or(false);
        if account["id"] == CLAUDE_LOGIN_ID {
            // Turned off, the CLI's own login is no longer the default by having no binding.
            builtin = claude_login_enabled(bindings);
            account["enabled"] = json!(builtin);
        } else if account["id"] == ANTIGRAVITY_LOGIN_ID {
            builtin = antigravity_login_enabled(bindings);
            account["enabled"] = json!(builtin);
        } else if builtin && account["enabled"].as_bool() == Some(false) {
            // A disabled codex-login (materialized with disabled = true) is also no longer
            // the default merely by having no family binding.
            builtin = false;
        }
        let family = account["family"].as_str().unwrap_or_default().to_owned();
        let id = account["id"].as_str().unwrap_or_default().to_owned();
        account["default"] = json!(is_default(bindings, &family, &id, builtin));
    }
    out
}

/// Whether account `id` of `family` is the one a new chat of that family runs
/// on: the family binding, else the global one, else the CLI's own login.
pub(super) fn is_default(
    bindings: &routes::Bindings,
    family: &str,
    id: &str,
    builtin: bool,
) -> bool {
    match bindings.families.get(family).or(bindings.global.as_ref()) {
        Some(bound) => bound == id,
        None => builtin,
    }
}

pub(super) fn with_native(
    config: &crate::config::Config,
    dir: Option<&Path>,
    state: &Path,
) -> Vec<Value> {
    use crate::agent_login::{Agent, google_account};
    let bindings = routes::bindings(state);
    let mut rows = list(dir, state, &bindings);
    let agent = Agent::Antigravity;
    if let Some(cli) = super::agent_login::cli_for(config, agent, None) {
        let store = cli.store(agent);
        if google_account::signed_in(&cli, agent, &store) {
            let enabled = antigravity_login_enabled(&bindings);
            rows.push(json!({
                "id": ANTIGRAVITY_LOGIN_ID, "family": "antigravity", "name": "Antigravity",
                "signedIn": true, "email": google_account::read(&cli, agent, &store).email,
                "enabled": enabled, "builtin": true, "home": null,
                "default": is_default(&bindings, "antigravity", ANTIGRAVITY_LOGIN_ID, enabled),
            }));
        }
    }
    rows
}

fn listed(dir: Option<&Path>, state: &Path) -> Vec<Value> {
    let mut out = Vec::new();
    if let Ok(builtin) = routes::find(dir, routes::CODEX_LOGIN_ROUTE_ID) {
        let home = builtin.file.account_home.clone().map(PathBuf::from);
        let folder = home.clone().or_else(crate::route_shadow::codex_base);
        out.push(view(&builtin, "codex", home.as_deref(), folder.as_deref(), true));
    }
    for route in routes::load(dir).0 {
        match route.file.kind {
            // Models lists and manages these grants.
            RouteKind::ChatgptPlan | RouteKind::ClaudeToken => continue,
            RouteKind::GrokPlan | RouteKind::CopilotPlan | RouteKind::KimiPlan => {
                if let Some(provider) = crate::subscriptions::Provider::for_kind(route.file.kind) {
                    out.push(key_view(
                        &route,
                        provider.family(),
                        provider.signed_in(state, &route.id),
                    ));
                }
                continue;
            }
            _ => {}
        }
        if route.is_openrouter() {
            out.push(key_view(&route, "openrouter", true));
        }
        if let Some(provider) = route.native_key_provider()
            && !route.file.families.iter().any(|family| family == provider.name())
        {
            out.push(key_view(&route, provider.name(), route.file.secret.is_some()));
        }
        if route.file.kind == RouteKind::DirectApiKey
            && route.file.provider() == "openrouter"
            && route.file.families.iter().any(|family| family == "claude")
            && route.file.families.len() > 1
        {
            out.push(key_view(&route, "claude", route.file.secret.is_some()));
        }
        let family = match route.file.families.as_slice() {
            [f] if f == "codex"
                || f == "claude"
                || f == "antigravity"
                || route.native_key_provider().is_some_and(|provider| provider.name() == f) =>
            {
                f.clone()
            }
            _ => continue,
        };
        if route.id == routes::CODEX_LOGIN_ROUTE_ID {
            continue;
        }
        if route.file.kind == RouteKind::DirectApiKey {
            out.push(key_view(&route, &family, route.file.secret.is_some()));
            continue;
        }
        if route.file.kind != RouteKind::DirectSubscription {
            continue;
        }
        let Some(home) = route.file.account_home.clone().map(PathBuf::from) else { continue };
        out.push(view(&route, &family, Some(&home), Some(&home), false));
    }
    let claude = claude_login(None);
    out.push(json!({
        "id": CLAUDE_LOGIN_ID, "family": "claude", "name": "Claude Code login", "home": null,
        "shadowOf": null, "signedIn": claude.signed_in, "plan": claude.plan,
        "accountKey": claude.account_key(),
        "email": claude.email, "org": claude.org, "orgId": claude.org_id,
        "keychainService": usage::claude_usage::keychain_service(None),
        "enabled": true, "builtin": true,
    }));
    out
}

/// An API-key route: signed in by its key reference, which is never resolved
/// here (a `keychain:` one would ask the keychain).
fn key_view(route: &Route, family: &str, signed_in: bool) -> Value {
    json!({
        "id": route.id, "family": family, "name": route.name(), "home": null,
        "shadowOf": null, "signedIn": signed_in, "plan": null, "email": null,
        "enabled": !route.file.disabled, "builtin": false,
        "key": route.file.kind == RouteKind::DirectApiKey, "kind": route.file.kind.as_str(),
    })
}

fn view(
    route: &Route,
    family: &str,
    home: Option<&Path>,
    folder: Option<&Path>,
    builtin: bool,
) -> Value {
    let login = match family {
        "codex" => folder.map(codex_login).unwrap_or_default(),
        "antigravity" => antigravity_login(folder),
        _ => claude_login(folder),
    };
    // Where Claude Code keeps this login on macOS: the signed app reads it for a usage read.
    let keychain = (family == "claude").then(|| usage::claude_usage::keychain_service(folder));
    json!({
        "id": route.id,
        "family": family,
        "name": route.name(),
        "home": home,
        "shadowOf": route.file.shadow_of,
        "signedIn": login.signed_in,
        "plan": login.plan,
        "email": login.email,
        "org": login.org,
        "accountKey": login.account_key(),
        "orgId": login.org_id,
        "keychainService": keychain,
        "enabled": !route.file.disabled,
        "builtin": builtin,
    })
}

/// Families for which `id` is currently the effective default (explicit family binding,
/// global binding, or enabled built-in CLI login with no overriding binding).
pub(super) fn default_families_for(dir: Option<&Path>, state: &Path, id: &str) -> Vec<String> {
    let bindings = routes::bindings(state);
    let mut families = Vec::new();
    if id == CLAUDE_LOGIN_ID {
        if is_default(&bindings, "claude", id, claude_login_enabled(&bindings)) {
            families.push("claude".to_owned());
        }
        return families;
    }
    if id == ANTIGRAVITY_LOGIN_ID {
        if is_default(&bindings, "antigravity", id, antigravity_login_enabled(&bindings)) {
            families.push("antigravity".to_owned());
        }
        return families;
    }
    if id == routes::CODEX_LOGIN_ROUTE_ID {
        let enabled = routes::find(dir, id).is_ok_and(|r| !r.file.disabled);
        if is_default(&bindings, "codex", id, enabled) {
            families.push("codex".to_owned());
        }
        return families;
    }
    let mut check: Vec<String> = routes::find(dir, id).map(|r| r.file.families).unwrap_or_default();
    for (family, bound) in &bindings.families {
        if bound == id && !check.iter().any(|f| f == family) {
            check.push(family.clone());
        }
    }
    for family in check {
        if is_default(&bindings, &family, id, false) {
            families.push(family);
        }
    }
    families
}

/// Re-enables `id` after a fresh sign-in so signing back into a previously disabled built-in or
/// route makes it usable immediately.
pub(super) fn enable_account(dir: Option<&Path>, state: &Path, id: &str) {
    if id == CLAUDE_LOGIN_ID || id == ANTIGRAVITY_LOGIN_ID {
        let _ = routes::update_bindings(state, |b| {
            b.disabled_connections.remove(id);
        });
        return;
    }
    let _ = routes::edit(dir, id, |file| {
        if file.disabled {
            file.disabled = false;
        }
        Ok(())
    });
}

/// Whether `family` currently has an enabled, signed-in default account.
pub(super) fn has_usable_default(dir: Option<&Path>, state: &Path, family: &str) -> bool {
    let bindings = routes::bindings(state);
    list(dir, state, &bindings).into_iter().any(|row| {
        row.get("family").and_then(Value::as_str) == Some(family)
            && row.get("default").and_then(Value::as_bool) == Some(true)
            && row.get("enabled").and_then(Value::as_bool) == Some(true)
            && row.get("signedIn").and_then(Value::as_bool) == Some(true)
    })
}

/// Whether the Claude Code login is on: it has no route file, so its switch is in the bindings.
pub(super) fn claude_login_enabled(bindings: &routes::Bindings) -> bool {
    !bindings.disabled_connections.contains(CLAUDE_LOGIN_ID)
}

/// Whether the Antigravity login is on: it has no route file, so its switch is in the bindings.
pub(super) fn antigravity_login_enabled(bindings: &routes::Bindings) -> bool {
    !bindings.disabled_connections.contains(ANTIGRAVITY_LOGIN_ID)
}

/// Whether `family`'s built-in CLI login is currently enabled (for fallback promotion).
pub(super) fn builtin_enabled(dir: Option<&Path>, bindings: &routes::Bindings, id: &str) -> bool {
    match id {
        CLAUDE_LOGIN_ID => claude_login_enabled(bindings),
        ANTIGRAVITY_LOGIN_ID => antigravity_login_enabled(bindings),
        routes::CODEX_LOGIN_ROUTE_ID => routes::find(dir, id).is_ok_and(|r| !r.file.disabled),
        _ => false,
    }
}

/// Built-in CLI login fallback candidate `(id)` for `family` when enabled and signed in.
pub(super) fn builtin_fallback_id(
    dir: Option<&Path>,
    bindings: &routes::Bindings,
    family: &str,
    excluded_id: &str,
) -> Option<&'static str> {
    match family {
        "codex" if excluded_id != routes::CODEX_LOGIN_ROUTE_ID => {
            let builtin = routes::find(dir, routes::CODEX_LOGIN_ROUTE_ID).ok()?;
            if builtin.file.disabled {
                return None;
            }
            let folder = builtin
                .file
                .account_home
                .as_deref()
                .map(PathBuf::from)
                .or_else(crate::route_shadow::codex_base);
            folder
                .as_deref()
                .is_some_and(|p| codex_login(p).signed_in)
                .then_some(routes::CODEX_LOGIN_ROUTE_ID)
        }
        "claude"
            if excluded_id != CLAUDE_LOGIN_ID
                && claude_login_enabled(bindings)
                && claude_login(None).signed_in =>
        {
            Some(CLAUDE_LOGIN_ID)
        }
        "antigravity"
            if excluded_id != ANTIGRAVITY_LOGIN_ID
                && antigravity_login_enabled(bindings)
                && antigravity_login(None).signed_in =>
        {
            Some(ANTIGRAVITY_LOGIN_ID)
        }
        _ => None,
    }
}

/// `(enabled, is_default)` for a native Antigravity login row in `connections`.
pub(super) fn antigravity_native_status(bindings: &routes::Bindings) -> (bool, bool) {
    let enabled = antigravity_login_enabled(bindings);
    (enabled, is_default(bindings, "antigravity", ANTIGRAVITY_LOGIN_ID, enabled))
}

/// Clears every default that names `id` (workspace, family, global): new chats stop moving onto
/// a connection turned off. A chat bound to it keeps it.
fn clear_defaults(b: &mut routes::Bindings, id: &str) {
    b.workspaces.retain(|_, r| r != id);
    b.families.retain(|_, r| r != id);
    if b.global.as_deref() == Some(id) {
        b.global = None;
    }
}

/// Turns the Claude Code login on or off (it has no route file to carry the switch).
fn set_claude_login(state: &Path, enabled: Option<bool>) -> Result<Value, RpcError> {
    let error = |e: routes::RouteError| crate::hub::route_error(&e);
    let b = routes::update_bindings(state, |b| match enabled {
        Some(false) => {
            b.disabled_connections.insert(CLAUDE_LOGIN_ID.to_owned());
            clear_defaults(b, CLAUDE_LOGIN_ID);
        }
        Some(true) => {
            b.disabled_connections.remove(CLAUDE_LOGIN_ID);
        }
        None => {}
    })
    .map_err(error)?;
    let claude = claude_login(None);
    Ok(json!({
        "id": CLAUDE_LOGIN_ID, "family": "claude", "name": "Claude Code login", "home": null,
        "shadowOf": null, "signedIn": claude.signed_in, "plan": claude.plan,
        "accountKey": claude.account_key(),
        "email": claude.email, "org": claude.org, "orgId": claude.org_id,
        "keychainService": usage::claude_usage::keychain_service(None),
        "enabled": claude_login_enabled(&b), "builtin": true,
        "default": is_default(&b, "claude", CLAUDE_LOGIN_ID, claude_login_enabled(&b)),
    }))
}

/// Turns the Antigravity login on or off (it has no route file to carry the switch).
fn set_antigravity_login(state: &Path, enabled: Option<bool>) -> Result<Value, RpcError> {
    let error = |e: routes::RouteError| crate::hub::route_error(&e);
    let b = routes::update_bindings(state, |b| match enabled {
        Some(false) => {
            b.disabled_connections.insert(ANTIGRAVITY_LOGIN_ID.to_owned());
            clear_defaults(b, ANTIGRAVITY_LOGIN_ID);
        }
        Some(true) => {
            b.disabled_connections.remove(ANTIGRAVITY_LOGIN_ID);
        }
        None => {}
    })
    .map_err(error)?;
    let agy = antigravity_login(None);
    Ok(json!({
        "id": ANTIGRAVITY_LOGIN_ID, "family": "antigravity", "name": "Antigravity login", "home": null,
        "shadowOf": null, "signedIn": agy.signed_in, "plan": agy.plan,
        "email": agy.email, "org": agy.org, "orgId": agy.org_id,
        "keychainService": null,
        "enabled": antigravity_login_enabled(&b), "builtin": true,
        "default": is_default(&b, "antigravity", ANTIGRAVITY_LOGIN_ID, antigravity_login_enabled(&b)),
    }))
}

/// Turns an account on or off, or renames it. The built-in Codex login is
/// written as a route file of its id, which replaces the built-in one.
fn set(
    dir: Option<&Path>,
    state: &Path,
    id: &str,
    enabled: Option<bool>,
    name: Option<String>,
    cloud_use: Option<(bool, String)>,
    instance: Option<Option<String>>,
) -> Result<Value, RpcError> {
    let error = |e: routes::RouteError| crate::hub::route_error(&e);
    if cloud_use.is_some() && !matches!(&instance, Some(Some(_))) {
        return Err(RpcError::invalid_params("servesCloud needs a connection instance"));
    }
    if id == CLAUDE_LOGIN_ID && routes::find(dir, id).is_err() {
        if cloud_use.is_some() {
            return Err(RpcError::invalid_params("servesCloud needs an API-key connection"));
        }
        return set_claude_login(state, enabled);
    }
    if id == ANTIGRAVITY_LOGIN_ID && routes::find(dir, id).is_err() {
        if cloud_use.is_some() {
            return Err(RpcError::invalid_params("servesCloud needs an API-key connection"));
        }
        return set_antigravity_login(state, enabled);
    }
    let (written, key) = routes::edit(dir, id, |file| {
        if instance.as_ref().is_some_and(|expected| expected != &file.credential_instance) {
            return Err(routes::RouteError::BadParams(
                "the connection changed while it was open".into(),
            ));
        }
        let key = matches!(
            file.kind,
            RouteKind::DirectApiKey
                | RouteKind::ChatgptPlan
                | RouteKind::ClaudeToken
                | RouteKind::GrokPlan
                | RouteKind::CopilotPlan
                | RouteKind::KimiPlan
        );
        if !key
            && (file.kind != RouteKind::DirectSubscription
                || (id != routes::CODEX_LOGIN_ROUTE_ID && file.account_home.is_none()))
        {
            return Err(routes::RouteError::BadParams(format!("{id} is not an account")));
        }
        if let Some((on, revision)) = &cloud_use {
            let current = super::connections::key_revision(file).ok_or_else(|| {
                routes::RouteError::BadParams("servesCloud needs an API-key connection".into())
            })?;
            if current != *revision {
                return Err(routes::RouteError::BadParams(
                    "the connection changed while it was open".into(),
                ));
            }
            file.cloud_enabled = Some(*on);
        }
        if let Some(enabled) = enabled {
            file.disabled = !enabled;
        }
        if let Some(name) = name.filter(|n| !n.trim().is_empty()) {
            file.name = Some(name.trim().to_owned());
        }
        Ok(key)
    })
    .map_err(error)?;
    let file = &written.file;
    // An account turned off is no longer a workspace's, a family's or the global default: new chats
    // fall back to the CLI's own login instead of moving onto it by themselves (as a removed route's
    // defaults are cleared). A chat bound to it keeps running on it (`RouteFile::disabled`).
    if file.disabled && (cloud_use.is_none() || enabled.is_some()) {
        routes::update_bindings(state, |b| clear_defaults(b, id)).map_err(error)?;
    }
    let family = file.families.first().cloned().unwrap_or_else(|| "codex".into());
    if key {
        let signed_in = match written.file.kind {
            RouteKind::ChatgptPlan => {
                crate::chatgpt::store::metadata(state, id).is_some_and(|r| r.signed_in())
            }
            RouteKind::GrokPlan | RouteKind::CopilotPlan | RouteKind::KimiPlan => {
                crate::subscriptions::Provider::for_kind(written.file.kind)
                    .is_some_and(|provider| provider.signed_in(state, id))
            }
            _ => written.file.secret.is_some(),
        };
        return Ok(key_view(&written, &family, signed_in));
    }
    let home = written.file.account_home.clone().map(PathBuf::from);
    let folder = home.clone().or_else(crate::route_shadow::codex_base);
    Ok(view(
        &written,
        &family,
        home.as_deref(),
        folder.as_deref(),
        id == routes::CODEX_LOGIN_ROUTE_ID,
    ))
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

impl Login {
    /// Which account this login is, as the model picker and Settings tell two rows apart: its email
    /// (lowercased) and its organization's id. One email signed in to two orgs (a personal Claude
    /// and a Team org, a ChatGPT Plus and a Team workspace) is two accounts, and choosing one must
    /// never land on the other. None while the login names no email or no org id.
    pub(crate) fn account_key(&self) -> Option<String> {
        account_key(self.email.as_deref(), self.org_id.as_deref())
    }
}

/// `Login::account_key` from its parts: `<email>/<org id>`, the email lowercased and trimmed.
pub(crate) fn account_key(email: Option<&str>, org_id: Option<&str>) -> Option<String> {
    let email = email.map(str::trim).filter(|e| e.contains('@'))?.to_lowercase();
    let org = org_id.map(str::trim).filter(|o| !o.is_empty())?;
    Some(format!("{email}/{org}"))
}

/// An organization name as a row shows it: Claude names a person's own one
/// "<name>'s Organization", which reads as `Personal`.
fn org_name(name: Option<String>) -> Option<String> {
    let name = name?;
    let personal =
        ["'s Organization", "\u{2019}s Organization"].iter().any(|end| name.ends_with(end));
    Some(if personal { "Personal".to_owned() } else { name })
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

/// An Antigravity login in `folder` (`--gemini-dir` / `GEMINI_HOME`), else the CLI's default
/// `~/.gemini`: reads only files inside that store so an isolated account home never inherits
/// the primary login's token or email.
pub(crate) fn antigravity_login(folder: Option<&Path>) -> Login {
    let store = match folder {
        Some(folder) => folder.to_path_buf(),
        None => match dirs::home_dir() {
            Some(home) => home.join(".gemini"),
            None => return Login::default(),
        },
    };
    if folder.is_some() && crate::agent_login::antigravity_keychain::present(&store) {
        let email = crate::agent_login::antigravity_keychain::email(&store);
        return Login { signed_in: true, email, ..Login::default() };
    }
    let token_files = [
        store.join("antigravity-acp/acp_token.json"),
        store.join("antigravity-cli/antigravity-oauth-token"),
    ];
    let has_token = token_files
        .iter()
        .any(|path| std::fs::metadata(path).is_ok_and(|meta| meta.is_file() && meta.len() > 0));
    let signed_in = has_token;
    let email = if has_token {
        token_files.iter().find_map(|path| crate::agent_login::google_account::token_email(path))
    } else {
        None
    };
    Login { signed_in, email, ..Login::default() }
}

/// `set` for other modules' tests.
#[cfg(test)]
pub(super) fn set_for_test(
    dir: Option<&Path>,
    state: &Path,
    id: &str,
    enabled: Option<bool>,
) -> Result<Value, RpcError> {
    set(dir, state, id, enabled, None, None, None)
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "accounts_tests.rs"]
mod tests;
