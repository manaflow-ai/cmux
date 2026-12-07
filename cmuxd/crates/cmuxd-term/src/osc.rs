//! Streaming OSC (0/2 title, 7 CWD, 9/777/99 notifications, 52 clipboard, 133 semantic prompt)
//! and BEL tracker. Runs incrementally across arbitrary PTY read chunk boundaries.

use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::time::{SystemTime, UNIX_EPOCH};

const MAX_OSC_PAYLOAD: usize = 128 * 1024;
const MAX_RETAINED_NOTIFICATIONS: usize = 64;
const MAX_RETAINED_CLIPBOARD: usize = 16;

/// Desktop notification captured from OSC 9, OSC 777, or OSC 99.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalNotification {
    pub title: String,
    pub body: String,
    pub source: String,
    pub ts_ms: u64,
}

/// Clipboard action captured from OSC 52 (`write` carries decoded payload; `read` asks host).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClipboardEvent {
    pub selection: String,
    pub is_read: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data_b64: Option<String>,
    pub ts_ms: u64,
}

/// OSC 133 semantic prompt transition (`A` prompt, `B` input, `C` exec, `D;code` finished).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PromptMarker {
    pub phase: char,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i32>,
    pub ts_ms: u64,
}

/// Incremental deltas emitted by `OscTracker::feed`.
#[derive(Debug, Default, Clone)]
pub struct OscDelta {
    pub title_changed: Option<String>,
    pub cwd_changed: Option<String>,
    pub notifications: Vec<TerminalNotification>,
    pub clipboard: Vec<ClipboardEvent>,
    pub prompts: Vec<PromptMarker>,
    pub bells: u32,
}

/// Current snapshot of tracked OSC terminal metadata.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OscState {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_command_exit: Option<i32>,
    #[serde(default)]
    pub prompt_count: u64,
    #[serde(default)]
    pub in_command: bool,
    #[serde(default)]
    pub bell_count: u64,
    #[serde(default)]
    pub notifications: Vec<TerminalNotification>,
    #[serde(default)]
    pub last_clipboard_write: Option<ClipboardEvent>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ParseState {
    Ground,
    Esc,
    Osc,
    OscEsc,
}

/// Streaming byte-level OSC parser with zero allocations in the normal text fast path.
pub struct OscTracker {
    parse: ParseState,
    buf: Vec<u8>,
    pub title: Option<String>,
    pub cwd: Option<String>,
    pub last_command_exit: Option<i32>,
    pub prompt_count: u64,
    pub in_command: bool,
    pub bell_count: u64,
    notifications: VecDeque<TerminalNotification>,
    clipboard_writes: VecDeque<ClipboardEvent>,
}

impl Default for OscTracker {
    fn default() -> Self {
        Self::new()
    }
}

impl OscTracker {
    pub fn new() -> Self {
        Self {
            parse: ParseState::Ground,
            buf: Vec::new(),
            title: None,
            cwd: None,
            last_command_exit: None,
            prompt_count: 0,
            in_command: false,
            bell_count: 0,
            notifications: VecDeque::new(),
            clipboard_writes: VecDeque::new(),
        }
    }

    pub fn feed(&mut self, bytes: &[u8]) -> OscDelta {
        let mut delta = OscDelta::default();
        for &b in bytes {
            match self.parse {
                ParseState::Ground => {
                    if b == 0x1b {
                        self.parse = ParseState::Esc;
                    } else if b == 0x07 {
                        self.bell_count += 1;
                        delta.bells += 1;
                    }
                }
                ParseState::Esc => {
                    if b == b']' {
                        self.buf.clear();
                        self.parse = ParseState::Osc;
                    } else if b == 0x1b {
                        self.parse = ParseState::Esc;
                    } else {
                        self.parse = ParseState::Ground;
                    }
                }
                ParseState::Osc => {
                    if b == 0x07 {
                        self.dispatch_osc(&mut delta);
                        self.buf.clear();
                        self.parse = ParseState::Ground;
                    } else if b == 0x1b {
                        self.parse = ParseState::OscEsc;
                    } else if self.buf.len() < MAX_OSC_PAYLOAD {
                        self.buf.push(b);
                    }
                }
                ParseState::OscEsc => {
                    if b == b'\\' {
                        self.dispatch_osc(&mut delta);
                        self.buf.clear();
                        self.parse = ParseState::Ground;
                    } else {
                        self.buf.clear();
                        self.parse = ParseState::Ground;
                    }
                }
            }
        }
        delta
    }

    pub fn snapshot(&self) -> OscState {
        OscState {
            title: self.title.clone(),
            cwd: self.cwd.clone(),
            last_command_exit: self.last_command_exit,
            prompt_count: self.prompt_count,
            in_command: self.in_command,
            bell_count: self.bell_count,
            notifications: self.notifications.iter().cloned().collect(),
            last_clipboard_write: self.clipboard_writes.back().cloned(),
        }
    }

    fn dispatch_osc(&mut self, delta: &mut OscDelta) {
        let payload = String::from_utf8_lossy(&self.buf).into_owned();
        let Some((code, body)) = payload.split_once(';') else {
            return;
        };
        let ts_ms = now_ms();
        match code {
            "0" | "2" => {
                let title = body.to_string();
                if self.title.as_deref() != Some(title.as_str()) {
                    self.title = Some(title.clone());
                    delta.title_changed = Some(title);
                }
            }
            "7" => {
                if let Some(path) = parse_osc7_cwd(body)
                    && self.cwd.as_deref() != Some(path.as_str())
                {
                    self.cwd = Some(path.clone());
                    delta.cwd_changed = Some(path);
                }
            }
            // Ignore ConEmu/Ghostty OSC 9;4 progress reports; treat other OSC 9 as notification.
            "9" if !body.starts_with("4;") && !body.is_empty() => {
                let note = TerminalNotification {
                    title: self.title.clone().unwrap_or_else(|| "Terminal".into()),
                    body: body.to_string(),
                    source: "osc9".into(),
                    ts_ms,
                };
                self.push_notification(note.clone());
                delta.notifications.push(note);
            }
            "777" => {
                // rxvt/Ghostty OSC 777;notify;<title>;<body>
                if let Some(rest) = body.strip_prefix("notify;") {
                    let (title, msg) = rest.split_once(';').unwrap_or((rest, ""));
                    let note = TerminalNotification {
                        title: title.to_string(),
                        body: msg.to_string(),
                        source: "osc777".into(),
                        ts_ms,
                    };
                    self.push_notification(note.clone());
                    delta.notifications.push(note);
                }
            }
            "99" => {
                // Kitty OSC 99;<metadata>;<body>
                if let Some((_meta, msg)) = body.split_once(';')
                    && !msg.is_empty()
                {
                    let note = TerminalNotification {
                        title: self.title.clone().unwrap_or_else(|| "Terminal".into()),
                        body: msg.to_string(),
                        source: "osc99".into(),
                        ts_ms,
                    };
                    self.push_notification(note.clone());
                    delta.notifications.push(note);
                }
            }
            "52" => {
                if let Some((sel, data)) = body.split_once(';') {
                    let is_read = data == "?";
                    let ev = ClipboardEvent {
                        selection: if sel.is_empty() {
                            "c".into()
                        } else {
                            sel.to_string()
                        },
                        is_read,
                        data_b64: if is_read {
                            None
                        } else {
                            Some(data.to_string())
                        },
                        ts_ms,
                    };
                    if !is_read {
                        if self.clipboard_writes.len() >= MAX_RETAINED_CLIPBOARD {
                            self.clipboard_writes.pop_front();
                        }
                        self.clipboard_writes.push_back(ev.clone());
                    }
                    delta.clipboard.push(ev);
                }
            }
            "133" => {
                if let Some(first) = body.chars().next() {
                    let exit_code = if first == 'D' {
                        body.split(';')
                            .nth(1)
                            .and_then(|s| s.trim().parse::<i32>().ok())
                    } else {
                        None
                    };
                    match first {
                        'A' => {
                            self.prompt_count += 1;
                            self.in_command = false;
                        }
                        'C' => self.in_command = true,
                        'D' => {
                            self.in_command = false;
                            if exit_code.is_some() {
                                self.last_command_exit = exit_code;
                            }
                        }
                        _ => {}
                    }
                    delta.prompts.push(PromptMarker {
                        phase: first,
                        exit_code,
                        ts_ms,
                    });
                }
            }
            _ => {}
        }
    }

    fn push_notification(&mut self, note: TerminalNotification) {
        if self.notifications.len() >= MAX_RETAINED_NOTIFICATIONS {
            self.notifications.pop_front();
        }
        self.notifications.push_back(note);
    }
}

/// Decode `kitty-shell-cwd://host/path`, `file://host/encoded/path`, or a plain local path.
pub fn parse_osc7_cwd(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.contains('\0') {
        return None;
    }
    const KITTY_SCHEME: &str = "kitty-shell-cwd://";
    const FILE_SCHEME: &str = "file://";
    if trimmed
        .get(..KITTY_SCHEME.len())
        .is_some_and(|p| p.eq_ignore_ascii_case(KITTY_SCHEME))
    {
        // Ghostty/Kitty shell integration emits unencoded paths after `kitty-shell-cwd://HOST`.
        let rest = &trimmed[KITTY_SCHEME.len()..];
        let slash = rest.find('/')?;
        let path = &rest[slash..];
        return (!path.is_empty()).then(|| path.to_string());
    }
    if trimmed
        .get(..FILE_SCHEME.len())
        .is_some_and(|p| p.eq_ignore_ascii_case(FILE_SCHEME))
    {
        let rest = &trimmed[FILE_SCHEME.len()..];
        let slash = rest.find('/')?;
        let decoded = percent_decode(&rest[slash..]);
        return (!decoded.is_empty() && !decoded.contains('\0')).then_some(decoded);
    }
    if trimmed.starts_with('/') {
        return Some(trimmed.to_string());
    }
    None
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2]))
        {
            out.push((hi << 4) | lo);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}
