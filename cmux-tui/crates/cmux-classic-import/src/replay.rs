//! A classic terminal's saved scrollback as the text its new shell prints
//! once above its first prompt (`CMUX_RESTORE_SCROLLBACK_FILE`, read by the
//! shell layer). The text is read-only output: only printable text, line
//! breaks, tabs and color (SGR) sequences come back, so a saved title,
//! clipboard, hyperlink or mode change never runs again. The app only writes
//! it to a file only its user can read.

use std::borrow::Cow;

/// Classic's own limits for a restored terminal.
pub const MAX_CHARACTERS: usize = 400_000;
pub const MAX_LINES: usize = 4000;

#[inline]
fn swar_has_zero_mask(word: u64) -> u64 {
    word.wrapping_sub(0x0101_0101_0101_0101) & !word & 0x8080_8080_8080_8080
}

#[inline]
fn swar_all_printable_ascii(word: u64) -> bool {
    // Every byte is in 0x20..=0x7E (no high bit, no control < 0x20, no DEL 0x7F).
    (word & 0x8080_8080_8080_8080) == 0
        && (word.wrapping_sub(0x2020_2020_2020_2020) & !word & 0x8080_8080_8080_8080) == 0
        && swar_has_zero_mask(word ^ 0x7f7f_7f7f_7f7f_7f7f) == 0
}

#[inline]
fn swar_count_chars(bytes: &[u8]) -> usize {
    // Count UTF-8 continuation bytes (`10xxxxxx`, i.e. `b & 0x80 != 0 && b & 0x40 == 0`)
    // 8 bytes at a time via bitwise ops + popcnt, then subtract from total length.
    let (chunks, tail) = bytes.as_chunks::<8>();
    let mut cont = 0usize;
    for &arr in chunks {
        let word = u64::from_ne_bytes(arr);
        let mask = word & !(word << 1) & 0x8080_8080_8080_8080;
        cont = cont.wrapping_add(mask.count_ones() as usize);
    }
    for &b in tail {
        cont = cont.wrapping_add(usize::from((b & 0xC0) == 0x80));
    }
    bytes.len().saturating_sub(cont)
}

#[inline]
fn count_chars(text: &str) -> usize {
    swar_count_chars(text.as_bytes())
}

/// Byte offset of the `n`-th Unicode scalar in `text`, or `text.len()` if fewer than `n`.
fn nth_char_offset(text: &str, n: usize) -> usize {
    if n == 0 {
        return 0;
    }
    let bytes = text.as_bytes();
    let mut idx = 0usize;
    let mut seen = 0usize;
    // Fast-forward 8 bytes at a time while we are still well before the target scalar.
    while let Some(chunk) = bytes.get(idx..).and_then(|s| s.first_chunk::<8>()) {
        let word = u64::from_ne_bytes(*chunk);
        let cont = (word & !(word << 1) & 0x8080_8080_8080_8080).count_ones() as usize;
        let scalars = 8usize.saturating_sub(cont);
        if seen.saturating_add(scalars) <= n {
            seen = seen.saturating_add(scalars);
            idx = idx.saturating_add(8);
            continue;
        }
        break;
    }
    while let Some(&b) = bytes.get(idx) {
        if (b & 0xC0) != 0x80 {
            if seen == n {
                return idx;
            }
            seen = seen.saturating_add(1);
        }
        idx = idx.saturating_add(1);
    }
    text.len()
}

/// Finds the byte start of the last `max_lines` lines in `bytes` using an 8-byte SWAR reverse scan.
fn tail_lines_start(bytes: &[u8], max_lines: usize) -> usize {
    let mut pos = bytes.len();
    let mut newlines = 0usize;
    while pos >= 8 {
        let prev = pos.saturating_sub(8);
        if let Some(chunk) = bytes.get(prev..pos).and_then(|s| s.first_chunk::<8>()) {
            let word = u64::from_ne_bytes(*chunk);
            let mask = swar_has_zero_mask(word ^ 0x0a0a_0a0a_0a0a_0a0a);
            if mask == 0 {
                pos = prev;
                continue;
            }
            let count = mask.count_ones() as usize;
            if newlines.saturating_add(count) < max_lines {
                newlines = newlines.saturating_add(count);
                pos = prev;
                continue;
            }
        }
        break;
    }
    while pos > 0 {
        pos = pos.saturating_sub(1);
        if bytes.get(pos) == Some(&b'\n') {
            newlines = newlines.saturating_add(1);
            if newlines == max_lines {
                return pos.saturating_add(1);
            }
        }
    }
    0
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
    let start = tail_lines_start(trimmed.as_bytes(), MAX_LINES);
    let mut kept = trimmed.get(start..).unwrap_or("");
    // Since `count_chars(kept) <= kept.len()`, skip char counting when byte len already fits.
    let text = if kept.len() < MAX_CHARACTERS {
        kept
    } else {
        // Original sums `(line.chars().count() + 1)` per kept line == `count_chars(kept) + 1`.
        let mut count = count_chars(kept).saturating_add(1);
        while count > MAX_CHARACTERS {
            let Some(nl) = kept.find('\n') else { break };
            let first = kept.get(..nl).unwrap_or("");
            count = count.saturating_sub(count_chars(first).saturating_add(1));
            kept = kept.get(nl.saturating_add(1)..).unwrap_or("");
        }
        let length = count.saturating_sub(1);
        if length > MAX_CHARACTERS {
            let skip_bytes = nth_char_offset(kept, length.saturating_sub(MAX_CHARACTERS));
            kept.get(skip_bytes..).unwrap_or("")
        } else {
            kept
        }
    };

    // Reset before (a cut sequence) and after (a color still on).
    let mut result = String::with_capacity(text.len().saturating_add(9));
    result.push_str("\u{1b}[0m");
    result.push_str(text);
    result.push_str("\u{1b}[0m\n");
    Some(result)
}

/// Printable text, `\n`, tabs and SGR sequences; `\r\n` becomes `\n`.
/// Every other control character and escape sequence is dropped.
/// Borrows `scrollback` with zero allocation when no bytes need to be stripped.
fn printable(scrollback: &str) -> Cow<'_, str> {
    let bytes = scrollback.as_bytes();
    let mut out = String::new();
    let mut index = 0usize;
    let mut run_start = 0usize;

    while let Some(&b) = bytes.get(index) {
        // Fast 8-byte SWAR skip over runs of plain printable ASCII (`0x20..=0x7E`).
        if let Some(chunk) = bytes.get(index..).and_then(|s| s.first_chunk::<8>())
            && swar_all_printable_ascii(u64::from_ne_bytes(*chunk))
        {
            index = index.saturating_add(8);
            continue;
        }
        if (0x20..0x7F).contains(&b) || b == b'\n' || b == b'\t' {
            index = index.saturating_add(1);
            continue;
        }
        if b >= 0x80 {
            // In UTF-8, U+0080..=U+009F (C1 controls) are exclusively `0xC2 0x80..=0x9F`.
            if b == 0xC2
                && bytes
                    .get(index.saturating_add(1))
                    .is_some_and(|&next| (0x80..=0x9F).contains(&next))
            {
                if out.is_empty() {
                    out.reserve(scrollback.len());
                }
                if run_start < index
                    && let Some(seg) = scrollback.get(run_start..index)
                {
                    out.push_str(seg);
                }
                index = index.saturating_add(2);
                run_start = index;
            } else {
                index = index.saturating_add(1);
            }
            continue;
        }
        // Control byte (0x00..=0x1F except \n, \t) or 0x7F (DEL).
        if out.is_empty() {
            out.reserve(scrollback.len());
        }
        if run_start < index
            && let Some(seg) = scrollback.get(run_start..index)
        {
            out.push_str(seg);
        }
        if b == 0x1B {
            index = escape(scrollback, index.saturating_add(1), &mut out);
        } else {
            index = index.saturating_add(1);
        }
        run_start = index;
    }

    if run_start == 0 && out.is_empty() {
        return Cow::Borrowed(scrollback);
    }
    if run_start < bytes.len()
        && let Some(seg) = scrollback.get(run_start..)
    {
        out.push_str(seg);
    }
    Cow::Owned(out)
}

/// Skips the escape sequence after an ESC at `start - 1`, keeping it in
/// `out` only when it is SGR; returns the byte index where the text resumes.
fn escape(scrollback: &str, start: usize, out: &mut String) -> usize {
    let bytes = scrollback.as_bytes();
    let Some(&first) = bytes.get(start) else { return start };
    match first {
        b'[' => {
            // CSI: parameters and intermediates, then one final byte.
            let mut end = start.saturating_add(1);
            while bytes.get(end).is_some_and(|&b| (0x20..=0x3F).contains(&b)) {
                end = end.saturating_add(1);
            }
            if !bytes.get(end).is_some_and(|&b| (0x40..=0x7E).contains(&b)) {
                return end;
            }
            if bytes.get(end) == Some(&b'm')
                && bytes
                    .get(start.saturating_add(1)..end)
                    .is_some_and(|params| params.iter().all(|&b| (0x30..=0x3B).contains(&b)))
                && let Some(seq) = scrollback.get(start..=end)
            {
                out.push('\u{1b}');
                out.push_str(seq);
            }
            end.saturating_add(1)
        }
        b']' | b'P' | b'X' | b'^' | b'_' => {
            // OSC, DCS, SOS, PM, APC: a string up to BEL or ST (`ESC \`).
            let mut end = start.saturating_add(1);
            while let Some(chunk) = bytes.get(end..).and_then(|s| s.first_chunk::<8>()) {
                let word = u64::from_ne_bytes(*chunk);
                let hit = swar_has_zero_mask(word ^ 0x0707_0707_0707_0707)
                    | swar_has_zero_mask(word ^ 0x1b1b_1b1b_1b1b_1b1b);
                if hit == 0 {
                    end = end.saturating_add(8);
                    continue;
                }
                #[cfg(target_endian = "little")]
                {
                    end = end.saturating_add((hit.trailing_zeros() >> 3) as usize);
                }
                break;
            }
            while let Some(&b) = bytes.get(end) {
                if b == 0x07 {
                    return end.saturating_add(1);
                }
                // ST ends it; another ESC ends it and starts its own sequence.
                if b == 0x1B {
                    return if bytes.get(end.saturating_add(1)) == Some(&b'\\') {
                        end.saturating_add(2)
                    } else {
                        end
                    };
                }
                end = end.saturating_add(1);
            }
            end
        }
        _ => {
            // Intermediates, then one final character (charset, keypad, save cursor, ...).
            let mut end = start;
            while bytes.get(end).is_some_and(|&b| (0x20..=0x2F).contains(&b)) {
                end = end.saturating_add(1);
            }
            match bytes.get(end) {
                Some(&b) if b < 0x80 => end.saturating_add(1),
                Some(_) => {
                    let step = scrollback
                        .get(end..)
                        .and_then(|s| s.chars().next())
                        .map_or(1, char::len_utf8);
                    end.saturating_add(step)
                }
                None => end,
            }
        }
    }
}

#[cfg(test)]
#[path = "replay_tests.rs"]
mod tests;
