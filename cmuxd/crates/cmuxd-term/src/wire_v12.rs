//! Pure v12 wire frame & JSON event builders for terminal attach streams.

use crate::colors::TerminalColors;
use crate::replay::{LocalReadySnapshot, SnapshotBundle, VtReplayBundle};
use crate::tap::DeflatedHistoryChunk;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use serde_json::{Value, json};

/// Encode one `attach-frames-v1` 16-byte little-endian binary OUTPUT frame (`0xFF`, kind=1).
/// Header `offset` is the absolute stream offset of the FIRST byte of `payload`.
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

/// Build `vt-state` event JSON (initial byte-mode replay).
pub fn vt_state_event(
    surface: u64,
    replay: &VtReplayBundle,
    include_overrides: bool,
    include_pending: bool,
) -> Value {
    build_replay_event(
        "vt-state",
        "data",
        surface,
        replay,
        include_overrides,
        include_pending,
    )
}

/// Build `resized` event JSON (uses `"replay"` field per `cmux-tui` & `TerminalAttachment`).
pub fn resized_event(
    surface: u64,
    replay: &VtReplayBundle,
    include_overrides: bool,
    include_pending: bool,
) -> Value {
    build_replay_event(
        "resized",
        "replay",
        surface,
        replay,
        include_overrides,
        include_pending,
    )
}

fn build_replay_event(
    event_name: &str,
    payload_key: &str,
    surface: u64,
    replay: &VtReplayBundle,
    include_overrides: bool,
    include_pending: bool,
) -> Value {
    let (main_bytes, pending_opt) = if include_pending || replay.pending_sequence.is_empty() {
        let pending =
            (!replay.pending_sequence.is_empty()).then(|| B64.encode(&replay.pending_sequence));
        (B64.encode(&replay.bytes), pending)
    } else {
        let mut combined = Vec::with_capacity(replay.bytes.len() + replay.pending_sequence.len());
        combined.extend_from_slice(&replay.bytes);
        combined.extend_from_slice(&replay.pending_sequence);
        (B64.encode(&combined), None)
    };
    let mut ev = json!({
        "event": event_name,
        "surface": surface,
        "cols": replay.cols,
        "rows": replay.rows,
        payload_key: main_bytes,
        "colors": replay.colors.to_v12_json(include_overrides),
        "kitty_image_aliases": replay.kitty_image_aliases,
    });
    if let Some(map) = ev.as_object_mut() {
        if let Some(ks) = replay.kitty_graphics_state {
            map.insert("kitty_graphics_state".into(), json!(ks));
        }
        if let Some(pending) = pending_opt {
            map.insert("pending".into(), Value::String(pending));
        }
    }
    ev
}

/// Build flattened `colors-changed` event JSON (fields at top level, NOT nested under `"colors"`).
pub fn colors_changed_event(
    surface: u64,
    colors: &TerminalColors,
    include_overrides: bool,
) -> Value {
    let mut val = colors.to_v12_json(include_overrides);
    if let Some(map) = val.as_object_mut() {
        map.insert("event".into(), Value::String("colors-changed".into()));
        map.insert("surface".into(), json!(surface));
    }
    val
}

pub fn snapshot_ready_event(surface: u64, bundle: &SnapshotBundle) -> Value {
    json!({
        "event": "snapshot",
        "surface": surface,
        "phase": "ready",
        "generation": bundle.generation,
        "offset": bundle.offset,
        "version": bundle.version,
        "cols": bundle.cols,
        "rows": bundle.rows,
        "colors": bundle.colors.to_v12_json(true),
        "marker_epoch": bundle.marker_epoch,
        "active_top_marker": bundle.active_top_marker,
        "data": B64.encode(&bundle.ready),
    })
}

pub fn snapshot_local_ready_event(surface: u64, lr: &LocalReadySnapshot) -> Value {
    json!({
        "event": "snapshot",
        "surface": surface,
        "phase": "ready",
        "generation": lr.generation,
        "offset": lr.offset,
        "version": lr.version,
        "cols": lr.cols,
        "rows": lr.rows,
        "colors": lr.colors.to_v12_json(true),
        "marker_epoch": lr.marker_epoch,
        "active_top_marker": lr.active_top_marker,
        "history": "local",
        "history_rows": lr.history_rows,
        "history_digest": lr.history_digest_hex,
        "data": B64.encode(&lr.ready),
    })
}

pub fn snapshot_history_event(
    surface: u64,
    generation: u64,
    offset: u64,
    version: u16,
    chunk: &DeflatedHistoryChunk,
) -> Value {
    json!({
        "event": "snapshot",
        "surface": surface,
        "phase": "history",
        "generation": generation,
        "offset": offset,
        "version": version,
        "compression": "deflate",
        "raw_bytes": chunk.raw_bytes,
        "data": B64.encode(&chunk.compressed),
        "done": chunk.done,
    })
}

pub fn overflow_event(surface: u64) -> Value {
    json!({
        "event": "overflow",
        "scope": "surface",
        "surface": surface,
        "error": "surface stream fell behind; reattach the surface",
    })
}
