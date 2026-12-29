//! Matches in a terminal's rows, in screen coordinates (row 0 is the oldest retained row).

use std::collections::VecDeque;

use serde::{Deserialize, Serialize};

use crate::lines::{is_ascii_char_whitespace, snippet_with_ascii};
use crate::matcher::Matcher;

/// A cell's part in a grapheme, as Ghostty reports it (`ghostty_vt::CellWidth`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CellRole {
    /// A one-column cell.
    #[default]
    Narrow,
    /// The first cell of a two-column grapheme.
    Wide,
    /// The second cell of a two-column grapheme: no text of its own.
    SpacerTail,
    /// The blank a wide grapheme leaves at a row's end when it wraps to the next row.
    SpacerHead,
}

/// One cell: its grapheme (empty for a blank) and its role.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Cell {
    pub text: String,
    pub role: CellRole,
}

/// One row: a cell per column, and whether its text continues on the next row (a soft wrap).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RowCells {
    pub cells: Vec<Cell>,
    pub wraps: bool,
}

/// A cell in screen coordinates.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct ScreenPoint {
    pub row: u64,
    pub column: u16,
}

/// One match: the cells it covers (inclusive at both ends, `start` never after `end`) and a
/// snippet of its line, with the match's place in the snippet in UTF-16 units (what AppKit and
/// UIKit attributed strings index by).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ScreenMatch {
    pub start: ScreenPoint,
    pub end: ScreenPoint,
    pub snippet: String,
    pub snippet_start: u32,
    pub snippet_len: u32,
}

/// One page of a find, newest match first.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Page {
    /// Newest first: bottom row first, and right to left within a row.
    pub matches: Vec<ScreenMatch>,
    /// Where the next page starts (pass it as `before`): the first row of the oldest line this
    /// page searched. `None` once row 0 was searched.
    pub next_before: Option<u64>,
    /// Rows this page read.
    pub scanned_rows: u64,
    /// The rows changed under the find (`fetch` returned fewer rows than asked: the oldest
    /// were dropped); the page stops at what it could read and the find is complete.
    pub interrupted: bool,
}

/// One cell's place in a logical line's text.
struct Span {
    byte: usize,
    row: u64,
    column: u16,
    width: u16,
}

/// Searches the rows above `before` (exclusive), bottom up, until about `row_budget` rows were
/// read or `max_matches` matches found, always finishing the logical line it is in.
///
/// `fetch(start, end)` returns rows `start..end` top to bottom, reading `chunk` rows at a time,
/// so a caller holds the terminal's lock for one chunk and never for the whole search.
pub fn scan_page(
    matcher: &Matcher,
    before: u64,
    row_budget: u64,
    max_matches: usize,
    chunk: u64,
    mut fetch: impl FnMut(u64, u64) -> Vec<RowCells>,
) -> Page {
    let chunk = chunk.max(1);
    let mut page = Page::default();
    // The rows of the line being assembled, top to bottom, and the first one's row number.
    let mut pending: VecDeque<RowCells> = VecDeque::new();
    let mut scratch = LineScratch::default();
    let mut pending_top = before;
    let mut cursor = before;
    while cursor > 0 {
        let start = cursor.saturating_sub(chunk);
        let mut rows = fetch(start, cursor);
        let expected = usize::try_from(cursor.saturating_sub(start)).unwrap_or(usize::MAX);
        let complete = rows.len() == expected;
        let fetched_rows = u64::try_from(rows.len()).unwrap_or(u64::MAX);
        // A short read lost its oldest rows: keep the newest ones it has.
        let first = cursor.saturating_sub(fetched_rows);
        page.scanned_rows = page.scanned_rows.saturating_add(fetched_rows);
        for offset in (0..rows.len()).rev() {
            let number = first.saturating_add(u64::try_from(offset).unwrap_or(u64::MAX));
            let row_wraps = rows.get(offset).is_some_and(|r| r.wraps);
            if !row_wraps && !pending.is_empty() {
                // `row` ends a line, so the pending one (from `number + 1`) is whole.
                search_line(matcher, &pending, pending_top, &mut scratch, &mut page.matches);
                pending.clear();
                if before.saturating_sub(pending_top) >= row_budget
                    || page.matches.len() >= max_matches
                {
                    page.next_before = Some(pending_top);
                    return page;
                }
            }
            // Fast path for complete single-row lines inside the fetched chunk: when nothing is
            // pending and the immediately preceding row does not wrap into this row, borrow this
            // row directly without moving it into `pending`.
            let prev_wraps =
                offset.checked_sub(1).and_then(|i| rows.get(i)).is_none_or(|prev| prev.wraps);
            if pending.is_empty() && !prev_wraps {
                if let Some(row) = rows.get(offset) {
                    search_single_row(matcher, row, number, &mut scratch, &mut page.matches);
                }
                if before.saturating_sub(number) >= row_budget || page.matches.len() >= max_matches
                {
                    page.next_before = Some(number);
                    return page;
                }
                continue;
            }
            if let Some(slot) = rows.get_mut(offset) {
                pending.push_front(std::mem::take(slot));
                pending_top = number;
            }
        }
        if !complete {
            page.interrupted = true;
            search_line(matcher, &pending, pending_top, &mut scratch, &mut page.matches);
            // The rows above were evicted (eviction takes the oldest first), so nothing is left
            // to search: a cursor here would read zero rows and come back forever.
            page.next_before = None;
            return page;
        }
        cursor = start;
    }
    search_line(matcher, &pending, pending_top, &mut scratch, &mut page.matches);
    page
}

/// Reusable scratch buffers across every logical line in a [`scan_page`] call.
#[derive(Default)]
struct LineScratch {
    text: String,
    spans: Vec<Span>,
    found: Vec<(usize, usize)>,
}

#[inline]
fn row_drawn_end(row: &RowCells) -> usize {
    row.cells
        .iter()
        .rposition(|cell| {
            let bytes = cell.text.as_bytes();
            if bytes.is_empty() {
                return false;
            }
            if let [only] = bytes {
                return !is_ascii_char_whitespace(*only);
            }
            !cell.text.chars().all(char::is_whitespace)
        })
        .map_or(0, |at| at.saturating_add(1))
}

/// Appends the matches of a single non-wrapped row at `top`, rightmost first.
fn search_single_row(
    matcher: &Matcher,
    row: &RowCells,
    top: u64,
    scratch: &mut LineScratch,
    out: &mut Vec<ScreenMatch>,
) {
    let last_end = row_drawn_end(row);
    if last_end == 0 {
        return;
    }
    scratch.text.clear();
    scratch.text.reserve(last_end);
    let mut direct_columns = true;
    let mut all_ascii = true;
    for cell in row.cells.iter().take(last_end) {
        match cell.role {
            CellRole::SpacerTail | CellRole::SpacerHead => {
                direct_columns = false;
                continue;
            }
            CellRole::Wide => {
                direct_columns = false;
            }
            CellRole::Narrow => {}
        }
        match cell.text.as_bytes() {
            [] => scratch.text.push(' '),
            [only] => scratch.text.push(*only as char),
            _ => {
                direct_columns = false;
                if all_ascii && !cell.text.is_ascii() {
                    all_ascii = false;
                }
                scratch.text.push_str(&cell.text);
            }
        }
    }
    if scratch.text.is_empty() {
        return;
    }
    scratch.found.clear();
    scratch.found.extend(matcher.ranges_known_ascii(&scratch.text, all_ascii));
    if scratch.found.is_empty() {
        return;
    }
    if direct_columns {
        emit_direct_columns(&scratch.text, &scratch.found, top, out);
        return;
    }
    scratch.spans.clear();
    scratch.spans.reserve(last_end);
    let mut byte = 0usize;
    for (column, cell) in row.cells.iter().enumerate().take(last_end) {
        let width = match cell.role {
            CellRole::SpacerTail | CellRole::SpacerHead => continue,
            CellRole::Wide => 2,
            CellRole::Narrow => 1,
        };
        scratch.spans.push(Span {
            byte,
            row: top,
            column: u16::try_from(column).unwrap_or(u16::MAX),
            width,
        });
        byte = byte.saturating_add(if cell.text.is_empty() { 1 } else { cell.text.len() });
    }
    emit_mapped_spans(&scratch.text, &scratch.spans, &scratch.found, all_ascii, out);
}

/// Appends the matches of one logical line (its rows top to bottom, the first at `top`),
/// rightmost first.
fn search_line(
    matcher: &Matcher,
    rows: &VecDeque<RowCells>,
    top: u64,
    scratch: &mut LineScratch,
    out: &mut Vec<ScreenMatch>,
) {
    let Some(last) = rows.len().checked_sub(1) else {
        return;
    };
    if last == 0 {
        if let Some(row) = rows.front() {
            search_single_row(matcher, row, top, scratch, out);
        }
        return;
    }
    let last_end = rows.get(last).map_or(0, row_drawn_end);
    let total_cells = rows.iter().enumerate().fold(0usize, |acc, (index, row)| {
        acc.saturating_add(if index == last { last_end } else { row.cells.len() })
    });
    scratch.text.clear();
    scratch.text.reserve(total_cells);
    let mut all_ascii = true;
    // Defer building `spans` until `matcher` actually finds a match, and track ASCII in-flight
    // so non-matching and matching wrapped lines skip a redundant `is_ascii()` rescan.
    for (index, row) in rows.iter().enumerate() {
        // A line's last row ends at its last drawn cell; a wrapped row runs to its edge.
        let end = if index == last { last_end } else { row.cells.len() };
        for cell in row.cells.iter().take(end) {
            if matches!(cell.role, CellRole::SpacerTail | CellRole::SpacerHead) {
                continue;
            }
            match cell.text.as_bytes() {
                [] => scratch.text.push(' '),
                [only] => scratch.text.push(*only as char),
                _ => {
                    if all_ascii && !cell.text.is_ascii() {
                        all_ascii = false;
                    }
                    scratch.text.push_str(&cell.text);
                }
            }
        }
    }
    if scratch.text.is_empty() {
        return;
    }
    scratch.found.clear();
    scratch.found.extend(matcher.ranges_known_ascii(&scratch.text, all_ascii));
    if scratch.found.is_empty() {
        return;
    }
    scratch.spans.clear();
    scratch.spans.reserve(total_cells);
    let mut byte = 0usize;
    for (index, row) in rows.iter().enumerate() {
        let end = if index == last { last_end } else { row.cells.len() };
        let row_number = top.saturating_add(u64::try_from(index).unwrap_or(u64::MAX));
        for (column, cell) in row.cells.iter().enumerate().take(end) {
            let width = match cell.role {
                CellRole::SpacerTail | CellRole::SpacerHead => continue,
                CellRole::Wide => 2,
                CellRole::Narrow => 1,
            };
            scratch.spans.push(Span {
                byte,
                row: row_number,
                column: u16::try_from(column).unwrap_or(u16::MAX),
                width,
            });
            byte = byte.saturating_add(if cell.text.is_empty() { 1 } else { cell.text.len() });
        }
    }
    emit_mapped_spans(&scratch.text, &scratch.spans, &scratch.found, all_ascii, out);
}

#[inline]
fn emit_direct_columns(text: &str, found: &[(usize, usize)], top: u64, out: &mut Vec<ScreenMatch>) {
    for &(start, end) in found.iter().rev() {
        let Some(last_col) = end.checked_sub(1) else {
            continue;
        };
        let (snippet, snippet_start, snippet_len) = snippet_with_ascii(text, start, end, true);
        out.push(ScreenMatch {
            start: ScreenPoint { row: top, column: u16::try_from(start).unwrap_or(u16::MAX) },
            end: ScreenPoint { row: top, column: u16::try_from(last_col).unwrap_or(u16::MAX) },
            snippet,
            snippet_start,
            snippet_len,
        });
    }
}

/// Maps sorted non-overlapping byte ranges `found` (emitted rightmost first) to screen spans in
/// O(N + M) using a single monotonic backward cursor over `spans`.
fn emit_mapped_spans(
    text: &str,
    spans: &[Span],
    found: &[(usize, usize)],
    known_ascii: bool,
    out: &mut Vec<ScreenMatch>,
) {
    let mut cursor = spans.len();
    for &(start, end) in found.iter().rev() {
        while let Some(prev) = cursor.checked_sub(1) {
            if spans.get(prev).is_some_and(|span| span.byte >= end) {
                cursor = prev;
            } else {
                break;
            }
        }
        let Some(final_span) = cursor.checked_sub(1).and_then(|i| spans.get(i)) else {
            continue;
        };
        let mut start_cursor = cursor;
        while let Some(prev) = start_cursor.checked_sub(1) {
            if spans.get(prev).is_some_and(|span| span.byte > start) {
                start_cursor = prev;
            } else {
                break;
            }
        }
        let Some(first) = start_cursor.checked_sub(1).and_then(|i| spans.get(i)) else {
            continue;
        };
        cursor = start_cursor;
        let (snippet, snippet_start, snippet_len) =
            snippet_with_ascii(text, start, end, known_ascii);
        out.push(ScreenMatch {
            start: ScreenPoint { row: first.row, column: first.column },
            end: ScreenPoint {
                row: final_span.row,
                column: final_span.column.saturating_add(final_span.width.saturating_sub(1)),
            },
            snippet,
            snippet_start,
            snippet_len,
        });
    }
}
