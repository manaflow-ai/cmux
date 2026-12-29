//! The native read-only transcript (hq RFD 0121, "a native Rust transcript, first read-only behind a
//! flag"; built as one design with hq `docs/design/gui-chat-speed-ceiling.md`, whose verdict takes the
//! row heights from Rust).
//!
//! Leo: "Why should non visible thing even affect the renderer thread anyways?" The React transcript
//! shapes every turn (shapeTurn, foldTailTurns, isWorkNarration: 13.8% of the renderer main thread's
//! busy time in the replay under 4x load) on the same thread that produces the visible frames. This
//! crate does the visible viewport's part in Rust instead, where the page's main thread never runs it:
//! the page's experiment switch `nativeTranscript` starts a Worker that loads this crate as wasm
//! (`wasm.rs`), hands it the daemon's socket messages as they arrive, and paints the lines
//! [`Transcript::layout`] gives it onto an OffscreenCanvas on the Worker's own frame clock.
//!
//! - [`Transcript::message`]: one daemon socket message (JSON-RPC text): an `_acpmux/event`
//!   notification, or an attach answer with its `events`. Parsing is here too, not in the page.
//! - Rows: the person's messages, the agent's replies (a short progress note such as "Let me check
//!   the logs." is quiet, [`is_work_narration`], the port of turns.ts `isWorkNarration`), its
//!   thinking, and its tool calls (a call's later updates change its row in place). Only the newest
//!   [`KEEP`] rows are kept: the native view draws the visible tail, never the whole history.
//! - [`Transcript::layout`]: the viewport's lines, wrapped to its width with the page's measured
//!   glyph advances ([`Advance`]), bottom-anchored on the newest row. A row's wrap is kept until its
//!   text or the width changes, so a frame that brings one chunk re-wraps one row.
//!
//! Read-only: nothing here sends to the agent; the React transcript stays the chat's own view.

use std::collections::VecDeque;

use serde_json::Value;

mod json_scan;
mod narration;
#[cfg(target_arch = "wasm32")]
mod wasm;

/// Rows kept: the visible tail and a few screens above it.
pub const KEEP: usize = 200;
/// A row's text past this many bytes is laid out from its tail only (a long thought or reply shows
/// its newest part at the bottom of the viewport).
pub const TAIL_BYTES: usize = 4000;

/// How a row draws: the page maps each to its color.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Style {
    /// The person's message.
    User = 0,
    /// An agent reply that is a takeaway.
    Reply = 1,
    /// An agent reply that is only progress narration ([`is_work_narration`]).
    Quiet = 2,
    /// The agent's thinking.
    Thought = 3,
    /// A tool call.
    Tool = 4,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Kind {
    User,
    Reply,
    Thought,
    Tool,
}

#[derive(Debug)]
struct Row {
    kind: Kind,
    /// `messageId` of a reply, `toolCallId` of a tool call.
    key: Option<String>,
    text: String,
    /// Classification of the current reply text, computed only when the row is laid out.
    reply_style: Option<Style>,
    /// Width bits (`f32::to_bits`) for which `wrap_lines` is valid; `None` when dirty.
    wrap_width: Option<u32>,
    /// Cached byte ranges of `text`'s laid-out tail (reused across chunks without reallocating).
    wrap_lines: Vec<(usize, usize)>,
}

impl Row {
    fn new(kind: Kind, key: Option<String>, text: String) -> Self {
        Self { kind, key, text, reply_style: None, wrap_width: None, wrap_lines: Vec::new() }
    }

    fn text_changed(&mut self) {
        self.reply_style = None;
        self.wrap_width = None;
    }

    fn style(&mut self) -> Style {
        match self.kind {
            Kind::User => Style::User,
            Kind::Reply => {
                if let Some(style) = self.reply_style {
                    return style;
                }
                let style = if is_work_narration(&self.text) { Style::Quiet } else { Style::Reply };
                self.reply_style = Some(style);
                style
            }
            Kind::Thought => Style::Thought,
            Kind::Tool => Style::Tool,
        }
    }
}

/// The page's glyph advances, in CSS px: printable ASCII measured once by the Worker's canvas, and one
/// width for every other character.
#[derive(Clone, Debug, PartialEq)]
pub struct Advance {
    ascii: [f32; 95],
    other: f32,
}

impl Advance {
    /// `ascii[i]` is the advance of the character `' ' + i`; a missing entry reads as `other`.
    pub fn new(ascii: &[f32], other: f32) -> Self {
        let mut table = [other; 95];
        for (slot, width) in table.iter_mut().zip(ascii) {
            *slot = *width;
        }
        Self { ascii: table, other }
    }

    /// A fixed-pitch advance: every character `width` wide (tests, and before the page measured).
    pub fn fixed(width: f32) -> Self {
        Self::new(&[], width)
    }

    fn of(&self, c: char) -> f32 {
        let slot = (c as u32).checked_sub(32).and_then(|code| usize::try_from(code).ok());
        slot.and_then(|slot| self.ascii.get(slot)).copied().unwrap_or(self.other)
    }

    #[inline]
    fn of_ascii(&self, b: u8) -> f32 {
        if (32..=126).contains(&b) {
            self.ascii.get(usize::from(b - 32)).copied().unwrap_or(self.other)
        } else {
            self.other
        }
    }

    fn text(&self, text: &str) -> f32 {
        text.chars().map(|c| self.of(c)).sum()
    }
}

/// One laid-out line: its text, its style and its baseline in px from the viewport's top.
#[derive(Clone, Debug, PartialEq)]
pub struct Line<'a> {
    pub text: &'a str,
    pub style: Style,
    pub y: f32,
}

/// The chat's visible tail, shaped as rows.
#[derive(Debug, Default)]
pub struct Transcript {
    rows: VecDeque<Row>,
    /// Glyph metrics used by every cached wrap, including currently hidden rows.
    wrap_advance: Option<Advance>,
    /// Last rendered line count, used to size `layout`'s output vector in a single pass.
    last_layout_lines: usize,
}

impl Transcript {
    pub fn new() -> Self {
        Self::default()
    }

    /// Rows kept now.
    pub fn len(&self) -> usize {
        self.rows.len()
    }

    pub fn is_empty(&self) -> bool {
        self.rows.is_empty()
    }

    /// One socket message from the daemon. True when the rows changed.
    pub fn message(&mut self, text: &str) -> bool {
        if let Ok(parsed) = json_scan::parse_message(text) {
            return match parsed {
                json_scan::ParsedMessage::Single(ev) => self.apply_parsed_event(ev),
                json_scan::ParsedMessage::Attach(events) => {
                    let mut changed = false;
                    for ev in events {
                        changed |= self.apply_parsed_event(ev);
                    }
                    changed
                }
                json_scan::ParsedMessage::None => false,
            };
        }
        let Ok(message) = serde_json::from_str::<Value>(text) else {
            return false;
        };
        if message.get("method").and_then(Value::as_str) == Some("_acpmux/event") {
            return message.get("params").is_some_and(|event| self.event(event));
        }
        // An attach answer: the events the session has so far.
        let Some(events) =
            message.get("result").and_then(|result| result.get("events")).and_then(Value::as_array)
        else {
            return false;
        };
        let mut changed = false;
        for event in events {
            changed |= self.event(event);
        }
        changed
    }

    fn apply_parsed_event(&mut self, ev: json_scan::ParsedEvent<'_>) -> bool {
        let Some(kind) = ev.kind else {
            return false;
        };
        let changed = match kind {
            json_scan::EventKind::UserMessage => {
                let text = ev.user_text.map_or_else(String::new, std::borrow::Cow::into_owned);
                self.push(Row::new(Kind::User, None, text));
                true
            }
            json_scan::EventKind::AgentMessageChunk => self.append(
                Kind::Reply,
                ev.message_id.as_deref(),
                ev.chunk_text.as_deref().unwrap_or(""),
            ),
            json_scan::EventKind::AgentThoughtChunk => {
                self.append(Kind::Thought, None, ev.chunk_text.as_deref().unwrap_or(""))
            }
            json_scan::EventKind::ToolCall => {
                let key = ev.tool_call_id.map(std::borrow::Cow::into_owned);
                let line = format_tool_line(
                    ev.tool.as_deref().unwrap_or(""),
                    ev.title.as_deref().unwrap_or(""),
                    ev.status.map(json_scan::ToolStatus::as_str),
                );
                self.push(Row::new(Kind::Tool, key, line));
                true
            }
            json_scan::EventKind::ToolCallUpdate => {
                let Some(key) = ev.tool_call_id.as_deref() else {
                    return false;
                };
                self.tool_update_parts(
                    key,
                    ev.tool.as_deref().unwrap_or(""),
                    ev.title.as_deref().unwrap_or(""),
                    ev.status.map(json_scan::ToolStatus::as_str),
                )
            }
            json_scan::EventKind::Other => false,
        };
        while self.rows.len() > KEEP {
            self.rows.pop_front();
        }
        changed
    }

    /// One event record (`{kind, msg}`). True when the rows changed.
    pub fn event(&mut self, event: &Value) -> bool {
        let Some(kind) = event.get("kind").and_then(Value::as_str) else {
            return false;
        };
        let changed = match kind {
            "user_message" => {
                let text = event
                    .get("msg")
                    .and_then(|msg| msg.get("text"))
                    .and_then(Value::as_str)
                    .unwrap_or("");
                self.push(Row::new(Kind::User, None, text.to_owned()));
                true
            }
            "agent_message_chunk" => {
                let update = event_update(event);
                let key = update.get("messageId").and_then(Value::as_str);
                self.append(Kind::Reply, key, chunk_text(update))
            }
            "agent_thought_chunk" => {
                let update = event_update(event);
                self.append(Kind::Thought, None, chunk_text(update))
            }
            "tool_call" => {
                let update = event_update(event);
                let key = update.get("toolCallId").and_then(Value::as_str).map(str::to_owned);
                self.push(Row::new(Kind::Tool, key, tool_line(update)));
                true
            }
            "tool_call_update" => self.tool_update(event_update(event)),
            _ => false,
        };
        while self.rows.len() > KEEP {
            self.rows.pop_front();
        }
        changed
    }

    fn push(&mut self, row: Row) {
        self.rows.push_back(row);
    }

    /// A chunk joins the newest row when it is the same reply (or thought); otherwise it starts one.
    fn append(&mut self, kind: Kind, key: Option<&str>, chunk: &str) -> bool {
        if let Some(last) = self.rows.back_mut()
            && last.kind == kind
            && (key.is_none() || last.key.as_deref() == key)
        {
            if chunk.is_empty() {
                return false;
            }
            last.text.push_str(chunk);
            last.text_changed();
            return true;
        }
        self.push(Row::new(kind, key.map(str::to_owned), chunk.to_owned()));
        true
    }

    fn tool_update(&mut self, update: &Value) -> bool {
        let Some(key) = update.get("toolCallId").and_then(Value::as_str) else {
            return false;
        };
        let title = update.get("title").and_then(Value::as_str).unwrap_or("");
        let tool = update
            .get("_meta")
            .and_then(|meta| meta.get("claude"))
            .and_then(|claude| claude.get("tool"))
            .and_then(Value::as_str)
            .unwrap_or("");
        let status = match update.get("status").and_then(Value::as_str) {
            Some(status @ ("failed" | "completed")) => Some(status),
            _ => None,
        };
        self.tool_update_parts(key, tool, title, status)
    }

    fn tool_update_parts(
        &mut self,
        key: &str,
        tool: &str,
        title: &str,
        status: Option<&str>,
    ) -> bool {
        if tool.is_empty() && title.is_empty() {
            return false;
        }
        // A call's updates come while it runs: its row is near the tail.
        let Some(row) = self
            .rows
            .iter_mut()
            .rev()
            .take(64)
            .find(|row| row.kind == Kind::Tool && row.key.as_deref() == Some(key))
        else {
            return false;
        };
        if tool_line_equals(&row.text, tool, title, status) {
            return false;
        }
        write_tool_line(&mut row.text, tool, title, status);
        row.text_changed();
        true
    }

    /// The lines the viewport shows, top to bottom: the newest row's last line sits `pad` above the
    /// bottom, each row `gap` below the one before it.
    pub fn layout(&mut self, view: &View, advance: &Advance) -> Vec<Line<'_>> {
        // A new measurement can change wrapping without changing the viewport's width.
        if self.wrap_advance.as_ref() != Some(advance) {
            self.wrap_advance = Some(advance.clone());
            for row in &mut self.rows {
                row.wrap_width = None;
            }
        }
        let width = (view.width - 2.0 * view.pad).max(view.line_height);
        let bits = width.to_bits();
        let mut lines = Vec::with_capacity(self.last_layout_lines.max(16));
        let mut bottom = view.height - view.pad;
        for row in self.rows.iter_mut().rev() {
            if bottom <= 0.0 {
                break;
            }
            let style = row.style();
            let slice = tail(&row.text);
            let base = row.text.len().saturating_sub(slice.len());
            if row.wrap_width != Some(bits) {
                wrap_into(slice, width, advance, &mut row.wrap_lines);
                row.wrap_width = Some(bits);
            }
            for &(start, end) in row.wrap_lines.iter().rev() {
                if bottom <= 0.0 {
                    break;
                }
                let lo = base.saturating_add(start);
                let hi = base.saturating_add(end);
                lines.push(Line { text: row.text.get(lo..hi).unwrap_or(""), style, y: bottom });
                bottom -= view.line_height;
            }
            bottom -= view.gap;
        }
        self.last_layout_lines = lines.len();
        // Collected newest-first; the page draws top to bottom.
        lines.reverse();
        lines
    }
}

/// The viewport, in CSS px.
#[derive(Clone, Copy, Debug)]
pub struct View {
    pub width: f32,
    pub height: f32,
    pub line_height: f32,
    /// Space between rows.
    pub gap: f32,
    /// Inset on every side.
    pub pad: f32,
}

fn event_update(event: &Value) -> &Value {
    event
        .get("msg")
        .and_then(|msg| msg.get("params"))
        .and_then(|params| params.get("update"))
        .unwrap_or(&Value::Null)
}

fn chunk_text(update: &Value) -> &str {
    update
        .get("content")
        .and_then(|content| content.get("text"))
        .and_then(Value::as_str)
        .unwrap_or("")
}

fn tool_line_equals(existing: &str, tool: &str, title: &str, status: Option<&str>) -> bool {
    let has_space = !tool.is_empty() && !title.is_empty();
    let expected_len = tool
        .len()
        .saturating_add(usize::from(has_space))
        .saturating_add(title.len())
        .saturating_add(status.map_or(0, |s| s.len().saturating_add(3)));
    if existing.len() != expected_len {
        return false;
    }
    let mut rest = existing;
    if !tool.is_empty() {
        let Some(after) = rest.strip_prefix(tool) else {
            return false;
        };
        rest = after;
        if has_space {
            let Some(after) = rest.strip_prefix(' ') else {
                return false;
            };
            rest = after;
        }
    }
    let Some(after) = rest.strip_prefix(title) else {
        return false;
    };
    rest = after;
    match status {
        Some(s) => {
            rest.strip_prefix(" (").and_then(|r| r.strip_prefix(s)).is_some_and(|r| r == ")")
        }
        None => rest.is_empty(),
    }
}

fn write_tool_line(out: &mut String, tool: &str, title: &str, status: Option<&str>) {
    out.clear();
    if tool.is_empty() && title.is_empty() {
        return;
    }
    let cap = tool
        .len()
        .saturating_add(usize::from(!tool.is_empty() && !title.is_empty()))
        .saturating_add(title.len())
        .saturating_add(status.map_or(0, |s| s.len().saturating_add(3)));
    out.reserve(cap);
    if !tool.is_empty() {
        out.push_str(tool);
        if !title.is_empty() {
            out.push(' ');
        }
    }
    out.push_str(title);
    if let Some(status) = status {
        out.push_str(" (");
        out.push_str(status);
        out.push(')');
    }
}

fn format_tool_line(tool: &str, title: &str, status: Option<&str>) -> String {
    if tool.is_empty() && title.is_empty() {
        return String::new();
    }
    let mut out = String::new();
    write_tool_line(&mut out, tool, title, status);
    out
}

/// A tool call's one line: its title, and its status once it is not running.
fn tool_line(update: &Value) -> String {
    let title = update.get("title").and_then(Value::as_str).unwrap_or("");
    let tool = update
        .get("_meta")
        .and_then(|meta| meta.get("claude"))
        .and_then(|claude| claude.get("tool"))
        .and_then(Value::as_str)
        .unwrap_or("");
    let status = match update.get("status").and_then(Value::as_str) {
        Some(status @ ("failed" | "completed")) => Some(status),
        _ => None,
    };
    format_tool_line(tool, title, status)
}

/// The text's last [`TAIL_BYTES`], cut at a character boundary.
fn tail(text: &str) -> &str {
    if text.len() <= TAIL_BYTES {
        return text;
    }
    let mut at = text.len().saturating_sub(TAIL_BYTES);
    while at < text.len() && !text.is_char_boundary(at) {
        at = at.saturating_add(1);
    }
    text.get(at..).unwrap_or("")
}

/// Greedy word wrap to `width`: byte ranges of `text`, one per line. A hard line break ends a line;
/// a word wider than the line is broken between characters.
pub fn wrap(text: &str, width: f32, advance: &Advance) -> Vec<(usize, usize)> {
    let mut lines = Vec::with_capacity((text.len() / 64).max(1));
    wrap_into(text, width, advance, &mut lines);
    lines
}

fn wrap_ascii_into(bytes: &[u8], width: f32, advance: &Advance, lines: &mut Vec<(usize, usize)>) {
    let space = advance.of_ascii(b' ');
    let len = bytes.len();
    let mut i = 0usize;
    let mut start: Option<usize> = None;
    let mut end = 0usize;
    let mut used = 0.0f32;
    while i < len {
        let Some(&b) = bytes.get(i) else { break };
        if b == b'\n' {
            if let Some(begin) = start.take() {
                lines.push((begin, end));
            }
            i += 1;
            continue;
        }
        if b == b' ' {
            i += 1;
            continue;
        }
        let word_start = i;
        let mut wide = 0.0f32;
        while let Some(&wb) = bytes.get(i) {
            if wb == b' ' || wb == b'\n' {
                break;
            }
            wide += advance.of_ascii(wb);
            i += 1;
        }
        let word_end = i;
        match start {
            Some(_) if used + space + wide <= width => {
                used += space + wide;
                end = word_end;
            }
            _ => {
                if let Some(begin) = start.take() {
                    lines.push((begin, end));
                }
                if wide <= width {
                    start = Some(word_start);
                    end = word_end;
                    used = wide;
                    continue;
                }
                let mut begin = word_start;
                let mut run = 0.0f32;
                let mut k = word_start;
                while k < word_end {
                    let Some(&wb) = bytes.get(k) else { break };
                    let w = advance.of_ascii(wb);
                    if run + w > width && k > begin {
                        lines.push((begin, k));
                        begin = k;
                        run = 0.0;
                    }
                    run += w;
                    k += 1;
                }
                start = Some(begin);
                end = word_end;
                used = run;
            }
        }
    }
    if let Some(begin) = start {
        lines.push((begin, end));
    }
}

fn wrap_into(text: &str, width: f32, advance: &Advance, lines: &mut Vec<(usize, usize)>) {
    lines.clear();
    if text.is_ascii() {
        wrap_ascii_into(text.as_bytes(), width, advance, lines);
        return;
    }
    let space = advance.of(' ');
    let mut offset: usize = 0;
    for para in text.split('\n') {
        let mut start: Option<usize> = None;
        let mut end = 0;
        let mut used = 0.0f32;
        let mut at = offset;
        for word in para.split(' ') {
            let word_at = at;
            at = at.saturating_add(word.len()).saturating_add(1);
            if word.is_empty() {
                continue;
            }
            let wide = advance.text(word);
            match start {
                Some(_) if used + space + wide <= width => {
                    used += space + wide;
                    end = word_at.saturating_add(word.len());
                }
                _ => {
                    if let Some(begin) = start.take() {
                        lines.push((begin, end));
                    }
                    if wide <= width {
                        start = Some(word_at);
                        end = word_at.saturating_add(word.len());
                        used = wide;
                        continue;
                    }
                    // Break the word between characters.
                    let mut begin = word_at;
                    let mut run = 0.0f32;
                    for (i, c) in word.char_indices() {
                        let w = advance.of(c);
                        let cut = word_at.saturating_add(i);
                        if run + w > width && cut > begin {
                            lines.push((begin, cut));
                            begin = cut;
                            run = 0.0;
                        }
                        run += w;
                    }
                    start = Some(begin);
                    end = word_at.saturating_add(word.len());
                    used = run;
                }
            }
        }
        if let Some(begin) = start {
            lines.push((begin, end));
        }
        offset = offset.saturating_add(para.len()).saturating_add(1);
    }
}

pub use narration::is_work_narration;

#[cfg(test)]
mod tests;
