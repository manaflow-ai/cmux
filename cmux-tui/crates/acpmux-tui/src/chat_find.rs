//! Find in a terminal chat, as GUI chats find (webviews' `conversation/chatFind.ts`,
//! `ChatFindBar.tsx`). Leo, 2026-11-24: "in terminals and guis alike perhaps terminal simply
//! needs to also have the fixes and enhancements".
//!
//! The GUI searches prompts, replies and tool rows, shows "N of M", steps with Enter and
//! Shift-Enter (Cmd-G, Shift-Cmd-G), closes with Escape, and folds case the same way
//! (`foldFind`: U+0130 to "i", then lowercase). Here the same runs over the rows the transcript
//! draws, so a match is always a place on screen: the current one scrolls into view and is drawn
//! stronger than the rest.

use unicode_width::UnicodeWidthChar;

/// One match: the drawn row and its display columns `[start, end)`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Match {
    pub row: usize,
    pub start: usize,
    pub end: usize,
}

/// The open find bar of one session's transcript.
#[derive(Debug, Default, Clone)]
pub struct Find {
    pub session: String,
    pub query: String,
    pub matches: Vec<Match>,
    /// Index into `matches`.
    pub current: usize,
    /// Matches need a new search: the query or the drawn rows changed.
    pub stale: bool,
    /// The current match must be scrolled into view at the next draw.
    pub reveal: bool,
}

impl Find {
    pub fn open(session: String) -> Self {
        Self { session, stale: true, ..Self::default() }
    }

    pub fn type_char(&mut self, c: char) {
        self.query.push(c);
        self.stale = true;
        self.reveal = true;
    }

    pub fn backspace(&mut self) {
        if self.query.pop().is_some() {
            self.stale = true;
            self.reveal = true;
        }
    }

    pub fn clear(&mut self) {
        if !self.query.is_empty() {
            self.query.clear();
            self.stale = true;
        }
    }

    /// Step to the next (`1`) or previous (`-1`) match, wrapping as the GUI does.
    pub fn step(&mut self, by: isize) {
        let n = self.matches.len();
        if n == 0 {
            return;
        }
        let cur = isize::try_from(self.current).unwrap_or(0);
        let n_i = isize::try_from(n).unwrap_or(1).max(1);
        self.current = usize::try_from(cur.saturating_add(by).rem_euclid(n_i)).unwrap_or(0);
        self.reveal = true;
    }

    pub fn current_match(&self) -> Option<Match> {
        self.matches.get(self.current).copied()
    }

    /// Search `rows` again. The current match becomes the first at or below `from_row` (the top
    /// of the viewport, so the reader's place holds), else the last one.
    pub fn refresh(&mut self, rows: &[String], from_row: usize) {
        let before = self.current_match();
        self.matches = search(rows, &self.query);
        self.stale = false;
        let keep = before.and_then(|b| {
            let idx = self.matches.partition_point(|m| m.row < b.row);
            self.matches
                .get(idx..)
                .into_iter()
                .flatten()
                .take_while(|m| m.row == b.row)
                .position(|m| *m == b)
                .map(|off| idx.saturating_add(off))
        });
        self.current = keep
            .or_else(|| {
                let idx = self.matches.partition_point(|m| m.row < from_row);
                (idx < self.matches.len()).then_some(idx)
            })
            .unwrap_or(self.matches.len().saturating_sub(1));
    }

    /// "3 of 12", "No results", or nothing before a query.
    pub fn count_label(&self) -> String {
        if self.query.is_empty() {
            String::new()
        } else if self.matches.is_empty() {
            "No results".into()
        } else {
            format!("{} of {}", self.current.saturating_add(1), self.matches.len())
        }
    }

    /// The viewport offset that shows the current match, or None when it already shows.
    pub fn reveal_offset(&self, offset: usize, visible: usize, total: usize) -> Option<usize> {
        let row = self.current_match()?.row;
        if visible == 0 || (row >= offset && row < offset.saturating_add(visible)) {
            return None;
        }
        let max = total.saturating_sub(visible);
        Some(row.saturating_sub(visible / 3).min(max))
    }
}

/// The GUI's `foldFind`, one char at a time so folded bytes map back to the char they came from.
fn fold_char(c: char, out: &mut String) {
    if c == '\u{130}' {
        out.push('i');
    } else {
        out.extend(c.to_lowercase());
    }
}

fn fold(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    s.chars().for_each(|c| fold_char(c, &mut out));
    out
}

/// Finds the next ASCII case-insensitive match of lowercased `needle` in `haystack` starting at
/// `from`. Both slices are ASCII and `needle` is non-empty and already lowercased.
fn find_ascii_ci(haystack: &[u8], needle: &[u8], from: usize) -> Option<usize> {
    const LO: u64 = 0x0101_0101_0101_0101;
    const HI: u64 = 0x8080_8080_8080_8080;
    const CASE_BIT: u64 = 0x2020_2020_2020_2020;

    let nlen = needle.len();
    let last_start = haystack.len().checked_sub(nlen)?;
    if from > last_start {
        return None;
    }
    let first = *needle.first()?;
    let first_is_alpha = first.is_ascii_lowercase();
    let tail = needle.get(1..).unwrap_or_default();
    let splat = u64::from_ne_bytes([first; 8]);
    let mask = if first_is_alpha { CASE_BIT } else { 0 };
    let search_end = last_start.saturating_add(1);
    let search = haystack.get(from..search_end).unwrap_or_default();
    let mut base = from;
    let mut chunks = search.chunks_exact(8);
    for chunk in &mut chunks {
        let Ok(arr) = <[u8; 8]>::try_from(chunk) else {
            break;
        };
        let word = u64::from_le_bytes(arr) | mask;
        let x = word ^ splat;
        let mut hits = x.wrapping_sub(LO) & !x & HI;
        while hits != 0 {
            let off = usize::try_from(hits.trailing_zeros() >> 3).unwrap_or(0);
            let pos = base.saturating_add(off);
            if haystack
                .get(pos.saturating_add(1)..pos.saturating_add(nlen))
                .is_some_and(|slice| slice.eq_ignore_ascii_case(tail))
            {
                return Some(pos);
            }
            hits &= hits.wrapping_sub(1);
        }
        base = base.saturating_add(8);
    }
    for (off, &b) in chunks.remainder().iter().enumerate() {
        let head_matches = if first_is_alpha { (b | 0x20) == first } else { b == first };
        if head_matches {
            let pos = base.saturating_add(off);
            if haystack
                .get(pos.saturating_add(1)..pos.saturating_add(nlen))
                .is_some_and(|slice| slice.eq_ignore_ascii_case(tail))
            {
                return Some(pos);
            }
        }
    }
    None
}

fn search_unicode_row(
    row: usize,
    text: &str,
    needle: &str,
    folded: &mut String,
    col_at: &mut Vec<usize>,
    end_col: &mut Vec<usize>,
    out: &mut Vec<Match>,
) {
    folded.clear();
    for c in text.chars() {
        fold_char(c, folded);
    }
    if !folded.contains(needle) {
        return;
    }
    // Only build column maps on rows that actually matched.
    folded.clear();
    col_at.clear();
    end_col.clear();
    let mut col = 0;
    for c in text.chars() {
        let w = c.width().unwrap_or(0);
        let at = folded.len();
        fold_char(c, folded);
        for _ in at..folded.len() {
            col_at.push(col);
            end_col.push(col.saturating_add(w));
        }
        col = col.saturating_add(w);
    }
    for (start, _) in folded.match_indices(needle) {
        let last = start.saturating_add(needle.len()).saturating_sub(1);
        let (Some(&s), Some(&e)) = (col_at.get(start), end_col.get(last)) else {
            continue;
        };
        out.push(Match { row, start: s, end: e.max(s.saturating_add(1)) });
    }
}

/// Every match of `query` in `rows`, in reading order, as display columns.
pub fn search(rows: &[String], query: &str) -> Vec<Match> {
    let needle = fold(query);
    if needle.trim().is_empty() {
        return Vec::new();
    }
    let needle_ascii = needle.is_ascii();
    let needle_bytes = needle.as_bytes();
    let mut out = Vec::new();
    let mut folded = String::new();
    // Per folded byte: the display column its char starts at; one extra entry for the end.
    let mut col_at: Vec<usize> = Vec::new();
    let mut end_col: Vec<usize> = Vec::new();
    for (row, text) in rows.iter().enumerate() {
        if needle_ascii && text.is_ascii() {
            let hay = text.as_bytes();
            let Some(first_hit) = find_ascii_ci(hay, needle_bytes, 0) else {
                continue;
            };
            if hay.iter().all(|&b| (0x20..=0x7E).contains(&b)) {
                let mut pos = first_hit;
                loop {
                    let end = pos.saturating_add(needle_bytes.len());
                    out.push(Match { row, start: pos, end: end.max(pos.saturating_add(1)) });
                    match find_ascii_ci(hay, needle_bytes, end) {
                        Some(next) => pos = next,
                        None => break,
                    }
                }
                continue;
            }
        }
        search_unicode_row(
            row,
            text,
            needle.as_str(),
            &mut folded,
            &mut col_at,
            &mut end_col,
            &mut out,
        );
    }
    out
}

#[cfg(test)]
#[path = "chat_find_tests.rs"]
mod tests;
