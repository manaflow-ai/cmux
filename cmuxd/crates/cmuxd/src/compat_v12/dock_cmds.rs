//! Home workspace (`workspace.ensure_home`) and viewport dock column handlers (`dock-columns-v1`,
//! `pinned-dock-v1`, `pinned-dock-alone-v1`, `move-tab`, `move-tab-to-column`, `set-column-dock`,
//! `screen.get`, `column.update`).

use crate::compat_v12::helpers::{
    V12CommandOutcome, default_user_cwd, find_pane_by_handle, find_tab_by_handle,
    spawn_terminal_tab_in_pane, v2_err,
};
use crate::compat_v12::ordered_tx::{Mutating, OrderedLock, ReadOnly, TreeCommitToken};
use crate::compat_v12::tree::{V12Meta, numeric_handle, workspace_uuid};
use crate::runtime::DaemonRuntime;
use cmuxd_kernel::{
    KernelCommand, apply_set_column_dock, build_screen_get_doc, is_pinned_dock_pane,
    remove_pane_docks, update_dock_allow_tabs, upsert_screen_dock, valid_dock_edge,
    valid_dock_mode,
};
use cmuxd_proto::{KernelEvent, PaneId, SplitDirection, SplitPlacement, TabId, WorkspaceId};
use cmuxd_term::SpawnCwdKind;
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};

/// Handle `cmux.protocol/2` `workspace.ensure_home`. Idempotently creates or returns the Home workspace.
pub(crate) fn handle_ensure_home(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    id: Value,
) -> (Value, Option<TreeCommitToken>) {
    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    if let Some(wid) = tx.meta().home_workspace_id.clone()
        && tx
            .state()
            .workspaces
            .contains_key(&WorkspaceId::new(wid.as_str()))
    {
        let h = numeric_handle(&wid);
        return (
            json!({
                "id": id,
                "ok": true,
                "result": { "replayed": true, "value": { "workspace_id": format!("ws_{h}") } }
            }),
            None,
        );
    }
    let evs = match tx.apply_kernel(KernelCommand::CreateWorkspace {
        title: "Home".to_string(),
        cwd: default_user_cwd(),
    }) {
        Ok(e) => e,
        Err(e) => return (v2_err(id, &e.code, &e.message), None),
    };
    let Some(KernelEvent::WorkspaceCreated { workspace_id, .. }) = evs.first().map(|r| &r.event)
    else {
        return (
            v2_err(id, "internal", "failed to create home workspace"),
            None,
        );
    };
    let wid = workspace_id.as_str().to_string();
    let h = numeric_handle(&wid);
    // Keep Home anchored at index 0 even if other workspaces already exist.
    if tx.state().workspace_order.first() != Some(workspace_id) {
        let _ = tx.apply_kernel(KernelCommand::MoveWorkspace {
            workspace_id: workspace_id.clone(),
            target_index: 0,
        });
    }
    tx.meta_mut().home_workspace_id = Some(wid);
    let token = tx.commit(rt, true);
    (
        json!({
            "id": id,
            "ok": true,
            "result": { "replayed": false, "value": { "workspace_id": format!("ws_{h}") } }
        }),
        Some(token),
    )
}

/// Handle `cmux.protocol/2` `screen.get`.
pub(crate) fn handle_screen_get(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    id: Value,
    params: &Value,
) -> Value {
    let raw = params.get("screen").and_then(Value::as_str).unwrap_or("");
    let lock = OrderedLock::<ReadOnly>::read(rt, meta);
    let Some((scr_id, scr_h, leaf_panes)) = lock.state().find_screen_leaves_by_resource(raw) else {
        return v2_err(id, "not_found", "screen not found");
    };
    let docks = lock
        .meta()
        .screen_docks
        .get(&scr_id)
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    let doc = build_screen_get_doc(&format!("screen_{scr_h}"), &leaf_panes, docks);
    json!({ "id": id, "ok": true, "result": doc })
}

/// Handle `cmux.protocol/2` `column.update` (`allow_tabs`).
pub(crate) fn handle_column_update(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    id: Value,
    params: &Value,
) -> (Value, Option<TreeCommitToken>) {
    let raw_scr = params.get("screen").and_then(Value::as_str).unwrap_or("");
    let raw_col = params.get("column").and_then(Value::as_str).unwrap_or("");
    let Some(col_id) = raw_col
        .strip_prefix("col_")
        .unwrap_or(raw_col)
        .parse::<u64>()
        .ok()
    else {
        return (v2_err(id, "validation.invalid", "invalid column id"), None);
    };
    let allow_tabs = params.get("allow_tabs").and_then(Value::as_bool);
    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    let Some((scr_id, _, _)) = tx.state().find_screen_leaves_by_resource(raw_scr) else {
        return (v2_err(id, "not_found", "screen not found"), None);
    };
    if !update_dock_allow_tabs(&mut tx.meta_mut().screen_docks, &scr_id, col_id, allow_tabs) {
        return (v2_err(id, "not_found", "column not found"), None);
    }
    let token = tx.commit(rt, true);
    (
        json!({
            "id": id, "ok": true,
            "result": { "replayed": false, "value": { "column": raw_col, "allow_tabs": allow_tabs } }
        }),
        Some(token),
    )
}

/// Handle v12 `move-tab` (event-sourced cross-pane move and/or same-pane indexed reorder).
pub(crate) fn handle_move_tab(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(surf_h) = msg.get("surface").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing surface");
    };
    let Some(tab_id) = find_tab_by_handle(rt, surf_h) else {
        return V12CommandOutcome::err("not_found", "tab not found");
    };
    let target_pane = msg
        .get("pane")
        .or_else(|| msg.get("target_pane"))
        .and_then(Value::as_u64)
        .and_then(|h| find_pane_by_handle(rt, h));
    let req_idx = msg.get("index").and_then(Value::as_u64).map(|i| i as usize);

    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    let Some(src_pane) = tx.state().tabs.get(&tab_id).map(|t| t.pane_id.clone()) else {
        return V12CommandOutcome::err("not_found", "tab not found");
    };
    let dst_pane = target_pane.unwrap_or_else(|| src_pane.clone());
    if is_pinned_dock_first_tab_locked(tx.state(), tx.meta(), &tab_id)
        && (src_pane != dst_pane || req_idx.is_some_and(|i| i > 0))
    {
        return V12CommandOutcome::err("dock-column-pinned", "pinned dock tab cannot be moved");
    }
    let effective_index = req_idx.map(|idx| {
        let dst_pinned = tx.state().panes.get(&dst_pane).is_some_and(|p| {
            !p.tab_order.is_empty()
                && is_pinned_dock_pane(
                    &tx.meta().screen_docks,
                    p.screen_id.as_str(),
                    dst_pane.as_str(),
                )
        });
        let min_idx = usize::from(
            dst_pinned
                && (src_pane != dst_pane
                    || tx
                        .state()
                        .panes
                        .get(&dst_pane)
                        .is_some_and(|p| p.tab_order.len() > 1)),
        );
        idx.max(min_idx)
    });
    if let Err(e) = tx.apply_kernel(KernelCommand::MoveTab {
        tab_id: tab_id.clone(),
        target_pane_id: dst_pane.clone(),
        index: effective_index,
    }) {
        return V12CommandOutcome::err(&e.code, e.message);
    }
    let persist = src_pane != dst_pane
        && !tx.state().panes.contains_key(&src_pane)
        && remove_pane_docks(&mut tx.meta_mut().screen_docks, src_pane.as_str());
    let token = tx.commit(rt, persist);
    V12CommandOutcome::ok_committed(tab_move_reply(rt, meta, &tab_id, &dst_pane), token)
}

/// Handle v12 `move-tab-to-column` (supports `dock`, `width`, `respawn`, and `pinned-dock-alone-v1`).
pub(crate) fn handle_move_tab_to_column(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(surf_h) = msg.get("surface").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing surface");
    };
    let Some(tab_id) = find_tab_by_handle(rt, surf_h) else {
        return V12CommandOutcome::err("not_found", "tab not found");
    };
    let (src_pane, scr_id, pane_tab_count) = {
        let store = rt.lock_kernel();
        let Some(tab) = store.state.tabs.get(&tab_id) else {
            return V12CommandOutcome::err("not_found", "tab not found");
        };
        let Some(pane) = store.state.panes.get(&tab.pane_id) else {
            return V12CommandOutcome::err("not_found", "pane not found");
        };
        (
            pane.id.clone(),
            pane.screen_id.clone(),
            pane.tab_order.len(),
        )
    };
    let dock_obj = msg.get("dock").and_then(Value::as_object);
    let edge = dock_obj
        .and_then(|d| d.get("edge"))
        .and_then(Value::as_str)
        .unwrap_or("right");
    let mode = dock_obj
        .and_then(|d| d.get("mode"))
        .and_then(Value::as_str)
        .unwrap_or("docked");
    if dock_obj.is_some() && (!valid_dock_edge(edge) || !valid_dock_mode(mode)) {
        return V12CommandOutcome::err("invalid_params", "invalid dock edge or mode");
    }
    let pinned = dock_obj
        .and_then(|d| d.get("pinned"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let has_respawn = msg.get("respawn").is_some_and(|v| !v.is_null());
    let width = msg
        .get("width")
        .and_then(Value::as_f64)
        .unwrap_or(0.32)
        .clamp(0.1, 1.0);
    let placement = if edge == "left" {
        SplitPlacement::Before
    } else {
        SplitPlacement::After
    };

    let dest_pane = if pane_tab_count == 1 && pinned && !has_respawn {
        src_pane.clone()
    } else {
        let evs = match rt.apply_command(KernelCommand::SplitPane {
            pane_id: src_pane.clone(),
            direction: SplitDirection::Vertical,
            placement,
            ratio_bps: ((width * 10_000.0) as u16).clamp(1_000, 9_000),
        }) {
            Ok(e) => e,
            Err(e) => return V12CommandOutcome::err(&e.code, e.message),
        };
        let Some(KernelEvent::PaneSplit { new_pane_id, .. }) = evs.first().map(|r| &r.event) else {
            return V12CommandOutcome::err("internal", "split produced no pane");
        };
        if let Err(e) = rt.apply_command(KernelCommand::MoveTab {
            tab_id: tab_id.clone(),
            target_pane_id: new_pane_id.clone(),
            index: None,
        }) {
            return V12CommandOutcome::err(&e.code, e.message);
        }
        if has_respawn {
            let _ = spawn_terminal_tab_in_pane(rt, meta, &src_pane, msg, None, SpawnCwdKind::Tab);
        }
        new_pane_id.clone()
    };

    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    let mut persist = false;
    if let Some(d) = dock_obj {
        let role = d
            .get("role")
            .and_then(Value::as_str)
            .map(ToString::to_string);
        upsert_screen_dock(
            &mut tx.meta_mut().screen_docks,
            scr_id.as_str(),
            dest_pane.as_str(),
            width,
            edge,
            mode,
            role,
            pinned,
        );
        persist = true;
    }
    let token = tx.commit(rt, persist);
    V12CommandOutcome::ok_committed(tab_move_reply(rt, meta, &tab_id, &dest_pane), token)
}

/// Handle v12 `set-column-dock`.
pub(crate) fn handle_set_column_dock(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(pane_h) = msg.get("pane").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing pane");
    };
    let dock_flag = msg.get("dock").and_then(Value::as_bool).unwrap_or(true);
    let edge = msg.get("edge").and_then(Value::as_str).unwrap_or("right");
    let mode = msg.get("mode").and_then(Value::as_str).unwrap_or("docked");
    if !valid_dock_edge(edge) || !valid_dock_mode(mode) {
        return V12CommandOutcome::err("invalid_params", "invalid dock edge or mode");
    }
    let role = msg
        .get("role")
        .and_then(Value::as_str)
        .map(ToString::to_string);
    let pinned_req = msg.get("pinned").and_then(Value::as_bool);

    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    let Some(pane_id) = tx.state().find_pane_by_handle(pane_h) else {
        return V12CommandOutcome::err("not_found", "pane not found");
    };
    let Some(scr_id) = tx.state().panes.get(&pane_id).map(|p| p.screen_id.clone()) else {
        return V12CommandOutcome::err("not_found", "pane not found");
    };
    match apply_set_column_dock(
        &mut tx.meta_mut().screen_docks,
        scr_id.as_str(),
        pane_id.as_str(),
        dock_flag,
        edge,
        mode,
        role,
        pinned_req,
    ) {
        Ok((col, dock_json)) => {
            let token = tx.commit(rt, true);
            V12CommandOutcome::ok_committed(
                json!({
                    "screen": numeric_handle(scr_id.as_str()),
                    "column": col,
                    "dock": dock_json,
                    "changed": true,
                }),
                token,
            )
        }
        Err(code) => V12CommandOutcome::err(code, "column cannot be undocked"),
    }
}

/// Returns true if `tab_handle` is the protected first tab of a pinned dock column (`pinned-dock-v1`).
pub(crate) fn is_pinned_dock_first_tab(
    rt: &DaemonRuntime,
    meta: &Arc<Mutex<V12Meta>>,
    tab_handle: u64,
) -> bool {
    let lock = OrderedLock::<ReadOnly>::read(rt, meta);
    let Some(tab_id) = lock.state().find_tab_by_handle(tab_handle) else {
        return false;
    };
    is_pinned_dock_first_tab_locked(lock.state(), lock.meta(), &tab_id)
}

fn is_pinned_dock_first_tab_locked(
    state: &cmuxd_kernel::KernelState,
    meta: &V12Meta,
    tab_id: &TabId,
) -> bool {
    let Some(tab) = state.tabs.get(tab_id) else {
        return false;
    };
    let Some(pane) = state.panes.get(&tab.pane_id) else {
        return false;
    };
    pane.tab_order.first() == Some(tab_id)
        && is_pinned_dock_pane(
            &meta.screen_docks,
            pane.screen_id.as_str(),
            pane.id.as_str(),
        )
}

pub(crate) fn handle_bind_conversation_tab(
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
    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    let entry = tx
        .meta_mut()
        .conversation_refs
        .entry(surf_h)
        .or_insert_with(|| {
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
    let token = tx.commit(rt, true);
    V12CommandOutcome::ok_committed(
        json!({ "surface": surf_h, "session": session, "replayed": false }),
        token,
    )
}

fn tab_move_reply(
    rt: &DaemonRuntime,
    meta: &Arc<Mutex<V12Meta>>,
    tab_id: &TabId,
    pane_id: &PaneId,
) -> Value {
    let lock = OrderedLock::<ReadOnly>::read(rt, meta);
    let pane = lock.state().panes.get(pane_id);
    let scr_h = pane
        .map(|p| numeric_handle(p.screen_id.as_str()))
        .unwrap_or(1);
    let ws_id = pane
        .map(|p| p.workspace_id.as_str().to_string())
        .unwrap_or_else(|| "ws-1".to_string());
    let idx = pane
        .and_then(|p| p.tab_order.iter().position(|t| t == tab_id))
        .unwrap_or(0);
    let key = workspace_uuid(&ws_id, lock.meta());
    json!({
        "surface": numeric_handle(tab_id.as_str()),
        "pane": numeric_handle(pane_id.as_str()),
        "screen": scr_h,
        "workspace": numeric_handle(&ws_id),
        "key": key,
        "index": idx,
        "moved": true,
        "undoable": false,
    })
}
