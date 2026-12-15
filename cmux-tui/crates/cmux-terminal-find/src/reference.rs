//! The find as it was before the literal fast paths (#84068: `memmem`/ASCII case-folding
//! matcher, ASCII line offsets and snippets, scratch reuse and direct columns in `scan_page`),
//! kept as the oracle the fast paths are checked against. Only in tests and with the
//! `reference` feature (the fuzz targets in `fuzz/`), never in a release build.
//!
//! Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".

use std::collections::VecDeque;

use regex::{Regex, RegexBuilder};

use crate::{
    Cell, CellRole, FindError, FindOptions, LineMatch, Matcher, Page, RowCells, SNIPPET_CHARS,
    ScreenMatch, ScreenPoint, find_in_lines, scan_page,
};

/// The matcher as it was: one `regex` for every query, literal or not.
#[derive(Debug, Clone)]
pub struct ReferenceMatcher {
    regex: Regex,
}

impl ReferenceMatcher {
    /// [`Matcher::new`] as it was.
    pub fn new(query: &str, options: FindOptions) -> Result<Option<Self>, FindError> {
        if query.is_empty() {
            return Ok(None);
        }
        let body = if options.regex { query.to_owned() } else { regex::escape(query) };
        let pattern = if options.whole_word { format!(r"\b(?:{body})\b") } else { body };
        let regex = RegexBuilder::new(&pattern)
            .case_insensitive(!options.case_sensitive)
            .size_limit(2 << 20)
            .build()
            .map_err(|err| FindError::InvalidPattern(err.to_string()))?;
        Ok(Some(Self { regex }))
    }

    /// [`Matcher::ranges`] as it was.
    pub fn ranges<'t>(&'t self, text: &'t str) -> impl Iterator<Item = (usize, usize)> + 't {
        self.regex
            .find_iter(text)
            .filter(|found| !found.is_empty())
            .map(|found| (found.start(), found.end()))
    }
}

fn utf16_len(text: &str) -> u32 {
    u32::try_from(text.encode_utf16().count()).unwrap_or(u32::MAX)
}

/// [`find_in_lines`] as it was.
pub fn find_in_lines_reference<S: AsRef<str>>(
    matcher: &ReferenceMatcher,
    lines: &[S],
    max_matches: usize,
) -> (Vec<LineMatch>, bool) {
    let mut out = Vec::new();
    for (index, line) in lines.iter().enumerate().rev() {
        let line = line.as_ref();
        let mut found: Vec<(usize, usize, u32)> = Vec::new();
        let (mut counted_to, mut offset) = (0usize, 0u32);
        for (start, end) in matcher.ranges(line) {
            offset =
                offset.saturating_add(utf16_len(line.get(counted_to..start).unwrap_or_default()));
            counted_to = start;
            found.push((start, end, offset));
        }
        for &(start, end, start16) in found.iter().rev() {
            if out.len() == max_matches {
                return (out, true);
            }
            let (snippet, snippet_start, snippet_len) = snippet_reference(line, start, end);
            out.push(LineMatch {
                line: index,
                start: start16,
                len: utf16_len(line.get(start..end).unwrap_or_default()),
                snippet,
                snippet_start,
                snippet_len,
            });
        }
    }
    (out, false)
}

/// The snippet as it was.
pub fn snippet_reference(line: &str, start: usize, end: usize) -> (String, u32, u32) {
    let matched = line.get(start..end).unwrap_or_default();
    let room = SNIPPET_CHARS.saturating_sub(matched.chars().count());
    let before_room = room / 3;
    let before = line.get(..start).unwrap_or_default();
    let lead_start =
        before.char_indices().rev().take(before_room).last().map_or(start, |(at, _)| at);
    let lead = before.get(lead_start..).unwrap_or_default();
    let take_before = lead.chars().count();
    let after_room = room.saturating_sub(take_before);
    let lead = lead.trim_start();
    let tail: String = line.get(end..).unwrap_or_default().chars().take(after_room).collect();
    let tail = tail.trim_end();
    let text = format!("{lead}{matched}{tail}");
    (text, utf16_len(lead), utf16_len(matched))
}

struct Span {
    byte: usize,
    row: u64,
    column: u16,
    width: u16,
}

/// [`scan_page`] as it was.
pub fn scan_page_reference(
    matcher: &ReferenceMatcher,
    before: u64,
    row_budget: u64,
    max_matches: usize,
    chunk: u64,
    mut fetch: impl FnMut(u64, u64) -> Vec<RowCells>,
) -> Page {
    let chunk = chunk.max(1);
    let mut page = Page::default();
    let mut pending: VecDeque<RowCells> = VecDeque::new();
    let mut pending_top = before;
    let mut cursor = before;
    while cursor > 0 {
        let start = cursor.saturating_sub(chunk);
        let rows = fetch(start, cursor);
        let expected = usize::try_from(cursor - start).unwrap_or(usize::MAX);
        let complete = rows.len() == expected;
        let first = cursor - rows.len() as u64;
        page.scanned_rows += rows.len() as u64;
        for (offset, row) in rows.into_iter().enumerate().rev() {
            let number = first + offset as u64;
            if !row.wraps && !pending.is_empty() {
                search_line(matcher, &pending, pending_top, &mut page.matches);
                pending.clear();
                if before - pending_top >= row_budget || page.matches.len() >= max_matches {
                    page.next_before = Some(pending_top);
                    return page;
                }
            }
            pending.push_front(row);
            pending_top = number;
        }
        if !complete {
            page.interrupted = true;
            search_line(matcher, &pending, pending_top, &mut page.matches);
            page.next_before = None;
            return page;
        }
        cursor = start;
    }
    search_line(matcher, &pending, pending_top, &mut page.matches);
    page
}

fn search_line(
    matcher: &ReferenceMatcher,
    rows: &VecDeque<RowCells>,
    top: u64,
    out: &mut Vec<ScreenMatch>,
) {
    if rows.is_empty() {
        return;
    }
    let mut text = String::new();
    let mut spans = Vec::new();
    let last = rows.len() - 1;
    for (index, row) in rows.iter().enumerate() {
        let end = if index == last {
            row.cells
                .iter()
                .rposition(|cell| {
                    !cell.text.is_empty() && !cell.text.chars().all(char::is_whitespace)
                })
                .map_or(0, |at| at + 1)
        } else {
            row.cells.len()
        };
        for (column, cell) in row.cells.iter().enumerate().take(end) {
            let width = match cell.role {
                CellRole::SpacerTail | CellRole::SpacerHead => continue,
                CellRole::Wide => 2,
                CellRole::Narrow => 1,
            };
            spans.push(Span {
                byte: text.len(),
                row: top + index as u64,
                column: u16::try_from(column).unwrap_or(u16::MAX),
                width,
            });
            text.push_str(if cell.text.is_empty() { " " } else { &cell.text });
        }
    }
    if spans.is_empty() {
        return;
    }
    let found: Vec<(usize, usize)> = matcher.ranges(&text).collect();
    for &(start, end) in found.iter().rev() {
        let Some(first) = spans
            .partition_point(|span| span.byte <= start)
            .checked_sub(1)
            .and_then(|i| spans.get(i))
        else {
            continue;
        };
        let Some(final_span) =
            spans.partition_point(|span| span.byte < end).checked_sub(1).and_then(|i| spans.get(i))
        else {
            continue;
        };
        let (snippet, snippet_start, snippet_len) = snippet_reference(&text, start, end);
        out.push(ScreenMatch {
            start: ScreenPoint { row: first.row, column: first.column },
            end: ScreenPoint {
                row: final_span.row,
                column: final_span.column.saturating_add(final_span.width - 1),
            },
            snippet,
            snippet_start,
            snippet_len,
        });
    }
}

/// What one differential case searches: a query with its toggles, a screen of rows, and the
/// paging a find bar would use.
#[derive(Debug, Clone)]
pub struct FindCase {
    pub query: String,
    pub options: FindOptions,
    pub rows: Vec<RowCells>,
    pub lines: Vec<String>,
    pub row_budget: u64,
    pub max_matches: usize,
    pub chunk: u64,
    /// Rows the fetch drops from the top on its first read (an eviction under the find).
    pub evict: usize,
}

/// Graphemes the generated screens and queries are made of: ASCII of both cases, the Unicode
/// case-folding traps for ASCII letters (Kelvin sign, long s, dotted I), wide CJK and emoji,
/// combining marks, blanks, regex metacharacters, and whitespace other than space.
pub const ALPHABET: &[&str] = &[
    "a",
    "A",
    "b",
    "B",
    "k",
    "K",
    "s",
    "S",
    "i",
    "I",
    "e",
    " ",
    " ",
    "x",
    "X",
    ".",
    "*",
    "(",
    "-",
    "_",
    "1",
    ":",
    "\t",
    "\u{212A}",
    "\u{17F}",
    "\u{130}",
    "\u{131}",
    "\u{DF}",
    "\u{E9}",
    "e\u{301}",
    "\u{3000}",
    "\u{4E2D}",
    "\u{6587}",
    "\u{1F44D}",
    "\u{FF21}",
    "\u{FF41}",
    "",
];

/// Whether `grapheme` takes two columns in the generated screens.
pub fn is_wide(grapheme: &str) -> bool {
    grapheme.chars().next().is_some_and(|c| {
        matches!(c, '\u{3000}' | '\u{4E2D}' | '\u{6587}' | '\u{1F44D}' | '\u{FF21}' | '\u{FF41}')
    })
}

/// Lays `lines` of graphemes into rows of `cols` cells the way a terminal does: a wide grapheme
/// takes a `Wide` cell and a `SpacerTail`, and one that does not fit at a row's end leaves a
/// `SpacerHead` and wraps. Each line's last row does not wrap; blank cells pad every row.
pub fn layout(lines: &[Vec<&str>], cols: usize) -> Vec<RowCells> {
    let cols = cols.max(2);
    let mut rows = Vec::new();
    for line in lines {
        let mut row: Vec<Cell> = Vec::new();
        for &grapheme in line {
            let width = if is_wide(grapheme) { 2 } else { 1 };
            if row.len() + width > cols {
                if row.len() < cols {
                    row.push(Cell { text: String::new(), role: CellRole::SpacerHead });
                }
                row.resize(cols, Cell::default());
                rows.push(RowCells { cells: std::mem::take(&mut row), wraps: true });
            }
            if width == 2 {
                row.push(Cell { text: grapheme.to_owned(), role: CellRole::Wide });
                row.push(Cell { text: String::new(), role: CellRole::SpacerTail });
            } else {
                row.push(Cell { text: grapheme.to_owned(), role: CellRole::Narrow });
            }
        }
        row.resize(cols, Cell::default());
        rows.push(RowCells { cells: row, wraps: false });
    }
    rows
}

/// A case from arbitrary bytes (the fuzz targets' input): every byte string is a valid case.
pub fn case_from_bytes(data: &[u8]) -> FindCase {
    let mut bytes = data.iter().copied();
    let mut next = move || bytes.next();
    let flags = next().unwrap_or(0);
    let options = FindOptions {
        case_sensitive: flags & 1 != 0,
        whole_word: flags & 2 != 0,
        // Regex mode is not a fast path; a little of it checks the switch between them.
        regex: flags & 0b1100 == 0b1100,
    };
    let cols = 2 + usize::from(next().unwrap_or(0) % 14);
    let query_len = usize::from(next().unwrap_or(0) % 6);
    let mut query = String::new();
    for _ in 0..query_len {
        let pick = usize::from(next().unwrap_or(0));
        query.push_str(ALPHABET.get(pick % ALPHABET.len()).copied().unwrap_or("a"));
    }
    let paging = next().unwrap_or(0);
    let row_budget = [1, 2, 3, 5, 8, u64::MAX][usize::from(paging % 6)];
    let max_matches = [1, 2, 4, usize::MAX][usize::from((paging >> 3) % 4)];
    let chunk = [1, 2, 3, 7, 64][usize::from((paging >> 5) % 5)];
    let evict = usize::from(next().unwrap_or(0) % 4);
    let mut lines: Vec<Vec<&str>> = vec![Vec::new()];
    for byte in std::iter::from_fn(next) {
        if byte >= 0xF0 {
            lines.push(Vec::new());
        } else if let Some(line) = lines.last_mut() {
            line.push(ALPHABET.get(usize::from(byte) % ALPHABET.len()).copied().unwrap_or("a"));
        }
    }
    let text_lines = lines.iter().map(|line| line.concat()).collect();
    FindCase {
        query,
        options,
        rows: layout(&lines, cols),
        lines: text_lines,
        row_budget,
        max_matches,
        chunk,
        evict,
    }
}

/// Why a fast result differs from the reference: what was compared and both values.
fn same<T: PartialEq + std::fmt::Debug>(
    got: T,
    want: T,
    what: impl FnOnce() -> String,
) -> Result<(), String> {
    if got == want {
        Ok(())
    } else {
        Err(format!("{} differs:\nfast      {got:?}\nreference {want:?}", what()))
    }
}

/// The differential property: the fast find and the reference agree on every compiled query,
/// every match range, every page of a paged scan (with an eviction on the first read) and every
/// plain-line match. `Err` names the first difference and the case.
pub fn check_case(case: &FindCase) -> Result<(), String> {
    let fast = Matcher::new(&case.query, case.options);
    let slow = ReferenceMatcher::new(&case.query, case.options);
    let (fast, slow) = match (fast, slow) {
        (Ok(Some(fast)), Ok(Some(slow))) => (fast, slow),
        (Ok(None), Ok(None)) => return Ok(()),
        (Err(a), Err(b)) => return same(a, b, || format!("compile error for {case:?}")),
        (fast, slow) => {
            return Err(format!(
                "compile differs: fast {:?} reference {:?} for {case:?}",
                fast.map(|m| m.is_some()),
                slow.map(|m| m.is_some())
            ));
        }
    };
    for line in &case.lines {
        let got: Vec<_> = fast.ranges(line).collect();
        let want: Vec<_> = slow.ranges(line).collect();
        same(got, want, || format!("ranges of {line:?} for {case:?}"))?;
    }
    for max in [0, 1, 3, usize::MAX] {
        same(
            find_in_lines(&fast, &case.lines, max),
            find_in_lines_reference(&slow, &case.lines, max),
            || format!("find_in_lines max {max} for {case:?}"),
        )?;
    }
    // Page through the whole screen as a find bar does, the fast and the reference side by side.
    let rows = &case.rows;
    let mut before = Some(rows.len() as u64);
    let (mut fast_evicted, mut slow_evicted) = (false, false);
    let mut pages = 0;
    while let Some(at) = before {
        let got = scan_page(
            &fast,
            at,
            case.row_budget,
            case.max_matches,
            case.chunk,
            fetcher(rows, case.evict, &mut fast_evicted),
        );
        let want = scan_page_reference(
            &slow,
            at,
            case.row_budget,
            case.max_matches,
            case.chunk,
            fetcher(rows, case.evict, &mut slow_evicted),
        );
        before = got.next_before;
        same(got, want, || format!("page from {at} for {case:?}"))?;
        pages += 1;
        if pages > rows.len() + 1 {
            return Err(format!("paging did not end for {case:?}"));
        }
    }
    Ok(())
}

/// `rows` a read at a time; the first read that has more than `evict` rows loses its oldest
/// `evict` (the terminal evicted them under the find).
fn fetcher<'a>(
    rows: &'a [RowCells],
    evict: usize,
    evicted: &'a mut bool,
) -> impl FnMut(u64, u64) -> Vec<RowCells> + 'a {
    move |start, end| {
        let (start, end) = (start as usize, end as usize);
        let mut out = rows.get(start..end).unwrap_or_default().to_vec();
        if !*evicted && evict > 0 && evict < out.len() {
            *evicted = true;
            out.drain(..evict);
        }
        out
    }
}

/// [`check_case`] over a case built from arbitrary bytes: the fuzz targets' property.
pub fn check_bytes(data: &[u8]) -> Result<(), String> {
    check_case(&case_from_bytes(data))
}
