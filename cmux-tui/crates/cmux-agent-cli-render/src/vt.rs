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

/// Where the viewer's cursor goes after a frame.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Cursor {
    pub x: u16,
    pub y: u16,
    pub visible: bool,
}

fn push_u16(out: &mut String, mut value: u16) {
    if value < 10 {
        out.push(char::from(b'0' + value as u8));
        return;
    }
    let mut buf = [0u8; 5];
    let mut len = 0usize;
    while value > 0 {
        if let Some(slot) = buf.get_mut(len) {
            *slot = b'0' + (value % 10) as u8;
            len += 1;
        }
        value /= 10;
    }
    for &b in buf.get(..len).unwrap_or_default().iter().rev() {
        out.push(char::from(b));
    }
}

fn push_cup(out: &mut String, row1: u16, col1: u16) {
    out.push_str("\x1b[");
    push_u16(out, row1);
    out.push(';');
    push_u16(out, col1);
    out.push('H');
}

fn sgr(out: &mut String, style: Style) {
    out.push_str("\x1b[0");
    for (bit, code) in [
        (BOLD, ";1"),
        (FAINT, ";2"),
        (ITALIC, ";3"),
        (BLINK, ";5"),
        (INVERSE, ";7"),
        (INVISIBLE, ";8"),
        (STRIKETHROUGH, ";9"),
    ] {
        if style.attrs & bit != 0 {
            out.push_str(code);
        }
    }
    if style.attrs & UNDERLINE != 0 {
        // `4` alone for a single line, `4:2` to `4:5` for double, curly, dotted and dashed.
        match (style.attrs & UNDERLINE_STYLE) >> 9 {
            0 => out.push_str(";4"),
            kind => {
                out.push_str(";4:");
                push_u16(out, kind + 1);
            }
        }
    }
    let color = |out: &mut String, color: Color, base: u16, bright: u16, extended: &str| match color
    {
        Color::Default => {}
        Color::Palette(i) if i < 8 => {
            out.push(';');
            push_u16(out, base + u16::from(i));
        }
        Color::Palette(i) if i < 16 => {
            out.push(';');
            push_u16(out, bright + u16::from(i - 8));
        }
        Color::Palette(i) => {
            out.push_str(extended);
            out.push_str(";5;");
            push_u16(out, u16::from(i));
        }
        Color::Rgb(r, g, b) => {
            out.push_str(extended);
            out.push_str(";2;");
            push_u16(out, u16::from(r));
            out.push(';');
            push_u16(out, u16::from(g));
            out.push(';');
            push_u16(out, u16::from(b));
        }
    };
    color(out, style.fg, 30, 90, ";38");
    color(out, style.bg, 40, 100, ";48");
    out.push('m');
}

fn set_style(out: &mut String, style: &mut Option<Style>, want: Style) {
    if *style != Some(want) {
        sgr(out, want);
        *style = Some(want);
    }
}

#[derive(Clone, Copy)]
struct CellRef<'a> {
    text: &'a str,
    style: Style,
}

enum SpanRef<'a> {
    Set { row: u16, col: u16, cells: Vec<CellRef<'a>> },
    Clear { row: u16, col: u16, len: u16 },
}

/// Decodes `bytes` directly into borrowed spans with contiguous `Set` spans on the same row
/// coalesced in place (no per-cell `String` allocation and no second cloning pass).
fn decode_joined_runs(bytes: &[u8]) -> Option<(i16, Vec<SpanRef<'_>>)> {
    let mut r = Reader::new(bytes);
    let _seq = r.varint()?;
    let _at_ms = r.varint()?;
    let shift = r.shift()?;
    let count = r.varint()?;
    let cap = usize::try_from(count).unwrap_or(0).min(1024);
    let mut out: Vec<SpanRef<'_>> = Vec::with_capacity(cap);
    for _ in 0..count {
        let row = r.u16()?;
        let col = r.u16()?;
        let len = r.varint()?;
        let n = u16::try_from(len >> 1).ok()?;
        if len & 1 == 0 {
            out.push(SpanRef::Clear { row, col, len: n });
            continue;
        }
        let style = r.style()?;
        let join = matches!(
            out.last(),
            Some(SpanRef::Set { row: prev_row, col: prev_col, cells })
                if *prev_row == row && usize::from(*prev_col) + cells.len() == usize::from(col)
        );
        if join && let Some(SpanRef::Set { cells, .. }) = out.last_mut() {
            cells.reserve(usize::from(n));
            for _ in 0..n {
                cells.push(CellRef { text: r.text_slice(V1_EMPTY)?, style });
            }
        } else {
            let mut cells = Vec::with_capacity(usize::from(n));
            for _ in 0..n {
                cells.push(CellRef { text: r.text_slice(V1_EMPTY)?, style });
            }
            out.push(SpanRef::Set { row, col, cells });
        }
    }
    r.is_at_end().then_some((shift, out))
}

/// The bytes that apply `frame` to a terminal of `rows` rows showing the frame's base (a
/// blank one for a keyframe), then put the cursor at `cursor`. `None` when `frame.data` is
/// not a delta.
pub fn frame_bytes(frame: &Frame, rows: u16, cursor: Cursor) -> Option<Vec<u8>> {
    let (shift, spans) = decode_joined_runs(&frame.data)?;
    // Synchronized output (mode 2026): the viewer draws the frame as one update.
    let mut out = String::with_capacity(frame.data.len().saturating_mul(3).saturating_add(64));
    out.push_str("\x1b[?2026h\x1b[?25l\x1b[0m");
    if frame.base.is_none() {
        out.push_str("\x1b[H\x1b[2J");
    }
    match shift {
        0 => {}
        up if up > 0 => {
            // Line feeds on the last row: the rows that leave the top go to scrollback.
            push_cup(&mut out, rows, 1);
            for _ in 0..up {
                out.push('\n');
            }
        }
        down => {
            out.push_str("\x1b[");
            push_u16(&mut out, down.unsigned_abs());
            out.push('T');
        }
    }
    let mut style: Option<Style> = None;
    for span in &spans {
        match span {
            SpanRef::Set { row, col, cells } => {
                push_cup(&mut out, row + 1, col + 1);
                // Whether the cursor stands at the next cell's column. After a glyph that is
                // not one ASCII character it may not: the viewer's terminal gives it the width
                // its own Unicode tables say (🚀 and ✅ are wide in Ghostty), so the next
                // cell is placed by column.
                let mut placed = true;
                let mut skip = false;
                for (i, cell) in cells.iter().enumerate() {
                    let x = col.saturating_add(u16::try_from(i).unwrap_or(u16::MAX));
                    if std::mem::take(&mut skip) {
                        continue;
                    }
                    let ascii = matches!(cell.text.as_bytes(), [b] if (0x20..=0x7e).contains(b));
                    let next = cells.get(i + 1).filter(|next| next.text.is_empty());
                    if !ascii
                        && !cell.text.is_empty()
                        && let Some(next) = next
                    {
                        // The empty cell right of a glyph first: a wide glyph then covers it,
                        // a narrow one leaves it blank. Which it is is the viewer's to say.
                        push_cup(&mut out, row + 1, x.saturating_add(2));
                        set_style(&mut out, &mut style, next.style);
                        out.push(' ');
                        push_cup(&mut out, row + 1, x.saturating_add(1));
                        set_style(&mut out, &mut style, cell.style);
                        out.push_str(cell.text);
                        skip = true;
                        placed = false;
                        continue;
                    }
                    if !placed {
                        push_cup(&mut out, row + 1, x.saturating_add(1));
                    }
                    set_style(&mut out, &mut style, cell.style);
                    if cell.text.is_empty() {
                        out.push(' ');
                        placed = true;
                        continue;
                    }
                    out.push_str(cell.text);
                    placed = ascii;
                }
            }
            SpanRef::Clear { row, col, len } => {
                // The drawn screen under the overlay is blank: these cells go back to blank.
                if style != Some(Style::PLAIN) {
                    out.push_str("\x1b[0m");
                    style = Some(Style::PLAIN);
                }
                push_cup(&mut out, row + 1, col + 1);
                out.push_str("\x1b[");
                push_u16(&mut out, *len);
                out.push('X');
            }
        }
    }
    out.push_str("\x1b[0m");
    push_cup(&mut out, cursor.y + 1, cursor.x + 1);
    if cursor.visible {
        out.push_str("\x1b[?25h");
    }
    out.push_str("\x1b[?2026l");
    Some(out.into_bytes())
}

#[cfg(test)]
#[path = "vt_tests.rs"]
mod tests;
