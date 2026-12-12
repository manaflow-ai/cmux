//! Backend-agnostic replay, GHOSTSNP snapshot, screen digest, scrollback, and key-input models.

use crate::colors::{Rgb, TerminalColors};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::sync::Arc;

/// Maximum bounded VT replay payload size (32 MiB, matching `cmux-tui-core`).
pub const VT_REPLAY_MAX_BYTES: usize = 32 * 1024 * 1024;

/// Maximum uncompressed GHOSTSNP history chunk size (1 MiB, matching `cmux-tui-core`).
pub const HISTORY_CHUNK_BYTES: usize = 1 << 20;

/// Unfinished escape-sequence continuation ceiling enforced by libghostty-vt snapshots.
pub const SNAPSHOT_CONTINUATION_MAX_BYTES: usize = 1 << 20;

/// Kitty image alias entry reported in `vt-state` and `resized`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KittyImageAlias {
    pub image_id: u32,
    pub image_number: u32,
}

/// Kitty replay metadata reported in `vt-state` and `resized`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct KittyGraphicsState {
    pub image_bytes: u64,
    pub inflight_bytes: u64,
    pub images: u32,
    pub placements: u32,
    pub replay_cursor_offset: u64,
    pub primary_replay_next_image_id: u32,
    pub primary_next_image_id: u32,
    pub alternate_replay_next_image_id: u32,
    pub alternate_next_image_id: u32,
}

/// Complete VT replay payload captured atomically under the terminal lock.
#[derive(Debug, Clone)]
pub struct VtReplayBundle {
    pub cols: u16,
    pub rows: u16,
    pub bytes: Arc<[u8]>,
    pub pending_sequence: Arc<[u8]>,
    pub kitty_image_aliases: Vec<KittyImageAlias>,
    pub kitty_graphics_state: Option<KittyGraphicsState>,
    pub colors: TerminalColors,
}

/// Complete GHOSTSNP snapshot split into READY prefix and history tail.
#[derive(Debug, Clone)]
pub struct SnapshotBundle {
    pub version: u16,
    pub generation: u64,
    pub offset: u64,
    pub cols: u16,
    pub rows: u16,
    pub colors: TerminalColors,
    pub marker_epoch: u64,
    pub active_top_marker: u64,
    pub ready: Arc<[u8]>,
    pub history: Vec<u8>,
}

/// Local-history READY snapshot taken directly at a resize cut under the terminal lock.
#[derive(Debug, Clone)]
pub struct LocalReadySnapshot {
    pub version: u16,
    pub generation: u64,
    pub offset: u64,
    pub cols: u16,
    pub rows: u16,
    pub colors: TerminalColors,
    pub marker_epoch: u64,
    pub active_top_marker: u64,
    pub ready: Arc<[u8]>,
    pub history_rows: u64,
    pub history_digest_hex: String,
}

/// Policy-free active-screen digest matching `ghostty_terminal_screen_digest`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScreenDigestData {
    pub version: u32,
    pub alternate: bool,
    pub cols: u16,
    pub rows: u16,
    pub cursor_x: u16,
    pub cursor_y: u16,
    pub row_hashes: Vec<u64>,
}

impl ScreenDigestData {
    pub fn to_v12_json(&self) -> Value {
        let hashes: Vec<String> = self
            .row_hashes
            .iter()
            .map(|h| format!("{h:016x}"))
            .collect();
        json!({
            "version": self.version,
            "alt": self.alternate,
            "cols": self.cols,
            "rows": self.rows,
            "cursor": [self.cursor_x, self.cursor_y],
            "row_hashes": hashes,
        })
    }
}

/// Idle digest payload emitted 2s after output goes idle on snapshot attachments.
#[derive(Debug, Clone)]
pub struct IdleDigestData {
    pub generation: u64,
    pub offset: u64,
    pub version: u16,
    pub sha256_hex: String,
    pub screen: Option<ScreenDigestData>,
}

impl IdleDigestData {
    pub fn to_v12_event(&self, surface: u64) -> Value {
        let mut ev = json!({
            "event": "digest",
            "surface": surface,
            "generation": self.generation,
            "offset": self.offset,
            "version": self.version,
            "sha256": self.sha256_hex,
        });
        if let Some(screen) = &self.screen
            && let Some(map) = ev.as_object_mut()
        {
            map.insert("screen".into(), screen.to_v12_json());
        }
        ev
    }
}

/// Styled run inside a scrollback row (`read-scrollback`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScrollbackRun {
    pub text: String,
    pub fg: Option<Rgb>,
    pub bg: Option<Rgb>,
    pub attrs: u16,
}

impl ScrollbackRun {
    pub fn to_v12_json(&self) -> Value {
        json!({
            "text": self.text,
            "fg": self.fg.map(Rgb::to_hex),
            "bg": self.bg.map(Rgb::to_hex),
            "attrs": self.attrs,
        })
    }
}

/// Styled scrollback page returned by `read-scrollback`.
#[derive(Debug, Clone)]
pub struct ScrollbackPage {
    pub rows: Vec<Vec<ScrollbackRun>>,
    pub start: u32,
    pub total: u32,
    pub epoch: u64,
}

/// Current scrollbar position reported via `scroll-changed`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScrollPosition {
    pub offset: u64,
    pub at_bottom: bool,
}

/// Outcome of `clear-history` inside the terminal backend.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClearHistoryOutcome {
    Cleared(Vec<u8>),
    EncodedFallback(Vec<u8>),
    Noop,
    Blocked,
}

/// Modifier bitset matching `cmux-tui-core::protocol_key::ProtocolModifiers` & Swift `DaemonKeyInput.Modifiers`.
#[derive(Debug, Clone, Copy, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProtocolModifiers {
    #[serde(default)]
    pub shift: bool,
    #[serde(default)]
    pub control: bool,
    #[serde(default)]
    pub alt: bool,
    #[serde(default, rename = "super")]
    pub super_key: bool,
    #[serde(default)]
    pub caps_lock: bool,
    #[serde(default)]
    pub num_lock: bool,
}

/// Exact `fallback_key` schema accepted by `clear-history` (`clear-history-key-v1`).
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProtocolKeyInput {
    pub key: String,
    #[serde(default)]
    pub mods: ProtocolModifiers,
    #[serde(default)]
    pub consumed_mods: ProtocolModifiers,
    #[serde(default)]
    pub composing: bool,
    #[serde(default)]
    pub utf8: Option<String>,
    #[serde(default)]
    pub unshifted_codepoint: Option<char>,
    #[serde(default)]
    pub shifted_codepoint: Option<char>,
    #[serde(default)]
    pub base_layout_codepoint: Option<char>,
    #[serde(default)]
    pub action: Option<String>,
    #[serde(default)]
    pub macos_option_as_alt: bool,
}

/// Lowercase hex encoding helper (zero extra dependency).
pub fn hex_lower(bytes: &[u8]) -> String {
    const LUT: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(LUT[(b >> 4) as usize] as char);
        out.push(LUT[(b & 0x0f) as usize] as char);
    }
    out
}
