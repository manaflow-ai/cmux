//! A terminal's title as the program in it sets it (plans/cmux-next/osc-titles.md).
//!
//! libghostty-vt stores the OSC 0/2 title, but it treats xterm's title stack
//! (`CSI 22 ; Ps t` push, `CSI 23 ; Ps t` pop) as a no-op and drops OSC 1
//! (the icon name). [`TitleTracker`] follows the title in the output stream
//! and turns each pop into the `OSC 2` that restores the pushed title, and
//! an OSC 1 that comes before any OSC 0/2 into the `OSC 2` it stands for. The
//! rewrite only inserts bytes after a whole sequence, so the terminal, every
//! mirror fed the normalized stream and every attach client see one title.
//!
//! [`sanitize`] is the one way the daemon reads a title out of a terminal:
//! no control characters, no bidi overrides, at most 256 characters.
//! [`TabTitle::terminal`] is the one rule for what a tab shows of it: the
//! text without the leading status glyphs, and their [`TitleActivity`].

#[cfg(test)]
use std::borrow::Cow;
use std::sync::Arc;

pub(crate) use cmux_terminal_title_policy::sanitize;
pub use cmux_terminal_title_policy::TitleActivity;

/// The title read from `term`, sanitized; empty when the program set none.
pub(crate) fn read(term: &ghostty_vt::Terminal) -> String {
    sanitize(&term.title().unwrap_or_default())
}

/// What a tab shows of a title: its text and what its leading glyphs said.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TabTitle {
    /// The title without its leading status glyphs; empty for none.
    pub text: Arc<str>,
    /// What the stripped glyphs said; `None` when the title had none.
    pub activity: Option<TitleActivity>,
}

impl TabTitle {
    /// A page's title: shown as is (a remote terminal tab uses the terminal rule).
    pub fn page(raw: &str) -> Self {
        Self { text: Arc::from(raw), activity: None }
    }

    /// An already sanitized terminal title, split into display text and activity.
    pub fn terminal(raw: &str) -> Self {
        let (text, activity) = cmux_terminal_title_policy::split(raw);
        Self { text: Arc::from(text), activity }
    }
}

impl TabTitle {
    /// What a tab of `kind` (a tree tab's `kind`) shows of `raw`: a local or a
    /// remote terminal's title loses its status glyphs, any other shows as is.
    pub(crate) fn of_kind(kind: Option<&str>, raw: &str) -> Self {
        match kind {
            Some("pty" | crate::state::remote_terminal_tabs_store::REMOTE_TERMINAL_KIND) => {
                Self::terminal(raw)
            }
            _ => Self::page(raw),
        }
    }

    /// What a `list-workspaces` tab shows: its `title_text` and
    /// `title_activity`, or, from a daemon before them, the rule of its kind
    /// over its raw `title`. Clients show this and never the raw title, which
    /// keeps a spinner frame the daemon does not announce.
    pub fn of_tree_tab(tab: &serde_json::Value) -> Self {
        let field = |name| tab.get(name).and_then(serde_json::Value::as_str);
        let Some(text) = field("title_text") else {
            return Self::of_kind(field("kind"), field("title").unwrap_or_default());
        };
        let activity = field("title_activity").and_then(TitleActivity::from_wire);
        Self { text: Arc::from(text), activity }
    }
}

/// Stores `title` as the terminal's raw title. Returns it when what a tab
/// shows of it ([`TabTitle::terminal`]) moved: a spinner frame, or a program
/// that writes the same title again, announces nothing.
pub(crate) fn store(stored: &mut String, title: String) -> Option<String> {
    if *stored == title {
        return None;
    }
    let moved = TabTitle::terminal(stored) != TabTitle::terminal(&title);
    *stored = title;
    moved.then(|| stored.clone())
}

/// How many pushed titles the stack keeps, as xterm does.
const MAX_STACK: usize = 10;
/// The most title bytes kept: libghostty-vt cuts a title to 1024 bytes too.
const MAX_TITLE_BYTES: usize = 1024;
/// The most CSI parameter bytes followed; a longer CSI is no title op.
const MAX_CSI_BYTES: usize = 16;

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
enum ScanState {
    #[default]
    Ground,
    Escape,
    Csi,
    /// A CSI too long or too odd to be a title op: skipped to its final byte.
    CsiIgnore,
    Osc,
    /// An ESC inside an OSC: `\` ends it (ST), anything else aborts it.
    OscEscape,
}

/// Follows OSC 0/1/2 and the xterm title stack across output chunks.
#[derive(Debug, Default)]
pub(crate) struct TitleTracker {
    state: ScanState,
    csi: Vec<u8>,
    osc: Vec<u8>,
    /// The title as the stream set it: what a push saves.
    title: Vec<u8>,
    /// An OSC 0 or 2 set the title; from then on OSC 1 names only the icon.
    titled: bool,
    stack: Vec<Vec<u8>>,
}

impl TitleTracker {
    /// `data` with the title sequences libghostty-vt cannot apply rewritten
    /// into the `OSC 2` that applies them; borrowed when nothing changed. The
    /// output paths run it inside `terminal_metadata`'s one shared scan.
    #[cfg(test)]
    // perf-hot: 0.1ns/byte terminal-output-scan (every output byte, host and daemon)
    pub(crate) fn rewrite<'a>(&mut self, data: &'a [u8]) -> Cow<'a, [u8]> {
        let mut out: Option<Vec<u8>> = None;
        let mut copied = 0;
        let mut index = 0;
        while let Some(rest) = data.get(index..) {
            // On the ground only an ESC starts a sequence: jump to the next one.
            if self.state == ScanState::Ground {
                let Some(offset) = memchr::memchr(0x1b, rest) else { break };
                index = index.saturating_add(offset);
                // A whole CSI that is no window op (an SGR color, a cursor
                // move) leaves the scan as it was: jump over it at once.
                let skip = csi_not_window_op_len(data.get(index..).unwrap_or_default());
                if skip > 0 {
                    index = index.saturating_add(skip);
                    continue;
                }
            }
            let Some(&byte) = data.get(index) else { break };
            index = index.saturating_add(1);
            let Some(title) = self.step(byte) else { continue };
            let out = out.get_or_insert_with(|| {
                Vec::with_capacity(data.len().saturating_add(title.len()).saturating_add(6))
            });
            out.extend_from_slice(data.get(copied..index).unwrap_or_default());
            copied = index;
            out.extend_from_slice(b"\x1b]2;");
            out.extend_from_slice(&title);
            out.push(0x07);
        }
        match out {
            None => Cow::Borrowed(data),
            Some(mut out) => {
                out.extend_from_slice(data.get(copied..).unwrap_or_default());
                Cow::Owned(out)
            }
        }
    }

    /// Whether the tracker is outside every sequence: only an ESC moves it.
    pub(crate) fn on_ground(&self) -> bool {
        self.state == ScanState::Ground
    }

    /// One byte of the shared output scan (`terminal_metadata`); `Some(title)`
    /// when the sequence it ends needs an `OSC 2 ; title` right after it.
    pub(crate) fn step_byte(&mut self, byte: u8) -> Option<Vec<u8>> {
        self.step(byte)
    }

    /// Advances over one byte; `Some(title)` when the sequence it ends needs
    /// an `OSC 2 ; title` right after it.
    fn step(&mut self, byte: u8) -> Option<Vec<u8>> {
        match self.state {
            ScanState::Ground => {
                if byte == 0x1b {
                    self.state = ScanState::Escape;
                }
                None
            }
            ScanState::Escape => {
                self.state = match byte {
                    b'[' => {
                        self.csi.clear();
                        ScanState::Csi
                    }
                    b']' => {
                        self.osc.clear();
                        ScanState::Osc
                    }
                    0x1b => ScanState::Escape,
                    _ => ScanState::Ground,
                };
                None
            }
            ScanState::Csi | ScanState::CsiIgnore => match byte {
                0x40..=0x7e => {
                    let ignored = self.state == ScanState::CsiIgnore;
                    self.state = ScanState::Ground;
                    let title = (!ignored && byte == b't').then(|| self.window_op()).flatten();
                    // The parameters live only inside a CSI, so a CSI the
                    // scan jumps (`csi_not_window_op_len`) leaves the same state.
                    self.csi.clear();
                    title
                }
                0x1b => {
                    self.csi.clear();
                    self.state = ScanState::Escape;
                    None
                }
                0x18 | 0x1a => {
                    self.csi.clear();
                    self.state = ScanState::Ground;
                    None
                }
                b'0'..=b'9' | b';'
                    if self.state == ScanState::Csi && self.csi.len() < MAX_CSI_BYTES =>
                {
                    self.csi.push(byte);
                    None
                }
                // C0 controls run inside a CSI without ending it.
                0x00..=0x1f => None,
                _ => {
                    self.state = ScanState::CsiIgnore;
                    None
                }
            },
            ScanState::Osc => match byte {
                0x07 => {
                    self.state = ScanState::Ground;
                    self.osc_end()
                }
                0x1b => {
                    self.state = ScanState::OscEscape;
                    None
                }
                0x18 | 0x1a => {
                    self.state = ScanState::Ground;
                    None
                }
                _ => {
                    if self.osc.len() < MAX_TITLE_BYTES + 8 {
                        self.osc.push(byte);
                    }
                    None
                }
            },
            ScanState::OscEscape => {
                if byte == b'\\' {
                    self.state = ScanState::Ground;
                    return self.osc_end();
                }
                // Another sequence aborted the OSC: the terminal applied it,
                // but nothing can go between this ESC and its sequence.
                let _ = self.osc_end();
                self.state = ScanState::Escape;
                self.step(byte)
            }
        }
    }

    /// `CSI Ps ; Ps t`: 22 pushes and 23 pops the title (second parameter 0,
    /// 2 or none; 1 is the icon name only).
    fn window_op(&mut self) -> Option<Vec<u8>> {
        let mut params = self.csi.split(|&b| b == b';');
        let op = params.next().filter(|p| !p.is_empty());
        let which = params.next().filter(|p| !p.is_empty());
        let which_title = matches!(which, None | Some(b"0") | Some(b"2"));
        match op {
            Some(b"22") if which_title => {
                if self.stack.len() == MAX_STACK {
                    self.stack.remove(0);
                }
                self.stack.push(self.title.clone());
                None
            }
            Some(b"23") if which_title => {
                let title = self.stack.pop()?;
                self.title = title.clone();
                Some(title)
            }
            _ => None,
        }
    }

    fn osc_end(&mut self) -> Option<Vec<u8>> {
        let split = self.osc.iter().position(|&b| b == b';')?;
        let (command, payload) = (&self.osc[..split], &self.osc[split + 1..]);
        let payload = clip_utf8(payload, MAX_TITLE_BYTES);
        match command {
            b"0" | b"2" => {
                self.title = payload.to_vec();
                self.titled = true;
                None
            }
            b"1" if !self.titled => {
                self.title = payload.to_vec();
                Some(self.title.clone())
            }
            _ => None,
        }
    }
}

/// Length of the complete CSI at the start of `data` (`ESC [`, parameter
/// and intermediate bytes, then a final byte other than `t`), or 0 when
/// `data` does not start with one. Such a CSI is no title op: stepping over
/// it ends on the ground with nothing to rewrite, so the scan jumps it.
pub(crate) fn csi_not_window_op_len(data: &[u8]) -> usize {
    if data.get(..2) != Some(b"\x1b[".as_slice()) {
        return 0;
    }
    let rest = data.get(2..).unwrap_or_default();
    let Some(end) = rest.iter().position(|byte| !(0x20..=0x3f).contains(byte)) else {
        return 0;
    };
    match rest.get(end) {
        Some(&fin) if (0x40..=0x7e).contains(&fin) && fin != b't' => end.saturating_add(3),
        _ => 0,
    }
}

/// At most `max` bytes of `bytes`, never ending inside a UTF-8 sequence.
fn clip_utf8(bytes: &[u8], max: usize) -> &[u8] {
    if bytes.len() <= max {
        return bytes;
    }
    let mut end = max;
    while end > 0 && (bytes[end] & 0xC0) == 0x80 {
        end -= 1;
    }
    &bytes[..end]
}

#[cfg(test)]
#[path = "terminal_title_tests.rs"]
mod tests;
