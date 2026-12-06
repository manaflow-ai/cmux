//! Terminal attachment, I/O, resize, screen/scrollback, and tab lifecycle handlers for v12.

use crate::compat_v12::helpers::{
    V12CommandOutcome, V12ConnState, extract_input_bytes, find_tab_by_handle,
    find_terminal_for_surface, resolve_surface_terminal,
};
use crate::compat_v12::tree::{V12Meta, terminal_wire_id};
use crate::runtime::DaemonRuntime;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use cmuxd_kernel::KernelCommand;
use serde_json::{Value, json};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

static LEASE_COUNTER: AtomicU64 = AtomicU64::new(1);

pub(crate) fn handle_attach_surface(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    conn: &mut V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let surf_opt = msg.get("surface").and_then(Value::as_u64);
    let expected_tid = msg.get("expected_terminal_id").and_then(Value::as_str);

    let (surf_h, tid) = match resolve_surface_terminal(rt, meta, surf_opt, expected_tid) {
        Some(pair) => pair,
        None => return V12CommandOutcome::err("not_found", "surface or terminal not found"),
    };

    if let (Some(c), Some(r)) = (
        msg.get("cols").and_then(Value::as_u64),
        msg.get("rows").and_then(Value::as_u64),
    ) {
        let _ = rt.terminals.resize(&tid, c as u16, r as u16);
    }

    let info = match rt.terminals.info(&tid) {
        Ok(i) => i,
        Err(e) => return V12CommandOutcome::err("not_found", e.to_string()),
    };
    let (replay_bytes, _) = rt
        .terminals
        .vt_replay_bytes(&tid, 256 * 1024)
        .unwrap_or_default();

    let lease_n = LEASE_COUNTER.fetch_add(1, Ordering::Relaxed);
    let lease = format!("lease-{lease_n}");
    let participant = format!("client-{lease_n}");

    conn.attached_surface = Some(surf_h);
    conn.attached_terminal = Some(tid);
    conn.attached_lease = Some(lease.clone());
    conn.visible = true;

    let mut out = V12CommandOutcome::ok(json!({
        "lease": lease,
        "participant": participant,
        "size_state": {
            "generation": 1,
            "cols": info.cols,
            "rows": info.rows,
            "reason": "latest",
            "owners": [participant],
            "policy": {
                "mode": "latest",
                "priority": [],
                "fixed": null,
            },
            "participants": [{
                "id": participant,
                "user_id": null,
                "display_name": null,
                "device_kind": "mac",
                "device_name": null,
                "device_id": null,
                "via": null,
                "viewport": { "cols": info.cols, "rows": info.rows },
                "counts_override": null,
                "counts": true,
                "priority_key": "anon:local/mac",
            }],
        }
    }));
    // `TerminalAttachment` expects `vt-state` BEFORE the attach reply so unplaced targets
    // resolve `surface` before the reply returns and before live output begins.
    out.before_reply_events.push(json!({
        "event": "vt-state",
        "surface": surf_h,
        "cols": info.cols,
        "rows": info.rows,
        "replay": B64.encode(&replay_bytes),
    }));
    out
}

pub(crate) fn handle_send_input(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let no_reply = msg
        .get("no_reply")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let tid = msg
        .get("terminal_id")
        .and_then(Value::as_str)
        .and_then(|raw| {
            meta.lock()
                .unwrap_or_else(|e| e.into_inner())
                .resolve_terminal(raw)
        })
        .or_else(|| {
            msg.get("surface")
                .and_then(Value::as_u64)
                .and_then(|s| resolve_surface_terminal(rt, meta, Some(s), None).map(|(_, t)| t))
        })
        .or_else(|| conn.attached_terminal.clone());

    let Some(tid) = tid else {
        return if no_reply {
            V12CommandOutcome::silent()
        } else {
            V12CommandOutcome::err("not_found", "target terminal not found")
        };
    };

    let Some(bytes) = extract_input_bytes(msg) else {
        return V12CommandOutcome::err("invalid_params", "missing bytes or text");
    };
    if let Err(e) = rt.terminals.write(&tid, &bytes) {
        return if no_reply {
            V12CommandOutcome::silent()
        } else {
            V12CommandOutcome::err("io_error", e.to_string())
        };
    }

    if no_reply {
        V12CommandOutcome::silent()
    } else {
        V12CommandOutcome::ok(json!({}))
    }
}

pub(crate) fn handle_send_key(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let key = msg.get("key").and_then(Value::as_str).unwrap_or("");
    let bytes: &[u8] = match key {
        "enter" | "return" => b"\r",
        "tab" => b"\t",
        "escape" | "esc" => b"\x1b",
        "backspace" => b"\x7f",
        "ctrl+c" | "c-c" => b"\x03",
        "ctrl+d" | "c-d" => b"\x04",
        other => other.as_bytes(),
    };
    let tid = msg
        .get("surface")
        .and_then(Value::as_u64)
        .and_then(|s| find_terminal_for_surface(rt, s))
        .or_else(|| conn.attached_terminal.clone());
    let Some(tid) = tid else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    match rt.terminals.write(&tid, bytes) {
        Ok(()) => V12CommandOutcome::ok(json!({})),
        Err(e) => V12CommandOutcome::err("io_error", e.to_string()),
    }
}

pub(crate) fn handle_resize_surface(
    rt: &Arc<DaemonRuntime>,
    conn: &V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let cols = msg.get("cols").and_then(Value::as_u64).unwrap_or(80) as u16;
    let rows = msg.get("rows").and_then(Value::as_u64).unwrap_or(24) as u16;
    let tid = msg
        .get("surface")
        .and_then(Value::as_u64)
        .and_then(|s| find_terminal_for_surface(rt, s))
        .or_else(|| conn.attached_terminal.clone());
    let Some(tid) = tid else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    match rt.terminals.resize(&tid, cols, rows) {
        Ok(()) => V12CommandOutcome::ok(json!({
            "accepted": true,
            "outcome": "applied",
            "cols": cols,
            "rows": rows,
        })),
        Err(e) => V12CommandOutcome::err("io_error", e.to_string()),
    }
}

pub(crate) fn handle_focus_tab(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
    let Some(surf_h) = msg.get("surface").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing surface");
    };
    let Some(tab_id) = find_tab_by_handle(rt, surf_h) else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    match rt.apply_command(KernelCommand::FocusTab { tab_id }) {
        Ok(_) => V12CommandOutcome::ok_mutating(json!({})),
        Err(e) => V12CommandOutcome::err(&e.code, e.message),
    }
}

pub(crate) fn handle_rename_tab(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
    let Some(surf_h) = msg.get("surface").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing surface");
    };
    let title = msg
        .get("name")
        .or_else(|| msg.get("title"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let Some(tab_id) = find_tab_by_handle(rt, surf_h) else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    match rt.apply_command(KernelCommand::RenameTab { tab_id, title }) {
        Ok(_) => V12CommandOutcome::ok_mutating(json!({})),
        Err(e) => V12CommandOutcome::err(&e.code, e.message),
    }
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
            if let Some(s) = v.as_u64() {
                handles.push(s);
            }
        }
    }
    let mut closed = Vec::new();
    let mut ended_terms = Vec::new();
    for h in handles {
        if let Some(tid) = find_terminal_for_surface(rt, h) {
            let wire_id = {
                let m = meta.lock().unwrap_or_else(|e| e.into_inner());
                terminal_wire_id(&tid, &m)
            };
            let _ = rt.terminals.close(&tid);
            let _ = rt.apply_command(KernelCommand::CloseTerminal {
                terminal_id: tid,
                exit_code: None,
            });
            ended_terms.push(json!({
                "terminal_id": wire_id,
                "terminal_incarnation": "1",
            }));
        }
        if let Some(tab_id) = find_tab_by_handle(rt, h)
            && rt.apply_command(KernelCommand::CloseTab { tab_id }).is_ok()
        {
            closed.push(h);
        }
    }
    V12CommandOutcome::ok_mutating(json!({
        "closed": closed,
        "terminals": ended_terms,
        "resource_revision": rt.workspace_revision(),
        "replayed": false,
    }))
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
    let exit_code = rt.terminals.close(&tid).ok().flatten();
    let _ = rt.apply_command(KernelCommand::CloseTerminal {
        terminal_id: tid,
        exit_code,
    });
    V12CommandOutcome::ok_mutating(json!({ "exit_code": exit_code }))
}

pub(crate) fn handle_read_screen(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
    let Some(surf_h) = msg.get("surface").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing surface");
    };
    let Some(tid) = find_terminal_for_surface(rt, surf_h) else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    match rt.terminals.snapshot(&tid) {
        Ok(snap) => V12CommandOutcome::ok(json!({
            "text": snap.lines.join("\n"),
            "cols": snap.cols,
            "rows": snap.rows,
            "cursor": { "x": snap.cursor_col, "y": snap.cursor_row },
        })),
        Err(e) => V12CommandOutcome::err("not_found", e.to_string()),
    }
}

pub(crate) fn handle_read_scrollback(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
    let Some(surf_h) = msg.get("surface").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing surface");
    };
    let Some(tid) = find_terminal_for_surface(rt, surf_h) else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    let limit = msg.get("limit").and_then(Value::as_u64).unwrap_or(500) as usize;
    let lines = rt
        .terminals
        .scrollback_tail(&tid, limit)
        .unwrap_or_default();
    let total = lines.len();
    let rows: Vec<Value> = lines
        .into_iter()
        .map(|text| json!({ "runs": [{ "text": text }] }))
        .collect();
    V12CommandOutcome::ok(json!({ "rows": rows, "start": 0, "total": total }))
}

pub(crate) fn handle_last_command(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
    let Some(surf_h) = msg.get("surface").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing surface");
    };
    let Some(tid) = find_terminal_for_surface(rt, surf_h) else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    let osc = rt.terminals.osc_state(&tid).unwrap_or_default();
    V12CommandOutcome::ok(json!({
        "exit_code": osc.last_command_exit,
        "prompt_count": osc.prompt_count,
    }))
}

pub(crate) fn handle_list_notifications(rt: &Arc<DaemonRuntime>) -> V12CommandOutcome {
    let mut notes = Vec::new();
    for info in rt.terminals.list() {
        if let Ok(osc) = rt.terminals.osc_state(&info.terminal_id) {
            for n in osc.notifications {
                notes.push(json!({
                    "source": "terminal",
                    "title": n.title,
                    "body": n.body,
                    "ts_ms": n.ts_ms,
                }));
            }
        }
    }
    V12CommandOutcome::ok(json!({ "notifications": notes }))
}
