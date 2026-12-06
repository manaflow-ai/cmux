use serde::{Deserialize, Serialize};
use std::collections::VecDeque;

/// Default maximum scrollback lines retained per terminal session.
pub const DEFAULT_MAX_SCROLLBACK: usize = 4_096;

/// Serializable terminal screen snapshot compatible with remote & native renderers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScreenSnapshot {
    pub backend: String,
    pub cols: u16,
    pub rows: u16,
    pub cursor_col: u16,
    pub cursor_row: u16,
    pub generation: u64,
    pub lines: Vec<String>,
    pub scrollback_len: usize,
}

/// Pluggable terminal emulation backend isolating VT parsing from kernel/agent/net crates.
pub trait TerminalScreen: Send {
    fn backend_name(&self) -> &'static str;
    fn cols(&self) -> u16;
    fn rows(&self) -> u16;
    fn feed(&mut self, bytes: &[u8]);
    fn resize(&mut self, cols: u16, rows: u16);
    fn snapshot(&mut self) -> ScreenSnapshot;
    fn scrollback_tail(&self, max_lines: usize) -> Vec<String>;
    fn generation(&self) -> u64;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum AnsiState {
    Normal,
    Esc,
    Csi,
    Osc,
    OscEsc,
}

/// Fast, zero-Zig ANSI/UTF-8 terminal screen with bounded ring-buffer scrollback.
///
/// Serves as the default backend for headless CI, tests, and ultra-fast builds while
/// `ghostty` remains an isolated opt-in feature.
pub struct PlainAnsiScreen {
    cols: u16,
    rows: u16,
    max_scrollback: usize,
    scrollback: VecDeque<String>,
    current_line: String,
    cursor_col: usize,
    generation: u64,
    ansi: AnsiState,
    utf8_buf: Vec<u8>,
}

impl PlainAnsiScreen {
    pub fn new(cols: u16, rows: u16, max_scrollback: usize) -> Self {
        Self {
            cols: cols.max(1),
            rows: rows.max(1),
            max_scrollback: max_scrollback.max(16),
            scrollback: VecDeque::with_capacity(max_scrollback.min(256)),
            current_line: String::new(),
            cursor_col: 0,
            generation: 0,
            ansi: AnsiState::Normal,
            utf8_buf: Vec::new(),
        }
    }

    fn commit_line(&mut self) {
        let finished = std::mem::take(&mut self.current_line);
        if self.scrollback.len() >= self.max_scrollback {
            self.scrollback.pop_front();
        }
        self.scrollback.push_back(finished);
        self.cursor_col = 0;
    }

    fn push_char(&mut self, ch: char) {
        match ch {
            '\n' => self.commit_line(),
            '\r' => self.cursor_col = 0,
            '\x08' => {
                if self.cursor_col > 0 {
                    self.cursor_col -= 1;
                    self.current_line.pop();
                }
            }
            '\t' => {
                let next_stop = ((self.cursor_col / 8) + 1) * 8;
                let spaces = next_stop.saturating_sub(self.cursor_col).min(8);
                for _ in 0..spaces {
                    self.write_printable(' ');
                }
            }
            c if c.is_control() => {}
            c => self.write_printable(c),
        }
    }

    fn write_printable(&mut self, ch: char) {
        let mut chars: Vec<char> = self.current_line.chars().collect();
        if self.cursor_col >= chars.len() {
            while chars.len() < self.cursor_col {
                chars.push(' ');
            }
            chars.push(ch);
        } else {
            chars[self.cursor_col] = ch;
        }
        self.cursor_col += 1;
        self.current_line = chars.into_iter().collect();
        if self.cursor_col >= usize::from(self.cols) {
            self.commit_line();
        }
    }

    fn process_text(&mut self, text: &str) {
        for ch in text.chars() {
            match self.ansi {
                AnsiState::Normal => {
                    if ch == '\x1b' {
                        self.ansi = AnsiState::Esc;
                    } else {
                        self.push_char(ch);
                    }
                }
                AnsiState::Esc => match ch {
                    '[' => self.ansi = AnsiState::Csi,
                    ']' => self.ansi = AnsiState::Osc,
                    _ => self.ansi = AnsiState::Normal,
                },
                AnsiState::Csi => {
                    if ('@'..='~').contains(&ch) {
                        self.ansi = AnsiState::Normal;
                    }
                }
                AnsiState::Osc => {
                    if ch == '\x07' {
                        self.ansi = AnsiState::Normal;
                    } else if ch == '\x1b' {
                        self.ansi = AnsiState::OscEsc;
                    }
                }
                AnsiState::OscEsc => {
                    self.ansi = AnsiState::Normal;
                }
            }
        }
    }
}

impl TerminalScreen for PlainAnsiScreen {
    fn backend_name(&self) -> &'static str {
        "plain-ansi"
    }

    fn cols(&self) -> u16 {
        self.cols
    }

    fn rows(&self) -> u16 {
        self.rows
    }

    fn feed(&mut self, bytes: &[u8]) {
        if bytes.is_empty() {
            return;
        }
        self.utf8_buf.extend_from_slice(bytes);
        let mut consumed = 0usize;
        while consumed < self.utf8_buf.len() {
            match std::str::from_utf8(&self.utf8_buf[consumed..]) {
                Ok(valid) => {
                    let s = valid.to_owned();
                    self.process_text(&s);
                    consumed = self.utf8_buf.len();
                }
                Err(err) => {
                    let valid_up_to = err.valid_up_to();
                    if valid_up_to > 0 {
                        let s =
                            std::str::from_utf8(&self.utf8_buf[consumed..consumed + valid_up_to])
                                .unwrap_or("")
                                .to_owned();
                        self.process_text(&s);
                        consumed += valid_up_to;
                    }
                    match err.error_len() {
                        Some(invalid_len) => {
                            self.push_char('\u{FFFD}');
                            consumed += invalid_len;
                        }
                        None => break, // Incomplete trailing UTF-8 sequence; wait for next feed
                    }
                }
            }
        }
        if consumed > 0 {
            self.utf8_buf.drain(0..consumed);
        }
        self.generation += 1;
    }

    fn resize(&mut self, cols: u16, rows: u16) {
        self.cols = cols.max(1);
        self.rows = rows.max(1);
        self.generation += 1;
    }

    fn snapshot(&mut self) -> ScreenSnapshot {
        let row_cap = usize::from(self.rows);
        let mut all: Vec<String> = self.scrollback.iter().cloned().collect();
        if !self.current_line.is_empty() || all.is_empty() {
            all.push(self.current_line.clone());
        }
        let start = all.len().saturating_sub(row_cap);
        let lines = all[start..].to_vec();
        let cursor_row = lines.len().saturating_sub(1) as u16;
        ScreenSnapshot {
            backend: self.backend_name().to_string(),
            cols: self.cols,
            rows: self.rows,
            cursor_col: (self.cursor_col as u16).min(self.cols.saturating_sub(1)),
            cursor_row,
            generation: self.generation,
            lines,
            scrollback_len: self.scrollback.len(),
        }
    }

    fn scrollback_tail(&self, max_lines: usize) -> Vec<String> {
        let mut all: Vec<String> = self.scrollback.iter().cloned().collect();
        if !self.current_line.is_empty() {
            all.push(self.current_line.clone());
        }
        let start = all.len().saturating_sub(max_lines);
        all[start..].to_vec()
    }

    fn generation(&self) -> u64 {
        self.generation
    }
}
