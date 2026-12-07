//! Workspace and pane command handlers extracted from `commands.rs` to stay under LOC budgets.

use crate::compat_v12::dock_cmds::is_pinned_dock_first_tab;
use crate::compat_v12::helpers::{
    V12CommandOutcome, default_user_cwd, find_pane_by_handle, find_tab_by_handle,
    find_terminal_for_surface, find_workspace_by_param,
};
use crate::compat_v12::tree::{V12Meta, numeric_handle, terminal_wire_id, workspace_uuid};
use crate::runtime::DaemonRuntime;
use cmuxd_kernel::KernelCommand;
use cmuxd_proto::{KernelEvent, TabId, TerminalId};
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
    if meta
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .home_workspace_id
        .as_deref()
        == Some(ws_id.as_str())
    {
        return V12CommandOutcome::err("home_not_closable", "home workspace cannot be closed");
    }
    let (end_terms, end_tabs): (Vec<TerminalId>, Vec<u64>) = {
        let store = rt.lock_kernel();
        let terms = store
            .state
            .tabs
            .values()
            .filter(|t| t.workspace_id == ws_id)
            .filter_map(|t| t.terminal_id.clone())
            .collect();
        let tabs = store
            .state
            .tabs
            .values()
            .filter(|t| t.workspace_id == ws_id)
            .map(|t| numeric_handle(t.id.as_str()))
            .collect();
        (terms, tabs)
    };
    let reply_json = workspace_mutation_json(rt, meta, ws_id.as_str(), true);
    ok_or_err(
        rt.apply_command(KernelCommand::CloseWorkspace {
            workspace_id: ws_id.clone(),
        }),
        |_| {
            for tid in &end_terms {
                let _ = rt.terminals.close(tid);
                if let Some(ref dir) = rt.state_dir {
                    cmuxd_term::remove_persisted_terminal(dir, tid);
                }
            }
            {
                let mut m = meta.lock().unwrap_or_else(|e| e.into_inner());
                m.workspace_keys.remove(ws_id.as_str());
                for tid in &end_terms {
                    m.prune_terminal(tid);
                }
                for h in end_tabs {
                    m.conversation_refs.remove(&h);
                }
                m.persist_meta();
            }
            reply_json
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

pub(crate) fn handle_close_pane(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(pane_h) = msg.get("pane").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing pane");
    };
    let Some(pane_id) = find_pane_by_handle(rt, pane_h) else {
        return V12CommandOutcome::err("not_found", "pane not found");
    };
    let (end_terms, end_tabs): (Vec<TerminalId>, Vec<u64>) = {
        let store = rt.lock_kernel();
        let terms = store
            .state
            .tabs
            .values()
            .filter(|t| t.pane_id == pane_id)
            .filter_map(|t| t.terminal_id.clone())
            .collect();
        let tabs = store
            .state
            .tabs
            .values()
            .filter(|t| t.pane_id == pane_id)
            .map(|t| numeric_handle(t.id.as_str()))
            .collect();
        (terms, tabs)
    };
    ok_or_err(
        rt.apply_command(KernelCommand::ClosePane { pane_id }),
        |_| {
            for tid in &end_terms {
                let exit_code = rt.terminals.close(tid).ok().flatten();
                if let Some(ref dir) = rt.state_dir {
                    cmuxd_term::remove_persisted_terminal(dir, tid);
                }
                let _ = rt.apply_command(KernelCommand::CloseTerminal {
                    terminal_id: tid.clone(),
                    exit_code,
                });
            }
            {
                let mut m = meta.lock().unwrap_or_else(|e| e.into_inner());
                for tid in &end_terms {
                    m.prune_terminal(tid);
                }
                for h in end_tabs {
                    m.conversation_refs.remove(&h);
                }
                m.persist_meta();
            }
            json!({})
        },
    )
}

pub(crate) fn handle_close_tabs(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let mut handles = Vec::new();
    if let Some(s) = msg.get("surface").and_then(Value::as_u64) {
        handles.push(s);
    }
    if let Some(arr) = msg.get("surfaces").and_then(Value::as_array) {
        for v in arr {
            if let Some(s) = v.as_u64()
                && !handles.contains(&s)
            {
                handles.push(s);
            }
        }
    }
    if handles.is_empty() {
        return V12CommandOutcome::err("invalid_params", "missing surface");
    }
    if handles.iter().any(|&h| find_tab_by_handle(rt, h).is_none()) {
        return V12CommandOutcome::err("not_found", "unknown surface");
    }
    if handles
        .iter()
        .any(|&h| is_pinned_dock_first_tab(rt, meta, h))
    {
        return V12CommandOutcome::err(
            "dock-column-pinned",
            "pinned dock column tab cannot be closed",
        );
    }
    let mut closed = Vec::new();
    let mut ended_terms = Vec::new();
    for h in handles {
        if let Some(tid) = find_terminal_for_surface(rt, h) {
            let wire_id = {
                let m = meta.lock().unwrap_or_else(|e| e.into_inner());
                terminal_wire_id(&tid, &m)
            };
            let exit_code = rt.terminals.close(&tid).ok().flatten();
            if let Some(ref dir) = rt.state_dir {
                cmuxd_term::remove_persisted_terminal(dir, &tid);
            }
            let _ = rt.apply_command(KernelCommand::CloseTerminal {
                terminal_id: tid.clone(),
                exit_code,
            });
            meta.lock()
                .unwrap_or_else(|e| e.into_inner())
                .prune_terminal(&tid);
            ended_terms.push(json!({
                "terminal_id": wire_id,
                "terminal_incarnation": "1",
            }));
        }
        if let Some(tab_id) = find_tab_by_handle(rt, h)
            && rt.apply_command(KernelCommand::CloseTab { tab_id }).is_ok()
        {
            meta.lock()
                .unwrap_or_else(|e| e.into_inner())
                .conversation_refs
                .remove(&h);
            closed.push(h);
        }
    }
    meta.lock()
        .unwrap_or_else(|e| e.into_inner())
        .persist_meta();
    let mut reply = json!({
        "closed": closed,
        "terminals": ended_terms,
        "resource_revision": rt.workspace_revision(),
        "replayed": false,
    });
    if let Some(tx) = msg.get("transaction").and_then(Value::as_str)
        && let Some(obj) = reply.as_object_mut()
    {
        obj.insert("transaction".into(), Value::String(tx.to_string()));
    }
    V12CommandOutcome::ok_mutating(reply)
}

pub(crate) fn handle_reopen_tab(rt: &Arc<DaemonRuntime>) -> V12CommandOutcome {
    match rt.apply_command(KernelCommand::UndoCloseTab { pane_id: None }) {
        Ok(_) => V12CommandOutcome::ok_mutating(json!({})),
        Err(e) => V12CommandOutcome::err(&e.code, e.message),
    }
}

pub(crate) fn handle_close_terminal(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let raw = msg.get("terminal_id").and_then(Value::as_str).unwrap_or("");
    let Some(tid) = meta
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .resolve_terminal(raw)
    else {
        return V12CommandOutcome::err("not_found", "terminal not found");
    };
    let (known_in_kernel, was_kernel_alive, hosting_tabs): (bool, bool, Vec<TabId>) = {
        let store = rt.lock_kernel();
        let meta_rec = store.state.terminals.get(&tid);
        let tabs: Vec<TabId> = store
            .state
            .tabs
            .values()
            .filter(|t| t.terminal_id.as_ref() == Some(&tid))
            .map(|t| t.id.clone())
            .collect();
        (
            meta_rec.is_some() || !tabs.is_empty(),
            meta_rec.is_some_and(|m| m.alive),
            tabs,
        )
    };
    let live_in_mgr = rt.terminals.info(&tid).is_ok();
    if !known_in_kernel && !live_in_mgr {
        return V12CommandOutcome::err("not_found", "terminal not found");
    }
    let already_closed = !live_in_mgr && !was_kernel_alive && hosting_tabs.is_empty();
    let first_surface = hosting_tabs.first().map(|t| numeric_handle(t.as_str()));
    let exit_code = rt.terminals.close(&tid).ok().flatten();
    if let Some(ref dir) = rt.state_dir {
        cmuxd_term::remove_persisted_terminal(dir, &tid);
    }
    let _ = rt.apply_command(KernelCommand::CloseTerminal {
        terminal_id: tid.clone(),
        exit_code,
    });
    for tab_id in hosting_tabs {
        let _ = rt.apply_command(KernelCommand::CloseTab { tab_id });
    }
    let wire_id = {
        let mut m = meta.lock().unwrap_or_else(|e| e.into_inner());
        let w = terminal_wire_id(&tid, &m);
        m.prune_terminal(&tid);
        m.persist_meta();
        w
    };
    V12CommandOutcome::ok_mutating(json!({
        "surface": first_surface,
        "terminal_id": wire_id,
        "terminal_incarnation": "1",
        "already_closed": already_closed,
        "closed": true,
        "exit_code": exit_code,
        "terminal_revision": rt.workspace_revision(),
        "registry_id": rt.registry_id,
        "generation": rt.generation.to_string(),
    }))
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
