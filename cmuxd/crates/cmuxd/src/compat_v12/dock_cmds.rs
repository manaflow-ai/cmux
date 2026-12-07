//! Home workspace (`workspace.ensure_home`) and viewport dock column handlers (`dock-columns-v1`,
//! `pinned-dock-v1`, `pinned-dock-alone-v1`, `move-tab`, `move-tab-to-column`, `set-column-dock`,
//! `screen.get`, `column.update`).

use crate::compat_v12::helpers::{
    V12CommandOutcome, default_user_cwd, find_pane_by_handle, find_tab_by_handle,
    spawn_terminal_tab_in_pane,
};
use crate::compat_v12::tree::{V12Meta, numeric_handle, workspace_uuid};
use crate::runtime::DaemonRuntime;
use cmuxd_kernel::{
    KernelCommand, apply_set_column_dock, build_screen_get_doc, is_pinned_dock_pane,
    update_dock_allow_tabs, upsert_screen_dock, valid_dock_edge, valid_dock_mode,
};
use cmuxd_proto::{KernelEvent, PaneId, SplitDirection, TabId, WorkspaceId};
use cmuxd_term::SpawnCwdKind;
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};

/// Handle `cmux.protocol/2` `workspace.ensure_home`. Idempotently creates or returns the Home workspace.
pub(crate) fn handle_ensure_home(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    id: Value,
) -> Value {
    let existing = {
        let candidate = meta
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .home_workspace_id
            .clone();
        candidate.filter(|wid| {
            rt.lock_kernel()
                .state
                .workspaces
                .contains_key(&WorkspaceId::new(wid.as_str()))
        })
    };
    if let Some(wid) = existing {
        let h = numeric_handle(&wid);
        return json!({
            "id": id,
            "ok": true,
            "result": { "replayed": true, "value": { "workspace_id": format!("ws_{h}") } }
        });
    }
    let evs = match rt.apply_command(KernelCommand::CreateWorkspace {
        title: "Home".to_string(),
        cwd: default_user_cwd(),
    }) {
        Ok(e) => e,
        Err(e) => return v2_err(id, &e.code, &e.message),
    };
    let Some(KernelEvent::WorkspaceCreated { workspace_id, .. }) = evs.first().map(|r| &r.event)
    else {
        return v2_err(id, "internal", "failed to create home workspace");
    };
    let wid = workspace_id.as_str().to_string();
    let h = numeric_handle(&wid);
    {
        let mut m = meta.lock().unwrap_or_else(|e| e.into_inner());
        m.home_workspace_id = Some(wid);
        m.persist_meta();
        m.notify_tree_changed();
    }
    json!({
        "id": id,
        "ok": true,
        "result": { "replayed": false, "value": { "workspace_id": format!("ws_{h}") } }
    })
}

/// Handle `cmux.protocol/2` `screen.get`.
pub(crate) fn handle_screen_get(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    id: Value,
    params: &Value,
) -> Value {
    let raw = params.get("screen").and_then(Value::as_str).unwrap_or("");
    let Some((scr_id, scr_h, leaf_panes)) = find_screen_by_resource(rt, raw) else {
        return v2_err(id, "not_found", "screen not found");
    };
    let m = meta.lock().unwrap_or_else(|e| e.into_inner());
    let docks = m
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
) -> Value {
    let raw_scr = params.get("screen").and_then(Value::as_str).unwrap_or("");
    let raw_col = params.get("column").and_then(Value::as_str).unwrap_or("");
    let Some((scr_id, _, _)) = find_screen_by_resource(rt, raw_scr) else {
        return v2_err(id, "not_found", "screen not found");
    };
    let Some(col_id) = raw_col
        .strip_prefix("col_")
        .unwrap_or(raw_col)
        .parse::<u64>()
        .ok()
    else {
        return v2_err(id, "validation.invalid", "invalid column id");
    };
    let allow_tabs = params.get("allow_tabs").and_then(Value::as_bool);
    let updated = {
        let mut m = meta.lock().unwrap_or_else(|e| e.into_inner());
        let ok = update_dock_allow_tabs(&mut m.screen_docks, &scr_id, col_id, allow_tabs);
        if ok {
            m.persist_meta();
            m.notify_tree_changed();
        }
        ok
    };
    if !updated {
        return v2_err(id, "not_found", "column not found");
    }
    json!({
        "id": id, "ok": true,
        "result": { "replayed": false, "value": { "column": raw_col, "allow_tabs": allow_tabs } }
    })
}

/// Handle v12 `move-tab` (move tab to target pane and/or reorder to `index`).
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
    let src_pane = rt
        .lock_kernel()
        .state
        .tabs
        .get(&tab_id)
        .map(|t| t.pane_id.clone());
    let Some(dst_pane) = target_pane.or(src_pane.clone()) else {
        return V12CommandOutcome::err("not_found", "target pane not found");
    };
    let req_idx = msg.get("index").and_then(Value::as_u64);
    if is_pinned_dock_first_tab(rt, meta, surf_h)
        && (src_pane.as_ref() != Some(&dst_pane) || req_idx.is_some_and(|i| i > 0))
    {
        return V12CommandOutcome::err("dock-column-pinned", "pinned dock tab cannot be moved");
    }
    if src_pane.as_ref() != Some(&dst_pane)
        && let Err(e) = rt.apply_command(KernelCommand::MoveTab {
            tab_id: tab_id.clone(),
            target_pane_id: dst_pane.clone(),
        })
    {
        return V12CommandOutcome::err(&e.code, e.message);
    }
    if let Some(idx) = req_idx {
        let dst_pinned = {
            let scr = rt
                .lock_kernel()
                .state
                .panes
                .get(&dst_pane)
                .map(|p| p.screen_id.as_str().to_string());
            let m = meta.lock().unwrap_or_else(|e| e.into_inner());
            scr.is_some_and(|s| is_pinned_dock_pane(&m.screen_docks, &s, dst_pane.as_str()))
        };
        let mut store = rt.lock_kernel();
        if let Some(pane) = store.state.panes.get_mut(&dst_pane)
            && let Some(pos) = pane.tab_order.iter().position(|t| t == &tab_id)
        {
            let removed = pane.tab_order.remove(pos);
            let min_idx = usize::from(dst_pinned && !pane.tab_order.is_empty());
            let at = (idx as usize).clamp(min_idx, pane.tab_order.len());
            pane.tab_order.insert(at, removed);
        }
    }
    V12CommandOutcome::ok_mutating(tab_move_reply(rt, meta, &tab_id, &dst_pane))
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

    let dest_pane = if pane_tab_count == 1 && pinned && !has_respawn {
        src_pane.clone()
    } else {
        let evs = match rt.apply_command(KernelCommand::SplitPane {
            pane_id: src_pane.clone(),
            direction: SplitDirection::Vertical,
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
        }) {
            return V12CommandOutcome::err(&e.code, e.message);
        }
        if has_respawn {
            let _ = spawn_terminal_tab_in_pane(rt, meta, &src_pane, msg, None, SpawnCwdKind::Tab);
        }
        new_pane_id.clone()
    };

    if let Some(d) = dock_obj {
        let edge = d.get("edge").and_then(Value::as_str).unwrap_or("right");
        let mode = d.get("mode").and_then(Value::as_str).unwrap_or("docked");
        if !valid_dock_edge(edge) || !valid_dock_mode(mode) {
            return V12CommandOutcome::err("invalid_params", "invalid dock edge or mode");
        }
        let role = d
            .get("role")
            .and_then(Value::as_str)
            .map(ToString::to_string);
        let mut m = meta.lock().unwrap_or_else(|e| e.into_inner());
        upsert_screen_dock(
            &mut m.screen_docks,
            scr_id.as_str(),
            dest_pane.as_str(),
            width,
            edge,
            mode,
            role,
            pinned,
        );
        m.persist_meta();
    }
    V12CommandOutcome::ok_mutating(tab_move_reply(rt, meta, &tab_id, &dest_pane))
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
    let Some(pane_id) = find_pane_by_handle(rt, pane_h) else {
        return V12CommandOutcome::err("not_found", "pane not found");
    };
    let Some(scr_id) = rt
        .lock_kernel()
        .state
        .panes
        .get(&pane_id)
        .map(|p| p.screen_id.clone())
    else {
        return V12CommandOutcome::err("not_found", "pane not found");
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
    let mut m = meta.lock().unwrap_or_else(|e| e.into_inner());
    match apply_set_column_dock(
        &mut m.screen_docks,
        scr_id.as_str(),
        pane_id.as_str(),
        dock_flag,
        edge,
        mode,
        role,
        pinned_req,
    ) {
        Ok((col, dock_json)) => {
            m.persist_meta();
            V12CommandOutcome::ok_mutating(json!({
                "screen": numeric_handle(scr_id.as_str()),
                "column": col,
                "dock": dock_json,
                "changed": true,
            }))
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
    let Some(tab_id) = find_tab_by_handle(rt, tab_handle) else {
        return false;
    };
    let (pane_id, scr_id, is_first) = {
        let store = rt.lock_kernel();
        let Some(tab) = store.state.tabs.get(&tab_id) else {
            return false;
        };
        let Some(pane) = store.state.panes.get(&tab.pane_id) else {
            return false;
        };
        (
            pane.id.as_str().to_string(),
            pane.screen_id.as_str().to_string(),
            pane.tab_order.first() == Some(&tab_id),
        )
    };
    if !is_first {
        return false;
    }
    let m = meta.lock().unwrap_or_else(|e| e.into_inner());
    is_pinned_dock_pane(&m.screen_docks, &scr_id, &pane_id)
}

type ScreenLeaves = (String, u64, Vec<(String, u64)>);

fn find_screen_by_resource(rt: &DaemonRuntime, raw: &str) -> Option<ScreenLeaves> {
    let target_h = raw
        .strip_prefix("screen_")
        .unwrap_or(raw)
        .parse::<u64>()
        .ok()?;
    let store = rt.lock_kernel();
    store.state.screens.values().find_map(|scr| {
        let h = numeric_handle(scr.id.as_str());
        (h == target_h).then(|| {
            let leaves = scr
                .layout
                .leaves()
                .into_iter()
                .map(|p| {
                    let ph = numeric_handle(p.as_str());
                    (p.as_str().to_string(), ph)
                })
                .collect();
            (scr.id.as_str().to_string(), h, leaves)
        })
    })
}

fn tab_move_reply(
    rt: &DaemonRuntime,
    meta: &Arc<Mutex<V12Meta>>,
    tab_id: &TabId,
    pane_id: &PaneId,
) -> Value {
    let (scr_h, ws_id, idx) = {
        let store = rt.lock_kernel();
        let pane = store.state.panes.get(pane_id);
        let scr_h = pane
            .map(|p| numeric_handle(p.screen_id.as_str()))
            .unwrap_or(1);
        let ws_id = pane
            .map(|p| p.workspace_id.as_str().to_string())
            .unwrap_or_else(|| "ws-1".to_string());
        let idx = pane
            .and_then(|p| p.tab_order.iter().position(|t| t == tab_id))
            .unwrap_or(0);
        (scr_h, ws_id, idx)
    };
    let key = workspace_uuid(&ws_id, &meta.lock().unwrap_or_else(|e| e.into_inner()));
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

fn v2_err(id: Value, code: &str, msg: &str) -> Value {
    json!({
        "id": id,
        "ok": false,
        "error": { "code": code, "message": msg, "retryable": false }
    })
}
