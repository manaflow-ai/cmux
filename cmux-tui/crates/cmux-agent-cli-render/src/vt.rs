//! A hybrid frame as terminal bytes, so a viewer keeps drawing with its own terminal (its
//! font, theme and scrollback: today's look) and only the wire changes.
//!
//! The viewer's terminal gets no byte the CLI wrote: only cursor moves, SGR, the changed
//! cells' text, line feeds for a scroll up (so scrolled rows reach its scrollback, as they do
//! from the PTY) and `CSI n T` for a scroll down. `tests/parity.rs` feeds these bytes to a
//! fresh ghostty-vt terminal and checks every frame against the real screen. The phone's
//! Swift decoder (`AgentCLIHybridFrame.swift` `terminalBytes`) makes the same bytes.

#[cfg(test)]
use crate::hybrid::{Delta, Span};
use crate::stream::Frame;
use crate::wire::Reader;
use crate::{
    BLINK, BOLD, Color, FAINT, INVERSE, INVISIBLE, ITALIC, STRIKETHROUGH, Style, UNDERLINE,
    UNDERLINE_STYLE,
};

const V1_EMPTY: u8 = 2;

/// Two-digit decimal lookup table for `00..=99` (zero divisions for all terminal rows/cols `< 100`
/// and SGR codes `< 100`).
const DEC_PAIRS: &[u8; 200] = b"\
00010203040506070809\
10111213141516171819\
20212223242526272829\
30313233343536373839\
40414243444546474849\
50515253545556575859\
60616263646566676869\
70717273747576777879\
80818283848586878889\
90919293949596979899";

/// Where the viewer's cursor goes after a frame.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Cursor {
    pub x: u16,
    pub y: u16,
    pub visible: bool,
}

#[inline]
fn push_u16(out: &mut Vec<u8>, value: u16) {
    if value < 10 {
        out.push(b'0'.wrapping_add(u8::try_from(value).unwrap_or(0)));
        return;
    }
    if value < 100 {
        let idx = usize::from(value).saturating_mul(2);
        if let Some(pair) = DEC_PAIRS.get(idx..idx.saturating_add(2)) {
            out.extend_from_slice(pair);
        }
        return;
    }
    let mut buf = [0u8; 5];
    let mut n = value;
    let mut pos = buf.len();
    while n >= 100 {
        let rem = usize::from(n % 100).saturating_mul(2);
        n /= 100;
        pos = pos.saturating_sub(2);
        if let (Some(dst), Some(src)) =
            (buf.get_mut(pos..pos.saturating_add(2)), DEC_PAIRS.get(rem..rem.saturating_add(2)))
        {
            dst.copy_from_slice(src);
        }
    }
    if n < 10 {
        pos = pos.saturating_sub(1);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.wrapping_add(u8::try_from(n).unwrap_or(0));
        }
    } else {
        let idx = usize::from(n).saturating_mul(2);
        pos = pos.saturating_sub(2);
        if let (Some(dst), Some(src)) =
            (buf.get_mut(pos..pos.saturating_add(2)), DEC_PAIRS.get(idx..idx.saturating_add(2)))
        {
            dst.copy_from_slice(src);
        }
    }
    out.extend_from_slice(buf.get(pos..).unwrap_or_default());
}

#[inline]
fn push_cup(out: &mut Vec<u8>, row1: u16, col1: u16) {
    out.extend_from_slice(b"\x1b[");
    push_u16(out, row1);
    out.push(b';');
    push_u16(out, col1);
    out.push(b'H');
}

fn sgr(out: &mut Vec<u8>, style: Style) {
    out.extend_from_slice(b"\x1b[0");
    if style.attrs != 0 {
        for (bit, code) in [
            (BOLD, b";1".as_slice()),
            (FAINT, b";2"),
            (ITALIC, b";3"),
            (BLINK, b";5"),
            (INVERSE, b";7"),
            (INVISIBLE, b";8"),
            (STRIKETHROUGH, b";9"),
        ] {
            if style.attrs & bit != 0 {
                out.extend_from_slice(code);
            }
        }
        if style.attrs & UNDERLINE != 0 {
            // `4` alone for a single line, `4:2` to `4:5` for double, curly, dotted and dashed.
            match (style.attrs & UNDERLINE_STYLE) >> 9 {
                0 => out.extend_from_slice(b";4"),
                kind => {
                    out.extend_from_slice(b";4:");
                    push_u16(out, kind.saturating_add(1));
                }
            }
        }
    }
    let color =
        |out: &mut Vec<u8>, color: Color, base: u16, bright: u16, extended: &[u8]| match color {
            Color::Default => {}
            Color::Palette(i) if i < 8 => {
                out.push(b';');
                push_u16(out, base.saturating_add(u16::from(i)));
            }
            Color::Palette(i) if i < 16 => {
                out.push(b';');
                push_u16(out, bright.saturating_add(u16::from(i.wrapping_sub(8))));
            }
            Color::Palette(i) => {
                out.extend_from_slice(extended);
                out.extend_from_slice(b";5;");
                push_u16(out, u16::from(i));
            }
            Color::Rgb(r, g, b) => {
                out.extend_from_slice(extended);
                out.extend_from_slice(b";2;");
                push_u16(out, u16::from(r));
                out.push(b';');
                push_u16(out, u16::from(g));
                out.push(b';');
                push_u16(out, u16::from(b));
            }
        };
    color(out, style.fg, 30, 90, b";38");
    color(out, style.bg, 40, 100, b";48");
    out.push(b'm');
}

#[inline]
fn set_style(out: &mut Vec<u8>, style: &mut Option<Style>, want: Style) {
    if *style != Some(want) {
        sgr(out, want);
        *style = Some(want);
    }
}

#[derive(Clone, Copy)]
struct PendingWide<'a> {
    row: u16,
    col: u16,
    text: &'a str,
    style: Style,
}

#[inline]
fn flush_pending_wide(
    out: &mut Vec<u8>,
    cur_style: &mut Option<Style>,
    placed: &mut bool,
    pending: &mut Option<PendingWide<'_>>,
) {
    if let Some(pw) = pending.take() {
        if !*placed {
            push_cup(out, pw.row.saturating_add(1), pw.col.saturating_add(1));
        }
        set_style(out, cur_style, pw.style);
        out.extend_from_slice(pw.text.as_bytes());
        *placed = false;
    }
}

/// The bytes that apply `frame` to a terminal of `rows` rows showing the frame's base (a
/// blank one for a keyframe), then put the cursor at `cursor`. `None` when `frame.data` is
/// not a delta.
///
/// Decodes and emits directly in one allocation-free streaming pass over `frame.data` with
/// SWAR printable-ASCII run batching and 1-cell wide-glyph lookahead across contiguous `Set`
/// spans.
pub fn frame_bytes(frame: &Frame, rows: u16, cursor: Cursor) -> Option<Vec<u8>> {
    let mut r = Reader::new(&frame.data);
    let _seq = r.varint()?;
    let _at_ms = r.varint()?;
    let shift = r.shift()?;
    let count = r.varint()?;

    // Synchronized output (mode 2026): the viewer draws the frame as one update.
    let mut out = Vec::with_capacity(frame.data.len().saturating_mul(3).saturating_add(64));
    out.extend_from_slice(b"\x1b[?2026h\x1b[?25l\x1b[0m");
    if frame.base.is_none() {
        out.extend_from_slice(b"\x1b[H\x1b[2J");
    }
    match shift {
        0 => {}
        up if up > 0 => {
            // Line feeds on the last row: the rows that leave the top go to scrollback.
            push_cup(&mut out, rows, 1);
            out.resize(out.len().saturating_add(usize::from(up.unsigned_abs())), b'\n');
        }
        down => {
            out.extend_from_slice(b"\x1b[");
            push_u16(&mut out, down.unsigned_abs());
            out.push(b'T');
        }
    }

    let mut cur_style: Option<Style> = None;
    // End `(row, col)` of the currently active coalesced `Set` run.
    let mut active_set_end: Option<(u16, usize)> = None;
    let mut placed = true;
    let mut pending_wide: Option<PendingWide<'_>> = None;

    for _ in 0..count {
        let row = r.u16()?;
        let col = r.u16()?;
        let len = r.varint()?;
        let n = u16::try_from(len >> 1).ok()?;
        if len & 1 == 0 {
            flush_pending_wide(&mut out, &mut cur_style, &mut placed, &mut pending_wide);
            active_set_end = None;
            // The drawn screen under the overlay is blank: these cells go back to blank.
            if cur_style != Some(Style::PLAIN) {
                out.extend_from_slice(b"\x1b[0m");
                cur_style = Some(Style::PLAIN);
            }
            push_cup(&mut out, row.saturating_add(1), col.saturating_add(1));
            out.extend_from_slice(b"\x1b[");
            push_u16(&mut out, n);
            out.push(b'X');
            continue;
        }

        let span_style = r.style()?;
        let joined = active_set_end == Some((row, usize::from(col)));
        if !joined {
            flush_pending_wide(&mut out, &mut cur_style, &mut placed, &mut pending_wide);
            push_cup(&mut out, row.saturating_add(1), col.saturating_add(1));
            placed = true;
        }

        let mut i = 0usize;
        let total = usize::from(n);
        while i < total {
            // Fast path: no pending wide glyph, bulk-copy consecutive printable ASCII bytes
            // straight from the wire buffer in one SWAR-accelerated memcpy.
            if pending_wide.is_none() {
                let run = r.take_ascii_run(total.saturating_sub(i));
                if !run.is_empty() {
                    if !placed {
                        let x = col.saturating_add(u16::try_from(i).unwrap_or(u16::MAX));
                        push_cup(&mut out, row.saturating_add(1), x.saturating_add(1));
                    }
                    set_style(&mut out, &mut cur_style, span_style);
                    out.extend_from_slice(run);
                    placed = true;
                    i = i.saturating_add(run.len());
                    continue;
                }
            }

            let text = r.text_slice(V1_EMPTY)?;
            let x = col.saturating_add(u16::try_from(i).unwrap_or(u16::MAX));
            i = i.saturating_add(1);

            if let Some(pw) = pending_wide.take() {
                if text.is_empty() {
                    // The empty cell right of a glyph first: a wide glyph then covers it,
                    // a narrow one leaves it blank. Which it is is the viewer's to say.
                    push_cup(&mut out, pw.row.saturating_add(1), pw.col.saturating_add(2));
                    set_style(&mut out, &mut cur_style, span_style);
                    out.push(b' ');
                    push_cup(&mut out, pw.row.saturating_add(1), pw.col.saturating_add(1));
                    set_style(&mut out, &mut cur_style, pw.style);
                    out.extend_from_slice(pw.text.as_bytes());
                    placed = false;
                    continue;
                }
                if !placed {
                    push_cup(&mut out, pw.row.saturating_add(1), pw.col.saturating_add(1));
                }
                set_style(&mut out, &mut cur_style, pw.style);
                out.extend_from_slice(pw.text.as_bytes());
                placed = false;
            }

            let ascii = matches!(text.as_bytes(), [b] if (0x20..=0x7e).contains(b));
            if !ascii && !text.is_empty() {
                // Hold one cell to see if the next cell in this coalesced run is its empty half.
                pending_wide = Some(PendingWide { row, col: x, text, style: span_style });
                continue;
            }

            if !placed {
                push_cup(&mut out, row.saturating_add(1), x.saturating_add(1));
            }
            set_style(&mut out, &mut cur_style, span_style);
            if text.is_empty() {
                out.push(b' ');
                placed = true;
            } else {
                out.extend_from_slice(text.as_bytes());
                placed = ascii;
            }
        }
        active_set_end = Some((row, usize::from(col).saturating_add(total)));
    }

    flush_pending_wide(&mut out, &mut cur_style, &mut placed, &mut pending_wide);
    if !r.is_at_end() {
        return None;
    }

    out.extend_from_slice(b"\x1b[0m");
    push_cup(&mut out, cursor.y.saturating_add(1), cursor.x.saturating_add(1));
    if cursor.visible {
        out.extend_from_slice(b"\x1b[?25h");
    }
    out.extend_from_slice(b"\x1b[?2026l");
    Some(out)
}

#[cfg(test)]
#[path = "vt_tests.rs"]
mod tests;
