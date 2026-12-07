//! Terminal attachment, I/O, screen/scrollback, and tab lifecycle handlers for `compat_v12`.

use crate::compat_v12::attach_stream::{ActiveAttach, ByteAttachState, SnapshotAttachState};
use crate::compat_v12::helpers::{
    V12CommandOutcome, V12ConnState, default_user_cwd, extract_input_bytes, find_tab_by_handle,
    find_terminal_for_surface, resolve_surface_terminal,
};
use crate::compat_v12::tree::{V12Meta, terminal_wire_id};
use crate::runtime::DaemonRuntime;
use cmuxd_kernel::KernelCommand;
use cmuxd_proto::TerminalId;
use cmuxd_term::{
    PtySpawnSpec, deflate_history_chunks, host_snapshot_version, size_state_json,
    snapshot_ready_event, vt_state_event,
};
use serde_json::{Value, json};
use std::collections::{HashSet, VecDeque};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

const TYPED_SUBMIT_GAP: Duration = Duration::from_millis(250);
const MAX_SEND_ONCE_KEYS: usize = 4096;

static SENT_KEYS: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();

fn claim_send_key(key: &str) -> bool {
    let set = SENT_KEYS.get_or_init(|| Mutex::new(HashSet::new()));
    let mut guard = set.lock().unwrap_or_else(|e| e.into_inner());
    if guard.contains(key) {
        return false;
    }
    if guard.len() >= MAX_SEND_ONCE_KEYS {
        guard.clear();
    }
    guard.insert(key.to_string());
    true
}

pub(crate) fn handle_attach_surface(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    conn: &mut V12ConnState,
    msg: &Value,
) -> V12CommandOutcome {
    let surf_opt = msg.get("surface").and_then(Value::as_u64);
    let expected_gen = msg.get("expected_generation").and_then(Value::as_str);
    let expected_tid = msg.get("expected_terminal_id").and_then(Value::as_str);

    if let Some(gen_str) = expected_gen
        && gen_str != rt.generation.to_string()
    {
        return V12CommandOutcome::err(
            "attachment_generation_mismatch",
            "attachment_generation_mismatch",
        );
    }
    if expected_gen.is_some() != expected_tid.is_some() {
        return V12CommandOutcome::err(
            "invalid_params",
            "attachment identity requires generation and terminal together",
        );
    }

    let initial_size = match (
        msg.get("cols").and_then(Value::as_u64),
        msg.get("rows").and_then(Value::as_u64),
    ) {
        (Some(c), Some(r)) => Some((c.max(1) as u16, r.max(1) as u16)),
        (None, None) => None,
        _ => {
            return V12CommandOutcome::err(
                "invalid_params",
                "attach-surface cols and rows must be supplied together",
            );
        }
    };

    let (surf_h, tid) = match resolve_surface_terminal(rt, meta, surf_opt, expected_tid) {
        Some(pair) => pair,
        None => return V12CommandOutcome::err("not_found", "surface or terminal not found"),
    };

    // Validate expected_terminal_id agrees with the placed surface when both are supplied.
    if let Some(raw_expected) = expected_tid {
        let matches = {
            let m = meta.lock().unwrap_or_else(|e| e.into_inner());
            m.resolve_terminal(raw_expected).as_ref() == Some(&tid)
                || format!("term_{}", terminal_wire_id(&tid, &m)) == raw_expected
                || terminal_wire_id(&tid, &m) == raw_expected
        };
        if !matches {
            return V12CommandOutcome::err(
                "attachment_terminal_mismatch",
                "attachment_terminal_mismatch",
            );
        }
    }

    // Check whether caller requested GHOSTSNP snapshots and host version matches.
    let wants_snapshot = match msg.get("snapshot").and_then(Value::as_str) {
        None => false,
        Some("ghostsnp") => {
            let host_ver = host_snapshot_version();
            let req_ver = msg
                .get("snapshot_version")
                .and_then(Value::as_u64)
                .map(|v| v as u16);
            host_ver > 0 && req_ver == Some(host_ver)
        }
        Some(other) => {
            return V12CommandOutcome::err(
                "invalid_params",
                format!("invalid: unsupported snapshot encoding {other:?}"),
            );
        }
    };

    // Cleanly detach any prior attachment on this connection before opening a new one.
    if let Some(prev) = conn.active_attach.take() {
        let _ = rt.terminals.detach_view(prev.terminal_id(), prev.lease());
    }

    // If this terminal tab was recovered from durable journal state after a daemon restart
    // and does not have a live PTY in this process yet, materialize its PTY on demand.
    if let Err(err) = ensure_terminal_materialized(rt, &tid, initial_size) {
        return V12CommandOutcome::err("internal", err);
    }

    let identity = conn.sizing_identity();
    if wants_snapshot {
        let local_history = msg
            .get("snapshot_local_history")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let backlog = msg
            .get("viewer_backlog_bytes")
            .and_then(Value::as_u64)
            .map(|v| v as usize);
        let handle = match rt.terminals.attach_snapshot_stream(
            &tid,
            &identity,
            initial_size,
            local_history,
            backlog,
        ) {
            Ok(h) => h,
            Err(e) => return V12CommandOutcome::err("internal", e.to_string()),
        };

        let ready_ev = snapshot_ready_event(surf_h, &handle.initial);
        let mut pending_history = VecDeque::new();
        if let Ok(chunks) = deflate_history_chunks(&handle.initial.history) {
            pending_history.extend(chunks);
        }

        let mut reply_data = json!({ "lease": handle.lease });
        if conn.shared_sizing
            && let Some(map) = reply_data.as_object_mut()
        {
            map.insert(
                "participant".into(),
                Value::String(handle.participant.clone()),
            );
            map.insert(
                "size_state".into(),
                size_state_json(&handle.size_state, conn.open_device_kinds),
            );
        }

        conn.active_attach = Some(ActiveAttach::Snapshot(SnapshotAttachState {
            surface: surf_h,
            terminal_id: tid,
            lease: handle.lease,
            participant: handle.participant,
            last_size_generation: handle.size_state.generation,
            generation: handle.initial.generation,
            offset: handle.initial.offset,
            version: handle.initial.version,
            receiver: handle.receiver,
            gate: handle.gate,
            pending_history,
            hidden_batch: Vec::new(),
            hidden_batch_flush_at: None,
            held_scroll: None,
            last_output_at: None,
            digest_sent_at: None,
        }));
        conn.visible = true;

        let mut out = V12CommandOutcome::ok(reply_data);
        out.before_reply_events.push(ready_ev);
        return out;
    }

    // Legacy byte-replay attach.
    let handle =
        match rt
            .terminals
            .attach_byte_stream(&tid, &identity, initial_size, conn.pending_sequence)
        {
            Ok(h) => h,
            Err(e) => return V12CommandOutcome::err("internal", e.to_string()),
        };

    let vt_ev = vt_state_event(
        surf_h,
        &handle.replay,
        conn.color_overrides,
        conn.pending_sequence,
    );
    let mut reply_data = json!({ "lease": handle.lease });
    if conn.shared_sizing
        && let Some(map) = reply_data.as_object_mut()
    {
        map.insert(
            "participant".into(),
            Value::String(handle.participant.clone()),
        );
        map.insert(
            "size_state".into(),
            size_state_json(&handle.size_state, conn.open_device_kinds),
        );
    }

    conn.active_attach = Some(ActiveAttach::Byte(ByteAttachState {
        surface: surf_h,
        terminal_id: tid,
        lease: handle.lease,
        participant: handle.participant,
        last_size_generation: handle.size_state.generation,
        stream_offset: handle.stream_offset,
        receiver: handle.receiver,
    }));
    conn.visible = true;

    let mut out = V12CommandOutcome::ok(reply_data);
    out.before_reply_events.push(vt_ev);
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
    if let Some(key) = msg.get("key").and_then(Value::as_str) {
        if key.is_empty() || key.len() > 256 {
            return V12CommandOutcome::err(
                "invalid_params",
                "bad request: key must be 1 to 256 bytes",
            );
        }
        if !claim_send_key(key) {
            return if no_reply {
                V12CommandOutcome::silent()
            } else {
                V12CommandOutcome::ok(json!({}))
            };
        }
    }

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
        .or_else(|| conn.attached_terminal());

    let Some(tid) = tid else {
        return if no_reply {
            V12CommandOutcome::silent()
        } else {
            V12CommandOutcome::err("not_found", "target terminal not found")
        };
    };
    let _ = ensure_terminal_materialized(rt, &tid, None);

    let paste = msg.get("paste").and_then(Value::as_bool).unwrap_or(false);
    let submit = msg.get("submit").and_then(Value::as_bool).unwrap_or(false);
    let bytes = extract_input_bytes(msg);
    if bytes.is_none() && !submit {
        return V12CommandOutcome::err("invalid_params", "missing bytes or text");
    }

    let mut wrote_text = false;
    if let Some(ref b) = bytes
        && !b.is_empty()
    {
        wrote_text = true;
        let res = if paste {
            rt.terminals.write_paste(&tid, b)
        } else {
            rt.terminals.write(&tid, b)
        };
        if let Err(e) = res {
            return if no_reply {
                V12CommandOutcome::silent()
            } else {
                V12CommandOutcome::err("io_error", e.to_string())
            };
        }
    }
    if submit {
        if !paste && wrote_text {
            std::thread::sleep(TYPED_SUBMIT_GAP);
        }
        if let Err(e) = rt.terminals.write(&tid, b"\r") {
            return if no_reply {
                V12CommandOutcome::silent()
            } else {
                V12CommandOutcome::err("io_error", format!("submit failed after text: {e}"))
            };
        }
    }

    let _ = rt.terminals.note_size_activity(&tid, conn.client_id);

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
    let mut chords: Vec<String> = Vec::new();
    if let Some(arr) = msg.get("keys").and_then(Value::as_array) {
        for v in arr {
            if let Some(s) = v.as_str() {
                chords.push(s.to_string());
            }
        }
    } else if let Some(k) = msg.get("key").and_then(Value::as_str)
        && !k.is_empty()
    {
        chords.push(k.to_string());
    }
    if chords.is_empty() {
        return V12CommandOutcome::err("invalid_params", "missing keys");
    }
    let tid = msg
        .get("surface")
        .and_then(Value::as_u64)
        .and_then(|s| find_terminal_for_surface(rt, s))
        .or_else(|| conn.attached_terminal());
    let Some(tid) = tid else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    match rt.terminals.send_key_chords(&tid, &chords) {
        Ok(()) => {
            let _ = rt.terminals.note_size_activity(&tid, conn.client_id);
            V12CommandOutcome::ok(json!({}))
        }
        Err(e) => V12CommandOutcome::err("invalid_params", e),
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

pub(crate) fn ensure_terminal_materialized(
    rt: &Arc<DaemonRuntime>,
    tid: &TerminalId,
    initial_size: Option<(u16, u16)>,
) -> Result<(), String> {
    if rt.terminals.info(tid).is_ok() {
        return Ok(());
    }
    let meta_opt = {
        let store = rt.lock_kernel();
        store.state.terminals.get(tid).cloned()
    };
    let Some(meta) = meta_opt else {
        return Err(format!("terminal {tid} not found"));
    };
    let seed = rt
        .state_dir
        .as_deref()
        .and_then(|dir| cmuxd_term::load_persisted_restore(dir, tid));
    let (cols, rows) = initial_size
        .or_else(|| {
            seed.as_ref()
                .map(|s| (s.meta.cols.max(1), s.meta.rows.max(1)))
        })
        .unwrap_or((meta.cols.max(1), meta.rows.max(1)));
    let cwd = seed
        .as_ref()
        .and_then(|s| s.meta.cwd.as_deref())
        .filter(|p| !p.is_empty() && std::path::Path::new(p).is_dir())
        .map(ToOwned::to_owned)
        .or_else(|| {
            (!meta.cwd.is_empty() && std::path::Path::new(&meta.cwd).is_dir()).then_some(meta.cwd)
        })
        .unwrap_or_else(default_user_cwd);
    let mut spec = PtySpawnSpec {
        cwd: Some(cwd),
        cols: cols.max(1),
        rows: rows.max(1),
        ..Default::default()
    };
    if let Some(ref s) = seed {
        if s.meta.cell_width_px > 0 {
            spec.cell_width_px = s.meta.cell_width_px;
        }
        if s.meta.cell_height_px > 0 {
            spec.cell_height_px = s.meta.cell_height_px;
        }
    }
    rt.terminals
        .spawn_with_seed(Some(tid.clone()), spec, seed)
        .map(|_| ())
        .map_err(|e| e.to_string())
}

pub(crate) fn handle_read_screen(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
    let Some(surf_h) = msg.get("surface").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing surface");
    };
    let Some(tid) = find_terminal_for_surface(rt, surf_h) else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    let _ = ensure_terminal_materialized(rt, &tid, None);
    let text = match rt.terminals.active_text(&tid) {
        Ok(t) => t,
        Err(e) => return V12CommandOutcome::err("not_found", e.to_string()),
    };
    let snap = rt.terminals.snapshot(&tid).ok();
    V12CommandOutcome::ok(json!({
        "text": text,
        "cols": snap.as_ref().map(|s| s.cols).unwrap_or(80),
        "rows": snap.as_ref().map(|s| s.rows).unwrap_or(24),
        "cursor": {
            "x": snap.as_ref().map(|s| s.cursor_col).unwrap_or(0),
            "y": snap.as_ref().map(|s| s.cursor_row).unwrap_or(0),
        },
    }))
}

pub(crate) fn handle_read_scrollback(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
    let Some(surf_h) = msg.get("surface").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing surface");
    };
    let Some(tid) = find_terminal_for_surface(rt, surf_h) else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    let _ = ensure_terminal_materialized(rt, &tid, None);
    let start = msg.get("start").and_then(Value::as_u64).unwrap_or(0) as u32;
    let count_u64 = msg
        .get("count")
        .or_else(|| msg.get("limit"))
        .and_then(Value::as_u64)
        .unwrap_or(500);
    let Ok(count) = u16::try_from(count_u64) else {
        return V12CommandOutcome::err("invalid_params", "count out of range");
    };
    let page = match rt.terminals.styled_scrollback(&tid, start, count) {
        Ok(p) => p,
        Err(e) => return V12CommandOutcome::err("not_found", e.to_string()),
    };
    let rows: Vec<Value> = page
        .rows
        .into_iter()
        .enumerate()
        .map(|(row, runs)| {
            let run_vals: Vec<Value> = runs.iter().map(|r| r.to_v12_json()).collect();
            json!({ "row": row as u16, "runs": run_vals })
        })
        .collect();
    V12CommandOutcome::ok(json!({
        "rows": rows,
        "start": page.start,
        "total": page.total,
        "epoch": page.epoch,
    }))
}

pub(crate) fn handle_process_info(rt: &Arc<DaemonRuntime>, msg: &Value) -> V12CommandOutcome {
    let Some(surf_h) = msg.get("surface").and_then(Value::as_u64) else {
        return V12CommandOutcome::err("invalid_params", "missing surface");
    };
    let Some(tid) = find_terminal_for_surface(rt, surf_h) else {
        return V12CommandOutcome::err("not_found", "surface not found");
    };
    let _ = ensure_terminal_materialized(rt, &tid, None);
    let Ok((fg, spawn_cmd)) = rt.terminals.process_info(&tid) else {
        return V12CommandOutcome::err("not_found", "terminal not found");
    };
    let cwd = fg
        .foreground_cwd
        .clone()
        .or_else(|| rt.terminals.osc_state(&tid).ok().and_then(|o| o.cwd))
        .or_else(|| {
            rt.lock_kernel()
                .state
                .terminals
                .get(&tid)
                .map(|m| m.cwd.clone())
        });
    V12CommandOutcome::ok(json!({
        "pid": fg.pid,
        "command": spawn_cmd,
        "cwd": cwd.clone(),
        "foreground_cwd": fg.foreground_cwd.or(cwd),
        "foreground_pid": fg.foreground_pid,
        "foreground_executable": fg.foreground_executable,
    }))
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
