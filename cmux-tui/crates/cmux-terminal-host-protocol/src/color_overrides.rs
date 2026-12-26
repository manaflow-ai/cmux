//! Terminal color overrides: apply them to a terminal and encode the VT bytes
//! that move a mirror from one override state to the next.

use ghostty_vt::{CursorShape, Rgb, Terminal, TerminalColorOverrides};

#[inline]
const fn hex_nibble(n: u8) -> u8 {
    if n < 10 { b'0' + n } else { b'a' + (n - 10) }
}

#[inline]
fn push_u8_dec(output: &mut Vec<u8>, value: u8) {
    if value >= 100 {
        output.push(b'0' + (value / 100));
        output.push(b'0' + ((value / 10) % 10));
        output.push(b'0' + (value % 10));
    } else if value >= 10 {
        output.push(b'0' + (value / 10));
        output.push(b'0' + (value % 10));
    } else {
        output.push(b'0' + value);
    }
}

#[inline]
fn push_rgb_tail(output: &mut Vec<u8>, color: Rgb) {
    output.extend_from_slice(&[
        hex_nibble(color.r >> 4),
        hex_nibble(color.r & 0x0f),
        b'/',
        hex_nibble(color.g >> 4),
        hex_nibble(color.g & 0x0f),
        b'/',
        hex_nibble(color.b >> 4),
        hex_nibble(color.b & 0x0f),
        0x1b,
        b'\\',
    ]);
}

#[inline]
fn push_dynamic_color(
    output: &mut Vec<u8>,
    set_prefix: &[u8],
    reset_seq: &[u8],
    color: Option<Rgb>,
) {
    match color {
        Some(color) => {
            output.extend_from_slice(set_prefix);
            push_rgb_tail(output, color);
        }
        None => output.extend_from_slice(reset_seq),
    }
}

fn delta_capacity(previous: &TerminalColorOverrides, next: &TerminalColorOverrides) -> usize {
    let mut cap = 0usize;
    if previous.foreground != next.foreground {
        cap += if next.foreground.is_some() { 19 } else { 7 };
    }
    if previous.background != next.background {
        cap += if next.background.is_some() { 19 } else { 7 };
    }
    if previous.cursor != next.cursor {
        cap += if next.cursor.is_some() { 19 } else { 7 };
    }
    if next.cursor_visual.is_some() {
        cap += 5;
    }
    for (index, (prev_color, next_color)) in
        previous.palette.iter().zip(next.palette.iter()).enumerate()
    {
        if prev_color == next_color {
            continue;
        }
        let digits = if index >= 100 {
            3
        } else if index >= 10 {
            2
        } else {
            1
        };
        cap += if next_color.is_some() { 19 + digits } else { 8 + digits };
    }
    cap
}

fn write_color_override_delta(
    output: &mut Vec<u8>,
    previous: &TerminalColorOverrides,
    next: &TerminalColorOverrides,
) {
    if previous.foreground != next.foreground {
        push_dynamic_color(output, b"\x1b]10;rgb:", b"\x1b]110\x1b\\", next.foreground);
    }
    if previous.background != next.background {
        push_dynamic_color(output, b"\x1b]11;rgb:", b"\x1b]111\x1b\\", next.background);
    }
    if previous.cursor != next.cursor {
        push_dynamic_color(output, b"\x1b]12;rgb:", b"\x1b]112\x1b\\", next.cursor);
    }
    // Version 1 has no cursor metadata, so absence means unknown/preserve for
    // live deltas. Every v2 pair is force-applied even when byte-identical:
    // cursor activity may have switched/reset per-screen storage in between.
    if let Some(cursor_visual) = next.cursor_visual {
        let seq: &[u8] = match cursor_visual {
            (CursorShape::Block | CursorShape::BlockHollow, true) => b"\x1b[1 q",
            (CursorShape::Block | CursorShape::BlockHollow, false) => b"\x1b[2 q",
            (CursorShape::Underline, true) => b"\x1b[3 q",
            (CursorShape::Underline, false) => b"\x1b[4 q",
            (CursorShape::Bar, true) => b"\x1b[5 q",
            (CursorShape::Bar, false) => b"\x1b[6 q",
        };
        output.extend_from_slice(seq);
    }
    for (index, (prev_color, next_color)) in
        previous.palette.iter().zip(next.palette.iter()).enumerate()
    {
        if prev_color == next_color {
            continue;
        }
        match next_color {
            Some(color) => {
                output.extend_from_slice(b"\x1b]4;");
                push_u8_dec(output, index as u8);
                output.extend_from_slice(b";rgb:");
                push_rgb_tail(output, *color);
            }
            None => {
                output.extend_from_slice(b"\x1b]104;");
                push_u8_dec(output, index as u8);
                output.extend_from_slice(b"\x1b\\");
            }
        }
    }
}

pub fn terminal_color_override_full_state(next: &TerminalColorOverrides) -> Vec<u8> {
    let default = TerminalColorOverrides::default();
    let prefix_len = if next.cursor_visual.is_some() { 5 } else { 0 };
    let mut output = Vec::with_capacity(prefix_len + delta_capacity(&default, next));
    if next.cursor_visual.is_some() {
        output.extend_from_slice(b"\x1b[0 q");
    }
    write_color_override_delta(&mut output, &default, next);
    output
}

/// Apply one complete terminal-host Colors state to a local libghostty parser.
/// Snapshot replay intentionally leaves embedder defaults local while this
/// helper restores application-authored dynamic colors, palette entries, and
/// cursor semantics at the advertised sequence boundary.
pub fn apply_terminal_color_overrides(terminal: &mut Terminal, colors: &TerminalColorOverrides) {
    let transition = terminal_color_override_full_state(colors);
    if !transition.is_empty() {
        terminal.vt_write(&transition);
    }
}

pub fn terminal_color_overrides_match_applied(
    mut observed: TerminalColorOverrides,
    applied: &TerminalColorOverrides,
) -> bool {
    // Version 1 has no cursor metadata. Its cursor state is carried only by
    // ordinary VT output, so it must not trip the sparse-color iff contract.
    if applied.cursor_visual.is_none() {
        observed.cursor_visual = None;
    }
    observed == *applied
}

pub fn terminal_color_override_delta(
    previous: &TerminalColorOverrides,
    next: &TerminalColorOverrides,
) -> Vec<u8> {
    let mut output = Vec::with_capacity(delta_capacity(previous, next));
    write_color_override_delta(&mut output, previous, next);
    output
}
