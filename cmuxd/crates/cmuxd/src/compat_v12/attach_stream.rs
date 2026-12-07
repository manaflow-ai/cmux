//! Per-connection terminal attach stream pump for `compat_v12`.
//!
//! Handles BOTH legacy byte-replay (`vt-state` / `resized` / `attach-frames-v1` / `overflow`)
//! AND GHOSTSNP snapshot (`snapshot` READY + raw-DEFLATE `history` / `LocalReady` /
//! `set-attach-visibility` 1s wall-clock batching / `snapshot-request` / 2s idle `digest`) modes.

use crate::runtime::DaemonRuntime;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use cmuxd_proto::TerminalId;
use cmuxd_rpc::write_json_line;
use cmuxd_term::{
    AttachFrame, AttachTapReceiver, DeflatedHistoryChunk, HIDDEN_BATCH_MAX_BYTES,
    SNAPSHOT_DIGEST_IDLE, SnapshotGate, SnapshotRequestOutcome, TapEvent, TerminalColors,
    colors_changed_event, deflate_history_chunks, encode_attach_output_frame, overflow_event,
    resized_event, snapshot_history_event, snapshot_local_ready_event, snapshot_ready_event,
};
use serde_json::json;
use std::collections::VecDeque;
use std::io;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncWrite, AsyncWriteExt};

pub struct ByteAttachState {
    pub surface: u64,
    pub terminal_id: TerminalId,
    pub lease: String,
    pub participant: String,
    pub last_size_generation: u64,
    pub stream_offset: u64,
    pub receiver: AttachTapReceiver,
}

pub struct SnapshotAttachState {
    pub surface: u64,
    pub terminal_id: TerminalId,
    pub lease: String,
    pub participant: String,
    pub last_size_generation: u64,
    pub generation: u64,
    pub offset: u64,
    pub version: u16,
    pub receiver: AttachTapReceiver,
    pub gate: SnapshotGate,
    pub pending_history: VecDeque<DeflatedHistoryChunk>,
    pub hidden_batch: Vec<u8>,
    pub hidden_batch_flush_at: Option<Instant>,
    pub held_scroll: Option<cmuxd_term::ScrollPosition>,
    pub last_output_at: Option<Instant>,
    pub digest_sent_at: Option<(u64, u64)>,
}

pub enum ActiveAttach {
    Byte(ByteAttachState),
    Snapshot(SnapshotAttachState),
}

impl ActiveAttach {
    pub fn surface(&self) -> u64 {
        match self {
            Self::Byte(b) => b.surface,
            Self::Snapshot(s) => s.surface,
        }
    }

    pub fn terminal_id(&self) -> &TerminalId {
        match self {
            Self::Byte(b) => &b.terminal_id,
            Self::Snapshot(s) => &s.terminal_id,
        }
    }

    pub fn lease(&self) -> &str {
        match self {
            Self::Byte(b) => &b.lease,
            Self::Snapshot(s) => &s.lease,
        }
    }

    pub fn participant(&self) -> &str {
        match self {
            Self::Byte(b) => &b.participant,
            Self::Snapshot(s) => &s.participant,
        }
    }

    pub fn should_emit_size_generation(&mut self, generation: u64) -> bool {
        let last = match self {
            Self::Byte(b) => &mut b.last_size_generation,
            Self::Snapshot(s) => &mut s.last_size_generation,
        };
        if generation > *last {
            *last = generation;
            true
        } else {
            false
        }
    }

    pub fn set_visible(&self, visible: bool) -> bool {
        match self {
            Self::Byte(_) => false,
            Self::Snapshot(s) => {
                s.gate.set_visible(visible);
                true
            }
        }
    }

    pub fn request_snapshot(&self, request_id: Option<String>) -> Option<SnapshotRequestOutcome> {
        match self {
            Self::Byte(_) => None,
            Self::Snapshot(s) => Some(s.gate.request_snapshot(Instant::now(), request_id)),
        }
    }

    pub async fn recv(&self) -> TapEvent {
        match self {
            Self::Byte(b) => b.receiver.recv().await,
            Self::Snapshot(s) => s.receiver.recv().await,
        }
    }

    /// True if snapshot mode has queued low-priority history chunks ready while tap is idle.
    pub fn has_idle_history_chunk(&self) -> bool {
        match self {
            Self::Byte(_) => false,
            Self::Snapshot(s) => !s.pending_history.is_empty() && s.receiver.is_idle(),
        }
    }

    /// Next maintenance deadline (hidden batch 1s flush, deferred snapshot-request, or 2s idle digest).
    pub fn next_maintenance_deadline(&self) -> Option<Instant> {
        let Self::Snapshot(s) = self else {
            return None;
        };
        let now = Instant::now();
        let mut earliest: Option<Instant> = None;
        let mut consider = |t: Instant| {
            earliest = Some(match earliest {
                Some(cur) => cur.min(t),
                None => t,
            });
        };
        if s.gate.take_due_request(now) {
            return Some(now);
        }
        if let Some(d) = s.gate.next_deferred_deadline() {
            consider(d);
        }
        if !s.hidden_batch.is_empty() {
            if !s.gate.is_hidden() {
                return Some(now);
            }
            consider(
                s.hidden_batch_flush_at
                    .unwrap_or_else(|| now + duration_until_next_wall_second()),
            );
        }
        if s.held_scroll.is_some() && !s.gate.is_hidden() {
            return Some(now);
        }
        if s.hidden_batch.is_empty()
            && s.pending_history.is_empty()
            && s.digest_sent_at != Some((s.generation, s.offset))
            && let Some(last) = s.last_output_at
        {
            consider(last + SNAPSHOT_DIGEST_IDLE);
        }
        earliest
    }
}

/// Handle one popped `TapEvent`. Returns `true` if the attachment ended and should be cleared.
pub async fn handle_tap_event<W: AsyncWrite + Unpin>(
    attach: &mut ActiveAttach,
    ev: TapEvent,
    rt: &DaemonRuntime,
    attach_frames_v1: bool,
    color_overrides: bool,
    pending_sequence: bool,
    write_half: &mut W,
) -> io::Result<bool> {
    match attach {
        ActiveAttach::Byte(b) => {
            handle_byte_event(
                b,
                ev,
                attach_frames_v1,
                color_overrides,
                pending_sequence,
                write_half,
            )
            .await
        }
        ActiveAttach::Snapshot(s) => {
            handle_snapshot_event(s, ev, rt, attach_frames_v1, write_half).await
        }
    }
}

async fn handle_byte_event<W: AsyncWrite + Unpin>(
    b: &mut ByteAttachState,
    ev: TapEvent,
    attach_frames_v1: bool,
    color_overrides: bool,
    pending_sequence: bool,
    write_half: &mut W,
) -> io::Result<bool> {
    match ev {
        TapEvent::Frame(AttachFrame::Output(bytes)) => {
            let first = b.stream_offset;
            b.stream_offset = b.stream_offset.saturating_add(bytes.len() as u64);
            if attach_frames_v1 {
                let frame = encode_attach_output_frame(0, first, &bytes);
                write_half.write_all(&frame).await?;
                write_half.flush().await?;
            } else {
                let line = json!({
                    "event": "output",
                    "surface": b.surface,
                    "data": B64.encode(&bytes),
                });
                write_json_line(write_half, &line).await?;
            }
            Ok(false)
        }
        TapEvent::Frame(AttachFrame::OutputWithColors { output, colors }) => {
            b.stream_offset = b.stream_offset.saturating_add(output.len() as u64);
            let line = json!({
                "event": "output",
                "surface": b.surface,
                "data": B64.encode(&output),
                "colors": colors.to_v12_json(color_overrides),
            });
            write_json_line(write_half, &line).await?;
            Ok(false)
        }
        TapEvent::Frame(AttachFrame::ColorsChanged(colors)) => {
            let line = colors_changed_event(b.surface, &colors, color_overrides);
            write_json_line(write_half, &line).await?;
            Ok(false)
        }
        TapEvent::Frame(AttachFrame::Resized(replay)) => {
            let line = resized_event(b.surface, &replay, color_overrides, pending_sequence);
            write_json_line(write_half, &line).await?;
            Ok(false)
        }
        TapEvent::Frame(AttachFrame::ScrollChanged(pos)) => {
            let line = json!({
                "event": "scroll-changed",
                "surface": b.surface,
                "offset": pos.offset,
                "at_bottom": pos.at_bottom,
            });
            write_json_line(write_half, &line).await?;
            Ok(false)
        }
        TapEvent::Frame(AttachFrame::LocalReady(_)) => Ok(false),
        TapEvent::Frame(AttachFrame::Exited) | TapEvent::Closed => {
            let line = json!({
                "event": "detached",
                "surface": b.surface,
                "reason": "exited",
            });
            write_json_line(write_half, &line).await?;
            Ok(true)
        }
        TapEvent::Overflow => {
            write_json_line(write_half, &overflow_event(b.surface)).await?;
            Ok(true)
        }
        TapEvent::NeedsSnapshot => Ok(false),
    }
}

async fn handle_snapshot_event<W: AsyncWrite + Unpin>(
    s: &mut SnapshotAttachState,
    ev: TapEvent,
    rt: &DaemonRuntime,
    attach_frames_v1: bool,
    write_half: &mut W,
) -> io::Result<bool> {
    match ev {
        TapEvent::Frame(AttachFrame::Output(bytes)) => {
            if s.gate.is_hidden() {
                if s.hidden_batch.is_empty() {
                    s.hidden_batch_flush_at =
                        Some(Instant::now() + duration_until_next_wall_second());
                }
                s.hidden_batch.extend_from_slice(&bytes);
                if s.hidden_batch.len() >= HIDDEN_BATCH_MAX_BYTES {
                    flush_snapshot_hidden_batch(s, attach_frames_v1, write_half).await?;
                }
            } else {
                write_snapshot_output(s, &bytes, None, attach_frames_v1, write_half).await?;
            }
            Ok(false)
        }
        TapEvent::Frame(AttachFrame::OutputWithColors { output, colors }) => {
            flush_snapshot_hidden_batch(s, attach_frames_v1, write_half).await?;
            write_snapshot_output(s, &output, Some(&colors), attach_frames_v1, write_half).await?;
            Ok(false)
        }
        TapEvent::Frame(AttachFrame::ColorsChanged(colors)) => {
            flush_snapshot_hidden_batch(s, attach_frames_v1, write_half).await?;
            let line = colors_changed_event(s.surface, &colors, true);
            write_json_line(write_half, &line).await?;
            Ok(false)
        }
        TapEvent::Frame(AttachFrame::LocalReady(lr)) => {
            flush_snapshot_hidden_batch(s, attach_frames_v1, write_half).await?;
            if s.pending_history.is_empty() && s.offset == lr.offset {
                let line = snapshot_local_ready_event(s.surface, &lr);
                write_json_line(write_half, &line).await?;
                s.generation = lr.generation;
                s.offset = lr.offset;
                s.version = lr.version;
                s.last_output_at = None;
                s.digest_sent_at = None;
                s.gate.mark_snapshot_sent(Instant::now());
            } else {
                send_fresh_snapshot(s, rt, write_half).await?;
            }
            Ok(false)
        }
        TapEvent::Frame(AttachFrame::ScrollChanged(pos)) => {
            if s.gate.is_hidden() {
                s.held_scroll = Some(pos);
            } else {
                let line = json!({
                    "event": "scroll-changed",
                    "surface": s.surface,
                    "offset": pos.offset,
                    "at_bottom": pos.at_bottom,
                });
                write_json_line(write_half, &line).await?;
            }
            Ok(false)
        }
        TapEvent::Frame(AttachFrame::Resized(_)) | TapEvent::NeedsSnapshot | TapEvent::Overflow => {
            send_fresh_snapshot(s, rt, write_half).await?;
            Ok(false)
        }
        TapEvent::Frame(AttachFrame::Exited) | TapEvent::Closed => {
            flush_snapshot_hidden_batch(s, attach_frames_v1, write_half).await?;
            let line = json!({
                "event": "detached",
                "surface": s.surface,
                "reason": "exited",
            });
            write_json_line(write_half, &line).await?;
            Ok(true)
        }
    }
}

/// Run periodic snapshot maintenance: due `snapshot-request`, due hidden-batch flush,
/// visible `held_scroll`, and 2s idle `digest`.
pub async fn run_snapshot_maintenance<W: AsyncWrite + Unpin>(
    attach: &mut ActiveAttach,
    rt: &DaemonRuntime,
    attach_frames_v1: bool,
    write_half: &mut W,
) -> io::Result<()> {
    let ActiveAttach::Snapshot(s) = attach else {
        return Ok(());
    };
    let now = Instant::now();
    if s.gate.take_due_request(now) {
        send_fresh_snapshot(s, rt, write_half).await?;
        return Ok(());
    }
    if !s.hidden_batch.is_empty() {
        let should_flush = !s.gate.is_hidden()
            || s.hidden_batch_flush_at
                .is_none_or(|deadline| now >= deadline);
        if should_flush {
            flush_snapshot_hidden_batch(s, attach_frames_v1, write_half).await?;
        }
    }
    if !s.gate.is_hidden()
        && let Some(pos) = s.held_scroll.take()
    {
        let line = json!({
            "event": "scroll-changed",
            "surface": s.surface,
            "offset": pos.offset,
            "at_bottom": pos.at_bottom,
        });
        write_json_line(write_half, &line).await?;
    }
    if s.hidden_batch.is_empty()
        && s.pending_history.is_empty()
        && s.digest_sent_at != Some((s.generation, s.offset))
        && let Some(last) = s.last_output_at
        && now.saturating_duration_since(last) >= SNAPSHOT_DIGEST_IDLE
    {
        if let Some(digest) =
            rt.terminals
                .compute_idle_digest_if_at(&s.terminal_id, s.generation, s.offset)
        {
            write_json_line(write_half, &digest.to_v12_event(s.surface)).await?;
        }
        s.digest_sent_at = Some((s.generation, s.offset));
    }
    Ok(())
}

/// Emit one low-priority raw-DEFLATE scrollback history chunk while the tap is idle.
pub async fn send_one_idle_history_chunk<W: AsyncWrite + Unpin>(
    attach: &mut ActiveAttach,
    write_half: &mut W,
) -> io::Result<()> {
    let ActiveAttach::Snapshot(s) = attach else {
        return Ok(());
    };
    if s.receiver.is_idle()
        && let Some(chunk) = s.pending_history.pop_front()
    {
        let line = snapshot_history_event(s.surface, s.generation, s.offset, s.version, &chunk);
        write_json_line(write_half, &line).await?;
    }
    Ok(())
}

async fn send_fresh_snapshot<W: AsyncWrite + Unpin>(
    s: &mut SnapshotAttachState,
    rt: &DaemonRuntime,
    write_half: &mut W,
) -> io::Result<()> {
    s.hidden_batch.clear();
    s.hidden_batch_flush_at = None;
    s.pending_history.clear();
    let now = Instant::now();
    match rt
        .terminals
        .take_snapshot_for_receiver(&s.terminal_id, &s.receiver)
    {
        Ok(Some(bundle)) => {
            let line = snapshot_ready_event(s.surface, &bundle);
            write_json_line(write_half, &line).await?;
            s.generation = bundle.generation;
            s.offset = bundle.offset;
            s.version = bundle.version;
            if let Ok(chunks) = deflate_history_chunks(&bundle.history) {
                s.pending_history.extend(chunks);
            }
            s.last_output_at = None;
            s.digest_sent_at = None;
            s.gate.mark_snapshot_sent(now);
        }
        Ok(None) => {
            s.gate.mark_snapshot_sent(now);
        }
        Err(_) => {}
    }
    Ok(())
}

async fn flush_snapshot_hidden_batch<W: AsyncWrite + Unpin>(
    s: &mut SnapshotAttachState,
    attach_frames_v1: bool,
    write_half: &mut W,
) -> io::Result<()> {
    if s.hidden_batch.is_empty() {
        s.hidden_batch_flush_at = None;
        return Ok(());
    }
    s.hidden_batch_flush_at = None;
    let bytes = std::mem::take(&mut s.hidden_batch);
    write_snapshot_output(s, &bytes, None, attach_frames_v1, write_half).await
}

async fn write_snapshot_output<W: AsyncWrite + Unpin>(
    s: &mut SnapshotAttachState,
    bytes: &[u8],
    colors: Option<&TerminalColors>,
    attach_frames_v1: bool,
    write_half: &mut W,
) -> io::Result<()> {
    let first_offset = s.offset;
    s.offset = s.offset.saturating_add(bytes.len() as u64);
    s.last_output_at = Some(Instant::now());
    s.digest_sent_at = None;

    if colors.is_none() && attach_frames_v1 {
        let frame = encode_attach_output_frame(0, first_offset, bytes);
        write_half.write_all(&frame).await?;
        write_half.flush().await
    } else {
        let mut line = json!({
            "event": "output",
            "surface": s.surface,
            "data": B64.encode(bytes),
            "generation": s.generation,
            "offset": s.offset,
        });
        if let Some(c) = colors
            && let Some(map) = line.as_object_mut()
        {
            map.insert("colors".into(), c.to_v12_json(true));
        }
        write_json_line(write_half, &line).await
    }
}

fn duration_until_next_wall_second() -> Duration {
    let sub_nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.subsec_nanos())
        .unwrap_or(0);
    Duration::from_nanos((1_000_000_000u32.saturating_sub(sub_nanos)).max(10_000_000) as u64)
}
