use std::path::{Path, PathBuf};

use serde_json::{Value, json};

use crate::cli::mcp::{self, CallFailure, FailureKind};
use crate::cli::{GlobalArgs, app, chief_target, wire};

use super::{
    Chat, acp, not_run, session_snapshot, session_workspace_keys, shown_in_session, workspace_key,
};

/// Pins the GUI, its ACP backend, and the terminal daemon used for scope and placement.
pub(in crate::cli::agents) struct ChatRoute {
    pub(in crate::cli::agents) global: GlobalArgs,
    pub(in crate::cli::agents) acpmux: Option<PathBuf>,
}

pub(in crate::cli::agents) enum ChatTarget {
    ExistingChat,
    NewChat { in_existing_workspace: bool },
}

/// Refuses explicit inference metadata when the selected daemon cannot enforce it.
/// Older daemons ignore unknown metadata, so sending the request would silently
/// turn a guarded inference session into an ordinary one.
pub(super) fn require_inference_feature(meta: &Value, daemon_supports: bool) -> Result<(), String> {
    let requested =
        meta.get(acpmux::cli::command_new::INFERENCE_FEATURE).is_some_and(|value| !value.is_null());
    acpmux::cli::command_new::require_inference_feature(requested, daemon_supports)
        .map_err(|_| crate::localization::catalog().chat_inference.old_daemon.to_owned())
}

/// Starts a chat in `cwd` with `meta` as its `_meta.acpmux`; the
/// `session/new` reply. No `cwd`: the peer `meta` names picks the folder (`acpmux new --on`).
pub(in crate::cli) fn new_session(
    cwd: Option<&str>,
    meta: Value,
    socket: Option<&Path>,
) -> Result<Value, String> {
    let mut params = json!({"mcpServers": [], "_meta": {"acpmux": meta}});
    if let (Some(cwd), Some(object)) = (cwd, params.as_object_mut()) {
        object.insert("cwd".into(), json!(cwd));
    }
    acp::block_on(async {
        let client = acp::client(socket).await?;
        let meta = params.pointer("/_meta/acpmux").unwrap_or(&Value::Null);
        require_inference_feature(
            meta,
            client.daemon_lists(acpmux::cli::command_new::INFERENCE_FEATURE),
        )
        .map_err(anyhow::Error::msg)?;
        client.request(acpmux::rpc::method::SESSION_NEW, params).await
    })
}

/// The compatibility pin must agree with the inherited control
/// socket. A standalone Chief can pin a direct path or its no-app
/// sentinel. An explicit --app-socket still wins over the owner.
fn inherited_chief_pin(global: &GlobalArgs) -> bool {
    let Some(app) = global.app_socket.as_deref() else { return false };
    let Some(home) = std::env::var_os("CMUX_CHIEF_HOME").filter(|v| !v.is_empty()) else {
        return false;
    };
    Path::new(&home).is_absolute()
        && app.is_absolute()
        && ["CMUX_CHIEF_MCP_APP_PIN", chief_target::APP_CONTROL_KEY]
            .iter()
            .all(|key| std::env::var_os(key).is_some_and(|v| Path::new(&v) == app))
}

impl ChatRoute {
    pub(in crate::cli::agents) fn resolve(
        global: &GlobalArgs,
        target: ChatTarget,
    ) -> Result<Self, CallFailure> {
        let mut route = Self { global: global.clone(), acpmux: None };
        let daemon = wire::resolve_socket_with_origin(global);
        let chief_owner_fallback = (global.app_socket.is_none() || inherited_chief_pin(global))
            && global.socket.is_none()
            && global.session.is_none()
            && matches!(&daemon, Ok((path, _))
                if std::env::var_os(chief_target::OWNER_KEY)
                    .is_some_and(|owner| Path::new(&owner) == path));
        // Existing chats in Chief's owner daemon stay reachable while the app links are
        // unpublished. New chats can use the live app as soon as its control socket answers.
        if chief_owner_fallback && matches!(target, ChatTarget::ExistingChat) {
            return Ok(route);
        }
        let Ok(socket) = app::socket_path(global) else { return Ok(route) };
        route.global.app_socket = Some(socket);
        // An explicit app choice overrides the terminal's inherited daemon. Check
        // both routes when the caller also passed --socket or --session.
        let daemon_named = global.session.is_some()
            || global.socket.is_some()
            || (global.app_socket.is_none()
                && !chief_owner_fallback
                && matches!(&daemon, Ok((_, false))));
        let app_only = global.app_socket.is_some() && !daemon_named;
        let needs_daemon = match target {
            ChatTarget::ExistingChat => true,
            ChatTarget::NewChat { in_existing_workspace } => in_existing_workspace,
        };
        let answer = match mcp::agent_app(
            &route.global,
            "agent.acpmux",
            json!({"include_daemon": needs_daemon || daemon_named}),
            app::READ_TIMEOUT,
            None,
        ) {
            Ok(answer) => answer,
            // A named daemon remains reachable when the app is stopped or restarting.
            Err(error)
                if error.get("code").and_then(Value::as_str) == Some("app.unreachable")
                    && daemon_named
                    && error.get("retryable").and_then(Value::as_bool) == Some(true) =>
            {
                return Ok(route);
            }
            Err(error)
                if app_only
                    || (global.app_socket.is_some()
                        && matches!(
                            error.get("code").and_then(Value::as_str),
                            Some("app.transport" | "app.unreachable")
                        )) =>
            {
                return Err(CallFailure {
                    kind: FailureKind::NotRun,
                    error,
                    idempotency_key: None,
                });
            }
            Err(_) => return Ok(route),
        };
        let reported_acpmux = acpmux_path(&answer);
        if app_only && !reported_acpmux.as_ref().is_some_and(|path| path.is_absolute()) {
            return Err(CallFailure::local(
                FailureKind::NotRun,
                "app.no_acpmux",
                "the selected cmux app did not report its acpmux socket",
            ));
        }
        route.acpmux = reported_acpmux.filter(|path| !same_socket(&acp::own_socket(), path));
        let no_daemon = || {
            CallFailure::local(
                FailureKind::NotRun,
                "socket.no_daemon",
                "the selected cmux app has no connected local daemon",
            )
        };
        if let Some(value) = answer.get("daemon_socket_path") {
            let path = value
                .as_str()
                .map(PathBuf::from)
                .filter(|path| path.is_absolute())
                .ok_or_else(no_daemon)?;
            if daemon_named {
                let (named, _) = daemon.map_err(|error| CallFailure {
                    kind: FailureKind::NotRun,
                    error: wire::resolve_failure(&error),
                    idempotency_key: None,
                })?;
                if !same_socket(&named, &path) {
                    return Err(not_run(
                        "socket.app_daemon_mismatch",
                        "the named daemon belongs to a different session than the selected cmux app",
                        json!({"daemon_socket_path": named, "app_daemon_socket_path": path}),
                    ));
                }
            }
            // Check the app-derived endpoint before a targeted start can create a chat.
            cmux_tui_core::server::verify_session_socket_directory(&path).map_err(|error| {
                not_run("socket.invalid", error.to_string(), json!({"daemon_socket_path": path}))
            })?;
            route.global.paired_daemon_socket = Some(path);
        } else if (app_only && needs_daemon) || global.session.is_some() || global.socket.is_some()
        {
            // A legacy app that does not identify its daemon cannot
            // confirm a second, independently selected destination.
            return Err(no_daemon());
        }
        Ok(route)
    }
}

/// One socket can be named two ways (`/tmp` and `/private/tmp`, a relative path).
pub(in crate::cli) fn same_socket(left: &Path, right: &Path) -> bool {
    left == right
        || matches!(
            (std::fs::canonicalize(left), std::fs::canonicalize(right)),
            (Ok(left), Ok(right)) if left == right
        )
}

fn acpmux_path(answer: &Value) -> Option<PathBuf> {
    answer.get("socket_path")?.as_str().filter(|path| !path.is_empty()).map(PathBuf::from)
}

/// The socket of the acpmux the cmux app's own chats use (`agent.acpmux`), when the app
/// answers and it is not the one `cmux acp` reaches from here; None otherwise.
pub(in crate::cli) fn app_acpmux(global: &GlobalArgs) -> Option<PathBuf> {
    required_app_acpmux(global).ok().filter(|path| !same_socket(&acp::own_socket(), path))
}

/// Keep a named app authoritative even on a timeout. Its own daemon
/// and an unresponsive app must be distinguishable for pinned moves.
pub(in crate::cli) fn required_app_acpmux(global: &GlobalArgs) -> Result<PathBuf, Value> {
    let answer = mcp::agent_app(global, "agent.acpmux", json!({}), app::READ_TIMEOUT, None)?;
    acpmux_path(&answer).ok_or_else(||json!({"code":"acpmux.unreachable","message":"the selected app did not name its agent socket","details":{},"retryable":true}))
}

pub(super) fn scoped_chat_on(route: &ChatRoute, target: &str) -> Result<Chat, CallFailure> {
    let global = &route.global;
    let not_found = |error: String| {
        not_run(
            "selector.not_found",
            format!("no agent chat matches {target:?}: {error}"),
            json!({"scope": "chat", "selector": target}),
        )
    };
    let ((chat, info), app) = if global.paired_daemon_socket.is_some() {
        (acp::lookup(target, route.acpmux.as_deref()).map_err(not_found)?, route.acpmux.clone())
    } else {
        match acp::lookup(target, None) {
            Ok(found) => (found, None),
            Err(error) => {
                let Some(app) = &route.acpmux else { return Err(not_found(error)) };
                (acp::lookup(target, Some(app)).map_err(not_found)?, Some(app.clone()))
            }
        }
    };
    let workspace =
        info.pointer("/sessionEnv/CMUX_WORKSPACE_ID").and_then(Value::as_str).map(workspace_key);
    let snapshot = session_snapshot(global)?;
    let in_workspace =
        workspace.as_ref().is_some_and(|key| session_workspace_keys(&snapshot).contains(key));
    // A chat that came here by a move (Bring Back Local, `cmux link agent move`) runs with no
    // workspace in its env: the move's guard clears the env it brought (`transfer_guard.rs`), and
    // the app shows it in a workspace it opened for it. Its tab there puts it in this session.
    if !in_workspace && !shown_in_session(global, &snapshot, &chat) {
        return Err(not_run(
            "chat.out_of_scope",
            format!("chat {chat} does not run in a workspace of this cmux session"),
            json!({"scope": "chat", "selector": target, "chat": chat}),
        ));
    }
    Ok(Chat { id: chat, app })
}
