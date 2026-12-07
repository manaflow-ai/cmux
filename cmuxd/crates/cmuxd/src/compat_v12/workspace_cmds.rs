//! Workspace and pane command handlers extracted from `commands.rs` to stay under LOC budgets.

use crate::compat_v12::dock_cmds::is_pinned_dock_first_tab;
use crate::compat_v12::helpers::{
    V12CommandOutcome, default_user_cwd, find_pane_by_handle, find_tab_by_handle,
    find_terminal_for_surface, find_workspace_by_param,
};
use crate::compat_v12::ordered_tx::{Mutating, OrderedLock, ReadOnly};
use crate::compat_v12::tree::{V12Meta, numeric_handle, terminal_wire_id, workspace_uuid};
use crate::runtime::DaemonRuntime;
use cmuxd_kernel::{
    KernelCommand, compute_workspace_move_index, remove_pane_docks, remove_screen_docks,
};
use cmuxd_proto::{KernelEvent, PaneId};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};

pub(crate) fn workspace_mutation_json(
    rt: &DaemonRuntime,
    meta: &Arc<Mutex<V12Meta>>,
    ws_id: &str,
    changed: bool,
) -> Value {
    let lock = OrderedLock::<ReadOnly>::read(rt, meta);
    workspace_mutation_payload(
        rt,
        ws_id,
        workspace_uuid(ws_id, lock.meta()),
        lock.tree_rev(),
        changed,
    )
}

fn workspace_mutation_payload(
    rt: &DaemonRuntime,
    ws_id: &str,
    key: String,
    rev: u64,
    changed: bool,
) -> Value {
    json!({
        "workspace": numeric_handle(ws_id), "key": key,
        "workspace_revision": rev, "changed": changed,
        "replayed": false, "registry_id": rt.registry_id, "generation": rt.generation.to_string(),
    })
}

fn ok_or_err<T>(
    rt: &DaemonRuntime,
    meta: &Mutex<V12Meta>,
    res: Result<T, cmuxd_proto::ErrorEnvelope>,
    ok: impl FnOnce(T) -> Value,
) -> V12CommandOutcome {
    match res {
        Ok(v) => V12CommandOutcome::ok_mutating(rt, meta, ok(v)),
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
    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    let cur_pos = tx
        .state()
        .workspace_order
        .iter()
        .position(|id| id == &ws_id);
    let before = tx.state().resolve_workspace_anchor(
        tx.meta(),
        msg.get("before").or_else(|| msg.get("target_workspace")),
    );
    let after = tx
        .state()
        .resolve_workspace_anchor(tx.meta(), msg.get("after"));
    let target_index = msg.get("index").and_then(Value::as_u64).map(|n| n as usize);
    let home_id = tx.meta().home_workspace_id.as_deref();
    let Some(dest_idx) = compute_workspace_move_index(
        &tx.state().workspace_order,
        &ws_id,
        home_id,
        target_index,
        before.as_ref(),
        after.as_ref(),
    ) else {
        drop(tx);
        return V12CommandOutcome::ok(workspace_mutation_json(rt, meta, ws_id.as_str(), false));
    };
    if cur_pos == Some(dest_idx) {
        drop(tx);
        return V12CommandOutcome::ok(workspace_mutation_json(rt, meta, ws_id.as_str(), false));
    }
    if let Err(e) = tx.apply_kernel(KernelCommand::MoveWorkspace {
        workspace_id: ws_id.clone(),
        target_index: dest_idx,
    }) {
        return V12CommandOutcome::err(&e.code, e.message);
    }
    let token = tx.commit(rt, false);
    V12CommandOutcome::ok_committed(
        workspace_mutation_json(rt, meta, ws_id.as_str(), true),
        token,
    )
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
        rt,
        meta,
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
        rt,
        meta,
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
    if V12Meta::lock(meta).home_workspace_id.as_deref() == Some(ws_id.as_str()) {
        return V12CommandOutcome::err("home_not_closable", "home workspace cannot be closed");
    }
    let (end_terms, end_tabs, end_screens, key) = {
        let lock = OrderedLock::<ReadOnly>::read(rt, meta);
        let (terms, tabs) = lock
            .state()
            .collect_tab_terms_and_handles(|t| t.workspace_id == ws_id);
        let screens: Vec<String> = lock
            .state()
            .workspaces
            .get(&ws_id)
            .map(|w| {
                w.screen_order
                    .iter()
                    .map(|s| s.as_str().to_string())
                    .collect()
            })
            .unwrap_or_default();
        (
            terms,
            tabs,
            screens,
            workspace_uuid(ws_id.as_str(), lock.meta()),
        )
    };
    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    if let Err(e) = tx.apply_kernel(KernelCommand::CloseWorkspace {
        workspace_id: ws_id.clone(),
    }) {
        return V12CommandOutcome::err(&e.code, e.message);
    }
    tx.meta_mut().workspace_keys.remove(ws_id.as_str());
    for tid in &end_terms {
        tx.meta_mut().prune_terminal(tid);
    }
    for h in end_tabs {
        tx.meta_mut().conversation_refs.remove(&h);
    }
    for scr in &end_screens {
        remove_screen_docks(&mut tx.meta_mut().screen_docks, scr);
    }
    let token = tx.commit(rt, true);
    for tid in &end_terms {
        let _ = rt.terminals.close(tid);
        if let Some(ref dir) = rt.state_dir {
            cmuxd_term::remove_persisted_terminal(dir, tid);
        }
    }
    V12CommandOutcome::ok_committed(
        workspace_mutation_payload(rt, ws_id.as_str(), key, token.rev(), true),
        token,
    )
}

pub(crate) fn handle_focus_pane(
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
    ok_or_err(
        rt,
        meta,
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
    let (end_terms, end_tabs) = rt
        .lock_kernel()
        .state
        .collect_tab_terms_and_handles(|t| t.pane_id == pane_id);
    if let Err(e) = rt.apply_command(KernelCommand::ClosePane {
        pane_id: pane_id.clone(),
    }) {
        return V12CommandOutcome::err(&e.code, e.message);
    }
    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    for tid in &end_terms {
        let exit_code = rt.terminals.close(tid).ok().flatten();
        if let Some(ref dir) = rt.state_dir {
            cmuxd_term::remove_persisted_terminal(dir, tid);
        }
        let _ = tx.apply_kernel(KernelCommand::CloseTerminal {
            terminal_id: tid.clone(),
            exit_code,
        });
        tx.meta_mut().prune_terminal(tid);
    }
    for h in end_tabs {
        tx.meta_mut().conversation_refs.remove(&h);
    }
    remove_pane_docks(&mut tx.meta_mut().screen_docks, pane_id.as_str());
    let token = tx.commit(rt, true);
    V12CommandOutcome::ok_committed(json!({}), token)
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
    let mut touched_panes: Vec<PaneId> = Vec::new();
    for h in handles {
        if let Some(tid) = find_terminal_for_surface(rt, h) {
            let wire_id = terminal_wire_id(&tid, &V12Meta::lock(meta));
            let exit_code = rt.terminals.close(&tid).ok().flatten();
            if let Some(ref dir) = rt.state_dir {
                cmuxd_term::remove_persisted_terminal(dir, &tid);
            }
            let _ = rt.apply_command(KernelCommand::CloseTerminal {
                terminal_id: tid.clone(),
                exit_code,
            });
            V12Meta::lock(meta).prune_terminal(&tid);
            ended_terms.push(json!({
                "terminal_id": wire_id,
                "terminal_incarnation": "1",
            }));
        }
        if let Some(tab_id) = find_tab_by_handle(rt, h) {
            if let Some(pid) = rt
                .lock_kernel()
                .state
                .tabs
                .get(&tab_id)
                .map(|t| t.pane_id.clone())
                && !touched_panes.contains(&pid)
            {
                touched_panes.push(pid);
            }
            if rt.apply_command(KernelCommand::CloseTab { tab_id }).is_ok() {
                V12Meta::lock(meta).conversation_refs.remove(&h);
                closed.push(h);
            }
        }
    }
    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    for pid in &touched_panes {
        if !tx.state().panes.contains_key(pid) {
            remove_pane_docks(&mut tx.meta_mut().screen_docks, pid.as_str());
        }
    }
    let token = tx.commit(rt, true);
    let mut reply = json!({
        "closed": closed,
        "terminals": ended_terms,
        "resource_revision": token.rev(),
        "replayed": false,
    });
    if let Some(tx_id) = msg.get("transaction").and_then(Value::as_str)
        && let Some(obj) = reply.as_object_mut()
    {
        obj.insert("transaction".into(), Value::String(tx_id.to_string()));
    }
    V12CommandOutcome::ok_committed(reply, token)
}

pub(crate) fn handle_reopen_tab(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
) -> V12CommandOutcome {
    ok_or_err(
        rt,
        meta,
        rt.apply_command(KernelCommand::UndoCloseTab { pane_id: None }),
        |_| json!({}),
    )
}

pub(crate) fn handle_close_terminal(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let raw = msg.get("terminal_id").and_then(Value::as_str).unwrap_or("");
    let Some(tid) = V12Meta::lock(meta).resolve_terminal(raw) else {
        return V12CommandOutcome::err("not_found", "terminal not found");
    };
    let (known_in_kernel, was_kernel_alive, hosting_tabs, touched_panes) = {
        let store = rt.lock_kernel();
        let meta_rec = store.state.terminals.get(&tid);
        let (tabs, panes) = store.state.tabs_and_panes_for_terminal(&tid);
        (
            meta_rec.is_some() || !tabs.is_empty(),
            meta_rec.is_some_and(|m| m.alive),
            tabs,
            panes,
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
    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    let _ = tx.apply_kernel(KernelCommand::CloseTerminal {
        terminal_id: tid.clone(),
        exit_code,
    });
    for tab_id in hosting_tabs {
        let _ = tx.apply_kernel(KernelCommand::CloseTab { tab_id });
    }
    for pid in &touched_panes {
        if !tx.state().panes.contains_key(pid) {
            remove_pane_docks(&mut tx.meta_mut().screen_docks, pid.as_str());
        }
    }
    let wire_id = terminal_wire_id(&tid, tx.meta());
    tx.meta_mut().prune_terminal(&tid);
    let token = tx.commit(rt, true);
    V12CommandOutcome::ok_committed(
        json!({
            "surface": first_surface,
            "terminal_id": wire_id,
            "terminal_incarnation": "1",
            "already_closed": already_closed,
            "closed": true,
            "exit_code": exit_code,
            "terminal_revision": token.rev(),
            "registry_id": rt.registry_id,
            "generation": rt.generation.to_string(),
        }),
        token,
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
    let req_idx = msg.get("index").and_then(Value::as_u64).map(|n| n as usize);
    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    let src_pane = tx.state().tabs.get(&tab_id).map(|t| t.pane_id.clone());
    let Some((screen_id, pane_id)) = tx
        .state()
        .workspaces
        .get(&target_ws)
        .and_then(|ws| tx.state().screens.get(&ws.active_screen))
        .map(|scr| (scr.id.clone(), scr.active_pane.clone()))
    else {
        return V12CommandOutcome::err("not_found", "screen not found");
    };
    if let Err(e) = tx.apply_kernel(KernelCommand::MoveTab {
        tab_id: tab_id.clone(),
        target_pane_id: pane_id.clone(),
        index: req_idx,
    }) {
        return V12CommandOutcome::err(&e.code, e.message);
    }
    let idx = tx
        .state()
        .panes
        .get(&pane_id)
        .and_then(|p| p.tab_order.iter().position(|t| t == &tab_id))
        .unwrap_or(0);
    let persist = src_pane.as_ref().is_some_and(|sp| {
        sp != &pane_id
            && !tx.state().panes.contains_key(sp)
            && remove_pane_docks(&mut tx.meta_mut().screen_docks, sp.as_str())
    });
    let key = workspace_uuid(target_ws.as_str(), tx.meta());
    let token = tx.commit(rt, persist);
    V12CommandOutcome::ok_committed(
        json!({
            "surface": surf_h, "pane": numeric_handle(pane_id.as_str()),
            "screen": numeric_handle(screen_id.as_str()), "workspace": numeric_handle(target_ws.as_str()),
            "key": key, "index": idx, "moved": true, "undoable": false,
        }),
        token,
    )
}
