//! Matches in plain text lines (persisted output and transcript text past the scrollback), and
//! the snippet every match carries.

use serde::Serialize;

use crate::SNIPPET_CHARS;
use crate::matcher::Matcher;

/// One match in a list of lines.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct LineMatch {
    /// The line's index in the list given.
    pub line: usize,
    /// The match's place in the line, in UTF-16 units.
    pub start: u32,
    pub len: u32,
    pub snippet: String,
    pub snippet_start: u32,
    pub snippet_len: u32,
}

/// Every match in `lines`, newest first: the last line first, right to left within a line, at
/// most `max_matches`. The second value is true when more matches were left out.
pub fn find_in_lines<S: AsRef<str>>(
    matcher: &Matcher,
    lines: &[S],
    max_matches: usize,
) -> (Vec<LineMatch>, bool) {
    if max_matches == 0 {
        let truncated =
            lines.iter().rev().any(|line| matcher.ranges(line.as_ref()).next().is_some());
        return (Vec::new(), truncated);
    }
    let mut out = Vec::new();
    let mut found: Vec<(usize, usize, u32)> = Vec::new();
    let defer_ascii_check = matcher.is_utf8_agnostic_literal();
    for (index, line) in lines.iter().enumerate().rev() {
        let line = line.as_ref();
        found.clear();
        let line_is_ascii = if defer_ascii_check {
            // Avoid scanning every non-matching line with `is_ascii()` when the literal engine
            // handles all UTF-8 directly; check ASCII only if at least one match is found.
            let mut ranges = matcher.ranges(line);
            let Some((first_start, first_end)) = ranges.next() else {
                continue;
            };
            let ascii = line.is_ascii();
            if ascii {
                found.push((
                    first_start,
                    first_end,
                    u32::try_from(first_start).unwrap_or(u32::MAX),
                ));
                for (start, end) in ranges {
                    found.push((start, end, u32::try_from(start).unwrap_or(u32::MAX)));
                }
            } else {
                let mut offset = utf16_len(line.get(..first_start).unwrap_or_default());
                let mut counted_to = first_start;
                found.push((first_start, first_end, offset));
                for (start, end) in ranges {
                    offset = offset
                        .saturating_add(utf16_len(line.get(counted_to..start).unwrap_or_default()));
                    counted_to = start;
                    found.push((start, end, offset));
                }
            }
            ascii
        } else {
            let ascii = line.is_ascii();
            if ascii {
                for (start, end) in matcher.ranges_known_ascii(line, true) {
                    found.push((start, end, u32::try_from(start).unwrap_or(u32::MAX)));
                }
            } else {
                // Each match's UTF-16 offset, counted on from the previous match's end: one pass over
                // the line, not a count from the line's start per match (quadratic on a long line).
                let (mut counted_to, mut offset) = (0usize, 0u32);
                for (start, end) in matcher.ranges_known_ascii(line, false) {
                    offset = offset
                        .saturating_add(utf16_len(line.get(counted_to..start).unwrap_or_default()));
                    counted_to = start;
                    found.push((start, end, offset));
                }
            }
            if found.is_empty() {
                continue;
            }
            ascii
        };
        for &(start, end, start16) in found.iter().rev() {
            if out.len() == max_matches {
                return (out, true);
            }
            let (snippet, snippet_start, snippet_len) =
                snippet_with_ascii(line, start, end, line_is_ascii);
            out.push(LineMatch {
                line: index,
                start: start16,
                len: snippet_len,
                snippet,
                snippet_start,
                snippet_len,
            });
        }
    }
    (out, false)
}

/// Counts UTF-16 code units of valid UTF-8 without decoding chars or encoding surrogates.
///
/// Every non-continuation byte (`(b & 0xC0) != 0x80`) starts a Unicode scalar value (1 UTF-16
/// unit), and every 4-byte UTF-8 lead (`b >= 0xF0`) encodes a supplementary scalar (`>= U+10000`)
/// requiring a 2nd UTF-16 code unit (surrogate pair).
#[inline]
pub(crate) fn utf16_len(text: &str) -> u32 {
    if text.is_ascii() {
        return u32::try_from(text.len()).unwrap_or(u32::MAX);
    }
    let mut units = 0usize;
    for &b in text.as_bytes() {
        units = units
            .saturating_add(usize::from((b & 0xC0) != 0x80))
            .saturating_add(usize::from(b >= 0xF0));
    }
    u32::try_from(units).unwrap_or(u32::MAX)
}

/// ASCII subset of `char::is_whitespace` (`\t`, `\n`, `\x0B`, `\x0C`, `\r`, `' '`).
#[inline]
pub(crate) fn is_ascii_char_whitespace(byte: u8) -> bool {
    byte == b' ' || (0x09..=0x0D).contains(&byte)
}

#[inline]
fn trim_ascii_char_start(text: &str) -> &str {
    let bytes = text.as_bytes();
    let mut start = 0usize;
    while bytes.get(start).is_some_and(|&b| is_ascii_char_whitespace(b)) {
        start = start.saturating_add(1);
    }
    text.get(start..).unwrap_or_default()
}

#[inline]
fn trim_ascii_char_end(text: &str) -> &str {
    let bytes = text.as_bytes();
    let mut end = bytes.len();
    while let Some(prev) = end.checked_sub(1) {
        if bytes.get(prev).is_some_and(|&b| is_ascii_char_whitespace(b)) {
            end = prev;
        } else {
            break;
        }
    }
    text.get(..end).unwrap_or_default()
}

/// Copies `lead + matched + tail` in one contiguous `memcpy` when `start..end` is a valid subslice
/// of `line` (always true for matcher ranges), with a safe fallback for out-of-range test calls.
#[inline]
fn assemble_snippet(
    line: &str,
    start: usize,
    end: usize,
    valid_range: bool,
    lead: &str,
    matched: &str,
    tail: &str,
) -> String {
    if valid_range {
        let trim_start = start.saturating_sub(lead.len());
        let trim_end = end.saturating_add(tail.len());
        if let Some(slice) = line.get(trim_start..trim_end) {
            return slice.to_owned();
        }
    }
    let cap = lead.len().saturating_add(matched.len()).saturating_add(tail.len());
    let mut text = String::with_capacity(cap);
    text.push_str(lead);
    text.push_str(matched);
    text.push_str(tail);
    text
}

/// The part of `line` around bytes `start..end`, at most [`SNIPPET_CHARS`] characters (more
/// only when the match itself is longer), trimmed of leading blanks, with the match's offset
/// and length in the snippet in UTF-16 units.
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn snippet(line: &str, start: usize, end: usize) -> (String, u32, u32) {
    snippet_with_ascii(line, start, end, false)
}

/// Same as [`snippet`] with a `line_is_ascii` fast path that skips all redundant `is_ascii()` and
/// UTF-16 scans when the caller already knows the entire line is pure ASCII.
pub(crate) fn snippet_with_ascii(
    line: &str,
    start: usize,
    end: usize,
    line_is_ascii: bool,
) -> (String, u32, u32) {
    // `start..end` come from the matcher's ranges, on char boundaries; an empty snippet is the
    // fallback, never a panic. Every scan below is bounded by `SNIPPET_CHARS`, never `line.len()`.
    let matched_opt = line.get(start..end);
    let valid_range = matched_opt.is_some();
    let matched = matched_opt.unwrap_or_default();
    let before = line.get(..start).unwrap_or_default();
    let after = line.get(end..).unwrap_or_default();
    if line_is_ascii {
        let room = SNIPPET_CHARS.saturating_sub(matched.len());
        let before_room = room / 3;
        let lead_start = before.len().saturating_sub(before_room);
        let raw_lead = before.get(lead_start..).unwrap_or_default();
        let after_room = room.saturating_sub(raw_lead.len());
        let tail_end = after.len().min(after_room);
        let raw_tail = after.get(..tail_end).unwrap_or_default();
        let lead = trim_ascii_char_start(raw_lead);
        let tail = trim_ascii_char_end(raw_tail);
        let text = assemble_snippet(line, start, end, valid_range, lead, matched, tail);
        return (
            text,
            u32::try_from(lead.len()).unwrap_or(u32::MAX),
            u32::try_from(matched.len()).unwrap_or(u32::MAX),
        );
    }
    let matched_chars = if matched.is_ascii() { matched.len() } else { matched.chars().count() };
    let room = SNIPPET_CHARS.saturating_sub(matched_chars);
    // A third of the room before the match, the rest after it: what follows a hit reads on.
    let before_room = room / 3;
    let ascii_lead_start = before.len().saturating_sub(before_room);
    let (raw_lead, take_before) =
        if before.as_bytes().get(ascii_lead_start..).is_some_and(|window| window.is_ascii()) {
            // All bytes in the window are < 0x80, so `ascii_lead_start` is a UTF-8 char boundary
            // and each byte is one character.
            let slice = before.get(ascii_lead_start..).unwrap_or_default();
            (slice, slice.len())
        } else {
            // Walk back from the match at most `before_room` characters: the snippet costs its own
            // length, never the line's (a find over a long soft-wrapped line reports many matches).
            let mut take_before = 0usize;
            let mut lead_start = start;
            for (at, _) in before.char_indices().rev().take(before_room) {
                lead_start = at;
                take_before = take_before.saturating_add(1);
            }
            (before.get(lead_start..).unwrap_or_default(), take_before)
        };
    let after_room = room.saturating_sub(take_before);
    let ascii_tail_end = after.len().min(after_room);
    let raw_tail = if after.as_bytes().get(..ascii_tail_end).is_some_and(|window| window.is_ascii())
    {
        after.get(..ascii_tail_end).unwrap_or_default()
    } else {
        let tail_end = after.char_indices().nth(after_room).map_or(after.len(), |(at, _)| at);
        after.get(..tail_end).unwrap_or_default()
    };
    let lead = raw_lead.trim_start();
    let tail = raw_tail.trim_end();
    let text = assemble_snippet(line, start, end, valid_range, lead, matched, tail);
    (text, utf16_len(lead), utf16_len(matched))
}
