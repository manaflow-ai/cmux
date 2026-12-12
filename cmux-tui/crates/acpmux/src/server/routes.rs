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
    id == routes::CODEX_LOGIN_ROUTE_ID || id == routes::CLAUDE_LOGIN_ROUTE_ID
}

/// The login a subscription route runs on. A route with no folder of its own keeps the chat's
/// folder (`route_account::switch_allowed`), and with no chat folder runs on the CLI's own login
/// (`codex_base` for Codex), so it is that account: it reads that login's email, and the lists
/// merge the two into one row instead of naming the route ("Codex CLI login") beside the same
/// person's email. `chat_home`: the folder of the chat the list is for, when the route serves it.
fn subscription_login(
    route: &routes::Route,
    chat_home: Option<&Path>,
    codex_base: Option<PathBuf>,
) -> Option<super::accounts::Login> {
    let home = route
        .file
        .account_home
        .as_deref()
        .map(PathBuf::from)
        .or_else(|| chat_home.map(Path::to_path_buf));
    if route.serves("codex") && !route.serves("claude") {
        home.or(codex_base).as_deref().map(super::accounts::codex_login)
    } else if route.serves("claude") && !route.serves("codex") {
        Some(super::accounts::claude_login(home.as_deref()))
    } else {
        None
    }
}

fn enrich_route_view(
    route: &routes::Route,
    state: &Path,
    family: Option<&str>,
    chat_home: Option<&Path>,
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
            // The chat's folder is its family's: it says nothing about another family's route.
            let chat_home = chat_home.filter(|_| family.is_some_and(|f| route.serves(f)));
            if let Some(login) =
                subscription_login(route, chat_home, crate::route_shadow::codex_base())
            {
                obj.insert("signedIn".into(), json!(login.signed_in));
                if let Some(email) = login.email {
                    obj.insert("email".into(), json!(email));
                }
                if let Some(plan) = login.plan {
                    obj.insert("plan".into(), json!(plan));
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
                && !route.file.claude_token_expires_at.is_some_and(|exp| now_secs >= exp);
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

fn list_response(
    dir: Option<&Path>,
    state: &Path,
    session_info: Option<(String, Option<String>, String, Option<PathBuf>)>,
) -> Value {
    let (list, problems) = routes::load(dir);
    let bindings = routes::bindings(state);
    let (active, family, chat_home) = match session_info {
        Some((session_id, workspace, family, chat_home)) => {
            let active = routes::bound_route(&bindings, &session_id, workspace.as_deref(), &family)
                .map(|(id, scope)| json!({"routeId": id, "scope": scope}));
            (active, Some(family), chat_home)
        }
        None => (None, None, None),
    };
    let now_secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let views = list
        .iter()
        .filter(|route| !is_builtin_route_id(&route.id))
        .map(|route| {
            enrich_route_view(route, state, family.as_deref(), chat_home.as_deref(), now_secs)
        })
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
            // With a session: its family, and which routes serve it (the
            // composer's Account menu lists only those).
            let session_info = match text("sessionId") {
                Some(key) => {
                    let s = hub.resolve(key)?;
                    let meta = s.meta();
                    let family = hub.config.read().await.family(&meta.harness).unwrap_or_default();
                    let workspace = meta.session_env.get("CMUX_WORKSPACE_ID").cloned();
                    // A route with no folder keeps this chat's own: its row names that login.
                    let (_, env) = hub.harness_env(&meta).await;
                    let chat_home = crate::route_account::current_home(&meta, &family, &env);
                    Some((s.id.clone(), workspace, family, chat_home))
                }
                None => None,
            };
            let config = hub.config.read().await.clone();
            tokio::task::spawn_blocking(move || {
                let mut reply = list_response(dir.as_deref(), &state, session_info);
                // The CLIs' own sign-ins (Antigravity, ...) beside Claude's and Codex's: signed in,
                // with the email Settings shows, so the picker never falls back to "CLI login".
                if let Some(builtins) = reply.get_mut("builtins").and_then(Value::as_object_mut) {
                    for (family, email) in super::connections::native_builtins(&config) {
                        let mut entry = serde_json::Map::new();
                        entry.insert("enabled".into(), json!(true));
                        entry.insert("signedIn".into(), json!(true));
                        if let Some(email) = email {
                            entry.insert("email".into(), json!(email));
                        }
                        builtins.entry(family).or_insert(Value::Object(entry));
                    }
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

#[cfg(all(test, acpmux_tests_server))]
mod tests {
    use super::*;

    /// A Codex route with no folder of its own is the CLI's own login: it names that login's
    /// email, so the picker shows the person, not the route's name.
    #[test]
    fn a_codex_route_with_no_folder_reads_the_cli_logins_email() {
        use base64::Engine as _;
        let root = tempfile::tempdir().unwrap();
        let base = root.path().join("codex");
        std::fs::create_dir_all(&base).unwrap();
        let claims =
            base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(r#"{"email":"alex@cmux.dev"}"#);
        std::fs::write(
            base.join("auth.json"),
            json!({"tokens": {"id_token": format!("h.{claims}.s")}}).to_string(),
        )
        .unwrap();
        let file = routes::file_from_json(&json!({
            "kind": "direct-subscription",
            "families": ["codex"],
            "name": "Codex CLI login",
        }))
        .unwrap();
        let path = root.path().join("codex-cli-login.toml");
        let route = routes::Route { id: "codex-cli-login".into(), file, path };
        let login = subscription_login(&route, None, Some(base.clone())).expect("a codex login");
        assert_eq!(login.email.as_deref(), Some("alex@cmux.dev"));
        // On a chat that runs in another account's folder the route keeps that folder, so it
        // names that login, not the CLI's own.
        let chat = root.path().join("codex-work");
        std::fs::create_dir_all(&chat).unwrap();
        let claims =
            base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(r#"{"email":"work@cmux.dev"}"#);
        std::fs::write(
            chat.join("auth.json"),
            json!({"tokens": {"id_token": format!("h.{claims}.s")}}).to_string(),
        )
        .unwrap();
        let login = subscription_login(&route, Some(&chat), Some(base)).expect("a codex login");
        assert_eq!(login.email.as_deref(), Some("work@cmux.dev"));
        // The list's view carries it: the email, and no row named for the route alone.
        let view = enrich_route_view(&route, root.path(), Some("codex"), Some(&chat), 0);
        assert_eq!(view["email"], "work@cmux.dev");
    }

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

        let reply = list_response(Some(&dir), &state, None);
        let listed = reply["routes"].as_array().unwrap();
        assert!(!listed.iter().any(|r| r["id"] == routes::CODEX_LOGIN_ROUTE_ID), "{reply}");
        assert!(!listed.iter().any(|r| r["id"] == routes::CLAUDE_LOGIN_ROUTE_ID), "{reply}");
        let work = listed.iter().find(|r| r["id"] == "claude-work").expect("claude-work");
        assert_eq!(work["enabled"], true);
        assert_eq!(work["signedIn"], true);
        assert_eq!(work["email"], "work@cmux.dev");
        assert_eq!(reply["builtins"]["codex"]["enabled"], false);
        assert!(reply["builtins"]["claude"]["enabled"].is_boolean());
    }
}
