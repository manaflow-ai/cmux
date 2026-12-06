//! Unified connection server handling BOTH native `cmuxd v2` RPC frames AND `CmuxNextDaemon` v12
//! (`cmd` / `cmux.protocol/2` + binary `0xFF` `attach-frames-v1` PTY streaming) on one Unix socket.

pub mod commands;
pub mod helpers;
pub mod projections;
pub mod surface_cmds;
pub mod tree;

use crate::compat_v12::commands::{dispatch_protocol_v2_op, dispatch_v12_command};
use crate::compat_v12::helpers::{V12ConnState, find_surface_for_terminal};
use crate::compat_v12::tree::{V12Meta, build_daemon_tree};
use crate::runtime::DaemonRuntime;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use cmuxd_proto::{MAX_FRAME_BYTES, Request, Response, StreamFrame, decode_json_line};
use cmuxd_rpc::{RpcContext, RpcRouter, write_json_line};
use cmuxd_term::{TerminalMetaEvent, TerminalOutputChunk};
use serde_json::{Value, json};
use std::io;
use std::sync::{Arc, Mutex};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::sync::watch;

/// Encode one `attach-frames-v1` 16-byte little-endian binary OUTPUT frame (`0xFF`, kind=1).
pub fn encode_attach_output_frame(stream: u16, first_byte_offset: u64, payload: &[u8]) -> Vec<u8> {
    let mut frame = Vec::with_capacity(16 + payload.len());
    frame.push(0xFF);
    frame.push(1);
    frame.extend_from_slice(&stream.to_le_bytes());
    frame.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    frame.extend_from_slice(&first_byte_offset.to_le_bytes());
    frame.extend_from_slice(payload);
    frame
}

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
    let mut conn = V12ConnState::default();
    let mut out_rx = rt.terminals.subscribe();
    let mut meta_rx = rt.terminals.subscribe_meta();
    let mut tree_rx = meta
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .tree_notify
        .subscribe();
    let mut raw = Vec::new();

    loop {
        tokio::select! {
            read_res = reader.read_until(b'\n', &mut raw) => {
                let n = read_res?;
                if n == 0 {
                    break;
                }
                let line_buf = std::mem::take(&mut raw);
                if line_buf.len() > MAX_FRAME_BYTES {
                    return Err(io::Error::new(io::ErrorKind::InvalidData, "frame exceeds MAX_FRAME_BYTES"));
                }
                if line_buf.iter().all(|b| b.is_ascii_whitespace()) {
                    continue;
                }
                let stop = handle_incoming_line(
                    &line_buf, &rt, &router, &meta, &ctx, &mut conn, &mut write_half, &shutdown_tx
                ).await?;
                if stop {
                    break;
                }
            }
            chunk_res = out_rx.recv(), if conn.attached_terminal.is_some() => {
                if let Ok(chunk) = chunk_res {
                    write_attached_chunk(&conn, &chunk, &mut write_half).await?;
                }
            }
            meta_res = meta_rx.recv(), if conn.subscribed || conn.attached_terminal.is_some() => {
                if let Ok(ev) = meta_res {
                    write_meta_event(&rt, &conn, &ev, &mut write_half).await?;
                }
            }
            kev_res = tree_rx.recv(), if conn.subscribed => {
                if kev_res.is_ok() {
                    let tree = build_daemon_tree(&rt, &meta);
                    let line = json!({ "event": "tree-changed", "tree": tree });
                    write_json_line(&mut write_half, &line).await?;
                }
            }
        }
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

    // 1. `cmux.protocol/2` resource envelope
    if val.get("protocol").and_then(Value::as_str) == Some("cmux.protocol/2") {
        let resp = dispatch_protocol_v2_op(rt, meta, &val);
        write_json_line(write_half, &resp).await?;
        return Ok(false);
    }

    // 2. `CmuxNextDaemon` v12 envelope (`{"id": <u64>, "cmd": "..."}`)
    if val.get("cmd").and_then(Value::as_str).is_some() {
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
        if outcome.tree_changed {
            meta.lock()
                .unwrap_or_else(|e| e.into_inner())
                .notify_tree_changed();
        }
        if outcome.shutdown_requested {
            let _ = shutdown_tx.send(true);
            return Ok(true);
        }
        return Ok(false);
    }

    // 3. Native `cmuxd v2` RPC (`Request` or `StreamFrame::Request`)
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

async fn write_attached_chunk<W: AsyncWrite + Unpin>(
    conn: &V12ConnState,
    chunk: &TerminalOutputChunk,
    write_half: &mut W,
) -> io::Result<()> {
    if conn.attached_terminal.as_ref() != Some(&chunk.terminal_id) {
        return Ok(());
    }
    if conn.attach_frames_v1 {
        let first_offset = chunk.offset.saturating_sub(chunk.bytes.len() as u64);
        let frame = encode_attach_output_frame(0, first_offset, &chunk.bytes);
        write_half.write_all(&frame).await?;
        write_half.flush().await
    } else {
        let line = json!({
            "event": "output",
            "surface": conn.attached_surface,
            "data": B64.encode(&chunk.bytes),
        });
        write_json_line(write_half, &line).await
    }
}

async fn write_meta_event<W: AsyncWrite + Unpin>(
    rt: &DaemonRuntime,
    conn: &V12ConnState,
    ev: &TerminalMetaEvent,
    write_half: &mut W,
) -> io::Result<()> {
    if !conn.subscribed {
        if let TerminalMetaEvent::Exited { terminal_id, .. } = ev
            && conn.attached_terminal.as_ref() == Some(terminal_id)
        {
            let line = json!({
                "event": "detached",
                "surface": conn.attached_surface,
                "reason": "exited",
            });
            write_json_line(write_half, &line).await?;
        }
        return Ok(());
    }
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
            find_surface_for_terminal(rt, terminal_id).map(|surf| {
                json!({
                    "event": "tab-changed",
                    "surface": surf,
                    "cwd": cwd,
                })
            })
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
