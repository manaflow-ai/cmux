//! Command dispatcher and workspace/pane/conversation handlers for v12 & `cmux.protocol/2`.

use crate::compat_v12::dock_cmds::{
    handle_bind_conversation_tab, handle_column_update, handle_ensure_home, handle_move_tab,
    handle_move_tab_to_column, handle_screen_get, handle_set_column_dock,
};
use crate::compat_v12::helpers::{
    V12CommandOutcome, V12ConnState, default_user_cwd, extract_input_bytes, pane_ancestors,
    resolve_new_terminal_cwd, resolve_or_create_target_pane, spawn_terminal_tab_in_pane, v2_err,
};
use crate::compat_v12::ordered_tx::{
    Mutating, OrderedLock, ReadOnly, TreeCommitToken, current_tree_rev,
};
use crate::compat_v12::projections::{
    handle_flush_launch_snapshot, handle_get_frontend_projection, handle_put_frontend_projection,
};
use crate::compat_v12::sizing_cmds::{
    handle_clear_history, handle_copy_surface, handle_detach_attached_view, handle_get_cell_pixels,
    handle_get_size_state, handle_note_size_activity, handle_reattach_view,
    handle_release_attached_view_size, handle_release_surface_size, handle_resize_attached_view,
    handle_resize_split, handle_resize_surface, handle_scroll_surface,
    handle_set_attach_visibility, handle_set_cell_pixels, handle_set_client_sizing,
    handle_set_default_colors, handle_set_size_counts, handle_set_size_policy,
    handle_snapshot_request, handle_vt_state_cmd,
};
use crate::compat_v12::surface_cmds::{
    handle_attach_surface, handle_focus_tab, handle_last_command, handle_list_notifications,
    handle_process_info, handle_read_screen, handle_read_scrollback, handle_rename_tab,
    handle_send_input, handle_send_key,
};
use crate::compat_v12::tree::{
    V12Meta, build_daemon_tree, build_v12_identify_with_rev, numeric_handle,
};
use crate::compat_v12::workspace_cmds::{
    handle_close_pane, handle_close_tabs, handle_close_terminal, handle_close_workspace,
    handle_focus_pane, handle_focus_workspace, handle_move_tab_to_workspace, handle_move_workspace,
    handle_rename_workspace, handle_reopen_tab, workspace_mutation_json,
};
use crate::runtime::DaemonRuntime;
use cmuxd_conversations::{ConversationCommandContext, ConversationManager};
use cmuxd_kernel::{KernelCommand, resolve_project_actions};
use cmuxd_proto::{KernelEvent, TabKind, parse_split_spec};
use cmuxd_term::{SpawnCwdKind, TerminalDeviceKind};
use serde_json::{Value, json};
use std::path::Path;
use std::sync::{Arc, Mutex};

/// Dispatch one v12 command object (`{"id": ..., "cmd": "...", ...}`).
pub fn dispatch_v12_command(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    conn: &mut V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let cmd = msg.get("cmd").and_then(Value::as_str).unwrap_or("");
    match cmd {
        "identify" => {
            V12CommandOutcome::ok(build_v12_identify_with_rev(rt, current_tree_rev(rt, meta)))
        }
        "ping" => V12CommandOutcome::ok(json!({ "pong": true })),
        "client-hello" => {
            V12CommandOutcome::ok(rt.frontend_auth.handle_hello(&mut conn.hello, msg))
        }
        "set-client-info" => handle_set_client_info(rt, conn, msg),
        "subscribe" => {
            let rev = current_tree_rev(rt, meta);
            conn.tree_sub.subscribe(rev);
            V12CommandOutcome::ok(json!({
                "generation": rt.generation.to_string(),
                "workspace_revision": rev,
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
        "list-clients" => V12CommandOutcome::ok(json!({
            "clients": rt.clients.list_json(conn.registered_client_id),
        })),
        "relaunch-kept-tabs" => V12CommandOutcome::ok(json!({ "relaunched": 0 })),
        "list-notifications" => handle_list_notifications(rt),
        "get-frontend-projection" => handle_get_frontend_projection(meta, msg),
        "put-frontend-projection" => handle_put_frontend_projection(rt, meta, msg),
        "flush-launch-snapshot" => handle_flush_launch_snapshot(rt, meta),
        "set-default-colors" => handle_set_default_colors(rt, msg),
        "set-client-sizing" => handle_set_client_sizing(rt, conn, msg),
        "set-size-counts" => handle_set_size_counts(rt, conn, msg),
        "set-size-policy" => handle_set_size_policy(rt, conn, msg),
        "get-size-state" => handle_get_size_state(rt, conn, msg),
        "note-size-activity" => handle_note_size_activity(rt, conn, msg),
        "reattach-view" => handle_reattach_view(rt, conn, msg),
        "set-attach-visibility" => handle_set_attach_visibility(conn, msg),
        "snapshot-request" => handle_snapshot_request(conn, msg),
        "release-attached-view-size" => handle_release_attached_view_size(rt, conn, msg),
        "release-surface-size" => handle_release_surface_size(rt, conn, msg),
        "set-cell-pixels" => handle_set_cell_pixels(rt, msg),
        "get-cell-pixels" => handle_get_cell_pixels(rt),
        "clear-history" => handle_clear_history(rt, conn, msg),
        "scroll-surface" => handle_scroll_surface(rt, conn, msg),
        "copy" => handle_copy_surface(rt, conn, msg),
        "vt-state" => handle_vt_state_cmd(rt, conn, msg),
        "resize-split" | "set-split-ratio" | "set-ratio" => handle_resize_split(rt, meta, msg),
        "move-workspace" => handle_move_workspace(rt, meta, msg),
        "move-tab" => handle_move_tab(rt, meta, msg),
        "move-tab-to-column" => handle_move_tab_to_column(rt, meta, msg),
        "set-column-dock" => handle_set_column_dock(rt, meta, msg),
        "move-tab-to-workspace" => handle_move_tab_to_workspace(rt, meta, msg),
        "create-workspace" | "new-workspace" => handle_create_workspace(rt, meta, msg),
        "rename-workspace" => handle_rename_workspace(rt, meta, msg),
        "focus-workspace" | "select-workspace" => handle_focus_workspace(rt, meta, msg),
        "close-workspace" => handle_close_workspace(rt, meta, msg),
        "new-tab" | "create-terminal" => handle_new_tab(rt, meta, msg, cmd == "create-terminal"),
        "split" | "new-pane" | "new-pane-right" | "new-column" | "new-screen" => {
            handle_split(rt, meta, msg)
        }
        "new-conversation-tab" => handle_new_conversation_tab(rt, meta, msg),
        "bind-conversation-tab-session" => handle_bind_conversation_tab(rt, meta, msg),
        "focus-pane" => handle_focus_pane(rt, meta, msg),
        "focus-tab" | "select-tab" => handle_focus_tab(rt, meta, msg),
        "rename-tab" | "rename-surface" => handle_rename_tab(rt, meta, msg),
        "close-surface" | "close-tabs" | "close-tab" => handle_close_tabs(rt, meta, msg),
        "close-pane" | "close-screen" => handle_close_pane(rt, meta, msg),
        "reopen-closed-tab" => handle_reopen_tab(rt, meta),
        "close-terminal" => handle_close_terminal(rt, meta, msg),
        "attach-surface" => handle_attach_surface(rt, meta, conn, msg),
        "detach-attached-view" => handle_detach_attached_view(rt, conn, msg),
        "send" => handle_send_input(rt, meta, conn, msg),
        "send-key" => handle_send_key(rt, conn, msg),
        "resize-attached-view" => handle_resize_attached_view(rt, conn, msg),
        "resize-surface" => handle_resize_surface(rt, conn, msg),
        "read-screen" => handle_read_screen(rt, msg),
        "read-scrollback" => handle_read_scrollback(rt, msg),
        "process-info" => handle_process_info(rt, msg),
        "terminal-last-command" => handle_last_command(rt, msg),
        "shutdown-daemon" => {
            let mut out = V12CommandOutcome::ok(json!({ "accepted": true, "shutting_down": true }));
            out.shutdown_requested = true;
            out
        }
        other if ConversationManager::handles_v12_cmd(other) => {
            let ctx = ConversationCommandContext {
                client_id: conn.client_id,
                principal: &conn.principal,
                is_unix: true,
            };
            let res = rt.conversations.dispatch_v12(&ctx, other, msg);
            if let Some(bound) = res.bound_principal {
                conn.principal = bound;
            }
            V12CommandOutcome::raw(res.reply)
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
    conn: &V12ConnState,
    msg: &Value,
) -> (Value, Option<TreeCommitToken>) {
    let id = msg.get("id").cloned().unwrap_or_else(|| json!(""));
    let op = msg
        .get("operation")
        .or_else(|| msg.get("op"))
        .and_then(Value::as_str)
        .unwrap_or("");
    let params = msg.get("params").cloned().unwrap_or_else(|| json!({}));

    if ConversationManager::handles_v2_op(op) {
        let ctx = ConversationCommandContext {
            client_id: conn.client_id,
            principal: &conn.principal,
            is_unix: true,
        };
        return (rt.conversations.dispatch_v2(&ctx, id, op, &params), None);
    }

    match op {
        "client.list" => (
            json!({
                "id": id,
                "ok": true,
                "result": rt.clients.list_json(conn.registered_client_id),
            }),
            None,
        ),
        "client.metadata.update" => (
            json!({
                "id": id,
                "ok": true,
                "result": rt.clients.metadata_update(conn.registered_client_id, &params),
            }),
            None,
        ),
        "workspace.ensure_home" => handle_ensure_home(rt, meta, id),
        "screen.get" => (handle_screen_get(rt, meta, id, &params), None),
        "column.update" => handle_column_update(rt, meta, id, &params),
        "project.actions.list" => {
            let folder = params
                .get("path")
                .or_else(|| params.get("folder"))
                .or_else(|| params.get("cwd"))
                .and_then(Value::as_str)
                .unwrap_or("");
            let result = if folder.is_empty() {
                json!({ "project_root": Value::Null, "actions": [], "problems": [] })
            } else {
                resolve_project_actions(Path::new(folder))
            };
            (json!({ "id": id, "ok": true, "result": result }), None)
        }
        "terminal.input.write" => {
            let raw_tid = params
                .get("terminal_id")
                .or_else(|| params.get("terminal"))
                .and_then(Value::as_str)
                .unwrap_or("");
            let tid = V12Meta::lock(meta).resolve_terminal(raw_tid);
            let bytes = extract_input_bytes(&params);
            let resp = match (tid, bytes) {
                (Some(t), Some(b)) => match rt.terminals.write(&t, &b) {
                    Ok(()) => json!({ "id": id, "ok": true, "result": {} }),
                    Err(e) => v2_err(id, "not_found", &e.to_string()),
                },
                _ => v2_err(id, "validation.invalid", "missing terminal_id or bytes"),
            };
            (resp, None)
        }
        "terminal.history.clear" => {
            let raw_tid = params
                .get("terminal_id")
                .or_else(|| params.get("terminal"))
                .and_then(Value::as_str)
                .unwrap_or("");
            let tid = V12Meta::lock(meta).resolve_terminal(raw_tid);
            let resp = match tid {
                Some(t) => match rt.terminals.clear_history(&t, None) {
                    Ok(()) => json!({ "id": id, "ok": true, "result": {} }),
                    Err(e) => v2_err(id, "not_found", &e),
                },
                None => v2_err(id, "validation.invalid", "missing terminal_id"),
            };
            (resp, None)
        }
        "workspace.agent_start.get" => (
            json!({ "id": id, "ok": true, "result": { "cwd": default_user_cwd() } }),
            None,
        ),
        other => (
            json!({
                "id": id,
                "ok": false,
                "error": {
                    "code": "validation.invalid",
                    "message": format!("unknown variant `{other}`"),
                    "details": { "error": format!("unknown variant `{other}`") },
                    "retryable": false
                }
            }),
            None,
        ),
    }
}

fn handle_set_client_info(
    rt: &Arc<DaemonRuntime>,
    conn: &mut V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    if let Some(caps) = msg.get("capabilities").and_then(Value::as_array) {
        let has = |name: &str| caps.iter().any(|v| v.as_str() == Some(name));
        conn.attach_frames_v1 = has("attach-frames-v1");
        conn.shared_sizing = has("shared-sizing-v1");
        conn.open_device_kinds = has("open-device-kinds-v1");
        conn.color_overrides = has("terminal-color-overrides-v1");
        conn.pending_sequence = has("terminal-pending-sequence-v1");
        conn.conversation_draft_events = has("conversation-draft-events-v1");
    }
    let name = msg
        .get("name")
        .and_then(Value::as_str)
        .map(ToString::to_string);
    let kind = msg.get("kind").map(|v| v.as_str().map(ToString::to_string));
    rt.clients.set_info(conn.registered_client_id, name, kind);
    if let Some(kind) = msg.get("device_kind").and_then(Value::as_str) {
        conn.device_kind = TerminalDeviceKind::parse(kind);
    }
    if let Some(dn) = msg.get("device_name").and_then(Value::as_str) {
        conn.device_name = Some(dn.to_string());
    }
    if let Some(did) = msg.get("device_id").and_then(Value::as_str) {
        conn.device_id = Some(did.to_string());
    }
    if let Some(uid) = msg.get("user_id").and_then(Value::as_str) {
        conn.user_id = Some(uid.to_string());
    }
    if let Some(pn) = msg
        .get("person_name")
        .or_else(|| msg.get("display_name"))
        .and_then(Value::as_str)
    {
        conn.display_name = Some(pn.to_string());
    }
    V12CommandOutcome::ok(json!({}))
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
    let cwd = resolve_new_terminal_cwd(rt, meta, None, msg, None, SpawnCwdKind::Window);

    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    let evs = match tx.apply_kernel(KernelCommand::CreateWorkspace { title, cwd }) {
        Ok(e) => e,
        Err(e) => return V12CommandOutcome::err(&e.code, e.message),
    };
    let Some(KernelEvent::WorkspaceCreated { workspace_id, .. }) = evs.first().map(|r| &r.event)
    else {
        return V12CommandOutcome::err("internal", "workspace creation produced no event");
    };
    let ws_str = workspace_id.as_str().to_string();
    let persist = if let Some(key) = msg.get("key").and_then(Value::as_str) {
        tx.meta_mut()
            .workspace_keys
            .insert(ws_str.clone(), key.to_string());
        true
    } else {
        false
    };
    let token = tx.commit(rt, persist);
    V12CommandOutcome::ok_committed(workspace_mutation_json(rt, meta, &ws_str, true), token)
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
    let kind = if is_create_terminal
        && msg
            .get("create_workspace")
            .and_then(Value::as_bool)
            .unwrap_or(false)
    {
        SpawnCwdKind::Window
    } else {
        SpawnCwdKind::Tab
    };
    let (surf_h, tid_wire, token) =
        match spawn_terminal_tab_in_pane(rt, meta, &pane_id, msg, None, kind) {
            Ok(v) => v,
            Err(e) => return V12CommandOutcome::err("internal", e),
        };
    if is_create_terminal {
        let (ws_h, scr_h, key) = pane_ancestors(rt, meta, &pane_id);
        V12CommandOutcome::ok_committed(
            json!({
                "surface": surf_h,
                "terminal_id": tid_wire,
                "terminal_incarnation": "1",
                "pane": numeric_handle(pane_id.as_str()),
                "screen": scr_h,
                "workspace": ws_h,
                "key": key,
                "lifecycle": "running",
                "terminal_revision": token.rev(),
                "replayed": false,
            }),
            token,
        )
    } else {
        V12CommandOutcome::ok_committed(
            json!({
                "surface": surf_h,
                "terminal_id": tid_wire,
                "terminal_incarnation": "1",
            }),
            token,
        )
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
    let (direction, placement) = parse_split_spec(
        msg.get("dir")
            .or_else(|| msg.get("direction"))
            .and_then(Value::as_str),
    );
    let source_cwd =
        resolve_new_terminal_cwd(rt, meta, Some(&source_pane), msg, None, SpawnCwdKind::Split);
    let evs = match rt.apply_command(KernelCommand::SplitPane {
        pane_id: source_pane,
        direction,
        placement,
        ratio_bps: 5_000,
    }) {
        Ok(e) => e,
        Err(e) => return V12CommandOutcome::err(&e.code, e.message),
    };
    let Some(KernelEvent::PaneSplit { new_pane_id, .. }) = evs.first().map(|r| &r.event) else {
        return V12CommandOutcome::err("internal", "split emitted no PaneSplit event");
    };
    let (surf_h, tid_wire, token) = match spawn_terminal_tab_in_pane(
        rt,
        meta,
        new_pane_id,
        msg,
        Some(&source_cwd),
        SpawnCwdKind::Split,
    ) {
        Ok(v) => v,
        Err(e) => return V12CommandOutcome::err("internal", e),
    };
    V12CommandOutcome::ok_committed(
        json!({
            "surface": surf_h,
            "pane": numeric_handle(new_pane_id.as_str()),
            "terminal_id": tid_wire,
            "terminal_incarnation": "1",
        }),
        token,
    )
}

fn handle_new_conversation_tab(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let mut_key = match (
        msg.get("origin").and_then(Value::as_str),
        msg.get("mutation_id").and_then(Value::as_str),
    ) {
        (Some(o), Some(m)) if !o.is_empty() && !m.is_empty() => Some(format!("{o}\0{m}")),
        _ => None,
    };
    if let Some(ref key) = mut_key {
        let lock = OrderedLock::<ReadOnly>::read(rt, meta);
        if let Some(&surf_h) = lock.meta().conversation_tab_keys.get(key)
            && lock.state().find_tab_by_handle(surf_h).is_some()
        {
            return V12CommandOutcome::ok(json!({
                "surface": surf_h,
                "tab_resource_id": format!("tab_{surf_h}"),
                "replayed": true,
            }));
        }
    }
    let mut pane_id = match resolve_or_create_target_pane(rt, meta, msg) {
        Ok(p) => p,
        Err(e) => return V12CommandOutcome::err("not_found", e),
    };
    let split_spec = msg.get("split").and_then(Value::as_object).map(|s| {
        parse_split_spec(
            s.get("direction")
                .or_else(|| s.get("dir"))
                .and_then(Value::as_str),
        )
    });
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
    let mut conv_ref = serde_json::Map::new();
    for field in ["agent_session", "page", "route", "conversation", "owner"] {
        if let Some(v) = msg.get(field) {
            conv_ref.insert(field.into(), v.clone());
        }
    }

    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    if let Some((direction, placement)) = split_spec
        && let Ok(evs) = tx.apply_kernel(KernelCommand::SplitPane {
            pane_id: pane_id.clone(),
            direction,
            placement,
            ratio_bps: 5_000,
        })
        && let Some(KernelEvent::PaneSplit { new_pane_id, .. }) = evs.first().map(|r| &r.event)
    {
        pane_id = new_pane_id.clone();
    }
    let evs = match tx.apply_kernel(KernelCommand::CreateTab {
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
    let persist = !conv_ref.is_empty() || mut_key.is_some();
    if !conv_ref.is_empty() {
        tx.meta_mut()
            .conversation_refs
            .insert(surf_h, Value::Object(conv_ref));
    }
    if let Some(key) = mut_key {
        tx.meta_mut().conversation_tab_keys.insert(key, surf_h);
    }
    let token = tx.commit(rt, persist);
    V12CommandOutcome::ok_committed(
        json!({
            "surface": surf_h,
            "tab_resource_id": format!("tab_{surf_h}"),
            "replayed": false,
        }),
        token,
    )
}
