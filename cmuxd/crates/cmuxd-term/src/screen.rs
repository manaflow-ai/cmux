use crate::osc::{OscDelta, OscState, OscTracker};
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;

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

/// Pluggable terminal emulation backend isolating VT parsing from kernel/agent/net crates.
pub trait TerminalScreen: Send {
    fn backend_name(&self) -> &'static str;
    fn cols(&self) -> u16;
    fn rows(&self) -> u16;
    fn feed(&mut self, bytes: &[u8]) -> OscDelta;
    fn resize(&mut self, cols: u16, rows: u16);
    fn snapshot(&mut self) -> ScreenSnapshot;
    fn delta_snapshot(&mut self) -> ScreenDelta;
    fn scrollback_tail(&self, max_lines: usize) -> Vec<String>;
    fn modes(&self) -> TerminalModes;
    fn osc_state(&self) -> OscState;
    fn vt_replay_bytes(&mut self, max_bytes: usize) -> Vec<u8>;
    fn take_pty_replies(&mut self) -> Vec<Vec<u8>>;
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

/// Zero-Zig ANSI/UTF-8 terminal screen with OSC tracking & bounded scrollback
/// (used on platforms/builds where `--features ghostty` is not compiled).
pub struct PlainAnsiScreen {
    cols: u16,
    rows: u16,
    max_scrollback: usize,
    scrollback: VecDeque<String>,
    current_line: String,
    cursor_col: usize,
    generation: u64,
    ansi: AnsiState,
    csi_buf: String,
    utf8_buf: Vec<u8>,
    osc: OscTracker,
    modes: TerminalModes,
    last_delta_gen: u64,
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
            csi_buf: String::new(),
            utf8_buf: Vec::new(),
            osc: OscTracker::new(),
            modes: TerminalModes::default(),
            last_delta_gen: 0,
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

    fn apply_dec_private_mode(&mut self, param_str: &str, set: bool) {
        for part in param_str.split(';') {
            match part {
                "25" => self.modes.cursor_visible = set,
                "47" | "1047" | "1049" => self.modes.alt_screen = set,
                "1000" | "1002" | "1003" => {
                    self.modes.mouse_tracking = set;
                    self.modes.mouse_format = if set { "x10".into() } else { "none".into() };
                }
                "1006" if set => self.modes.mouse_format = "sgr".into(),
                "1004" => self.modes.focus_events = set,
                "2004" => self.modes.bracketed_paste = set,
                "2026" => self.modes.sync_output = set,
                _ => {}
            }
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
                    '[' => {
                        self.csi_buf.clear();
                        self.ansi = AnsiState::Csi;
                    }
                    ']' => self.ansi = AnsiState::Osc,
                    _ => self.ansi = AnsiState::Normal,
                },
                AnsiState::Csi => {
                    if ('@'..='~').contains(&ch) {
                        if let Some(params) = self.csi_buf.strip_prefix('?').map(str::to_string) {
                            if ch == 'h' {
                                self.apply_dec_private_mode(&params, true);
                            } else if ch == 'l' {
                                self.apply_dec_private_mode(&params, false);
                            }
                        } else if ch == 'u'
                            && let Some(flags) = self.csi_buf.strip_prefix('>')
                        {
                            self.modes.kitty_keyboard_flags = flags.parse::<u8>().unwrap_or(1);
                        } else if ch == 'u' && self.csi_buf.starts_with('<') {
                            self.modes.kitty_keyboard_flags = 0;
                        }
                        self.csi_buf.clear();
                        self.ansi = AnsiState::Normal;
                    } else if self.csi_buf.len() < 64 {
                        self.csi_buf.push(ch);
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

    fn feed(&mut self, bytes: &[u8]) -> OscDelta {
        if bytes.is_empty() {
            return OscDelta::default();
        }
        let osc_delta = self.osc.feed(bytes);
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
                        None => break,
                    }
                }
            }
        }
        if consumed > 0 {
            self.utf8_buf.drain(0..consumed);
        }
        self.generation += 1;
        osc_delta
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
        let styled_rows = lines
            .iter()
            .map(|line| {
                vec![StyledSpan {
                    text: line.clone(),
                    fg_rgb: None,
                    bg_rgb: None,
                    attrs: 0,
                }]
            })
            .collect();
        let dirty_rows = (0..lines.len() as u16).collect();
        let cursor_row = lines.len().saturating_sub(1) as u16;
        ScreenSnapshot {
            backend: self.backend_name().to_string(),
            cols: self.cols,
            rows: self.rows,
            cursor_col: (self.cursor_col as u16).min(self.cols.saturating_sub(1)),
            cursor_row,
            cursor_visible: self.modes.cursor_visible,
            generation: self.generation,
            lines,
            styled_rows,
            dirty_rows,
            modes: self.modes.clone(),
            title: self.osc.title.clone(),
            cwd: self.osc.cwd.clone(),
            last_command_exit: self.osc.last_command_exit,
            scrollback_len: self.scrollback.len(),
        }
    }

    fn delta_snapshot(&mut self) -> ScreenDelta {
        let full = self.last_delta_gen == 0;
        let changed = self.generation != self.last_delta_gen;
        self.last_delta_gen = self.generation;
        let snap = self.snapshot();
        let dirty_rows = if changed || full {
            snap.lines
                .iter()
                .enumerate()
                .map(|(i, text)| DirtyRowSnapshot {
                    row: i as u16,
                    text: text.clone(),
                    spans: snap.styled_rows.get(i).cloned().unwrap_or_default(),
                })
                .collect()
        } else {
            Vec::new()
        };
        ScreenDelta {
            backend: snap.backend,
            cols: snap.cols,
            rows: snap.rows,
            cursor_col: snap.cursor_col,
            cursor_row: snap.cursor_row,
            cursor_visible: snap.cursor_visible,
            generation: snap.generation,
            full,
            dirty_rows,
            modes: snap.modes,
            title: snap.title,
            cwd: snap.cwd,
            scrollback_len: snap.scrollback_len,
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

    fn modes(&self) -> TerminalModes {
        self.modes.clone()
    }

    fn osc_state(&self) -> OscState {
        self.osc.snapshot()
    }

    fn vt_replay_bytes(&mut self, max_bytes: usize) -> Vec<u8> {
        let mut joined = self.scrollback_tail(512).join("\r\n");
        if joined.len() > max_bytes {
            let start = joined.ceil_char_boundary(joined.len() - max_bytes);
            joined = joined[start..].to_string();
        }
        joined.into_bytes()
    }

    fn take_pty_replies(&mut self) -> Vec<Vec<u8>> {
        Vec::new()
    }

    fn generation(&self) -> u64 {
        self.generation
    }
}
