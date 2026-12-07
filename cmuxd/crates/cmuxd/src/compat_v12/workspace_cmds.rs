//! Workspace and pane command handlers extracted from `commands.rs` to stay under LOC budgets.

use crate::compat_v12::helpers::{V12CommandOutcome, find_pane_by_handle, find_workspace_by_param};
use crate::compat_v12::tree::{V12Meta, numeric_handle, workspace_uuid};
use crate::runtime::DaemonRuntime;
use cmuxd_kernel::KernelCommand;
use cmuxd_proto::TerminalId;
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};

pub(crate) fn workspace_mutation_json(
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

pub(crate) fn handle_focus_workspace(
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

pub(crate) fn handle_close_workspace(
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

pub(crate) fn handle_focus_pane(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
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

pub(crate) fn handle_close_pane(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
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
