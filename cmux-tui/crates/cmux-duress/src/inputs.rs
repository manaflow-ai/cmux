//! The recordings the load is expanded from: a Claude Code PTY session (`{"t_ms","b64"}` lines)
//! and an acpmux chat (`EventRecord` lines), found in the repository by default, each read once
//! with its SHA-256 so `duress.json` names exactly what the load came from.

use std::borrow::Cow;
use std::collections::HashSet;
use std::path::{Path, PathBuf};

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

/// The recorded Claude Code session, relative to the repository root.
pub const DEFAULT_PTY: &str =
    "cmux-tui/crates/cmux-agent-cli-render/tests/fixtures/claude-code-2.1.310/pty.jsonl";
/// chat-sim's own recorded lane session, relative to the repository root.
pub const DEFAULT_CHAT: &str = "webviews/test/fixtures/chat-sim/replay-lane-session.ndjson";

/// One input file as `duress.json` names it.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Source {
    pub path: PathBuf,
    pub sha256: String,
    pub bytes: u64,
}

/// One PTY write, `t_ms` relative to the recording's first write.
#[derive(Clone, Debug, PartialEq)]
pub struct PtyChunk {
    pub t_ms: u64,
    pub bytes: Vec<u8>,
}

/// One chat record: the envelope's fields, `msg` kept as the recording wrote it.
#[derive(Clone, Debug)]
pub struct ChatRecord {
    pub session_id: String,
    pub at: u64,
    pub dir: String,
    pub kind: String,
    pub msg: String,
}

/// Both recordings, parsed.
#[derive(Clone, Debug)]
pub struct Inputs {
    pub pty_source: Source,
    pub chat_source: Source,
    pub pty: Vec<PtyChunk>,
    pub chat: Vec<ChatRecord>,
}

#[derive(Deserialize)]
struct PtyLine<'a> {
    t_ms: Option<u64>,
    #[serde(borrow)]
    b64: Option<Cow<'a, str>>,
}

#[derive(Deserialize)]
struct ChatLine<'a> {
    #[serde(rename = "sessionId")]
    session_id: String,
    at: u64,
    dir: String,
    kind: String,
    #[serde(borrow)]
    msg: &'a serde_json::value::RawValue,
}

impl Inputs {
    /// Reads both recordings.
    pub fn load(pty: &Path, chat: &Path) -> Result<Self, String> {
        let (pty_source, pty_text) = read(pty)?;
        let (chat_source, chat_text) = read(chat)?;
        Ok(Self {
            pty: parse_pty(&pty_text).map_err(|error| format!("{}: {error}", pty.display()))?,
            chat: parse_chat(&chat_text).map_err(|error| format!("{}: {error}", chat.display()))?,
            pty_source,
            chat_source,
        })
    }

    /// The default recordings under `repo`.
    pub fn load_repo(repo: &Path) -> Result<Self, String> {
        Self::load(&repo.join(DEFAULT_PTY), &repo.join(DEFAULT_CHAT))
    }
}

fn read(path: &Path) -> Result<(Source, String), String> {
    let text =
        std::fs::read_to_string(path).map_err(|error| format!("{}: {error}", path.display()))?;
    let source = Source {
        path: path.to_owned(),
        sha256: hex::encode(Sha256::digest(text.as_bytes())),
        bytes: text.len() as u64,
    };
    Ok((source, text))
}

/// The recording's writes; lines without bytes (a resize) are skipped, times rebased to 0.
pub fn parse_pty(text: &str) -> Result<Vec<PtyChunk>, String> {
    let mut chunks = Vec::with_capacity(text.len() / 128);
    let mut first = None;
    for (number, line) in text.lines().enumerate().filter(|(_, line)| !line.trim().is_empty()) {
        let parsed: PtyLine<'_> =
            serde_json::from_str(line).map_err(|error| format!("line {}: {error}", number + 1))?;
        let (Some(t_ms), Some(b64)) = (parsed.t_ms, parsed.b64) else {
            continue;
        };
        let bytes = STANDARD
            .decode(b64.as_bytes())
            .map_err(|error| format!("line {}: {error}", number + 1))?;
        let first = *first.get_or_insert(t_ms);
        chunks.push(PtyChunk { t_ms: t_ms.saturating_sub(first), bytes });
    }
    if chunks.is_empty() {
        return Err("no PTY writes".to_owned());
    }
    Ok(chunks)
}

/// The recording's records, in order.
pub fn parse_chat(text: &str) -> Result<Vec<ChatRecord>, String> {
    let mut records = Vec::with_capacity(text.len() / 256);
    for (number, line) in text.lines().enumerate().filter(|(_, line)| !line.trim().is_empty()) {
        let parsed: ChatLine<'_> =
            serde_json::from_str(line).map_err(|error| format!("line {}: {error}", number + 1))?;
        records.push(ChatRecord {
            session_id: parsed.session_id,
            at: parsed.at,
            dir: parsed.dir,
            kind: parsed.kind,
            msg: parsed.msg.get().to_owned(),
        });
    }
    if records.is_empty() {
        return Err("no chat records".to_owned());
    }
    Ok(records)
}

/// Accumulates one printable word at a time while stripping terminal escapes, avoiding a full
/// intermediate decoded transcript buffer and per-word rescans.
struct WordCollector {
    seen: HashSet<String>,
    words: Vec<String>,
    buf: String,
    chars: usize,
    has_alpha: bool,
    has_replacement: bool,
}

impl WordCollector {
    fn new() -> Self {
        Self {
            seen: HashSet::new(),
            words: Vec::new(),
            buf: String::with_capacity(32),
            chars: 0,
            has_alpha: false,
            has_replacement: false,
        }
    }

    #[inline]
    fn flush(&mut self) {
        if self.chars == 0 {
            return;
        }
        if (2..=24).contains(&self.chars)
            && self.has_alpha
            && !self.has_replacement
            && !self.seen.contains(self.buf.as_str())
        {
            let owned = self.buf.clone();
            self.seen.insert(owned.clone());
            self.words.push(owned);
        }
        self.buf.clear();
        self.chars = 0;
        self.has_alpha = false;
        self.has_replacement = false;
    }

    #[inline]
    fn push_ascii(&mut self, byte: u8) {
        if byte <= 0x20 || byte == 0x7f {
            self.flush();
            return;
        }
        self.chars += 1;
        if self.chars <= 24 {
            if byte.is_ascii_alphabetic() {
                self.has_alpha = true;
            }
            self.buf.push(char::from(byte));
        }
    }

    #[inline]
    fn push_char(&mut self, c: char) {
        if c.is_control() || c.is_whitespace() {
            self.flush();
            return;
        }
        self.chars += 1;
        if c == '\u{fffd}' {
            self.has_replacement = true;
        } else if self.chars <= 24 {
            if c.is_alphabetic() {
                self.has_alpha = true;
            }
            self.buf.push(c);
        }
    }

    fn feed_valid_str(&mut self, s: &str) {
        let bytes = s.as_bytes();
        let mut i = 0usize;
        while let Some(&b) = bytes.get(i) {
            if b == 0x1b {
                i += 1;
                match bytes.get(i).copied() {
                    Some(b'[') => {
                        // CSI: parameters, then a final byte in @..~.
                        i += 1;
                        let mut last = b' ';
                        while let Some(&cb) = bytes.get(i) {
                            i += 1;
                            last = cb;
                            if (b'@'..=b'~').contains(&cb) {
                                break;
                            }
                        }
                        if matches!(last, b'G' | b'C' | b'D' | b'A' | b'B' | b'H') {
                            self.flush();
                        }
                    }
                    Some(b']') => {
                        // OSC: up to BEL or ST.
                        i += 1;
                        while let Some(&ob) = bytes.get(i) {
                            i += 1;
                            if ob == 0x07 {
                                break;
                            }
                            if ob == 0x1b && bytes.get(i) == Some(&b'\\') {
                                i += 1;
                                break;
                            }
                        }
                    }
                    Some(nb) if nb < 0x80 => {
                        i += 1;
                    }
                    Some(_) => {
                        if let Some(ch) = s.get(i..).and_then(|tail| tail.chars().next()) {
                            i += ch.len_utf8();
                        } else {
                            break;
                        }
                    }
                    None => break,
                }
            } else if b < 0x80 {
                self.push_ascii(b);
                i += 1;
            } else if let Some(ch) = s.get(i..).and_then(|tail| tail.chars().next()) {
                self.push_char(ch);
                i += ch.len_utf8();
            } else {
                break;
            }
        }
    }

    fn feed_lossy_chars(&mut self, s: &str) {
        let mut iter = s.chars().peekable();
        while let Some(c) = iter.next() {
            match c {
                '\u{1b}' => match iter.next() {
                    Some('[') => {
                        // CSI: parameters, then a final byte in @..~.
                        let mut last = ' ';
                        for c in iter.by_ref() {
                            last = c;
                            if ('@'..='~').contains(&c) {
                                break;
                            }
                        }
                        if matches!(last, 'G' | 'C' | 'D' | 'A' | 'B' | 'H') {
                            self.flush();
                        }
                    }
                    Some(']') => {
                        // OSC: up to BEL or ST.
                        while let Some(c) = iter.next() {
                            if c == '\u{7}' || (c == '\u{1b}' && iter.next_if_eq(&'\\').is_some()) {
                                break;
                            }
                        }
                    }
                    _ => {}
                },
                c if c.is_control() => self.flush(),
                c => self.push_char(c),
            }
        }
    }
}

/// The recording's printable text with the escape sequences taken out (a cursor move that stands
/// for a space becomes one), split into words: the vocabulary synthesized rows are written from.
pub fn printable_words(chunks: &[PtyChunk]) -> Vec<String> {
    let mut collector = WordCollector::new();
    for chunk in chunks {
        match std::str::from_utf8(&chunk.bytes) {
            Ok(s) => collector.feed_valid_str(s),
            Err(_) => {
                let decoded = String::from_utf8_lossy(&chunk.bytes);
                collector.feed_lossy_chars(&decoded);
            }
        }
        collector.flush();
    }
    collector.words
}
