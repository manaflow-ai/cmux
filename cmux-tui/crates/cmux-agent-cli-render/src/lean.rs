//! The lean wire form of hybrid frames (`agent-cli-hybrid-v2`): one frame as one compact
//! byte string, so a viewer's link carries less than the PTY it replaces for every agent CLI.
//!
//! A v1 `agent-cli-frame` event repeats about 200 bytes of JSON keys and values per frame
//! (stream id, frame numbers, size, cursor) around a [`Delta`] that names every span's whole
//! style. A lean frame keeps per connection what the viewer already knows:
//!
//! - **Header**: a flags varint; the stream id, the size and the frame number only when they
//!   are new to the viewer (its first frame, a keyframe, a resume). A frame that follows the
//!   last one sent carries no number: it is that one plus one, on top of it.
//! - **Cursor**: only when it moved or changed visibility.
//! - **Styles**: a table the connection builds as it goes. A span names its style by index; an
//!   index one past the table's end brings a new style, which the table keeps. A connection
//!   starts with an empty table, so a viewer that reconnects starts over with the encoder.
//! - **Cells**: a printable ASCII cell is its byte; 0 is the empty half of a wide glyph; 1 is
//!   any other text (length, UTF-8); 2 is a run (count, then one cell repeated count times).
//!
//! [`LeanDecoder`] turns lean frames back into [`Frame`]s (the v1 encoding), which is what
//! `vt::frame_bytes` draws; `tests/parity.rs` checks every frame of the recorded sessions
//! through it and measures the link's bytes against the PTY's.

use std::collections::HashMap;
use std::hash::{BuildHasherDefault, Hasher};

#[cfg(test)]
use crate::Cell;
use crate::Style;
#[cfg(test)]
use crate::hybrid::{Delta, Span};
use crate::stream::Frame;
use crate::vt::Cursor;
use crate::wire::{Reader, put, put_shift, put_style, put_text};

/// The frame has no base: it draws over a blank screen.
const KEYFRAME: u64 = 1;
/// The stream id and the size follow.
const HEAD: u64 = 1 << 1;
/// The frame number follows (and its base, unless it is a keyframe).
const NUMBERED: u64 = 1 << 2;
/// The cursor's column and row follow.
const CURSOR: u64 = 1 << 3;
/// The cursor shows.
const CURSOR_VISIBLE: u64 = 1 << 4;

/// Cell tokens.
const EMPTY: u8 = 0;
const V1_EMPTY: u8 = 2;
const RUN: u8 = 2;
/// A run of fewer equal cells is written cell by cell.
const MIN_RUN: usize = 4;

#[derive(Default)]
struct FnvHasher(u64);

impl Hasher for FnvHasher {
    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        let mut h = if self.0 == 0 { 0xcbf2_9ce4_8422_2325 } else { self.0 };
        for &b in bytes {
            h ^= u64::from(b);
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
        self.0 = h;
    }

    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }
}

type FastStyleMap = HashMap<Style, usize, BuildHasherDefault<FnvHasher>>;

/// One connection's encoder: what its viewer was sent so far.
#[derive(Debug, Default)]
pub struct LeanEncoder {
    styles: Vec<Style>,
    style_index: FastStyleMap,
    last: Option<u64>,
    cursor: Option<Cursor>,
    size: Option<(u16, u16)>,
}

impl LeanEncoder {
    pub fn new() -> LeanEncoder {
        LeanEncoder::default()
    }

    /// `frame` of stream `stream` (a terminal of `cols` x `rows`, its cursor at `cursor`) as a
    /// lean frame; `None` when `frame.data` is not a [`Delta`].
    pub fn encode(
        &mut self,
        stream: &str,
        cols: u16,
        rows: u16,
        frame: &Frame,
        cursor: Cursor,
    ) -> Option<Vec<u8>> {
        let mut r = Reader::new(&frame.data);
        let _seq = r.varint()?;
        let _at_ms = r.varint()?;
        let shift = r.shift()?;
        let count = r.varint()?;
        let mut flags = 0;
        let follows = self.last.is_some()
            && frame.base == self.last
            && Some(frame.frame) == self.last.map(|n| n.saturating_add(1));
        if frame.base.is_none() {
            flags |= KEYFRAME;
        }
        let head = self.last.is_none() || frame.base.is_none() || self.size != Some((cols, rows));
        if head {
            flags |= HEAD;
        }
        if !follows || head {
            flags |= NUMBERED;
        }
        if self.cursor != Some(cursor) {
            flags |= CURSOR;
        }
        if cursor.visible {
            flags |= CURSOR_VISIBLE;
        }
        let mut out = Vec::with_capacity(frame.data.len().saturating_add(16));
        put(&mut out, flags);
        if head {
            put(&mut out, stream.len() as u64);
            out.extend_from_slice(stream.as_bytes());
            put(&mut out, u64::from(cols));
            put(&mut out, u64::from(rows));
        }
        if flags & NUMBERED != 0 {
            put(&mut out, frame.frame);
            if let Some(base) = frame.base {
                put(&mut out, base);
            }
        }
        if flags & CURSOR != 0 {
            put(&mut out, u64::from(cursor.x));
            put(&mut out, u64::from(cursor.y));
        }
        put_shift(&mut out, shift);
        put(&mut out, count);
        let saved_styles = self.styles.len();
        if !self.transcode_spans(&mut r, count, &mut out) || !r.is_at_end() {
            for style in self.styles.drain(saved_styles..) {
                self.style_index.remove(&style);
            }
            return None;
        }
        self.last = Some(frame.frame);
        self.cursor = Some(cursor);
        self.size = Some((cols, rows));
        Some(out)
    }

    fn transcode_spans(&mut self, r: &mut Reader<'_>, count: u64, out: &mut Vec<u8>) -> bool {
        for _ in 0..count {
            let (Some(row), Some(col), Some(len)) = (r.u16(), r.u16(), r.varint()) else {
                return false;
            };
            let Ok(n) = u16::try_from(len >> 1) else { return false };
            put(out, u64::from(row));
            put(out, u64::from(col));
            if len & 1 == 0 {
                put(out, u64::from(n) << 1);
                continue;
            }
            let Some(style) = r.style() else { return false };
            put(out, (u64::from(n) << 1) | 1);
            let span_style = if n == 0 { Style::default() } else { style };
            self.put_style(out, span_style);
            let mut run_text: Option<&str> = None;
            let mut run_len: usize = 0;
            for _ in 0..n {
                let Some(text) = r.text_slice(V1_EMPTY) else { return false };
                match run_text {
                    Some(prev) if prev == text => run_len = run_len.saturating_add(1),
                    Some(prev) => {
                        flush_run(out, prev, run_len);
                        run_text = Some(text);
                        run_len = 1;
                    }
                    None => {
                        run_text = Some(text);
                        run_len = 1;
                    }
                }
            }
            if let Some(prev) = run_text {
                flush_run(out, prev, run_len);
            }
        }
        true
    }

    #[inline]
    fn put_style(&mut self, out: &mut Vec<u8>, style: Style) {
        if let Some(&index) = self.style_index.get(&style) {
            put(out, index as u64);
            return;
        }
        let index = self.styles.len();
        put(out, index as u64);
        put_style(out, style);
        self.styles.push(style);
        self.style_index.insert(style, index);
    }
}

/// A lean frame read back: the v1 [`Frame`] it carries and what the header said.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Decoded {
    pub stream: String,
    pub cols: u16,
    pub rows: u16,
    pub frame: Frame,
    pub cursor: Cursor,
}

/// One connection's decoder, the viewer's side of a [`LeanEncoder`].
#[derive(Debug, Default)]
pub struct LeanDecoder {
    styles: Vec<Style>,
    stream: String,
    size: (u16, u16),
    last: Option<u64>,
    cursor: Cursor,
}

impl LeanDecoder {
    pub fn new() -> LeanDecoder {
        LeanDecoder::default()
    }

    /// The frame `bytes` carries; `None` when they are not a lean frame this connection can
    /// read (then the decoder is left as it was).
    pub fn decode(&mut self, bytes: &[u8]) -> Option<Decoded> {
        let saved_styles = self.styles.len();
        match self.read(&mut Reader::new(bytes), bytes.len()) {
            Some(decoded) => Some(decoded),
            None => {
                self.styles.truncate(saved_styles);
                None
            }
        }
    }

    fn read(&mut self, r: &mut Reader<'_>, input_len: usize) -> Option<Decoded> {
        let flags = r.varint()?;
        let (new_stream, next_size) = if flags & HEAD != 0 {
            let len = usize::try_from(r.varint()?).ok()?;
            let s = std::str::from_utf8(r.take(len)?).ok()?.to_owned();
            (Some(s), (r.u16()?, r.u16()?))
        } else if self.last.is_none() {
            return None;
        } else {
            (None, self.size)
        };
        let (number, base) = if flags & NUMBERED != 0 {
            let number = r.varint()?;
            let base = if flags & KEYFRAME != 0 { None } else { Some(r.varint()?) };
            (number, base)
        } else {
            let last = self.last?;
            (last.saturating_add(1), Some(last))
        };
        let mut next_cursor = self.cursor;
        if flags & CURSOR != 0 {
            next_cursor.x = r.u16()?;
            next_cursor.y = r.u16()?;
        }
        next_cursor.visible = flags & CURSOR_VISIBLE != 0;
        let shift = r.shift()?;
        let count = r.varint()?;
        let mut data = Vec::with_capacity(input_len.saturating_mul(2).saturating_add(16));
        let mut repeat_buf = Vec::new();
        // v1 Delta header: seq = 0, at_ms = 0, shift, span count.
        put(&mut data, 0);
        put(&mut data, 0);
        put_shift(&mut data, shift);
        put(&mut data, count);
        for _ in 0..count {
            let row = r.u16()?;
            let col = r.u16()?;
            let len = r.varint()?;
            let n = u16::try_from(len >> 1).ok()?;
            put(&mut data, u64::from(row));
            put(&mut data, u64::from(col));
            if len & 1 == 0 {
                put(&mut data, u64::from(n) << 1);
                continue;
            }
            let style = self.read_style(r)?;
            put(&mut data, (u64::from(n) << 1) | 1);
            put_style(&mut data, if n == 0 { Style::default() } else { style });
            let mut written = 0usize;
            let total = usize::from(n);
            while written < total {
                // Fast path: printable ASCII bytes (`0x20..=0x7e`) have identical v2 and v1
                // wire representation, so bulk-copy them with one SWAR-accelerated memcpy.
                let ascii_run = r.take_ascii_run(total.saturating_sub(written));
                if !ascii_run.is_empty() {
                    data.extend_from_slice(ascii_run);
                    written = written.saturating_add(ascii_run.len());
                    continue;
                }
                if r.peek()? == RUN {
                    r.byte()?;
                    let times = usize::try_from(r.varint()?).ok()?;
                    let text = r.text_slice(EMPTY)?;
                    if times == 0 || written.checked_add(times).is_none_or(|end| end > total) {
                        return None;
                    }
                    match text.as_bytes() {
                        [b @ 0x20..=0x7e] => {
                            data.resize(data.len().saturating_add(times), *b);
                        }
                        [] => {
                            data.resize(data.len().saturating_add(times), V1_EMPTY);
                        }
                        _ => {
                            repeat_buf.clear();
                            put_text(&mut repeat_buf, text, V1_EMPTY);
                            data.reserve(repeat_buf.len().saturating_mul(times));
                            for _ in 0..times {
                                data.extend_from_slice(&repeat_buf);
                            }
                        }
                    }
                    written = written.saturating_add(times);
                } else {
                    let text = r.text_slice(EMPTY)?;
                    put_text(&mut data, text, V1_EMPTY);
                    written = written.saturating_add(1);
                }
            }
        }
        if !r.is_at_end() {
            return None;
        }
        if let Some(stream) = new_stream {
            self.stream = stream;
        }
        self.size = next_size;
        self.last = Some(number);
        self.cursor = next_cursor;
        Some(Decoded {
            stream: self.stream.clone(),
            cols: self.size.0,
            rows: self.size.1,
            frame: Frame { frame: number, base, data },
            cursor: self.cursor,
        })
    }

    #[inline]
    fn read_style(&mut self, r: &mut Reader<'_>) -> Option<Style> {
        let index = usize::try_from(r.varint()?).ok()?;
        if let Some(style) = self.styles.get(index) {
            return Some(*style);
        }
        if index != self.styles.len() {
            return None;
        }
        let style = r.style()?;
        self.styles.push(style);
        Some(style)
    }
}

/// Emits a run of `len` equal cells (`RUN` token when `len >= MIN_RUN`, else raw cells).
#[inline]
fn flush_run(out: &mut Vec<u8>, text: &str, len: usize) {
    if len >= MIN_RUN {
        out.push(RUN);
        put(out, len as u64);
        put_text(out, text, EMPTY);
    } else {
        match text.as_bytes() {
            [b @ 0x20..=0x7e] => out.resize(out.len().saturating_add(len), *b),
            [] => out.resize(out.len().saturating_add(len), EMPTY),
            _ => {
                for _ in 0..len {
                    put_text(out, text, EMPTY);
                }
            }
        }
    }
}

#[cfg(test)]
#[path = "lean_tests.rs"]
mod tests;
