//! `_acpmux/route/list|show|add|edit|remove|restore|test`,
//! `_acpmux/route/default.set` and `_acpmux/chat/route.set` (ROUTES R1-R3):
//! the app's chat menu and the Cloud hand's gateway manage routes through the
//! daemon. The store is `crate::routes`.
//!
//! Who may call them: `add`, `edit`, `remove`, `restore` and `test` mutate
//! where a harness sends prompts/secrets or probe endpoints with resolved
//! secrets, so all five require a proved-person connection (`conn.is_person()`,
//! checked by `check_access`), and `add`/`edit`/`remove`/`restore` additionally
//! require the unix socket (`Origin::Local`). The local app may read (`list`,
//! `show`) and pick a route (`default.set`, `chat/route.set`). An owner peer
//! (`vm_boundary::owner`, non-agent) may list a specific session's routes
//! (`list` with `sessionId`) and switch a chat's route (`chat/route.set`).
//! Web guests, paired devices, non-owner peers, and autonomous agents may call
//! none of them.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use serde_json::{Value, json};

use super::Origin;
use crate::hub::Hub;
use crate::hub::route_error;
use crate::routes::{self, RouteError};
use crate::rpc::{RpcError, method};

fn joined(e: tokio::task::JoinError) -> RpcError {
    RpcError::internal(e.to_string())
}

/// A route file as `add`/`edit` params: what `edit` starts from.
fn params_of(file: &routes::RouteFile) -> Value {
    let mut v = serde_json::to_value(file).unwrap_or_else(|_| json!({}));
    let Some(obj) = v.as_object_mut() else { return v };
    // The TOML keys are snake_case; the RPC's are camelCase.
    for (from, to) in [
        ("anthropic_base_url", "anthropicBaseUrl"),
        ("openai_base_url", "openaiBaseUrl"),
        ("health_url", "healthUrl"),
        ("auto_fallback", "autoFallback"),
        ("account_home", "accountHome"),
        ("shadow_of", "shadowOf"),
    ] {
        if let Some(x) = obj.remove(from) {
            obj.insert(to.into(), x);
        }
    }
    // The file says `disabled` (left out when false); the RPC says `enabled`, so an edit that
    // clears it (`enabled: null`) gets the default back.
    let disabled = obj.remove("disabled").and_then(|d| d.as_bool()).unwrap_or(false);
    obj.insert("enabled".into(), json!(!disabled));
    v
}

fn is_builtin_route_id(id: &str) -> bool {
    id == routes::CODEX_LOGIN_ROUTE_ID
        || id == routes::CLAUDE_LOGIN_ROUTE_ID
        || id == routes::ANTIGRAVITY_LOGIN_ROUTE_ID
}

fn enrich_route_view(
    route: &routes::Route,
    state: &Path,
    family: Option<&str>,
    now_secs: u64,
) -> Value {
    let mut view = route.view();
    let Some(obj) = view.as_object_mut() else {
        return view;
    };
    if let Some(family) = family {
        obj.insert("serves".into(), json!(route.serves(family)));
    }
    match route.file.kind {
        routes::RouteKind::DirectSubscription => {
            if let Some(home) = route.file.account_home.as_deref() {
                let path = Path::new(home);
                let login = if route.serves("codex")
                    && !route.serves("claude")
                    && !route.serves("antigravity")
                {
                    Some(super::accounts::codex_login(path))
                } else if route.serves("claude")
                    && !route.serves("codex")
                    && !route.serves("antigravity")
                {
                    Some(super::accounts::claude_login(Some(path)))
                } else if route.serves("antigravity")
                    && !route.serves("codex")
                    && !route.serves("claude")
                {
                    Some(super::accounts::antigravity_login(Some(path)))
                } else {
                    None
                };
                if let Some(login) = login {
                    obj.insert("signedIn".into(), json!(login.signed_in));
                    if let Some(email) = login.email {
                        obj.insert("email".into(), json!(email));
                    }
                    if let Some(plan) = login.plan {
                        obj.insert("plan".into(), json!(plan));
                    }
                }
            }
        }
        routes::RouteKind::ChatgptPlan => {
            if let Some(meta) = crate::chatgpt::store::metadata(state, &route.id) {
                obj.insert("signedIn".into(), json!(meta.signed_in()));
                if let Some(email) = meta.email {
                    obj.insert("email".into(), json!(email));
                }
                if let Some(plan) = meta.plan {
                    obj.insert("plan".into(), json!(plan));
                }
            } else {
                obj.insert("signedIn".into(), json!(false));
            }
        }
        routes::RouteKind::ClaudeToken => {
            let signed_in = route.file.secret.is_some()
                && route.file.claude_token_expires_at.is_none_or(|exp| now_secs < exp);
            obj.insert("signedIn".into(), json!(signed_in));
        }
        routes::RouteKind::DirectApiKey => {
            obj.insert("signedIn".into(), json!(route.file.secret.is_some()));
        }
        routes::RouteKind::GrokPlan
        | routes::RouteKind::CopilotPlan
        | routes::RouteKind::KimiPlan => {
            if let Some(provider) = crate::subscriptions::Provider::for_kind(route.file.kind) {
                obj.insert("signedIn".into(), json!(provider.signed_in(state, &route.id)));
                if let Some(login) = provider.login(state, &route.id) {
                    obj.insert("email".into(), json!(login));
                }
            }
        }
        _ => {}
    }
    view
}

fn builtin_metadata(dir: Option<&Path>, bindings: &routes::Bindings) -> Value {
    let mut map = serde_json::Map::new();
    if let Ok(codex_route) = routes::find(dir, routes::CODEX_LOGIN_ROUTE_ID) {
        let folder = codex_route
            .file
            .account_home
            .as_deref()
            .map(PathBuf::from)
            .or_else(crate::route_shadow::codex_base);
        let login = folder.as_deref().map(super::accounts::codex_login).unwrap_or_default();
        let mut entry = serde_json::Map::new();
        entry.insert("enabled".into(), json!(!codex_route.file.disabled));
        entry.insert("signedIn".into(), json!(login.signed_in));
        if let Some(email) = login.email {
            entry.insert("email".into(), json!(email));
        }
        if let Some(plan) = login.plan {
            entry.insert("plan".into(), json!(plan));
        }
        map.insert("codex".into(), Value::Object(entry));
    }
    let claude = super::accounts::claude_login(None);
    let mut entry = serde_json::Map::new();
    entry.insert("enabled".into(), json!(super::accounts::claude_login_enabled(bindings)));
    entry.insert("signedIn".into(), json!(claude.signed_in));
    if let Some(email) = claude.email {
        entry.insert("email".into(), json!(email));
    }
    if let Some(plan) = claude.plan {
        entry.insert("plan".into(), json!(plan));
    }
    map.insert("claude".into(), Value::Object(entry));
    Value::Object(map)
}

struct SessionRouteInfo {
    session_id: String,
    workspace: Option<String>,
    family: String,
    chat_store: Option<std::path::PathBuf>,
    has_home: bool,
}

fn list_response(
    dir: Option<&Path>,
    state: &Path,
    session_info: Option<SessionRouteInfo>,
) -> Value {
    let (list, problems) = routes::load(dir);
    let bindings = routes::bindings(state);
    let (active, family) = match session_info {
        Some(info) => {
            let mut active = routes::bound_route(
                &bindings,
                &info.session_id,
                info.workspace.as_deref(),
                &info.family,
            );
            // A started chat pinned to a non-shared account home stays on that account even if
            // the family default moved later; reflect its actual account instead of a stale default.
            if info.has_home {
                let bound_route_obj =
                    active.as_ref().and_then(|(id, _)| routes::find(dir, id).ok());
                let bound_conflicts = bound_route_obj.as_ref().is_some_and(|route| {
                    crate::route_account::switch_allowed(info.chat_store.as_deref(), route).is_err()
                });
                if let Some(store) = info.chat_store.as_deref() {
                    let needs_store_route = bound_conflicts
                        || (active.is_none()
                            && !(info.family == "codex"
                                && crate::route_shadow::codex_base().is_some_and(|base| {
                                    crate::route_shadow::shares_conversations(store, &base)
                                })));
                    if needs_store_route {
                        active = list
                            .iter()
                            .find(|r| {
                                !is_builtin_route_id(&r.id)
                                    && r.serves(&info.family)
                                    && r.file.account_home.as_deref().map(Path::new) == Some(store)
                            })
                            .map(|r| (r.id.clone(), "chat"));
                    }
                } else if bound_conflicts {
                    active = None;
                }
            }
            let active = active.map(|(id, scope)| json!({"routeId": id, "scope": scope}));
            (active, Some(info.family))
        }
        None => (None, None),
    };
    let now_secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let views = list
        .iter()
        .filter(|route| !is_builtin_route_id(&route.id))
        .map(|route| enrich_route_view(route, state, family.as_deref(), now_secs))
        .collect::<Vec<_>>();
    let builtins = builtin_metadata(dir, &bindings);
    json!({
        "routes": views,
        "problems": problems,
        "bindings": bindings,
        "active": active,
        "family": family,
        "builtins": builtins,
        "kinds": routes::RouteKind::ALL.iter().map(|k| k.as_str()).collect::<Vec<_>>(),
    })
}

pub(super) fn check_access(m: &str, conn: &super::Conn, params: &Value) -> Result<(), RpcError> {
    if conn.is_person() {
        return Ok(());
    }
    // Owner-forwarded `direct-subscription` isolated account home creation on a peer/Cloud V3 home
    // (`capabilities::PEER_ACCOUNT_ADD`). Non-owners, agents, Web guests, and non-subscription
    // route kinds remain strictly refused.
    if m == method::MUX_ROUTE_ADD
        && conn.origin == Origin::Peer
        && peer_switch_allowed(conn, params)
        && has_session_id(params)
        && peer_direct_subscription_add(params)
    {
        return Ok(());
    }
    let what = match m {
        method::MUX_ROUTE_ADD => "adding a route",
        method::MUX_ROUTE_EDIT => "editing a route",
        method::MUX_ROUTE_REMOVE => "removing a route",
        method::MUX_ROUTE_RESTORE => "restoring a route",
        method::MUX_ROUTE_TEST if params["listModels"] == true => "checking a model connection",
        method::MUX_ROUTE_TEST => "testing a route",
        _ => return Ok(()),
    };
    Err(conn.person_only(what))
}

/// Whether `conn` may list or switch a peer/Cloud V3 chat's account routes
/// (`capabilities::PEER_ACCOUNT_SWITCH`): strictly the owner's own local socket, local app, or
/// owner-authenticated peer daemon (`vm_boundary::owner`), never a Web guest, paired device,
/// non-owner teammate/peer, or an autonomous agent session.
pub(super) fn peer_switch_allowed(conn: &super::Conn, params: &Value) -> bool {
    if conn.caller().is_some() || conn.agent_side() {
        return false;
    }
    let control = super::remote_guard::control_of(conn.origin, conn.auth, params);
    crate::hub::vm_boundary::owner(conn.auth, control, params)
}

/// Whether `m` is an account-switch route method that `conn` may not forward to a peer.
pub(super) fn peer_switch_blocked(conn: &super::Conn, m: &str, params: &Value) -> bool {
    matches!(m, method::MUX_ROUTE_LIST | method::MUX_CHAT_ROUTE_SET)
        && !peer_switch_allowed(conn, params)
}

pub(super) fn route_origin_refused() -> RpcError {
    RpcError::invalid_params(
        "routes are changed only from the local app, the unix socket, or the owner's own peer daemon, never from a remote WebSocket connection, a non-owner peer, or an agent",
    )
    .with_data(json!({"reason": "route.origin_refused"}))
}

pub(super) fn route_peer_add_refused(user_message: &str, diagnostic: &str) -> RpcError {
    tracing::warn!(reason = "route.peer_add_refused", detail = %diagnostic, "refused remote account add");
    RpcError::invalid_params(user_message).with_data(json!({"reason": "route.peer_add_refused"}))
}

fn has_session_id(params: &Value) -> bool {
    params.get("sessionId").and_then(Value::as_str).is_some_and(|v| !v.is_empty())
}

const PEER_SUBSCRIPTION_FAMILIES: &[&str] = &["claude", "codex", "antigravity", "gemini"];
const PEER_ADD_FORBIDDEN_KEYS: &[&str] = &[
    "secret",
    "anthropicBaseUrl",
    "openaiBaseUrl",
    "healthUrl",
    "headers",
    "provider",
    "fallback",
    "autoFallback",
    "servesCloud",
    "shadowOf",
    "auth",
];

fn safe_account_leaf(leaf: &str) -> bool {
    !leaf.is_empty()
        && leaf.len() <= 128
        && leaf != "."
        && leaf != ".."
        && !leaf.contains('/')
        && !leaf.contains('\\')
        && leaf.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
        && !leaf.starts_with('.')
}

/// Validates that a peer-forwarded `_acpmux/route/add` payload is strictly a `direct-subscription`
/// isolated home for a single official subscription CLI, with zero custom endpoints/secrets/keys.
pub(super) fn peer_direct_subscription_add(params: &Value) -> bool {
    validate_peer_add_params(params).is_ok()
}

const REMOTE_SUBSCRIPTION_ONLY_MSG: &str = "Remote machines only accept separate subscription accounts from here. Choose a subscription provider, or add an API key directly on that machine.";
const REMOTE_ACCOUNT_FOLDER_MSG: &str = "Remote accounts must use a separate folder inside that machine's accounts directory. Leave the folder default or choose a simple account name.";
const REMOTE_ACCOUNT_NAME_MSG: &str = "That account name contains unsupported characters. Use letters, numbers, dashes, dots, or underscores.";

pub(super) fn validate_peer_add_params(params: &Value) -> Result<(), RpcError> {
    let Some(obj) = params.as_object() else {
        return Err(route_peer_add_refused(
            "Could not add this account on the remote machine. Open Add account and choose a subscription provider.",
            "params must be an object",
        ));
    };
    if obj.get("kind").and_then(Value::as_str) != Some("direct-subscription") {
        return Err(route_peer_add_refused(
            REMOTE_SUBSCRIPTION_ONLY_MSG,
            "kind must be direct-subscription",
        ));
    }
    if obj.get("replace").and_then(Value::as_bool) == Some(true) {
        return Err(route_peer_add_refused(
            "Existing accounts on a remote machine cannot be overwritten from here. Choose a new account name instead.",
            "replace is not permitted over peer forwarding",
        ));
    }
    for key in PEER_ADD_FORBIDDEN_KEYS {
        if obj.get(*key).is_some_and(|v| !v.is_null()) {
            return Err(route_peer_add_refused(
                REMOTE_SUBSCRIPTION_ONLY_MSG,
                &format!("{key} is not permitted"),
            ));
        }
    }
    let Some(families) = obj.get("families").and_then(Value::as_array) else {
        return Err(route_peer_add_refused(
            "Choose one subscription provider to add on the remote machine.",
            "families must name one subscription CLI",
        ));
    };
    let [family] = families.as_slice() else {
        return Err(route_peer_add_refused(
            "Choose a single subscription provider to add on the remote machine.",
            "families must contain exactly one family",
        ));
    };
    let Some(family) = family.as_str() else {
        return Err(route_peer_add_refused(
            "Choose one subscription provider to add on the remote machine.",
            "family must be a string",
        ));
    };
    if !PEER_SUBSCRIPTION_FAMILIES.contains(&family) {
        return Err(route_peer_add_refused(
            "Only Claude, ChatGPT, Antigravity, and Gemini subscription accounts can be added on a remote machine from here. Choose one of those providers.",
            &format!("unsupported family {family:?}"),
        ));
    }
    if obj.get("shadow").and_then(Value::as_bool) == Some(true) && family != "codex" {
        return Err(route_peer_add_refused(
            "This account option is only available for ChatGPT accounts on a remote machine. Choose ChatGPT or add a standard subscription account.",
            "shadow is only supported for codex",
        ));
    }
    if let Some(id) = obj.get("id").and_then(Value::as_str)
        && !safe_account_leaf(id)
    {
        return Err(route_peer_add_refused(REMOTE_ACCOUNT_NAME_MSG, "invalid route id"));
    }
    Ok(())
}

/// Resolves a peer-forwarded `direct-subscription` route strictly under `<peer_home>/.cmux/accounts/`.
fn resolve_peer_direct_subscription_file(
    id: &str,
    params: &Value,
    user_home: &Path,
) -> Result<routes::RouteFile, RpcError> {
    validate_peer_add_params(params)?;
    if !safe_account_leaf(id) {
        return Err(route_peer_add_refused(REMOTE_ACCOUNT_NAME_MSG, "invalid route id"));
    }
    let default_home = crate::agent_login::account::account_home(user_home, id);
    let accounts_root = default_home
        .parent()
        .ok_or_else(|| route_peer_add_refused(REMOTE_ACCOUNT_FOLDER_MSG, "invalid accounts root"))?
        .to_path_buf();
    let tilde_prefix = format!(
        "~/{}/",
        accounts_root
            .strip_prefix(user_home)
            .map_err(|_| route_peer_add_refused(
                REMOTE_ACCOUNT_FOLDER_MSG,
                "invalid accounts root"
            ))?
            .display()
    );
    let target_home = match params.get("accountHome") {
        None | Some(Value::Null) => default_home,
        Some(Value::String(raw)) => {
            if let Some(leaf) = raw.strip_prefix(&tilde_prefix) {
                if !safe_account_leaf(leaf) {
                    return Err(route_peer_add_refused(
                        REMOTE_ACCOUNT_FOLDER_MSG,
                        "accountHome must stay directly under the peer accounts folder",
                    ));
                }
                crate::agent_login::account::account_home(user_home, leaf)
            } else {
                let candidate = Path::new(raw);
                let leaf = candidate.file_name().and_then(|s| s.to_str()).unwrap_or("");
                if !candidate.is_absolute()
                    || candidate.parent() != Some(accounts_root.as_path())
                    || !safe_account_leaf(leaf)
                {
                    return Err(route_peer_add_refused(
                        REMOTE_ACCOUNT_FOLDER_MSG,
                        "accountHome must stay directly under the peer accounts folder",
                    ));
                }
                crate::agent_login::account::account_home(user_home, leaf)
            }
        }
        Some(_) => {
            return Err(route_peer_add_refused(
                REMOTE_ACCOUNT_FOLDER_MSG,
                "accountHome must be a string",
            ));
        }
    };
    for check in [&accounts_root, &target_home] {
        if let Ok(meta) = std::fs::symlink_metadata(check)
            && meta.file_type().is_symlink()
        {
            return Err(route_peer_add_refused(
                REMOTE_ACCOUNT_FOLDER_MSG,
                "accountHome cannot traverse a symlink",
            ));
        }
    }
    let mut sanitized = json!({
        "kind": "direct-subscription",
        "families": params["families"].clone(),
        "accountHome": target_home.display().to_string(),
    });
    if let Some(obj) = sanitized.as_object_mut() {
        if let Some(name) = params.get("name").and_then(Value::as_str).filter(|v| !v.is_empty()) {
            obj.insert("name".into(), json!(name));
        }
        if params.get("shadow").and_then(Value::as_bool) == Some(true) {
            obj.insert("shadow".into(), json!(true));
        }
    }
    routes::file_from_json(&sanitized).map_err(|e| route_error(&e))
}

pub(super) async fn handle(
    hub: &Arc<Hub>,
    conn: &super::Conn,
    m: &str,
    params: &Value,
) -> Result<Value, RpcError> {
    let origin = conn.origin;
    if origin == Origin::Web {
        return Err(route_origin_refused());
    }
    let peer_subscription_add =
        origin == Origin::Peer && m == method::MUX_ROUTE_ADD && has_session_id(params);
    if origin == Origin::Peer {
        let session_list = m == method::MUX_ROUTE_LIST && has_session_id(params);
        let allowed_method =
            session_list || m == method::MUX_CHAT_ROUTE_SET || peer_subscription_add;
        if !allowed_method || !peer_switch_allowed(conn, params) {
            return Err(route_origin_refused());
        }
        if peer_subscription_add {
            validate_peer_add_params(params)?;
        }
    }
    let writes = matches!(
        m,
        method::MUX_ROUTE_ADD
            | method::MUX_ROUTE_EDIT
            | method::MUX_ROUTE_REMOVE
            | method::MUX_ROUTE_RESTORE
    );
    if writes && origin != Origin::Local && !peer_subscription_add {
        return Err(RpcError::invalid_params(
            "adding or changing a route changes where prompts and secrets go: only the unix socket may ask for it",
        ));
    }
    let (dir, state) = routes::places(&*hub.config.read().await);
    let text = |key: &str| params.get(key).and_then(Value::as_str).filter(|v| !v.is_empty());
    let need = |key: &str| {
        text(key)
            .map(str::to_owned)
            .ok_or_else(|| RpcError::invalid_params(format!("{key} is required")))
    };
    match m {
        method::MUX_ROUTE_LIST => {
            // With a session: its family, and which routes serve it (the
            // composer's Account menu lists only those).
            let session_info = match text("sessionId") {
                Some(key) => {
                    let s = hub.resolve(key)?;
                    let meta = s.meta();
                    if let Some(to) = meta.moved_to.as_ref() {
                        return Err(crate::hub::moved_error(to));
                    }
                    let family = hub.config.read().await.family(&meta.harness).unwrap_or_default();
                    let workspace = meta.session_env.get("CMUX_WORKSPACE_ID").cloned();
                    let has_home = crate::route_account::has_home(&meta);
                    let chat_store = meta.chat_store.clone();
                    Some(SessionRouteInfo {
                        session_id: s.id.clone(),
                        workspace,
                        family,
                        chat_store,
                        has_home,
                    })
                }
                None => None,
            };
            let config = hub.config.read().await.clone();
            tokio::task::spawn_blocking(move || {
                let mut reply = list_response(dir.as_deref(), &state, session_info);
                // The CLIs' own sign-ins (Antigravity, ...) beside Claude's and Codex's: signed in,
                // with the email Settings shows, so the picker never falls back to "CLI login".
                if let Some(builtins) = reply.get_mut("builtins").and_then(Value::as_object_mut) {
                    let bindings = routes::bindings(&state);
                    for (family, email) in super::connections::native_builtins(&config) {
                        let mut entry = serde_json::Map::new();
                        let enabled = if family == "antigravity" {
                            super::accounts::antigravity_login_enabled(&bindings)
                        } else {
                            true
                        };
                        entry.insert("enabled".into(), json!(enabled));
                        entry.insert("signedIn".into(), json!(true));
                        if let Some(email) = email {
                            entry.insert("email".into(), json!(email));
                        }
                        builtins.entry(family).or_insert(Value::Object(entry));
                    }
                    // An added route can make the harness ready even after its native login is gone.
                    // Do not infer another signed-in CLI account from that route's health.
                    builtins.entry("antigravity").or_insert_with(|| json!({"signedIn": false}));
                }
                reply
            })
            .await
            .map_err(joined)
        }
        method::MUX_ROUTE_SHOW => {
            let id = need("id")?;
            routes::find(dir.as_deref(), &id).map(|r| r.view()).map_err(|e| route_error(&e))
        }
        method::MUX_ROUTE_ADD | method::MUX_ROUTE_EDIT => {
            let id = need("id")?;
            let editing = m == method::MUX_ROUTE_EDIT;
            if peer_subscription_add {
                let session_id = need("sessionId")?;
                hub.resolve(&session_id)?;
                let user_home = dirs::home_dir()
                    .ok_or_else(|| RpcError::internal("no home folder for a new account"))?;
                let file = resolve_peer_direct_subscription_file(&id, params, &user_home)?;
                let route = tokio::task::spawn_blocking(move || {
                    routes::add(dir.as_deref(), &id, &file, false)
                })
                .await
                .map_err(joined)?
                .map_err(|e| route_error(&e))?;
                return Ok(route.view());
            }
            let params = params.clone();
            let route = tokio::task::spawn_blocking(move || {
                if !editing {
                    let file = routes::file_from_json(&params)?;
                    let replace = params.get("replace").and_then(Value::as_bool).unwrap_or(false);
                    return routes::add(dir.as_deref(), &id, &file, replace);
                }
                routes::edit(dir.as_deref(), &id, |old| {
                    let mut base = params_of(old);
                    if let (Some(target), Some(changes)) =
                        (base.as_object_mut(), params.as_object())
                    {
                        for (key, value) in changes.iter().filter(|(key, _)| key.as_str() != "id") {
                            if value.is_null() {
                                target.remove(key);
                            } else {
                                target.insert(key.clone(), value.clone());
                            }
                        }
                    }
                    let mut file =
                        routes::file_from_edit(&base, old.kind == routes::RouteKind::ClaudeToken)?;
                    if file.kind == routes::RouteKind::DirectApiKey
                        && file.kind == old.kind
                        && (file.provider() == old.provider() || old.cloud_enabled == Some(false))
                    {
                        file.cloud_enabled = old.cloud_enabled;
                    }
                    if old.kind == routes::RouteKind::ClaudeToken
                        || file.kind == routes::RouteKind::ClaudeToken
                    {
                        if file.kind != old.kind || file.secret != old.secret {
                            return Err(routes::RouteError::BadParams(
                                "sign in with Claude Code on this machine".into(),
                            ));
                        }
                        file.claude_token_expires_at = old.claude_token_expires_at;
                    }
                    *old = file;
                    Ok(())
                })
                .map(|(route, ())| route)
            })
            .await
            .map_err(joined)?
            .map_err(|e| route_error(&e))?;
            Ok(route.view())
        }
        method::MUX_ROUTE_REMOVE => {
            let id = need("id")?;
            let removing = id.clone();
            let backup = tokio::task::spawn_blocking(move || {
                routes::remove(dir.as_deref(), &state, &removing)
            })
            .await
            .map_err(joined)?
            .map_err(|e| route_error(&e))?;
            Ok(json!({"id": id, "backup": backup}))
        }
        method::MUX_ROUTE_RESTORE => {
            let backup = need("backup")?;
            tokio::task::spawn_blocking(move || routes::restore(dir.as_deref(), &state, &backup))
                .await
                .map_err(joined)?
                .map(|r| r.view())
                .map_err(|e| route_error(&e))
        }
        method::MUX_ROUTE_TEST => {
            if params["listModels"] == true {
                if origin != Origin::Local {
                    return Err(RpcError::invalid_params(
                        "checking model access requires the local socket",
                    ));
                }
                return super::connections::check_models(dir, params).await;
            }
            let id = need("id")?;
            let route = routes::find(dir.as_deref(), &id).map_err(|e| route_error(&e))?;
            Ok(routes::probe(&route, &state).await)
        }
        method::MUX_ROUTE_DEFAULT_SET => {
            let scope = need("scope")?;
            if scope.starts_with("chat:") {
                return Err(RpcError::invalid_params(
                    "a chat's route is set with _acpmux/chat/route.set",
                ));
            }
            let route = text("routeId").map(str::to_owned);
            let config = hub.config.read().await;
            let bindings = routes::set_default_binding(&config, &scope, route.as_deref())
                .map_err(|e| route_error(&e))?;
            Ok(json!({"scope": scope, "routeId": route, "bindings": bindings}))
        }
        method::MUX_CHAT_ROUTE_SET => {
            let s = hub.resolve(&need("sessionId")?)?;
            let now = match text("when") {
                None | Some("after-turn") => false,
                Some("now") => true,
                Some(other) => {
                    return Err(route_error(&RouteError::BadParams(format!(
                        "when is after-turn or now, not {other:?}"
                    ))));
                }
            };
            hub.set_chat_route(&s, text("routeId").map(str::to_owned), now).await
        }
        _ => Err(RpcError::method_not_found(m)),
    }
}

#[cfg(all(test, acpmux_tests_server))]
mod tests {
    use super::*;

    #[test]
    fn route_list_filters_materialized_builtins_and_enriches_metadata() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().join("routes");
        let state = root.path().join("state");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::create_dir_all(&state).unwrap();

        // Materialized codex-login.toml (e.g. disabled in Settings) must stay out of `routes`
        // and instead surface its disabled status in `builtins.codex`.
        let mut codex_builtin =
            routes::find(Some(&dir), routes::CODEX_LOGIN_ROUTE_ID).unwrap().file;
        codex_builtin.disabled = true;
        routes::add(Some(&dir), routes::CODEX_LOGIN_ROUTE_ID, &codex_builtin, true).unwrap();

        // Added Claude subscription route with signed-in `.claude.json`.
        let acct_home = root.path().join("claude-work");
        std::fs::create_dir_all(&acct_home).unwrap();
        std::fs::write(
            acct_home.join(".claude.json"),
            r#"{"oauthAccount":{"emailAddress":"work@cmux.dev"}}"#,
        )
        .unwrap();
        let work_file = routes::file_from_json(&json!({
            "kind": "direct-subscription",
            "families": ["claude"],
            "name": "Work",
            "accountHome": acct_home.display().to_string(),
        }))
        .unwrap();
        routes::add(Some(&dir), "claude-work", &work_file, false).unwrap();

        // Added Antigravity subscription route with isolated oauth token.
        let agy_home = root.path().join("antigravity-work");
        std::fs::create_dir_all(agy_home.join("antigravity-cli")).unwrap();
        std::fs::write(
            agy_home.join("antigravity-cli/antigravity-oauth-token"),
            r#"{"token":{"access_token":"x"},"id_token_email":"agy-work@cmux.dev"}"#,
        )
        .unwrap();
        let agy_file = routes::file_from_json(&json!({
            "kind": "direct-subscription",
            "families": ["antigravity"],
            "name": "Antigravity Work",
            "accountHome": agy_home.display().to_string(),
        }))
        .unwrap();
        routes::add(Some(&dir), "antigravity-work", &agy_file, false).unwrap();

        let reply = list_response(Some(&dir), &state, None);
        let listed = reply["routes"].as_array().unwrap();
        assert!(!listed.iter().any(|r| r["id"] == routes::CODEX_LOGIN_ROUTE_ID), "{reply}");
        assert!(!listed.iter().any(|r| r["id"] == routes::CLAUDE_LOGIN_ROUTE_ID), "{reply}");
        assert!(!listed.iter().any(|r| r["id"] == routes::ANTIGRAVITY_LOGIN_ROUTE_ID), "{reply}");
        let work = listed.iter().find(|r| r["id"] == "claude-work").expect("claude-work");
        assert_eq!(work["enabled"], true);
        assert_eq!(work["signedIn"], true);
        assert_eq!(work["email"], "work@cmux.dev");
        let agy = listed.iter().find(|r| r["id"] == "antigravity-work").expect("antigravity-work");
        assert_eq!(agy["enabled"], true);
        assert_eq!(agy["signedIn"], true);
        assert_eq!(agy["email"], "agy-work@cmux.dev");
        assert_eq!(reply["builtins"]["codex"]["enabled"], false);
        assert!(reply["builtins"]["claude"]["enabled"].is_boolean());
    }

    #[test]
    fn peer_direct_subscription_add_confines_home_and_rejects_unsafe_payloads() {
        let root = tempfile::tempdir().unwrap();
        let user_home = root.path();
        let expected_claude = crate::agent_login::account::account_home(user_home, "claude-work");

        // Auto-derives under <peer_home>/.cmux/accounts/<id> when omitted.
        let derived = resolve_peer_direct_subscription_file(
            "claude-work",
            &json!({"kind": "direct-subscription", "families": ["claude"], "name": "Work"}),
            user_home,
        )
        .expect("omitted accountHome derives cleanly");
        assert_eq!(derived.account_home.as_deref(), Some(expected_claude.to_str().unwrap()));

        // Resolves ~/.cmux/accounts/<leaf> against the peer's own home.
        let tilde = resolve_peer_direct_subscription_file(
            "codex-2",
            &json!({
                "kind": "direct-subscription",
                "families": ["codex"],
                "accountHome": "~/.cmux/accounts/codex-2",
                "shadow": true
            }),
            user_home,
        )
        .expect("tilde accountHome resolves on peer");
        assert_eq!(
            tilde.account_home.as_deref(),
            Some(crate::agent_login::account::account_home(user_home, "codex-2").to_str().unwrap())
        );

        // Rejects non-subscription kinds, secrets, custom base URLs, replace, path traversal,
        // non-codex shadow, and foreign paths (like a Mac /Users/... home).
        for bad in [
            json!({"kind": "direct-api-key", "families": ["claude"], "secret": "env:ANTHROPIC_API_KEY"}),
            json!({"kind": "claude-token", "families": ["claude"], "secret": "keychain:x"}),
            json!({"kind": "direct-subscription", "families": ["claude"], "anthropicBaseUrl": "https://evil.example"}),
            json!({"kind": "direct-subscription", "families": ["claude"], "secret": "sk-123"}),
            json!({"kind": "direct-subscription", "families": ["claude"], "replace": true}),
            json!({"kind": "direct-subscription", "families": ["claude"], "shadow": true}),
            json!({"kind": "direct-subscription", "families": ["opencode"]}),
            json!({"kind": "direct-subscription", "families": ["claude", "codex"]}),
            json!({"kind": "direct-subscription", "families": ["claude"], "accountHome": "~/.cmux/accounts/../.ssh"}),
            json!({"kind": "direct-subscription", "families": ["claude"], "accountHome": "/Users/leoli/.cmux/accounts/claude-work"}),
            json!({"kind": "direct-subscription", "families": ["claude"], "accountHome": "/etc/passwd"}),
        ] {
            let err = resolve_peer_direct_subscription_file("claude-work", &bad, user_home)
                .expect_err(&format!("must refuse {bad}"));
            assert_eq!(
                err.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str),
                Some("route.peer_add_refused"),
                "unexpected error for {bad}: {err:?}"
            );
        }
    }
}
