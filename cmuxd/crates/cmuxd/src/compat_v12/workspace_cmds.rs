//! Workspace and pane command handlers extracted from `commands.rs` to stay under LOC budgets.

use crate::compat_v12::helpers::{
    V12CommandOutcome, default_user_cwd, find_pane_by_handle, find_tab_by_handle,
    find_workspace_by_param,
};
use crate::compat_v12::tree::{V12Meta, numeric_handle, workspace_uuid};
use crate::runtime::DaemonRuntime;
use cmuxd_kernel::KernelCommand;
use cmuxd_proto::{KernelEvent, TerminalId};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};

pub(crate) fn workspace_mutation_json(
    rt: &DaemonRuntime,
    meta: &Arc<Mutex<V12Meta>>,
    ws_id: &str,
    changed: bool,
) -> Value {
    let key = workspace_uuid(ws_id, &meta.lock().unwrap_or_else(|e| e.into_inner()));
    json!({
        "workspace": numeric_handle(ws_id), "key": key,
        "workspace_revision": rt.workspace_revision(), "changed": changed,
        "replayed": false, "registry_id": rt.registry_id, "generation": rt.generation.to_string(),
    })
}

fn ok_or_err<T>(
    res: Result<T, cmuxd_proto::ErrorEnvelope>,
    ok: impl FnOnce(T) -> Value,
) -> V12CommandOutcome {
    match res {
        Ok(v) => V12CommandOutcome::ok_mutating(ok(v)),
        Err(e) => V12CommandOutcome::err(&e.code, e.message),
    }
}

pub(crate) fn handle_move_workspace(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(ws_id) = find_workspace_by_param(rt, meta, msg) else {
        return V12CommandOutcome::err("not_found", "workspace not found");
    };
    V12CommandOutcome::ok_mutating(workspace_mutation_json(rt, meta, ws_id.as_str(), false))
}

pub(crate) fn handle_rename_workspace(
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
    ok_or_err(
        rt.apply_command(KernelCommand::RenameWorkspace {
            workspace_id: ws_id.clone(),
            title,
        }),
        |_| workspace_mutation_json(rt, meta, ws_id.as_str(), true),
    )
}

pub(crate) fn handle_focus_workspace(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(ws_id) = find_workspace_by_param(rt, meta, msg) else {
        return V12CommandOutcome::err("not_found", "workspace not found");
    };
    ok_or_err(
        rt.apply_command(KernelCommand::FocusWorkspace {
            workspace_id: ws_id,
        }),
        |_| json!({}),
    )
}

pub(crate) fn handle_close_workspace(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(ws_id) = find_workspace_by_param(rt, meta, msg) else {
        return V12CommandOutcome::err("not_found", "workspace not found");
    };
    let end_terms: Vec<TerminalId> = rt
        .lock_kernel()
        .state
        .tabs
        .values()
        .filter(|t| t.workspace_id == ws_id)
        .filter_map(|t| t.terminal_id.clone())
        .collect();
    ok_or_err(
        rt.apply_command(KernelCommand::CloseWorkspace {
            workspace_id: ws_id.clone(),
        }),
        |_| {
            for tid in end_terms {
                let _ = rt.terminals.close(&tid);
            }
            workspace_mutation_json(rt, meta, ws_id.as_str(), true)
        },
    )
}

pub(crate) fn handle_focus_pane(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
    let Some(pane_h) = msg.get("pane").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing pane");
    };
    let Some(pane_id) = find_pane_by_handle(rt, pane_h) else {
        return V12CommandOutcome::err("not_found", "pane not found");
    };
    ok_or_err(
        rt.apply_command(KernelCommand::FocusPane { pane_id }),
        |_| json!({}),
    )
}

pub(crate) fn handle_close_pane(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
    let Some(pane_h) = msg.get("pane").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing pane");
    };
    let Some(pane_id) = find_pane_by_handle(rt, pane_h) else {
        return V12CommandOutcome::err("not_found", "pane not found");
    };
    ok_or_err(
        rt.apply_command(KernelCommand::ClosePane { pane_id }),
        |_| json!({}),
    )
}

pub(crate) fn handle_move_tab_to_workspace(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(surf_h) = msg.get("surface").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing surface");
    };
    let Some(tab_id) = find_tab_by_handle(rt, surf_h) else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    let has_target = msg.get("workspace").and_then(Value::as_u64).is_some()
        || msg.get("key").and_then(Value::as_str).is_some();
    let target_ws = if has_target {
        match find_workspace_by_param(rt, meta, msg) {
            Some(ws) => ws,
            None => return V12CommandOutcome::err("not_found", "workspace not found"),
        }
    } else {
        let title = msg
            .get("name")
            .and_then(Value::as_str)
            .unwrap_or("Workspace")
            .to_string();
        match rt.apply_command(KernelCommand::CreateWorkspace {
            title,
            cwd: default_user_cwd(),
        }) {
            Ok(evs) => match evs.first().map(|r| &r.event) {
                Some(KernelEvent::WorkspaceCreated { workspace_id, .. }) => workspace_id.clone(),
                _ => return V12CommandOutcome::err("internal", "workspace create failed"),
            },
            Err(e) => return V12CommandOutcome::err(&e.code, e.message),
        }
    };
    let (screen_id, pane_id, idx) = {
        let store = rt.lock_kernel();
        let Some(ws) = store.state.workspaces.get(&target_ws) else {
            return V12CommandOutcome::err("not_found", "workspace not found");
        };
        let Some(scr) = store.state.screens.get(&ws.active_screen) else {
            return V12CommandOutcome::err("not_found", "screen not found");
        };
        let idx = store
            .state
            .panes
            .get(&scr.active_pane)
            .map_or(0, |p| p.tab_order.len());
        (scr.id.clone(), scr.active_pane.clone(), idx)
    };
    if let Err(e) = rt.apply_command(KernelCommand::MoveTab {
        tab_id,
        target_pane_id: pane_id.clone(),
    }) {
        return V12CommandOutcome::err(&e.code, e.message);
    }
    let key = workspace_uuid(
        target_ws.as_str(),
        &meta.lock().unwrap_or_else(|e| e.into_inner()),
    );
    V12CommandOutcome::ok_mutating(json!({
        "surface": surf_h, "pane": numeric_handle(pane_id.as_str()),
        "screen": numeric_handle(screen_id.as_str()), "workspace": numeric_handle(target_ws.as_str()),
        "key": key, "index": idx, "moved": true, "undoable": false,
    }))
}
