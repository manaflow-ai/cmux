//! Unified connection server handling BOTH native `cmuxd v2` RPC frames AND `CmuxNextDaemon` v12
//! (`cmd` / `cmux.protocol/2` + binary `0xFF` `attach-frames-v1` + GHOSTSNP snapshots) on one Unix socket.

pub mod attach_stream;
pub mod commands;
pub mod dock_cmds;
pub mod helpers;
pub mod ordered_tx;
pub mod projections;
pub mod sizing_cmds;
pub mod surface_cmds;
pub mod tree;
pub mod workspace_cmds;

pub use cmuxd_term::encode_attach_output_frame;

use crate::compat_v12::attach_stream::{
    handle_tap_event, run_snapshot_maintenance, send_one_idle_history_chunk,
};
use crate::compat_v12::commands::{dispatch_protocol_v2_op, dispatch_v12_command};
use crate::compat_v12::helpers::{V12ConnState, find_surface_for_terminal};
use crate::compat_v12::tree::{V12Meta, build_tab_changed_event};
use crate::runtime::DaemonRuntime;
use cmuxd_conversations::{ConversationManager, ConversationWireEvent};
use cmuxd_proto::{MAX_FRAME_BYTES, Request, Response, StreamFrame, decode_json_line};
use cmuxd_rpc::{RpcContext, RpcRouter, write_json_line};
use cmuxd_term::{TerminalMetaEvent, TerminalSizingState, size_state_json};
use serde_json::{Value, json};
use std::io;
use std::sync::{Arc, Mutex};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, BufReader};
use tokio::sync::watch;

/// Serve one local IPC connection, auto-detecting native `cmuxd v2` vs `CmuxNextDaemon` v12 frames.
pub async fn serve_unified_connection<S>(
    stream: S,
    rt: Arc<DaemonRuntime>,
    router: Arc<RpcRouter>,
    meta: Arc<Mutex<V12Meta>>,
    ctx: RpcContext,
    shutdown_tx: watch::Sender<bool>,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send,
{
    let (read_half, mut write_half) = tokio::io::split(stream);
    let mut reader = BufReader::new(read_half);
    let registered_id = rt.clients.register_unix();
    let mut conn = V12ConnState {
        registered_client_id: registered_id,
        ..Default::default()
    };
    let mut meta_rx = rt.terminals.subscribe_meta();
    let mut size_rx = rt.terminals.subscribe_size_state();
    let mut conv_rx = rt.conversations.subscribe();
    let mut detached_rx = rt.clients.subscribe_detached();
    let mut tree_rx = V12Meta::lock(&meta).subscribe_tree();
    let mut raw = Vec::new();

    let loop_res = run_connection_loop(
        &mut reader,
        &mut write_half,
        &rt,
        &router,
        &meta,
        &ctx,
        &mut conn,
        &mut meta_rx,
        &mut size_rx,
        &mut conv_rx,
        &mut detached_rx,
        &mut tree_rx,
        &mut raw,
        &shutdown_tx,
    )
    .await;

    rt.conversations.disconnect_client(conn.client_id);
    rt.clients.unregister(registered_id);
    // Release any active shared-sizing lease on socket disconnect so dead viewers never pin grids.
    if let Some(attach) = conn.active_attach.take() {
        let _ = rt
            .terminals
            .detach_view(attach.terminal_id(), attach.lease());
    }
    loop_res
}

#[allow(clippy::too_many_arguments)]
async fn run_connection_loop<R, W>(
    reader: &mut BufReader<R>,
    write_half: &mut W,
    rt: &Arc<DaemonRuntime>,
    router: &Arc<RpcRouter>,
    meta: &Arc<Mutex<V12Meta>>,
    ctx: &RpcContext,
    conn: &mut V12ConnState,
    meta_rx: &mut tokio::sync::broadcast::Receiver<TerminalMetaEvent>,
    size_rx: &mut tokio::sync::broadcast::Receiver<cmuxd_term::TerminalSizeStateEvent>,
    conv_rx: &mut tokio::sync::broadcast::Receiver<ConversationWireEvent>,
    detached_rx: &mut tokio::sync::broadcast::Receiver<u64>,
    tree_rx: &mut watch::Receiver<u64>,
    raw: &mut Vec<u8>,
    shutdown_tx: &watch::Sender<bool>,
) -> io::Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    loop {
        let maint_deadline = conn
            .active_attach
            .as_ref()
            .and_then(|a| a.next_maintenance_deadline());
        let has_idle_history = conn
            .active_attach
            .as_ref()
            .is_some_and(|a| a.has_idle_history_chunk());
        let has_attach = conn.active_attach.is_some();
        let wants_size = conn.shared_sizing && has_attach;

        tokio::select! {
            biased;
            read_res = reader.read_until(b'\n', raw) => {
                let n = read_res?;
                if n == 0 {
                    break;
                }
                let line_buf = std::mem::take(raw);
                if line_buf.len() > MAX_FRAME_BYTES {
                    return Err(io::Error::new(io::ErrorKind::InvalidData, "frame exceeds MAX_FRAME_BYTES"));
                }
                if line_buf.iter().all(|b| b.is_ascii_whitespace()) {
                    continue;
                }
                if handle_incoming_line(
                    &line_buf, rt, router, meta, ctx, conn, tree_rx, write_half, shutdown_tx
                ).await? {
                    break;
                }
            }
            ev = recv_active_attach(&conn.active_attach), if has_attach => {
                if let Some(ev) = ev
                    && let Some(attach) = conn.active_attach.as_mut()
                {
                    let ended = handle_tap_event(
                        attach,
                        ev,
                        &rt.terminals,
                        conn.attach_frames_v1,
                        conn.color_overrides,
                        conn.pending_sequence,
                        write_half,
                    ).await?;
                    if ended
                        && let Some(old) = conn.active_attach.take()
                    {
                        let _ = rt.terminals.detach_view(old.terminal_id(), old.lease());
                    }
                }
            }
            _ = sleep_until_opt(maint_deadline), if maint_deadline.is_some() => {
                if let Some(attach) = conn.active_attach.as_mut() {
                    run_snapshot_maintenance(attach, &rt.terminals, conn.attach_frames_v1, write_half).await?;
                }
            }
            sz_res = size_rx.recv(), if wants_size => {
                if let Ok(sz_ev) = sz_res {
                    let emit_surf = conn.active_attach.as_mut().and_then(|attach| {
                        (attach.terminal_id() == &sz_ev.terminal_id
                            && attach.should_emit_size_generation(sz_ev.state.generation))
                        .then_some(attach.surface())
                    });
                    if let Some(surface) = emit_surf {
                        let line = size_state_event(surface, &sz_ev.state, conn);
                        write_json_line(write_half, &line).await?;
                    }
                }
            }
            meta_res = meta_rx.recv(), if conn.tree_sub.is_subscribed() => {
                if let Ok(ev) = meta_res {
                    if tree_rx.has_changed().unwrap_or(false) {
                        flush_tree_if_newer(rt, meta, conn, tree_rx, write_half).await?;
                    }
                    write_meta_event(rt, meta, &ev, write_half).await?;
                }
            }
            conv_res = conv_rx.recv() => {
                if let Ok(ev) = conv_res {
                    if let ConversationWireEvent::UnbindParticipant { ref participant } = ev
                        && conn.principal == *participant
                    {
                        break;
                    }
                    if conn.tree_sub.is_subscribed()
                        && let Some(frame) = ConversationManager::format_event_for_subscriber(
                            &ev,
                            &conn.principal,
                            conn.conversation_draft_events,
                        )
                    {
                        write_json_line(write_half, &frame).await?;
                    }
                }
            }
            det_res = detached_rx.recv(), if conn.tree_sub.is_subscribed() => {
                if let Ok(detached_id) = det_res
                    && detached_id != conn.registered_client_id
                {
                    let line = json!({
                        "event": "client-detached",
                        "client": detached_id,
                        "client_id": detached_id,
                    });
                    write_json_line(write_half, &line).await?;
                }
            }
            tree_res = tree_rx.changed(), if conn.tree_sub.is_subscribed() => {
                if tree_res.is_ok() {
                    flush_tree_if_newer(rt, meta, conn, tree_rx, write_half).await?;
                }
            }
            _ = tokio::task::yield_now(), if has_idle_history => {
                if let Some(attach) = conn.active_attach.as_mut() {
                    send_one_idle_history_chunk(attach, write_half).await?;
                }
            }
        }
    }
    Ok(())
}

async fn recv_active_attach(
    attach: &Option<attach_stream::ActiveAttach>,
) -> Option<cmuxd_term::TapEvent> {
    match attach {
        Some(a) => Some(a.recv().await),
        None => std::future::pending().await,
    }
}

async fn sleep_until_opt(deadline: Option<std::time::Instant>) {
    match deadline {
        Some(inst) => tokio::time::sleep_until(tokio::time::Instant::from_std(inst)).await,
        None => std::future::pending().await,
    }
}

async fn flush_tree_if_newer<W: AsyncWrite + Unpin>(
    rt: &DaemonRuntime,
    meta: &Mutex<V12Meta>,
    conn: &mut V12ConnState,
    tree_rx: &mut watch::Receiver<u64>,
    write_half: &mut W,
) -> io::Result<()> {
    let _ = tree_rx.borrow_and_update();
    if let Some(ev) = conn.tree_sub.prepare_if_newer(rt, meta) {
        write_json_line(write_half, &ev).await?;
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn handle_incoming_line<W: AsyncWrite + Unpin>(
    raw: &[u8],
    rt: &Arc<DaemonRuntime>,
    router: &Arc<RpcRouter>,
    meta: &Arc<Mutex<V12Meta>>,
    ctx: &RpcContext,
    conn: &mut V12ConnState,
    tree_rx: &mut watch::Receiver<u64>,
    write_half: &mut W,
    shutdown_tx: &watch::Sender<bool>,
) -> io::Result<bool> {
    let Ok(val) = serde_json::from_slice::<Value>(raw) else {
        let err = Response::err(
            "",
            cmuxd_proto::ErrorEnvelope::invalid_params("malformed JSON request frame"),
        );
        write_json_line(write_half, &err).await?;
        return Ok(false);
    };

    if val.get("protocol").and_then(Value::as_str) == Some("cmux.protocol/2") {
        let (resp, tree_commit) = dispatch_protocol_v2_op(rt, meta, conn, &val);
        write_json_line(write_half, &resp).await?;
        if tree_commit.is_some() {
            flush_tree_if_newer(rt, meta, conn, tree_rx, write_half).await?;
        }
        return Ok(false);
    }

    if let Some(cmd_name) = val.get("cmd").and_then(Value::as_str) {
        let id = val.get("id").cloned().unwrap_or_else(|| json!(0));
        let outcome = dispatch_v12_command(rt, meta, conn, &val);
        for ev in outcome.before_reply_events {
            write_json_line(write_half, &ev).await?;
        }
        if let Some(mut reply) = outcome.reply {
            if let Some(obj) = reply.as_object_mut() {
                obj.insert("id".into(), id);
            }
            write_json_line(write_half, &reply).await?;
        }
        for ev in outcome.initial_events {
            write_json_line(write_half, &ev).await?;
        }
        if cmd_name == "subscribe" {
            let _ = tree_rx.borrow_and_update();
        }
        if outcome.tree_commit.is_some() {
            flush_tree_if_newer(rt, meta, conn, tree_rx, write_half).await?;
        }
        if outcome.shutdown_requested {
            let _ = shutdown_tx.send(true);
            return Ok(true);
        }
        return Ok(false);
    }

    if let Ok(req) = decode_json_line::<Request>(raw) {
        let resp = router.dispatch(ctx.clone(), req).await;
        write_json_line(write_half, &resp).await?;
    } else if let Ok(StreamFrame::Request(req)) = decode_json_line::<StreamFrame>(raw) {
        let resp = router.dispatch(ctx.clone(), req).await;
        write_json_line(write_half, &StreamFrame::Response(resp)).await?;
    } else {
        let err = Response::err(
            "",
            cmuxd_proto::ErrorEnvelope::invalid_params("unrecognized JSON request frame"),
        );
        write_json_line(write_half, &err).await?;
    }
    Ok(false)
}

fn size_state_event(surface: u64, state: &TerminalSizingState, conn: &V12ConnState) -> Value {
    let mut ev = json!({
        "event": "size-state",
        "surface": surface,
        "state": size_state_json(state, conn.open_device_kinds),
    });
    if let Some(ref attach) = conn.active_attach
        && attach.surface() == surface
        && state.participant(attach.participant()).is_some()
        && let Some(map) = ev.as_object_mut()
    {
        map.insert(
            "self_participant".into(),
            Value::String(attach.participant().to_string()),
        );
    }
    ev
}

async fn write_meta_event<W: AsyncWrite + Unpin>(
    rt: &DaemonRuntime,
    meta: &Arc<Mutex<V12Meta>>,
    ev: &TerminalMetaEvent,
    write_half: &mut W,
) -> io::Result<()> {
    let payload = match ev {
        TerminalMetaEvent::TitleChanged { terminal_id, title } => {
            find_surface_for_terminal(rt, terminal_id).map(|surf| {
                json!({
                    "event": "title-changed",
                    "surface": surf,
                    "text": title,
                    "title": title,
                })
            })
        }
        TerminalMetaEvent::CwdChanged { terminal_id, cwd } => {
            if let Some(clean) = cmuxd_term::sanitize_cwd_candidate(cwd) {
                {
                    let mut store = rt.lock_kernel();
                    store
                        .state
                        .sync_terminal_runtime(terminal_id, Some(&clean), 0, 0, None);
                }
                V12Meta::lock(meta).note_working_dir(&clean);
            }
            build_tab_changed_event(rt, meta, terminal_id)
        }
        TerminalMetaEvent::Notification {
            terminal_id,
            notification,
        } => {
            let surf = find_surface_for_terminal(rt, terminal_id);
            Some(json!({
                "event": "notification",
                "source": "terminal",
                "surface": surf,
                "title": notification.title,
                "body": notification.body,
                "level": "info",
                "desktop": true,
            }))
        }
        TerminalMetaEvent::Bell { terminal_id } => {
            find_surface_for_terminal(rt, terminal_id).map(|surf| {
                json!({
                    "event": "bell",
                    "surface": surf,
                })
            })
        }
        TerminalMetaEvent::Resized {
            terminal_id,
            cols,
            rows,
        } => find_surface_for_terminal(rt, terminal_id).map(|surf| {
            json!({
                "event": "surface-resized",
                "surface": surf,
                "cols": cols,
                "rows": rows,
            })
        }),
        TerminalMetaEvent::Exited {
            terminal_id,
            exit_code,
        } => find_surface_for_terminal(rt, terminal_id).map(|surf| {
            json!({
                "event": "surface-exited",
                "surface": surf,
                "exit_code": exit_code,
            })
        }),
        _ => None,
    };
    if let Some(msg) = payload {
        write_json_line(write_half, &msg).await?;
    }
    Ok(())
}
