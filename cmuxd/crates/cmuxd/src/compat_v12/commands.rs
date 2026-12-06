//! Command dispatcher and workspace/pane/conversation handlers for v12 & `cmux.protocol/2`.

use crate::compat_v12::helpers::{
    V12CommandOutcome, V12ConnState, default_user_cwd, extract_input_bytes, find_pane_by_handle,
    find_workspace_by_param, pane_ancestors, resolve_or_create_target_pane,
    spawn_terminal_tab_in_pane,
};
use crate::compat_v12::projections::{
    handle_get_frontend_projection, handle_put_frontend_projection,
};
use crate::compat_v12::surface_cmds::{
    handle_attach_surface, handle_close_tabs, handle_close_terminal, handle_focus_tab,
    handle_last_command, handle_list_notifications, handle_read_screen, handle_read_scrollback,
    handle_rename_tab, handle_reopen_tab, handle_resize_surface, handle_send_input,
    handle_send_key,
};
use crate::compat_v12::tree::{
    V12Meta, build_daemon_tree, build_v12_identify, numeric_handle, workspace_uuid,
};
use crate::runtime::DaemonRuntime;
use cmuxd_kernel::KernelCommand;
use cmuxd_proto::{KernelEvent, SplitDirection, TabKind, TerminalId};
use serde_json::{Value, json};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

static HELLO_CONN_COUNTER: AtomicU64 = AtomicU64::new(1);

/// Dispatch one v12 command object (`{"id": ..., "cmd": "...", ...}`).
pub fn dispatch_v12_command(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    conn: &mut V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let cmd = msg.get("cmd").and_then(Value::as_str).unwrap_or("");
    match cmd {
        "identify" => V12CommandOutcome::ok(build_v12_identify(rt)),
        "client-hello" => handle_client_hello(msg),
        "set-client-info" => {
            if let Some(caps) = msg.get("capabilities").and_then(Value::as_array) {
                conn.attach_frames_v1 = caps.iter().any(|v| v.as_str() == Some("attach-frames-v1"));
            }
            V12CommandOutcome::ok(json!({}))
        }
        "subscribe" => {
            conn.subscribed = true;
            V12CommandOutcome::ok(json!({
                "generation": rt.generation.to_string(),
                "workspace_revision": rt.workspace_revision(),
            }))
        }
        "list-workspaces" | "get-tree" => V12CommandOutcome::ok(build_daemon_tree(rt, meta)),
        "list-personal" => V12CommandOutcome::ok(json!({
            "workspaces": [],
            "groups": [],
            "terminals": [],
            "browser_profiles": [],
            "profiles": [],
        })),
        "list-saved-tab-groups" => V12CommandOutcome::ok(json!({ "saved_tab_groups": [] })),
        "list-profiles" => V12CommandOutcome::ok(json!({ "profiles": [] })),
        "list-bookmarks" => V12CommandOutcome::ok(json!({ "bookmarks": [] })),
        "list-agents" => V12CommandOutcome::ok(json!({ "agents": [] })),
        "list-clients" => V12CommandOutcome::ok(json!({ "clients": [] })),
        "relaunch-kept-tabs" => V12CommandOutcome::ok(json!({ "relaunched": 0 })),
        "list-notifications" => handle_list_notifications(rt),
        "get-frontend-projection" => handle_get_frontend_projection(meta, msg),
        "put-frontend-projection" => handle_put_frontend_projection(meta, msg),
        "ack-tab-notifications"
        | "set-default-colors"
        | "set-client-sizing"
        | "set-size-counts"
        | "set-size-policy"
        | "set-attach-visibility"
        | "release-attached-view-size"
        | "terminal-clipboard-subscribe"
        | "terminal-clipboard-reply"
        | "set-terminal-keep"
        | "set-tab-pinned"
        | "swap-pane"
        | "resize-split"
        | "apps-provider-register"
        | "apps-link-changed"
        | "flush-launch-snapshot"
        | "clear-history" => {
            if cmd == "set-attach-visibility" {
                conn.visible = msg.get("visible").and_then(Value::as_bool).unwrap_or(true);
            }
            V12CommandOutcome::ok(json!({}))
        }
        "set-workspace-metadata" => handle_set_workspace_metadata(rt, meta, msg),
        "move-workspace" => handle_move_workspace(rt, meta, msg),
        "create-workspace" => handle_create_workspace(rt, meta, msg),
        "rename-workspace" => handle_rename_workspace(rt, meta, msg),
        "focus-workspace" => handle_focus_workspace(rt, meta, msg),
        "close-workspace" => handle_close_workspace(rt, meta, msg),
        "new-tab" | "create-terminal" => handle_new_tab(rt, meta, msg, cmd == "create-terminal"),
        "split" | "new-pane" | "new-pane-right" | "new-column" | "new-screen" => {
            handle_split(rt, meta, msg)
        }
        "new-conversation-tab" => handle_new_conversation_tab(rt, meta, msg),
        "bind-conversation-tab-session" => handle_bind_conversation_tab(rt, meta, msg),
        "focus-pane" => handle_focus_pane(rt, msg),
        "focus-tab" | "select-tab" => handle_focus_tab(rt, msg),
        "rename-tab" => handle_rename_tab(rt, msg),
        "close-surface" | "close-tabs" | "close-tab" => handle_close_tabs(rt, meta, msg),
        "close-pane" | "close-screen" => handle_close_pane(rt, msg),
        "reopen-closed-tab" => handle_reopen_tab(rt),
        "close-terminal" => handle_close_terminal(rt, meta, msg),
        "attach-surface" => handle_attach_surface(rt, meta, conn, msg),
        "detach-attached-view" => {
            conn.attached_surface = None;
            conn.attached_terminal = None;
            conn.attached_lease = None;
            V12CommandOutcome::ok(json!({}))
        }
        "send" => handle_send_input(rt, meta, conn, msg),
        "send-key" => handle_send_key(rt, conn, msg),
        "resize-attached-view" | "resize-surface" => handle_resize_surface(rt, conn, msg),
        "read-screen" => handle_read_screen(rt, msg),
        "read-scrollback" => handle_read_scrollback(rt, msg),
        "terminal-last-command" => handle_last_command(rt, msg),
        "shutdown-daemon" => {
            let mut out = V12CommandOutcome::ok(json!({ "accepted": true, "shutting_down": true }));
            out.shutdown_requested = true;
            out
        }
        other => V12CommandOutcome::err(
            "method_not_found",
            format!("unsupported cmuxd v2 command `{other}`"),
        ),
    }
}

/// Dispatch one `cmux.protocol/2` resource operation (`{"protocol":"cmux.protocol/2","operation":"..."}`).
pub fn dispatch_protocol_v2_op(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> Value {
    let id = msg.get("id").cloned().unwrap_or_else(|| json!(""));
    let op = msg.get("operation").and_then(Value::as_str).unwrap_or("");
    let params = msg.get("params").cloned().unwrap_or_else(|| json!({}));

    match op {
        "terminal.input.write" => {
            let raw_tid = params
                .get("terminal_id")
                .or_else(|| params.get("terminal"))
                .and_then(Value::as_str)
                .unwrap_or("");
            let tid = meta
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .resolve_terminal(raw_tid);
            let bytes = extract_input_bytes(&params);
            match (tid, bytes) {
                (Some(t), Some(b)) => match rt.terminals.write(&t, &b) {
                    Ok(()) => json!({ "id": id, "ok": true, "result": {} }),
                    Err(e) => json!({
                        "id": id,
                        "ok": false,
                        "error": { "code": "not_found", "message": e.to_string(), "retryable": false }
                    }),
                },
                _ => json!({
                    "id": id,
                    "ok": false,
                    "error": { "code": "validation.invalid", "message": "missing terminal_id or bytes", "retryable": false }
                }),
            }
        }
        "terminal.history.clear" => json!({ "id": id, "ok": true, "result": {} }),
        "workspace.agent_start.get" => {
            json!({ "id": id, "ok": true, "result": { "cwd": default_user_cwd() } })
        }
        other => json!({
            "id": id,
            "ok": false,
            "error": {
                "code": "validation.invalid",
                "message": format!("unknown variant `{other}`"),
                "details": { "error": format!("unknown variant `{other}`") },
                "retryable": false
            }
        }),
    }
}

fn handle_client_hello(msg: &Value) -> V12CommandOutcome {
    if msg.get("proof").and_then(Value::as_str).is_some() {
        V12CommandOutcome::ok(json!({
            "verified": true,
            "user_origin_allowed": true,
        }))
    } else {
        let conn_n = HELLO_CONN_COUNTER.fetch_add(1, Ordering::Relaxed);
        let has_install_id = msg.get("install_id").and_then(Value::as_str).is_some();
        if has_install_id {
            V12CommandOutcome::ok(json!({
                "connection_id": format!("conn-{conn_n}"),
                "nonce": "0123456789abcdef0123456789abcdef",
                "user_origin_allowed": true,
            }))
        } else {
            V12CommandOutcome::ok(json!({
                "connection_id": format!("conn-{conn_n}"),
                "user_origin_allowed": true,
            }))
        }
    }
}

fn workspace_mutation_json(
    rt: &DaemonRuntime,
    meta: &Arc<Mutex<V12Meta>>,
    ws_id: &str,
    changed: bool,
) -> Value {
    let key = {
        let m = meta.lock().unwrap_or_else(|e| e.into_inner());
        workspace_uuid(ws_id, &m)
    };
    json!({
        "workspace": numeric_handle(ws_id),
        "key": key,
        "workspace_revision": rt.workspace_revision(),
        "changed": changed,
        "replayed": false,
        "registry_id": rt.registry_id,
        "generation": rt.generation.to_string(),
    })
}

fn handle_create_workspace(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let title = msg
        .get("name")
        .or_else(|| msg.get("title"))
        .and_then(Value::as_str)
        .unwrap_or("Workspace")
        .to_string();
    let cwd = msg
        .get("cwd")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned)
        .unwrap_or_else(default_user_cwd);

    let evs = match rt.apply_command(KernelCommand::CreateWorkspace { title, cwd }) {
        Ok(e) => e,
        Err(e) => return V12CommandOutcome::err(&e.code, e.message),
    };
    let Some(KernelEvent::WorkspaceCreated { workspace_id, .. }) = evs.first().map(|r| &r.event)
    else {
        return V12CommandOutcome::err("internal", "workspace creation produced no event");
    };

    if let Some(key) = msg.get("key").and_then(Value::as_str) {
        meta.lock()
            .unwrap_or_else(|e| e.into_inner())
            .workspace_keys
            .insert(workspace_id.as_str().to_string(), key.to_string());
    }

    V12CommandOutcome::ok_mutating(workspace_mutation_json(
        rt,
        meta,
        workspace_id.as_str(),
        true,
    ))
}

fn handle_new_tab(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
    is_create_terminal: bool,
) -> V12CommandOutcome {
    let pane_id = match resolve_or_create_target_pane(rt, meta, msg) {
        Ok(p) => p,
        Err(e) => return V12CommandOutcome::err("not_found", e),
    };
    let (surf_h, tid_wire) = match spawn_terminal_tab_in_pane(rt, meta, &pane_id, msg, None) {
        Ok(v) => v,
        Err(e) => return V12CommandOutcome::err("internal", e),
    };
    if is_create_terminal {
        let (ws_h, scr_h, key) = pane_ancestors(rt, meta, &pane_id);
        V12CommandOutcome::ok_mutating(json!({
            "surface": surf_h,
            "terminal_id": tid_wire,
            "terminal_incarnation": "1",
            "pane": numeric_handle(pane_id.as_str()),
            "screen": scr_h,
            "workspace": ws_h,
            "key": key,
            "lifecycle": "running",
            "terminal_revision": rt.workspace_revision(),
            "replayed": false,
        }))
    } else {
        V12CommandOutcome::ok_mutating(json!({
            "surface": surf_h,
            "terminal_id": tid_wire,
            "terminal_incarnation": "1",
        }))
    }
}

fn handle_split(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let source_pane = match resolve_or_create_target_pane(rt, meta, msg) {
        Ok(p) => p,
        Err(e) => return V12CommandOutcome::err("not_found", e),
    };
    let dir = match msg
        .get("dir")
        .or_else(|| msg.get("direction"))
        .and_then(Value::as_str)
    {
        Some("down") | Some("horizontal") => SplitDirection::Horizontal,
        _ => SplitDirection::Vertical,
    };
    let evs = match rt.apply_command(KernelCommand::SplitPane {
        pane_id: source_pane,
        direction: dir,
        ratio_bps: 5_000,
    }) {
        Ok(e) => e,
        Err(e) => return V12CommandOutcome::err(&e.code, e.message),
    };
    let Some(KernelEvent::PaneSplit { new_pane_id, .. }) = evs.first().map(|r| &r.event) else {
        return V12CommandOutcome::err("internal", "split emitted no PaneSplit event");
    };
    let (surf_h, tid_wire) = match spawn_terminal_tab_in_pane(rt, meta, new_pane_id, msg, None) {
        Ok(v) => v,
        Err(e) => return V12CommandOutcome::err("internal", e),
    };
    V12CommandOutcome::ok_mutating(json!({
        "surface": surf_h,
        "pane": numeric_handle(new_pane_id.as_str()),
        "terminal_id": tid_wire,
        "terminal_incarnation": "1",
    }))
}

fn handle_new_conversation_tab(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let mut pane_id = match resolve_or_create_target_pane(rt, meta, msg) {
        Ok(p) => p,
        Err(e) => return V12CommandOutcome::err("not_found", e),
    };
    if let Some(split_obj) = msg.get("split").and_then(Value::as_object) {
        let dir = match split_obj.get("direction").and_then(Value::as_str) {
            Some("down") | Some("horizontal") => SplitDirection::Horizontal,
            _ => SplitDirection::Vertical,
        };
        if let Ok(evs) = rt.apply_command(KernelCommand::SplitPane {
            pane_id: pane_id.clone(),
            direction: dir,
            ratio_bps: 5_000,
        }) && let Some(KernelEvent::PaneSplit { new_pane_id, .. }) =
            evs.first().map(|r| &r.event)
        {
            pane_id = new_pane_id.clone();
        }
    }
    let title = msg
        .get("title")
        .or_else(|| msg.get("name"))
        .and_then(Value::as_str)
        .unwrap_or("Chat")
        .to_string();
    let agent_sid = msg
        .pointer("/agent_session/session")
        .and_then(Value::as_str)
        .map(cmuxd_proto::AgentSessionId::new);
    let kind = if msg.get("page").is_some() {
        TabKind::Page
    } else {
        TabKind::Agent
    };
    let evs = match rt.apply_command(KernelCommand::CreateTab {
        pane_id,
        kind,
        title,
        terminal_id: None,
        agent_session_id: agent_sid,
    }) {
        Ok(e) => e,
        Err(e) => return V12CommandOutcome::err(&e.code, e.message),
    };
    let Some(KernelEvent::TabCreated { tab_id, .. }) = evs.first().map(|r| &r.event) else {
        return V12CommandOutcome::err("internal", "tab creation emitted no event");
    };
    let surf_h = numeric_handle(tab_id.as_str());
    let mut conv_ref = serde_json::Map::new();
    for field in ["agent_session", "page", "route", "conversation", "owner"] {
        if let Some(v) = msg.get(field) {
            conv_ref.insert(field.into(), v.clone());
        }
    }
    if !conv_ref.is_empty() {
        meta.lock()
            .unwrap_or_else(|e| e.into_inner())
            .conversation_refs
            .insert(surf_h, Value::Object(conv_ref));
    }
    V12CommandOutcome::ok_mutating(json!({
        "surface": surf_h,
        "tab_resource_id": format!("tab_{surf_h}"),
        "replayed": false,
    }))
}

fn handle_bind_conversation_tab(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(surf_h) = msg.get("surface").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing surface");
    };
    let session = msg
        .get("session")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let harness = msg
        .get("harness")
        .and_then(Value::as_str)
        .unwrap_or("claude")
        .to_string();
    {
        let mut m = meta.lock().unwrap_or_else(|e| e.into_inner());
        let entry = m.conversation_refs.entry(surf_h).or_insert_with(|| {
            json!({
                "agent_session": {
                    "host": format!("install:{}", rt.registry_id),
                    "host_name": "local",
                    "session": session,
                    "harness": harness,
                }
            })
        });
        if let Some(obj) = entry
            .get_mut("agent_session")
            .and_then(Value::as_object_mut)
        {
            obj.insert("session".into(), json!(session));
            obj.insert("harness".into(), json!(harness));
        }
    }
    V12CommandOutcome::ok_mutating(
        json!({ "surface": surf_h, "session": session, "replayed": false }),
    )
}

fn handle_set_workspace_metadata(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(ws_id) = find_workspace_by_param(rt, meta, msg) else {
        return V12CommandOutcome::err("not_found", "workspace not found");
    };
    let key = {
        let m = meta.lock().unwrap_or_else(|e| e.into_inner());
        workspace_uuid(ws_id.as_str(), &m)
    };
    V12CommandOutcome::ok_mutating(json!({
        "workspace": numeric_handle(ws_id.as_str()),
        "key": key,
        "workspace_revision": rt.workspace_revision(),
        "changed": true,
        "replayed": false,
    }))
}

fn handle_move_workspace(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(ws_id) = find_workspace_by_param(rt, meta, msg) else {
        return V12CommandOutcome::err("not_found", "workspace not found");
    };
    V12CommandOutcome::ok_mutating(workspace_mutation_json(rt, meta, ws_id.as_str(), false))
}

fn handle_rename_workspace(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let title = msg
        .get("name")
        .or_else(|| msg.get("title"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let Some(ws_id) = find_workspace_by_param(rt, meta, msg) else {
        return V12CommandOutcome::err("not_found", "workspace not found");
    };
    match rt.apply_command(KernelCommand::RenameWorkspace {
        workspace_id: ws_id.clone(),
        title,
    }) {
        Ok(_) => {
            V12CommandOutcome::ok_mutating(workspace_mutation_json(rt, meta, ws_id.as_str(), true))
        }
        Err(e) => V12CommandOutcome::err(&e.code, e.message),
    }
}

fn handle_focus_workspace(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(ws_id) = find_workspace_by_param(rt, meta, msg) else {
        return V12CommandOutcome::err("not_found", "workspace not found");
    };
    match rt.apply_command(KernelCommand::FocusWorkspace {
        workspace_id: ws_id,
    }) {
        Ok(_) => V12CommandOutcome::ok_mutating(json!({})),
        Err(e) => V12CommandOutcome::err(&e.code, e.message),
    }
}

fn handle_close_workspace(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(ws_id) = find_workspace_by_param(rt, meta, msg) else {
        return V12CommandOutcome::err("not_found", "workspace not found");
    };
    let end_terms: Vec<TerminalId> = {
        let store = rt.lock_kernel();
        store
            .state
            .tabs
            .values()
            .filter(|t| t.workspace_id == ws_id)
            .filter_map(|t| t.terminal_id.clone())
            .collect()
    };
    match rt.apply_command(KernelCommand::CloseWorkspace {
        workspace_id: ws_id.clone(),
    }) {
        Ok(_) => {
            for tid in end_terms {
                let _ = rt.terminals.close(&tid);
            }
            V12CommandOutcome::ok_mutating(workspace_mutation_json(rt, meta, ws_id.as_str(), true))
        }
        Err(e) => V12CommandOutcome::err(&e.code, e.message),
    }
}

fn handle_focus_pane(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
    let Some(pane_h) = msg.get("pane").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing pane");
    };
    let Some(pane_id) = find_pane_by_handle(rt, pane_h) else {
        return V12CommandOutcome::err("not_found", "pane not found");
    };
    match rt.apply_command(KernelCommand::FocusPane { pane_id }) {
        Ok(_) => V12CommandOutcome::ok_mutating(json!({})),
        Err(e) => V12CommandOutcome::err(&e.code, e.message),
    }
}

fn handle_close_pane(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
    let Some(pane_h) = msg.get("pane").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing pane");
    };
    let Some(pane_id) = find_pane_by_handle(rt, pane_h) else {
        return V12CommandOutcome::err("not_found", "pane not found");
    };
    match rt.apply_command(KernelCommand::ClosePane { pane_id }) {
        Ok(_) => V12CommandOutcome::ok_mutating(json!({})),
        Err(e) => V12CommandOutcome::err(&e.code, e.message),
    }
}
