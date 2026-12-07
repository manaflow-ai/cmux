//! Production `ghostty-vt` terminal screen adapter, strictly isolated inside `cmuxd-term`.
//!
//! Compiled when `cmuxd-term` is built with `--features ghostty`.

#![cfg(feature = "ghostty")]

use crate::colors::{DefaultColors, TerminalColors};
use crate::ghostty_helpers::{
    apply_defaults_to_term, build_terminal_colors, compute_idle_digest, encode_local_ready,
    encode_snapshot_complete, protocol_key_to_ghostty, screen_digest, styled_scrollback,
};
use crate::osc::{OscDelta, OscState, OscTracker, parse_osc7_cwd};
use crate::replay::{
    ClearHistoryOutcome, IdleDigestData, KittyGraphicsState, KittyImageAlias, LocalReadySnapshot,
    ProtocolKeyInput, ScreenDigestData, ScrollPosition, ScrollbackPage, SnapshotBundle,
    VtReplayBundle,
};
use crate::screen::{
    DEFAULT_GHOSTTY_SCROLLBACK_BYTES, DirtyRowSnapshot, FeedResult, ScreenDelta, ScreenSnapshot,
    StyledSpan, TerminalModes, TerminalScreen,
};
use std::sync::{Arc, Mutex};

#[derive(Default)]
struct CallbackQueue {
    pty_writes: Vec<Vec<u8>>,
    title_dirty: bool,
    bells: u32,
}

pub struct GhosttyScreen {
    term: ghostty_vt::Terminal,
    render: ghostty_vt::RenderState,
    key_encoder: Option<ghostty_vt::KeyEncoder>,
    queue: Arc<Mutex<CallbackQueue>>,
    osc: OscTracker,
    generation: u64,
    cached_scrollback: Vec<String>,
    has_built_delta: bool,
}

impl GhosttyScreen {
    pub fn new(
        cols: u16,
        rows: u16,
        max_scrollback_bytes: usize,
        defaults: DefaultColors,
    ) -> Result<Self, String> {
        let queue = Arc::new(Mutex::new(CallbackQueue::default()));
        let q_pty = Arc::clone(&queue);
        let q_title = Arc::clone(&queue);
        let q_bell = Arc::clone(&queue);

        let callbacks = ghostty_vt::Callbacks {
            on_pty_write: Some(Box::new(move |bytes| {
                if !bytes.is_empty() {
                    let mut q = q_pty.lock().unwrap_or_else(|e| e.into_inner());
                    q.pty_writes.push(bytes.to_vec());
                }
            })),
            on_title_changed: Some(Box::new(move || {
                let mut q = q_title.lock().unwrap_or_else(|e| e.into_inner());
                q.title_dirty = true;
            })),
            on_bell: Some(Box::new(move || {
                let mut q = q_bell.lock().unwrap_or_else(|e| e.into_inner());
                q.bells = q.bells.saturating_add(1);
            })),
            ..ghostty_vt::Callbacks::default()
        };

        let scrollback_budget = if max_scrollback_bytes < 512 * 1024 {
            DEFAULT_GHOSTTY_SCROLLBACK_BYTES
        } else {
            max_scrollback_bytes
        };

        let mut term =
            ghostty_vt::Terminal::new(cols.max(1), rows.max(1), scrollback_budget, callbacks)
                .map_err(|e| format!("ghostty-vt Terminal::new failed: {e:?}"))?;
        apply_defaults_to_term(&mut term, defaults);

        let render = ghostty_vt::RenderState::new()
            .map_err(|e| format!("ghostty-vt RenderState::new failed: {e:?}"))?;
        let key_encoder = ghostty_vt::KeyEncoder::new().ok();

        Ok(Self {
            term,
            render,
            key_encoder,
            queue,
            osc: OscTracker::new(),
            generation: 0,
            cached_scrollback: Vec::new(),
            has_built_delta: false,
        })
    }

    fn current_modes(&self) -> TerminalModes {
        let mouse_format = match self.term.active_mouse_format() {
            ghostty_vt::MouseWireFormat::X10 => "x10",
            ghostty_vt::MouseWireFormat::Utf8 => "utf8",
            ghostty_vt::MouseWireFormat::Sgr => "sgr",
            ghostty_vt::MouseWireFormat::Urxvt => "urxvt",
            ghostty_vt::MouseWireFormat::SgrPixels => "sgr_pixels",
        };
        let mouse_tracking = self.term.mouse_tracking();
        TerminalModes {
            alt_screen: self.term.active_screen() == ghostty_vt::Screen::Alternate,
            cursor_visible: self.term.mode(25, false),
            mouse_tracking,
            mouse_format: if mouse_tracking {
                mouse_format.to_string()
            } else {
                "none".to_string()
            },
            bracketed_paste: self.term.mode(2004, false),
            focus_events: self.term.mode(1004, false),
            sync_output: self.term.mode(2026, false),
            kitty_keyboard_flags: self.term.kitty_keyboard_flags(),
        }
    }

    fn effective_title(&self) -> Option<String> {
        self.term.title().or_else(|| self.osc.title.clone())
    }

    fn effective_cwd(&self) -> Option<String> {
        self.term
            .pwd()
            .map(|raw| parse_osc7_cwd(&raw).unwrap_or(raw))
            .or_else(|| self.osc.cwd.clone())
    }

    fn read_scroll_position(&self) -> Option<ScrollPosition> {
        let sb = self.term.scrollbar()?;
        Some(ScrollPosition {
            offset: sb.offset,
            at_bottom: sb.offset.saturating_add(sb.len) >= sb.total,
        })
    }
}

impl TerminalScreen for GhosttyScreen {
    fn backend_name(&self) -> &'static str {
        "ghostty-vt"
    }

    fn cols(&self) -> u16 {
        self.term.cols()
    }

    fn rows(&self) -> u16 {
        self.term.rows()
    }

    fn feed(&mut self, bytes: &[u8]) -> OscDelta {
        self.feed_normalized(bytes).osc
    }

    fn feed_normalized(&mut self, bytes: &[u8]) -> FeedResult {
        if bytes.is_empty() {
            return FeedResult::default();
        }
        let prev_pwd = self.term.pwd();
        let scroll_before = self.read_scroll_position();
        let color_rev = self.term.color_revision();
        let color_reapply = self.term.color_reapply_revision();
        let cursor_act = self.term.cursor_activity().unwrap_or(0);

        let mut delta = self.osc.feed(bytes);
        let normalized = self.term.vt_write_with_normalized(bytes).into_owned();
        self.generation += 1;

        let cursor_changed = self.term.cursor_activity().unwrap_or(0) != cursor_act;
        let color_changed = self.term.color_revision() != color_rev || cursor_changed;
        let color_force = self.term.color_reapply_revision() != color_reapply || cursor_changed;
        let scroll_after = self.read_scroll_position();
        let scroll_changed = (scroll_after != scroll_before)
            .then_some(scroll_after)
            .flatten();

        let title_dirty = {
            let mut q = self.queue.lock().unwrap_or_else(|e| e.into_inner());
            let td = q.title_dirty;
            q.title_dirty = false;
            q.bells = 0;
            td
        };
        if title_dirty
            && let Some(t) = self.term.title()
            && delta.title_changed.is_none()
        {
            self.osc.title = Some(t.clone());
            delta.title_changed = Some(t);
        }
        let next_pwd = self.term.pwd();
        if next_pwd != prev_pwd
            && let Some(raw) = next_pwd
            && delta.cwd_changed.is_none()
        {
            let pwd = parse_osc7_cwd(&raw).unwrap_or(raw);
            self.osc.cwd = Some(pwd.clone());
            delta.cwd_changed = Some(pwd);
        }

        FeedResult {
            osc: delta,
            normalized,
            color_changed,
            color_force,
            scroll_changed,
        }
    }

    fn resize(&mut self, cols: u16, rows: u16) {
        let _ = self.resize_with_pixels(cols, rows, 8, 16);
    }

    fn resize_with_pixels(
        &mut self,
        cols: u16,
        rows: u16,
        cell_width_px: u16,
        cell_height_px: u16,
    ) -> Result<(), String> {
        self.term
            .resize(
                cols.max(1),
                rows.max(1),
                u32::from(cell_width_px.max(1)),
                u32::from(cell_height_px.max(1)),
            )
            .map_err(|e| format!("ghostty-vt resize failed: {e:?}"))?;
        self.generation += 1;
        self.has_built_delta = false;
        Ok(())
    }

    fn snapshot(&mut self) -> ScreenSnapshot {
        let _ = self.render.update(&mut self.term);
        let (styled_rows, dirty_rows, lines, cursor_col, cursor_row) =
            match self.render.build_frame() {
                Ok(frame) => {
                    let runs = frame.runs();
                    let styled: Vec<Vec<StyledSpan>> = runs
                        .iter()
                        .map(|row| {
                            row.iter()
                                .map(|r| StyledSpan {
                                    text: r.text.clone(),
                                    fg_rgb: r.fg.map(|c| [c.r, c.g, c.b]),
                                    bg_rgb: r.bg.map(|c| [c.r, c.g, c.b]),
                                    attrs: r.attrs,
                                })
                                .collect()
                        })
                        .collect();
                    let plain: Vec<String> = runs
                        .iter()
                        .map(|row| {
                            let s: String = row.iter().map(|r| r.text.as_str()).collect();
                            s.trim_end().to_string()
                        })
                        .collect();
                    let (cc, cr) = frame
                        .cursor
                        .map(|c| (c.x, c.y))
                        .or_else(|| self.term.cursor_position())
                        .unwrap_or((0, 0));
                    (styled, frame.dirty_rows, plain, cc, cr)
                }
                Err(_) => {
                    let text = self.term.active_text().unwrap_or_default();
                    let plain: Vec<String> = text.lines().map(ToOwned::to_owned).collect();
                    let (cc, cr) = self.term.cursor_position().unwrap_or((0, 0));
                    (Vec::new(), Vec::new(), plain, cc, cr)
                }
            };

        self.cached_scrollback = self
            .term
            .last_lines_text(512, false)
            .unwrap_or_default()
            .lines()
            .map(ToOwned::to_owned)
            .collect();

        let modes = self.current_modes();
        ScreenSnapshot {
            backend: self.backend_name().to_string(),
            cols: self.term.cols(),
            rows: self.term.rows(),
            cursor_col,
            cursor_row,
            cursor_visible: modes.cursor_visible,
            generation: self.generation,
            lines,
            styled_rows,
            dirty_rows,
            modes,
            title: self.effective_title(),
            cwd: self.effective_cwd(),
            last_command_exit: self.osc.last_command_exit,
            scrollback_len: self.term.scrollback_rows(),
        }
    }

    fn delta_snapshot(&mut self) -> ScreenDelta {
        let _ = self.render.update(&mut self.term);
        let full_first = !self.has_built_delta;
        self.has_built_delta = true;

        let modes = self.current_modes();
        let (full, dirty_rows, cursor_col, cursor_row) = match self.render.build_frame() {
            Ok(frame) => {
                let is_full = full_first || frame.dirty == ghostty_vt::Dirty::Full;
                let row_indices: Vec<u16> = if is_full {
                    (0..frame.size.1).collect()
                } else {
                    frame.dirty_rows.clone()
                };
                let mut rows_out = Vec::with_capacity(row_indices.len());
                for row_idx in row_indices {
                    if let Some(runs) = frame.row_runs(row_idx) {
                        let text: String = runs
                            .iter()
                            .map(|r| r.text.as_str())
                            .collect::<String>()
                            .trim_end()
                            .to_string();
                        let spans: Vec<StyledSpan> = runs
                            .into_iter()
                            .map(|r| StyledSpan {
                                text: r.text,
                                fg_rgb: r.fg.map(|c| [c.r, c.g, c.b]),
                                bg_rgb: r.bg.map(|c| [c.r, c.g, c.b]),
                                attrs: r.attrs,
                            })
                            .collect();
                        rows_out.push(DirtyRowSnapshot {
                            row: row_idx,
                            text,
                            spans,
                        });
                    }
                }
                let (cc, cr) = frame
                    .cursor
                    .map(|c| (c.x, c.y))
                    .or_else(|| self.term.cursor_position())
                    .unwrap_or((0, 0));
                (is_full, rows_out, cc, cr)
            }
            Err(_) => {
                let (cc, cr) = self.term.cursor_position().unwrap_or((0, 0));
                (true, Vec::new(), cc, cr)
            }
        };

        ScreenDelta {
            backend: self.backend_name().to_string(),
            cols: self.term.cols(),
            rows: self.term.rows(),
            cursor_col,
            cursor_row,
            cursor_visible: modes.cursor_visible,
            generation: self.generation,
            full,
            dirty_rows,
            modes,
            title: self.effective_title(),
            cwd: self.effective_cwd(),
            scrollback_len: self.term.scrollback_rows(),
        }
    }

    fn scrollback_tail(&self, max_lines: usize) -> Vec<String> {
        let start = self.cached_scrollback.len().saturating_sub(max_lines);
        self.cached_scrollback[start..].to_vec()
    }

    fn modes(&self) -> TerminalModes {
        self.current_modes()
    }

    fn osc_state(&self) -> OscState {
        let mut st = self.osc.snapshot();
        if let Some(t) = self.term.title() {
            st.title = Some(t);
        }
        if let Some(p) = self.effective_cwd() {
            st.cwd = Some(p);
        }
        st
    }

    fn vt_replay_bytes(&mut self, max_bytes: usize) -> Vec<u8> {
        self.term
            .vt_replay_bounded_theme_portable(max_bytes)
            .or_else(|_| self.term.vt_replay_bounded_bytes(max_bytes))
            .unwrap_or_default()
    }

    fn vt_replay_bundle(
        &mut self,
        max_bytes: usize,
        defaults: DefaultColors,
    ) -> Result<VtReplayBundle, String> {
        let replay = self
            .term
            .vt_replay_bounded_theme_portable_with_aliases(max_bytes)
            .map_err(|e| format!("vt_replay_bounded_theme_portable_with_aliases failed: {e:?}"))?;
        let aliases = replay
            .kitty_image_aliases
            .into_iter()
            .map(|a| KittyImageAlias {
                image_id: a.image_id,
                image_number: a.image_number,
            })
            .collect();
        let ks = replay.kitty_state;
        let kitty_graphics_state = Some(KittyGraphicsState {
            image_bytes: ks.limits.image_bytes,
            inflight_bytes: ks.limits.inflight_bytes,
            images: ks.limits.images as u32,
            placements: ks.limits.placements as u32,
            replay_cursor_offset: u64::from(ks.replay_cursor_offset),
            primary_replay_next_image_id: ks.replay_next_image_ids.primary,
            primary_next_image_id: ks.next_image_ids.primary,
            alternate_replay_next_image_id: ks.replay_next_image_ids.alternate,
            alternate_next_image_id: ks.next_image_ids.alternate,
        });
        Ok(VtReplayBundle {
            cols: self.term.cols(),
            rows: self.term.rows(),
            bytes: Arc::from(replay.bytes),
            pending_sequence: Arc::from(replay.pending_sequence),
            kitty_image_aliases: aliases,
            kitty_graphics_state,
            colors: build_terminal_colors(&self.term, defaults, true),
        })
    }

    fn vt_replay_resumes_stream(&self) -> bool {
        self.term.vt_replay_resumes_stream()
    }

    fn preflight_vt_replay(&self, max_bytes: usize) -> Result<(), String> {
        self.term
            .preflight_vt_replay_bounded(max_bytes)
            .map_err(|e| format!("preflight_vt_replay_bounded failed: {e:?}"))
    }

    fn snapshot_version(&self) -> u16 {
        ghostty_vt::snapshot_version()
    }

    fn encode_snapshot_complete(
        &self,
        generation: u64,
        offset: u64,
        defaults: DefaultColors,
    ) -> Result<SnapshotBundle, String> {
        encode_snapshot_complete(&self.term, generation, offset, defaults)
    }

    fn encode_local_ready(
        &self,
        generation: u64,
        offset: u64,
        defaults: DefaultColors,
    ) -> Option<LocalReadySnapshot> {
        encode_local_ready(&self.term, generation, offset, defaults)
    }

    fn compute_idle_digest(&self, generation: u64, offset: u64) -> Option<IdleDigestData> {
        compute_idle_digest(&self.term, generation, offset)
    }

    fn screen_digest(&self) -> Option<ScreenDigestData> {
        screen_digest(&self.term)
    }

    fn apply_default_colors(&mut self, defaults: DefaultColors) {
        apply_defaults_to_term(&mut self.term, defaults);
    }

    fn terminal_colors(&self, defaults: DefaultColors, include_cursor: bool) -> TerminalColors {
        build_terminal_colors(&self.term, defaults, include_cursor)
    }

    fn scroll_position(&self) -> Option<ScrollPosition> {
        self.read_scroll_position()
    }

    fn scroll_delta(&mut self, delta: isize) {
        self.term.scroll_delta(delta);
    }

    fn scroll_to_bottom(&mut self) {
        self.term.scroll_to_bottom();
    }

    fn styled_scrollback(&self, start: u32, count: u16) -> ScrollbackPage {
        styled_scrollback(&self.term, start, count)
    }

    fn active_text(&mut self) -> String {
        self.term.active_text().unwrap_or_default()
    }

    fn plain_text(&mut self) -> String {
        self.term.plain_text().unwrap_or_default()
    }

    fn clear_history_or_encode_key(
        &mut self,
        fallback: Option<&ProtocolKeyInput>,
    ) -> Result<ClearHistoryOutcome, String> {
        if self.term.active_screen() == ghostty_vt::Screen::Alternate {
            let Some(fk) = fallback else {
                return Ok(ClearHistoryOutcome::Noop);
            };
            let key_input = protocol_key_to_ghostty(fk)?;
            let enc = self.key_encoder.as_mut().ok_or_else(|| {
                "cannot encode clear-history fallback key: encoder unavailable".to_string()
            })?;
            enc.sync_from_terminal(&self.term);
            let mut out = Vec::new();
            enc.encode(&key_input, &mut out)
                .map_err(|e| format!("cannot encode clear-history fallback key: {e:?}"))?;
            if out.is_empty() {
                return Err("cannot encode clear-history fallback key: empty encoding".into());
            }
            return Ok(ClearHistoryOutcome::EncodedFallback(out));
        }

        match self.term.clear_history_preserving_prompt() {
            ghostty_vt::ClearHistoryOutcome::Cleared(bytes) => {
                self.generation += 1;
                Ok(ClearHistoryOutcome::Cleared(bytes))
            }
            ghostty_vt::ClearHistoryOutcome::Blocked => Ok(ClearHistoryOutcome::Blocked),
            ghostty_vt::ClearHistoryOutcome::Unchanged => Ok(ClearHistoryOutcome::Noop),
        }
    }

    fn encode_key_chords(&mut self, chords: &[String]) -> Result<Vec<u8>, String> {
        self.term.scroll_to_bottom();
        let enc = self
            .key_encoder
            .as_mut()
            .ok_or_else(|| "key encoder unavailable".to_string())?;
        enc.sync_from_terminal(&self.term);
        let mut out = Vec::new();
        for chord in chords {
            let norm = chord.to_ascii_lowercase();
            let input = ghostty_vt::key_input_from_chord(&norm)
                .ok_or_else(|| format!("unknown key chord: {chord:?}"))?;
            enc.encode(&input, &mut out)
                .map_err(|e| format!("key encode failed for {chord:?}: {e:?}"))?;
        }
        Ok(out)
    }

    fn take_pty_replies(&mut self) -> Vec<Vec<u8>> {
        let mut q = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        std::mem::take(&mut q.pty_writes)
    }

    fn seed_metadata(&mut self, title: Option<&str>, cwd: Option<&str>) {
        if let Some(t) = title.filter(|s| !s.is_empty()) {
            self.osc.title = Some(t.to_string());
        }
        if let Some(c) = cwd.filter(|s| !s.is_empty()) {
            self.osc.cwd = Some(c.to_string());
        }
    }

    fn generation(&self) -> u64 {
        self.generation
    }
}

/// Probe the host's GHOSTSNP format version (`0` when compiled without ghostty).
pub fn host_snapshot_version() -> u16 {
    ghostty_vt::snapshot_version()
}
