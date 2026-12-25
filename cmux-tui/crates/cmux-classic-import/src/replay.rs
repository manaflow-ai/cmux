//! A classic terminal's saved scrollback as the text its new shell prints
//! once above its first prompt (`CMUX_RESTORE_SCROLLBACK_FILE`, read by the
//! shell layer). The text is read-only output: only printable text, line
//! breaks, tabs and color (SGR) sequences come back, so a saved title,
//! clipboard, hyperlink or mode change never runs again. The app only writes
//! it to a file only its user can read.

/// Classic's own limits for a restored terminal.
pub const MAX_CHARACTERS: usize = 400_000;
pub const MAX_LINES: usize = 4000;

#[inline]
fn count_chars(text: &str) -> usize {
    // Count UTF-8 lead bytes (every byte that is not a 10xxxxxx continuation byte).
    text.bytes().filter(|&b| (b & 0xC0) != 0x80).count()
}

/// Byte offset of the `n`-th Unicode scalar in `text`, or `text.len()` if fewer than `n`.
fn nth_char_offset(text: &str, n: usize) -> usize {
    if n == 0 {
        return 0;
    }
    let mut seen = 0usize;
    for (idx, &b) in text.as_bytes().iter().enumerate() {
        if (b & 0xC0) != 0x80 {
            if seen == n {
                return idx;
            }
            seen += 1;
        }
    }
    text.len()
}

/// The output to print for `scrollback`: the newest lines within the
/// limits, colors reset before and after, ending on a fresh line. None when
/// nothing printable is left.
pub fn replay(scrollback: &str) -> Option<String> {
    let clean = printable(scrollback);
    let trimmed = clean.trim_end_matches('\n');
    if trimmed.is_empty() {
        return None;
    }

    // Keep at most the last `MAX_LINES` lines without allocating a `Vec<&str>`.
    let mut start = 0usize;
    let bytes = trimmed.as_bytes();
    let mut newlines = 0usize;
    let mut pos = bytes.len();
    while pos > 0 {
        pos -= 1;
        if bytes.get(pos) == Some(&b'\n') {
            newlines += 1;
            if newlines == MAX_LINES {
                start = pos + 1;
                break;
            }
        }
    }

    let mut kept = trimmed.get(start..).unwrap_or("");
    // Since `count_chars(kept) <= kept.len()`, skip char counting when byte len already fits.
    let text = if kept.len() < MAX_CHARACTERS {
        kept
    } else {
        // Original sums `(line.chars().count() + 1)` per kept line == `count_chars(kept) + 1`.
        let mut count = count_chars(kept) + 1;
        while count > MAX_CHARACTERS {
            let Some(nl) = kept.find('\n') else { break };
            let first = kept.get(..nl).unwrap_or("");
            count -= count_chars(first) + 1;
            kept = kept.get(nl + 1..).unwrap_or("");
        }
        let length = count - 1;
        if length > MAX_CHARACTERS {
            let skip_bytes = nth_char_offset(kept, length - MAX_CHARACTERS);
            kept.get(skip_bytes..).unwrap_or("")
        } else {
            kept
        }
    };

    // Reset before (a cut sequence) and after (a color still on).
    let mut result = String::with_capacity(text.len() + 9);
    result.push_str("\u{1b}[0m");
    result.push_str(text);
    result.push_str("\u{1b}[0m\n");
    Some(result)
}

/// Printable text, `\n`, tabs and SGR sequences; `\r\n` becomes `\n`.
/// Every other control character and escape sequence is dropped.
fn printable(scrollback: &str) -> String {
    let bytes = scrollback.as_bytes();
    let mut out = String::with_capacity(scrollback.len());
    let mut index = 0usize;
    let mut run_start = 0usize;

    while let Some(&b) = bytes.get(index) {
        if (0x20..0x7F).contains(&b) || b == b'\n' || b == b'\t' {
            index += 1;
            continue;
        }
        if b >= 0x80 {
            // In UTF-8, U+0080..=U+009F (C1 controls) are exclusively `0xC2 0x80..=0x9F`.
            if b == 0xC2 && bytes.get(index + 1).is_some_and(|&next| (0x80..=0x9F).contains(&next))
            {
                if run_start < index
                    && let Some(seg) = scrollback.get(run_start..index)
                {
                    out.push_str(seg);
                }
                index += 2;
                run_start = index;
            } else {
                index += 1;
            }
            continue;
        }
        // Control byte (0x00..=0x1F except \n, \t) or 0x7F (DEL).
        if run_start < index
            && let Some(seg) = scrollback.get(run_start..index)
        {
            out.push_str(seg);
        }
        if b == 0x1B {
            index = escape(scrollback, index + 1, &mut out);
        } else {
            index += 1;
        }
        run_start = index;
    }

    if run_start < bytes.len()
        && let Some(seg) = scrollback.get(run_start..)
    {
        out.push_str(seg);
    }
    out
}

/// Skips the escape sequence after an ESC at `start - 1`, keeping it in
/// `out` only when it is SGR; returns the byte index where the text resumes.
fn escape(scrollback: &str, start: usize, out: &mut String) -> usize {
    let bytes = scrollback.as_bytes();
    let Some(&first) = bytes.get(start) else { return start };
    match first {
        b'[' => {
            // CSI: parameters and intermediates, then one final byte.
            let mut end = start + 1;
            while bytes.get(end).is_some_and(|&b| (0x20..=0x3F).contains(&b)) {
                end += 1;
            }
            if !bytes.get(end).is_some_and(|&b| (0x40..=0x7E).contains(&b)) {
                return end;
            }
            if bytes.get(end) == Some(&b'm')
                && bytes
                    .get(start + 1..end)
                    .is_some_and(|params| params.iter().all(|&b| (0x30..=0x3B).contains(&b)))
                && let Some(seq) = scrollback.get(start..=end)
            {
                out.push('\u{1b}');
                out.push_str(seq);
            }
            end + 1
        }
        b']' | b'P' | b'X' | b'^' | b'_' => {
            // OSC, DCS, SOS, PM, APC: a string up to BEL or ST (`ESC \`).
            let mut end = start + 1;
            while let Some(&b) = bytes.get(end) {
                if b == 0x07 {
                    return end + 1;
                }
                // ST ends it; another ESC ends it and starts its own sequence.
                if b == 0x1B {
                    return if bytes.get(end + 1) == Some(&b'\\') { end + 2 } else { end };
                }
                end += 1;
            }
            end
        }
        _ => {
            // Intermediates, then one final character (charset, keypad, save cursor, ...).
            let mut end = start;
            while bytes.get(end).is_some_and(|&b| (0x20..=0x2F).contains(&b)) {
                end += 1;
            }
            match bytes.get(end) {
                Some(&b) if b < 0x80 => end + 1,
                Some(_) => {
                    let step = scrollback
                        .get(end..)
                        .and_then(|s| s.chars().next())
                        .map_or(1, char::len_utf8);
                    end + step
                }
                None => end,
            }
        }
    }
}

#[cfg(test)]
#[path = "replay_tests.rs"]
mod tests;
