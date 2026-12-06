//! Production `ghostty-vt` terminal screen adapter, strictly isolated inside `cmuxd-term`.
//!
//! Compiled when `cmuxd-term` is built with `--features ghostty`. Provides styled cell grids,
//! dirty-row delta snapshots, 10 MiB scrollback, full mode queries, OSC metadata, VT replay
//! bytes for live Metal `libghostty` attach, and deferred `on_pty_write` query responses.

#![cfg(feature = "ghostty")]

use crate::osc::{OscDelta, OscState, OscTracker, parse_osc7_cwd};
use crate::screen::{
    DEFAULT_GHOSTTY_SCROLLBACK_BYTES, DirtyRowSnapshot, ScreenDelta, ScreenSnapshot, StyledSpan,
    TerminalModes, TerminalScreen,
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
    queue: Arc<Mutex<CallbackQueue>>,
    osc: OscTracker,
    generation: u64,
    cached_scrollback: Vec<String>,
    has_built_delta: bool,
}

impl GhosttyScreen {
    pub fn new(cols: u16, rows: u16, max_scrollback_bytes: usize) -> Result<Self, String> {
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

        let term =
            ghostty_vt::Terminal::new(cols.max(1), rows.max(1), scrollback_budget, callbacks)
                .map_err(|e| format!("ghostty-vt Terminal::new failed: {e:?}"))?;

        let render = ghostty_vt::RenderState::new()
            .map_err(|e| format!("ghostty-vt RenderState::new failed: {e:?}"))?;

        Ok(Self {
            term,
            render,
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
        if bytes.is_empty() {
            return OscDelta::default();
        }
        let prev_pwd = self.term.pwd();
        let mut delta = self.osc.feed(bytes);
        self.term.vt_write(bytes);
        self.generation += 1;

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
        delta
    }

    fn resize(&mut self, cols: u16, rows: u16) {
        let _ = self.term.resize(cols.max(1), rows.max(1), 0, 0);
        self.generation += 1;
        self.has_built_delta = false;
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

    fn take_pty_replies(&mut self) -> Vec<Vec<u8>> {
        let mut q = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        std::mem::take(&mut q.pty_writes)
    }

    fn generation(&self) -> u64 {
        self.generation
    }
}
