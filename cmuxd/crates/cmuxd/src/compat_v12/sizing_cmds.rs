//! Shared terminal sizing, visibility, snapshot-request, default colors, clear-history,
//! cell-pixels, scroll, copy, vt-state, and split-ratio handlers for `compat_v12`.

use crate::compat_v12::helpers::{V12CommandOutcome, V12ConnState, find_terminal_for_surface};
use crate::compat_v12::ordered_tx::{Mutating, OrderedLock};
use crate::compat_v12::tree::{V12Meta, numeric_handle};
use crate::runtime::DaemonRuntime;
use cmuxd_kernel::KernelCommand;
use cmuxd_term::{
    ProtocolKeyInput, SizingMutationOutcome, SnapshotRequestOutcome, TerminalSizingPolicy,
    size_state_json, vt_state_event,
};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};

fn resize_reply(o: SizingMutationOutcome) -> V12CommandOutcome {
    V12CommandOutcome::ok(json!({
        "accepted": o.accepted, "reservation_id": Value::Null,
        "outcome": o.outcome, "cols": o.state.cols, "rows": o.state.rows,
    }))
}

fn tid_or_err(
    rt: &DaemonRuntime,
    conn: &V12ConnState,
    msg: &Value,
) -> Result<cmuxd_proto::TerminalId, V12CommandOutcome> {
    resolve_tid(rt, conn, msg)
        .ok_or_else(|| V12CommandOutcome::err("not_found", "surface not found"))
}

pub(crate) fn handle_detach_attached_view(
    rt: &Arc<DaemonRuntime>,
    conn: &mut V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let lease_arg = msg.get("lease").and_then(Value::as_str);
    if lease_arg.is_none() && msg.get("view").and_then(Value::as_str).is_none() {
        return V12CommandOutcome::err(
            "invalid_params",
            "detach-attached-view needs lease or view",
        );
    }
    let mut outcome = "superseded";
    if let (Some(tid), Some(lease)) = (resolve_tid(rt, conn, msg), lease_arg)
        && let Ok(res) = rt.terminals.detach_view(&tid, lease)
    {
        outcome = res.outcome;
    }
    if let Some(ref a) = conn.active_attach
        && (lease_arg.is_none() || lease_arg == Some(a.lease()))
    {
        conn.active_attach = None;
    }
    V12CommandOutcome::ok(json!({ "outcome": outcome }))
}

pub(crate) fn handle_resize_attached_view(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let (cols, rows) = parse_grid(msg);
    let tid = match tid_or_err(rt, conn, msg) {
        Ok(t) => t,
        Err(e) => return e,
    };
    let lease = msg
        .get("lease")
        .and_then(Value::as_str)
        .or_else(|| conn.active_attach.as_ref().map(|a| a.lease()));
    let res = match lease {
        Some(l) => rt.terminals.resize_attached_view(&tid, l, cols, rows),
        None => rt
            .terminals
            .resize_surface_for_client(&tid, conn.client_id, cols, rows),
    };
    res.map(resize_reply)
        .unwrap_or_else(|e| V12CommandOutcome::err("io_error", e.to_string()))
}

pub(crate) fn handle_resize_surface(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let (cols, rows) = parse_grid(msg);
    let tid = match tid_or_err(rt, conn, msg) {
        Ok(t) => t,
        Err(e) => return e,
    };
    rt.terminals
        .resize_surface_for_client(&tid, conn.client_id, cols, rows)
        .map(resize_reply)
        .unwrap_or_else(|e| V12CommandOutcome::err("io_error", e.to_string()))
}

pub(crate) fn handle_release_attached_view_size(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let tid = match tid_or_err(rt, conn, msg) {
        Ok(t) => t,
        Err(e) => return e,
    };
    let lease = msg
        .get("lease")
        .and_then(Value::as_str)
        .or_else(|| conn.active_attach.as_ref().map(|a| a.lease()));
    let res = match lease {
        Some(l) => rt.terminals.release_attached_view_size(&tid, l),
        None => rt.terminals.release_surface_size(&tid, conn.client_id),
    };
    res.map(|o| V12CommandOutcome::ok(json!({ "outcome": o.outcome })))
        .unwrap_or_else(|e| V12CommandOutcome::err("not_found", e.to_string()))
}

pub(crate) fn handle_release_surface_size(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let tid = match tid_or_err(rt, conn, msg) {
        Ok(t) => t,
        Err(e) => return e,
    };
    rt.terminals
        .release_surface_size(&tid, conn.client_id)
        .map(|o| V12CommandOutcome::ok(json!({ "outcome": o.outcome })))
        .unwrap_or_else(|e| V12CommandOutcome::err("not_found", e.to_string()))
}

pub(crate) fn handle_set_client_sizing(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let tid = match tid_or_err(rt, conn, msg) {
        Ok(t) => t,
        Err(e) => return e,
    };
    let client_id = msg
        .get("client")
        .and_then(Value::as_u64)
        .unwrap_or(conn.client_id);
    let enabled = msg.get("enabled").and_then(Value::as_bool).unwrap_or(true);
    let exclusive = msg
        .get("exclusive")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    rt.terminals
        .set_client_sizing(&tid, client_id, enabled, exclusive)
        .map(|_| V12CommandOutcome::ok(json!({})))
        .unwrap_or_else(|e| V12CommandOutcome::err("invalid_params", e))
}

pub(crate) fn handle_set_size_counts(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let tid = match tid_or_err(rt, conn, msg) {
        Ok(t) => t,
        Err(e) => return e,
    };
    let lease = msg.get("lease").and_then(Value::as_str);
    let participant = msg.get("participant").and_then(Value::as_str);
    let client_id = msg
        .get("client")
        .and_then(Value::as_u64)
        .unwrap_or(conn.client_id);
    let counts = msg.get("counts").and_then(Value::as_bool);
    match rt
        .terminals
        .set_size_counts(&tid, lease, participant, client_id, counts)
    {
        Ok(o) if o.outcome == "superseded" => {
            V12CommandOutcome::ok(json!({ "outcome": "superseded" }))
        }
        Ok(o) => V12CommandOutcome::ok(
            json!({ "outcome": "applied", "changed": o.state_changed, "participant": o.participant.unwrap_or_default() }),
        ),
        Err(e) => V12CommandOutcome::err("not_found", e.to_string()),
    }
}

pub(crate) fn handle_set_size_policy(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let policy: Option<TerminalSizingPolicy> = match msg.get("policy") {
        None | Some(Value::Null) => None,
        Some(v) => match serde_json::from_value(v.clone()) {
            Ok(p) => Some(p),
            Err(e) => {
                return V12CommandOutcome::err("invalid_params", format!("invalid policy: {e}"));
            }
        },
    };
    if let Some(tid) = resolve_tid(rt, conn, msg) {
        rt.terminals
            .set_size_policy(&tid, policy)
            .map(|o| {
                V12CommandOutcome::ok(
                    json!({ "state": size_state_json(&o.state, conn.open_device_kinds) }),
                )
            })
            .unwrap_or_else(|e| V12CommandOutcome::err("not_found", e.to_string()))
    } else {
        for info in rt.terminals.list() {
            let _ = rt
                .terminals
                .set_size_policy(&info.terminal_id, policy.clone());
        }
        V12CommandOutcome::ok(json!({}))
    }
}

pub(crate) fn handle_get_size_state(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let tid = match tid_or_err(rt, conn, msg) {
        Ok(t) => t,
        Err(e) => return e,
    };
    rt.terminals.get_size_state(&tid, conn.client_id)
        .map(|(st, self_p)| V12CommandOutcome::ok(json!({ "state": size_state_json(&st, conn.open_device_kinds), "self_participant": self_p })))
        .unwrap_or_else(|e| V12CommandOutcome::err("not_found", e.to_string()))
}

pub(crate) fn handle_note_size_activity(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let tid = match tid_or_err(rt, conn, msg) {
        Ok(t) => t,
        Err(e) => return e,
    };
    match rt.terminals.note_size_activity(&tid, conn.client_id) {
        Ok(Some(o)) => V12CommandOutcome::ok(
            json!({ "participant": o.participant.unwrap_or_default(), "changed": o.state_changed }),
        ),
        Ok(None) => V12CommandOutcome::ok(
            json!({ "participant": format!("c{}", conn.client_id), "changed": false }),
        ),
        Err(e) => V12CommandOutcome::err("not_found", e.to_string()),
    }
}

pub(crate) fn handle_reattach_view(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let tid = match tid_or_err(rt, conn, msg) {
        Ok(t) => t,
        Err(e) => return e,
    };
    let counts = msg.get("counts").and_then(Value::as_bool);
    rt.terminals
        .reattach_view(&tid, &conn.sizing_identity(), counts)
        .map(|(p, st)| {
            V12CommandOutcome::ok(
                json!({ "participant": p, "state": size_state_json(&st, conn.open_device_kinds) }),
            )
        })
        .unwrap_or_else(|e| V12CommandOutcome::err("not_found", e.to_string()))
}

pub(crate) fn handle_set_attach_visibility(
    conn: &mut V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let visible = msg.get("visible").and_then(Value::as_bool).unwrap_or(true);
    let surf = msg.get("surface").and_then(Value::as_u64);
    conn.visible = visible;
    let viewers = match &conn.active_attach {
        Some(a) if surf.is_none() || surf == Some(a.surface()) => {
            usize::from(a.set_visible(visible))
        }
        _ => 0,
    };
    V12CommandOutcome::ok(json!({ "viewers": viewers }))
}

pub(crate) fn handle_snapshot_request(conn: &V12ConnState, msg: &Value) -> V12CommandOutcome {
    let Some(surf) = msg.get("surface").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "invalid: missing surface");
    };
    let req_id = msg
        .get("request_id")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    if req_id.as_ref().is_some_and(|s| s.len() > 128) {
        return V12CommandOutcome::err("invalid_params", "invalid: request_id too long");
    }
    if let Some(ver) = msg
        .pointer("/have/snapshot_version")
        .and_then(Value::as_u64)
    {
        let host_ver = cmuxd_term::host_snapshot_version();
        if host_ver == 0 || ver != u64::from(host_ver) {
            return V12CommandOutcome::err("unsupported_version", "unsupported_version");
        }
    }
    let Some(attach) = conn.active_attach.as_ref().filter(|a| a.surface() == surf) else {
        return V12CommandOutcome::err("not_attached", "not_attached");
    };
    let Some(outcome) = attach.request_snapshot(req_id.clone()) else {
        return V12CommandOutcome::err("not_attached", "not_attached");
    };
    let mut data = match outcome {
        SnapshotRequestOutcome::Accepted => json!({ "status": "accepted", "surface": surf }),
        SnapshotRequestOutcome::Collapsed => json!({ "status": "collapsed", "surface": surf }),
        SnapshotRequestOutcome::Throttled { retry_after_ms } => {
            json!({ "status": "snapshot_throttled", "surface": surf, "retry_after_ms": retry_after_ms })
        }
    };
    if let Some(map) = data.as_object_mut() {
        if let Some(id) = req_id {
            map.insert("request_id".into(), Value::String(id));
        }
        if let Some(r) = msg.get("reason").and_then(Value::as_str) {
            map.insert("reason".into(), Value::String(r.to_string()));
        }
    }
    V12CommandOutcome::ok(data)
}

pub(crate) fn handle_set_default_colors(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
    let mut defaults = rt.terminals.default_colors();
    if let Err(e) = defaults.apply_v12_update(msg) {
        return V12CommandOutcome::err("invalid_params", e);
    }
    rt.terminals.set_default_colors(defaults);
    V12CommandOutcome::ok(json!({}))
}

pub(crate) fn handle_clear_history(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(tid) = resolve_tid(rt, conn, msg) else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    let fallback: Option<ProtocolKeyInput> = match msg.get("fallback_key") {
        None | Some(Value::Null) => None,
        Some(v) => match serde_json::from_value(v.clone()) {
            Ok(fk) => Some(fk),
            Err(e) => {
                return V12CommandOutcome::err(
                    "invalid_params",
                    format!("cannot encode clear-history fallback key: {e}"),
                );
            }
        },
    };
    rt.terminals
        .clear_history(&tid, fallback.as_ref())
        .map(|()| V12CommandOutcome::ok(json!({})))
        .unwrap_or_else(|e| V12CommandOutcome::err("invalid_params", e))
}

pub(crate) fn handle_scroll_surface(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(tid) = resolve_tid(rt, conn, msg) else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    let delta = msg.get("delta").and_then(Value::as_i64).unwrap_or(0) as isize;
    rt.terminals
        .scroll_delta(&tid, delta)
        .map(|()| V12CommandOutcome::ok(json!({})))
        .unwrap_or_else(|e| V12CommandOutcome::err("not_found", e.to_string()))
}

pub(crate) fn handle_copy_surface(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(tid) = resolve_tid(rt, conn, msg) else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    let mode = msg.get("mode").and_then(Value::as_str).unwrap_or("screen");
    let text = match mode {
        "scrollback" => rt.terminals.plain_text(&tid),
        _ => rt.terminals.active_text(&tid),
    };
    text.map(|t| V12CommandOutcome::ok(json!({ "text": t, "mode": mode })))
        .unwrap_or_else(|e| V12CommandOutcome::err("not_found", e.to_string()))
}

pub(crate) fn handle_set_cell_pixels(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
    let w = msg
        .get("width_px")
        .or_else(|| msg.get("cell_width"))
        .and_then(Value::as_u64)
        .unwrap_or(0) as u16;
    let h = msg
        .get("height_px")
        .or_else(|| msg.get("cell_height"))
        .and_then(Value::as_u64)
        .unwrap_or(0) as u16;
    if w == 0 || h == 0 {
        return V12CommandOutcome::err("invalid_params", "width_px and height_px must be > 0");
    }
    let updated = rt.terminals.set_cell_pixels(w, h);
    let resizes: Vec<Value> = {
        let store = rt.lock_kernel();
        updated
            .into_iter()
            .filter_map(|(tid, cols, rows)| {
                let surf = store.state.tabs.values().find(|t| t.terminal_id.as_ref() == Some(&tid))
                    .map(|t| numeric_handle(t.id.as_str()))?;
                Some(json!({ "surface": surf, "cols": cols, "rows": rows, "reservation_id": Value::Null }))
            })
            .collect()
    };
    V12CommandOutcome::ok(
        json!({ "width_px": w, "height_px": h, "resizes": resizes, "failures": [] }),
    )
}

pub(crate) fn handle_get_cell_pixels(rt: &Arc<DaemonRuntime>) -> V12CommandOutcome {
    let (w, h) = rt.terminals.default_cell_pixels();
    let surfaces: Vec<Value> = {
        let store = rt.lock_kernel();
        store
            .state
            .tabs
            .values()
            .filter_map(|t| {
                let (cw, ch) = rt.terminals.terminal_cell_pixels(t.terminal_id.as_ref()?).ok()?;
                Some(json!({ "surface": numeric_handle(t.id.as_str()), "width_px": cw, "height_px": ch }))
            })
            .collect()
    };
    V12CommandOutcome::ok(json!({ "width_px": w, "height_px": h, "surfaces": surfaces }))
}

pub(crate) fn handle_vt_state_cmd(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let Some(surf_h) = msg
        .get("surface")
        .and_then(Value::as_u64)
        .or_else(|| conn.attached_surface())
    else {
        return V12CommandOutcome::err("invalid_params", "missing surface");
    };
    let Some(tid) = find_terminal_for_surface(rt, surf_h) else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    let _ = crate::compat_v12::surface_cmds::ensure_terminal_materialized(rt, &tid, None);
    match rt.terminals.vt_replay_bundle(&tid) {
        Ok(bundle) => {
            let mut ev =
                vt_state_event(surf_h, &bundle, conn.color_overrides, conn.pending_sequence);
            if let Some(map) = ev.as_object_mut() {
                map.remove("event");
            }
            V12CommandOutcome::ok(ev)
        }
        Err(e) => V12CommandOutcome::err("internal", e.to_string()),
    }
}

pub(crate) fn handle_resize_split(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let split_id = msg
        .get("split")
        .and_then(Value::as_u64)
        .or_else(|| {
            msg.get("split_id")
                .and_then(Value::as_str)
                .and_then(|s| s.strip_prefix("split_"))
                .and_then(|s| s.parse().ok())
        })
        .unwrap_or(1)
        .max(1);
    let Some(ratio) = msg.get("ratio").and_then(Value::as_f64) else {
        return V12CommandOutcome::err("invalid_params", "missing ratio");
    };
    let ratio_bps = (ratio.clamp(0.1, 0.9) * 10_000.0).round() as u16;
    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    let screen_id = match msg.get("screen").and_then(Value::as_u64) {
        Some(sh) => tx.state().find_screen_by_handle(sh),
        None => tx
            .state()
            .screen_for_split(split_id)
            .or_else(|| {
                tx.state()
                    .active_workspace
                    .as_ref()
                    .and_then(|w| tx.state().workspaces.get(w))
                    .map(|w| w.active_screen.clone())
            })
            .or_else(|| tx.state().screens.keys().next().cloned()),
    };
    let Some(screen_id) = screen_id else {
        return V12CommandOutcome::err("not_found", "screen not found");
    };
    if let Err(e) = tx.apply_kernel(KernelCommand::ResizeSplit {
        screen_id,
        split_id,
        ratio_bps,
    }) {
        return V12CommandOutcome::err(&e.code, e.message);
    }
    let token = tx.commit(rt, false);
    V12CommandOutcome::ok_committed(
        json!({
            "split": split_id, "ratio": f64::from(ratio_bps) / 10_000.0,
            "layout_revision": token.rev(),
        }),
        token,
    )
}

fn parse_grid(msg: &Value) -> (u16, u16) {
    let cols = msg.get("cols").and_then(Value::as_u64).unwrap_or(80).max(1) as u16;
    let rows = msg.get("rows").and_then(Value::as_u64).unwrap_or(24).max(1) as u16;
    (cols, rows)
}

fn resolve_tid(
    rt: &DaemonRuntime,
    conn: &V12ConnState,
    msg: &Value,
) -> Option<cmuxd_proto::TerminalId> {
    msg.get("surface")
        .and_then(Value::as_u64)
        .and_then(|s| find_terminal_for_surface(rt, s))
        .or_else(|| conn.attached_terminal())
}
