use crate::colors::{DefaultColors, TerminalColors};
use crate::osc::{OscDelta, OscState};
use crate::replay::{
    ClearHistoryOutcome, IdleDigestData, LocalReadySnapshot, ProtocolKeyInput, ScreenDigestData,
    ScrollPosition, ScrollbackPage, ScrollbackRun, SnapshotBundle, VtReplayBundle,
};
use serde::{Deserialize, Serialize};
use std::sync::Arc;

pub use crate::plain_screen::PlainAnsiScreen;

/// Default maximum scrollback lines retained per terminal session (for plain fallback).
pub const DEFAULT_MAX_SCROLLBACK: usize = 4_096;

/// Default Ghostty VT scrollback memory budget per terminal (10 MiB, matching v1 cmux-tui-core).
pub const DEFAULT_GHOSTTY_SCROLLBACK_BYTES: usize = 10 * 1024 * 1024;

/// Active terminal emulation modes exposed to renderers and clients.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalModes {
    pub alt_screen: bool,
    pub cursor_visible: bool,
    pub mouse_tracking: bool,
    pub mouse_format: String,
    pub bracketed_paste: bool,
    pub focus_events: bool,
    pub sync_output: bool,
    pub kitty_keyboard_flags: u8,
}

impl Default for TerminalModes {
    fn default() -> Self {
        Self {
            alt_screen: false,
            cursor_visible: true,
            mouse_tracking: false,
            mouse_format: "none".to_string(),
            bracketed_paste: false,
            focus_events: false,
            sync_output: false,
            kitty_keyboard_flags: 0,
        }
    }
}

/// Compact run-length-encoded styled span within a rendered row.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StyledSpan {
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fg_rgb: Option<[u8; 3]>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bg_rgb: Option<[u8; 3]>,
    #[serde(default)]
    pub attrs: u16,
}

/// Dirty row delta returned by incremental screen snapshots.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DirtyRowSnapshot {
    pub row: u16,
    pub text: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub spans: Vec<StyledSpan>,
}

/// Serializable terminal screen snapshot compatible with remote & native renderers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScreenSnapshot {
    pub backend: String,
    pub cols: u16,
    pub rows: u16,
    pub cursor_col: u16,
    pub cursor_row: u16,
    #[serde(default = "default_true")]
    pub cursor_visible: bool,
    pub generation: u64,
    pub lines: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub styled_rows: Vec<Vec<StyledSpan>>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub dirty_rows: Vec<u16>,
    #[serde(default)]
    pub modes: TerminalModes,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_command_exit: Option<i32>,
    pub scrollback_len: usize,
}

/// Incremental dirty-row delta snapshot for efficient UI/remote updates.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScreenDelta {
    pub backend: String,
    pub cols: u16,
    pub rows: u16,
    pub cursor_col: u16,
    pub cursor_row: u16,
    pub cursor_visible: bool,
    pub generation: u64,
    pub full: bool,
    pub dirty_rows: Vec<DirtyRowSnapshot>,
    pub modes: TerminalModes,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    pub scrollback_len: usize,
}

fn default_true() -> bool {
    true
}

/// Result of feeding one raw PTY output chunk into a `TerminalScreen`.
#[derive(Debug, Default)]
pub struct FeedResult {
    pub osc: OscDelta,
    /// Normalized bytes (e.g. 8-bit C1 controls converted to 7-bit) to broadcast to mirrors.
    pub normalized: Vec<u8>,
    pub color_changed: bool,
    pub color_force: bool,
    pub scroll_changed: Option<ScrollPosition>,
}

/// Pluggable terminal emulation backend isolating VT parsing from kernel/agent/net crates.
pub trait TerminalScreen: Send {
    fn backend_name(&self) -> &'static str;
    fn cols(&self) -> u16;
    fn rows(&self) -> u16;
    fn feed(&mut self, bytes: &[u8]) -> OscDelta;
    fn feed_normalized(&mut self, bytes: &[u8]) -> FeedResult {
        let osc = self.feed(bytes);
        FeedResult {
            osc,
            normalized: bytes.to_vec(),
            color_changed: false,
            color_force: false,
            scroll_changed: None,
        }
    }
    fn resize(&mut self, cols: u16, rows: u16);
    fn resize_with_pixels(
        &mut self,
        cols: u16,
        rows: u16,
        _cell_width_px: u16,
        _cell_height_px: u16,
    ) -> Result<(), String> {
        self.resize(cols, rows);
        Ok(())
    }
    fn snapshot(&mut self) -> ScreenSnapshot;
    fn delta_snapshot(&mut self) -> ScreenDelta;
    fn scrollback_tail(&self, max_lines: usize) -> Vec<String>;
    fn modes(&self) -> TerminalModes;
    fn osc_state(&self) -> OscState;
    fn seed_metadata(&mut self, _title: Option<&str>, _cwd: Option<&str>) {}
    fn vt_replay_bytes(&mut self, max_bytes: usize) -> Vec<u8>;
    fn vt_replay_bundle(
        &mut self,
        max_bytes: usize,
        _defaults: DefaultColors,
    ) -> Result<VtReplayBundle, String> {
        let bytes = self.vt_replay_bytes(max_bytes);
        Ok(VtReplayBundle {
            cols: self.cols(),
            rows: self.rows(),
            bytes: Arc::from(bytes),
            pending_sequence: Arc::from([]),
            kitty_image_aliases: Vec::new(),
            kitty_graphics_state: None,
            colors: TerminalColors::default(),
        })
    }
    fn vt_replay_resumes_stream(&self) -> bool {
        true
    }
    fn preflight_vt_replay(&self, _max_bytes: usize) -> Result<(), String> {
        Ok(())
    }
    fn snapshot_version(&self) -> u16 {
        0
    }
    fn encode_snapshot_complete(
        &self,
        _generation: u64,
        _offset: u64,
        _defaults: DefaultColors,
    ) -> Result<SnapshotBundle, String> {
        Err("snapshots not supported by backend".into())
    }
    fn encode_local_ready(
        &self,
        _generation: u64,
        _offset: u64,
        _defaults: DefaultColors,
    ) -> Option<LocalReadySnapshot> {
        None
    }
    fn compute_idle_digest(&self, _generation: u64, _offset: u64) -> Option<IdleDigestData> {
        None
    }
    fn screen_digest(&self) -> Option<ScreenDigestData> {
        None
    }
    fn apply_default_colors(&mut self, _defaults: DefaultColors) {}
    fn terminal_colors(&self, _defaults: DefaultColors, _include_cursor: bool) -> TerminalColors {
        TerminalColors::default()
    }
    fn scroll_position(&self) -> Option<ScrollPosition> {
        None
    }
    fn scroll_delta(&mut self, _delta: isize) {}
    fn scroll_to_bottom(&mut self) {}
    fn styled_scrollback(&self, start: u32, count: u16) -> ScrollbackPage {
        let lines = self.scrollback_tail(usize::MAX);
        let total = lines.len() as u32;
        let clamped_start = start.min(total) as usize;
        let end = clamped_start
            .saturating_add(usize::from(count))
            .min(lines.len());
        let rows = lines[clamped_start..end]
            .iter()
            .map(|text| {
                vec![ScrollbackRun {
                    text: text.clone(),
                    fg: None,
                    bg: None,
                    attrs: 0,
                }]
            })
            .collect();
        ScrollbackPage {
            rows,
            start: clamped_start as u32,
            total,
            epoch: 0,
        }
    }
    fn active_text(&mut self) -> String {
        self.snapshot().lines.join("\n")
    }
    fn plain_text(&mut self) -> String {
        self.scrollback_tail(usize::MAX).join("\n")
    }
    fn clear_history_or_encode_key(
        &mut self,
        _fallback: Option<&ProtocolKeyInput>,
    ) -> Result<ClearHistoryOutcome, String> {
        Ok(ClearHistoryOutcome::Noop)
    }
    fn encode_key_chords(&mut self, chords: &[String]) -> Result<Vec<u8>, String> {
        let mut out = Vec::new();
        for chord in chords {
            match chord.to_ascii_lowercase().as_str() {
                "enter" | "return" => out.push(b'\r'),
                "tab" => out.push(b'\t'),
                "escape" | "esc" => out.push(0x1b),
                "backspace" => out.push(0x7f),
                "ctrl+c" | "c-c" => out.push(0x03),
                "ctrl+d" | "c-d" => out.push(0x04),
                other => out.extend_from_slice(other.as_bytes()),
            }
        }
        Ok(out)
    }
    fn take_pty_replies(&mut self) -> Vec<Vec<u8>>;
    fn generation(&self) -> u64;
}
