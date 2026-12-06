//! Strictly isolated optional `ghostty-vt` terminal screen adapter.
//!
//! Only compiled when `cmuxd-term` is built with `--features ghostty`.

#![cfg(feature = "ghostty")]

use crate::screen::{ScreenSnapshot, TerminalScreen};

pub struct GhosttyScreen {
    term: ghostty_vt::Terminal,
    generation: u64,
    cached_scrollback: Vec<String>,
}

impl GhosttyScreen {
    pub fn new(cols: u16, rows: u16, max_scrollback: usize) -> Result<Self, String> {
        let term = ghostty_vt::Terminal::new(
            cols.max(1),
            rows.max(1),
            max_scrollback,
            ghostty_vt::Callbacks::default(),
        )
        .map_err(|e| format!("ghostty-vt init failed: {e:?}"))?;
        Ok(Self {
            term,
            generation: 0,
            cached_scrollback: Vec::new(),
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

    fn feed(&mut self, bytes: &[u8]) {
        if !bytes.is_empty() {
            self.term.vt_write(bytes);
            self.generation += 1;
        }
    }

    fn resize(&mut self, cols: u16, rows: u16) {
        let _ = self.term.resize(cols.max(1), rows.max(1), 0, 0);
        self.generation += 1;
    }

    fn snapshot(&mut self) -> ScreenSnapshot {
        let text = self.term.active_text().unwrap_or_default();
        let lines: Vec<String> = text.lines().map(ToOwned::to_owned).collect();
        self.cached_scrollback = self
            .term
            .plain_text()
            .unwrap_or_default()
            .lines()
            .map(ToOwned::to_owned)
            .collect();
        ScreenSnapshot {
            backend: self.backend_name().to_string(),
            cols: self.term.cols(),
            rows: self.term.rows(),
            cursor_col: 0,
            cursor_row: lines.len().saturating_sub(1) as u16,
            generation: self.generation,
            lines,
            scrollback_len: self.cached_scrollback.len(),
        }
    }

    fn scrollback_tail(&self, max_lines: usize) -> Vec<String> {
        let start = self.cached_scrollback.len().saturating_sub(max_lines);
        self.cached_scrollback[start..].to_vec()
    }

    fn generation(&self) -> u64 {
        self.generation
    }
}
