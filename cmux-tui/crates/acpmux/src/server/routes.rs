//! `_acpmux/route/list|show|add|edit|remove|restore|test`,
//! `_acpmux/route/default.set` and `_acpmux/chat/route.set` (ROUTES R1-R3):
//! the app's chat menu and the Cloud hand's gateway manage routes through the
//! daemon. The store is `crate::routes`.
//!
//! Who may call them: `add`, `edit`, `remove` and `restore` change where a
//! harness sends prompts and which secret it sends, so only the unix socket
//! may call them (the app's host calls them over it from a user action). The
//! local app may read (`list`, `show`), `test` and pick a route
//! (`default.set`, `chat/route.set`). Web and peer may call none of them.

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

/// The account a new local chat uses without a chat or a workspace route in its session env.
/// The local pane starts it this way. The bridge only needs the account’s display fields.
fn preview_account(
    profile: &crate::config::HarnessProfile,
    family: &str,
    bindings: &routes::Bindings,
    list: &[routes::Route],
) -> Option<Value> {
    let launcher = crate::session_status::launcher(&profile.argv).is_some()
        || crate::codex_app_server::is_profile_launcher(&profile.argv);
    let own_account = || {
        (launcher || crate::byo_endpoint::Kind::of_env(&profile.env).is_some())
            .then(|| json!({"source": "profile"}))
    };
    let Some((id, scope)) =
        routes::launch_route(bindings, None, None, family, &profile.env, || {
            routes::automatic_connection_from(list, bindings, family)
        })
    else {
        return own_account();
    };
    let Some(route) = routes::find_in(list, &id) else {
        return Some(json!({"source": "unavailable"}));
    };
    if !route.serves(family) {
        return if scope == "profile" {
            Some(json!({"source": "unavailable"}))
        } else {
            own_account()
        };
    }
    if route.check_local_harness(Some(profile)).is_err() {
        return Some(json!({"source": "unavailable"}));
    }
    if launcher {
        return own_account();
    }
    Some(json!({
        "source": "route",
        "id": route.id,
        "name": route.name(),
        "kind": route.file.kind.as_str()
    }))
}

pub(super) async fn handle(
    hub: &Arc<Hub>,
    origin: Origin,
    m: &str,
    params: &Value,
) -> Result<Value, RpcError> {
    if origin.web_class() {
        return Err(RpcError::invalid_params(
            "routes are changed only from the local app or the unix socket, never from a remote WebSocket connection or a peer",
        ));
    }
    let writes = matches!(
        m,
        method::MUX_ROUTE_ADD
            | method::MUX_ROUTE_EDIT
            | method::MUX_ROUTE_REMOVE
            | method::MUX_ROUTE_RESTORE
    );
    if writes && origin != Origin::Local {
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
            let (list, problems) = routes::load(dir.as_deref());
            let bindings = routes::bindings(&state);
            if params["accountPreview"] == true {
                let config = hub.config.read().await;
                let previews = config
                    .harnesses
                    .iter()
                    .filter_map(|(harness, profile)| {
                        let family = crate::config::derive_family(harness, profile);
                        preview_account(profile, &family, &bindings, &list)
                            .map(|account| (harness.clone(), account))
                    })
                    .collect::<serde_json::Map<_, _>>();
                return Ok(json!({"accountPreviews": previews}));
            }
            // With a session: its family, and which routes serve it (the
            // composer's Account menu lists only those).
            let (active, family) = match text("sessionId") {
                Some(key) => {
                    let s = hub.resolve(key)?;
                    let meta = s.meta();
                    let family = hub.config.read().await.family(&meta.harness).unwrap_or_default();
                    let workspace = meta.session_env.get("CMUX_WORKSPACE_ID").map(String::as_str);
                    let active = routes::bound_route(&bindings, &s.id, workspace, &family)
                        .map(|(id, scope)| json!({"routeId": id, "scope": scope}));
                    (active, Some(family))
                }
                None => (None, None),
            };
            let views = list
                .iter()
                .map(|route| {
                    let mut view = route.view();
                    if let (Some(family), Some(obj)) = (&family, view.as_object_mut()) {
                        obj.insert("serves".into(), json!(route.serves(family)));
                    }
                    view
                })
                .collect::<Vec<_>>();
            Ok(json!({
                "routes": views,
                "problems": problems,
                "bindings": bindings,
                "active": active,
                "family": family,
                "kinds": routes::RouteKind::ALL.iter().map(|k| k.as_str()).collect::<Vec<_>>(),
            }))
        }
        method::MUX_ROUTE_SHOW => {
            let id = need("id")?;
            routes::find(dir.as_deref(), &id).map(|r| r.view()).map_err(|e| route_error(&e))
        }
        method::MUX_ROUTE_ADD | method::MUX_ROUTE_EDIT => {
            let id = need("id")?;
            let editing = m == method::MUX_ROUTE_EDIT;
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
                    if file.kind == routes::RouteKind::ClaudeToken {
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
