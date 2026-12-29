//! A multi-line text editor for the composer, with the readline and emacs
//! motions people expect from opencode, Claude Code, and shells. Stores the
//! text as a Vec<char> so cursor math is by character, and renders into a
//! fixed-width box with soft wrapping and an internal scroll.

use std::collections::VecDeque;

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use unicode_width::UnicodeWidthChar;

#[derive(Debug, Clone, Default)]
pub struct Editor {
    chars: Vec<char>,
    cursor: usize,
    /// Undo stack of (chars, cursor). Bounded.
    undo: VecDeque<(Vec<char>, usize)>,
    /// Sent messages, newest last, for Up/Down recall.
    history: VecDeque<String>,
    /// Index into `history` while browsing, and the draft that was there before.
    browsing: Option<(usize, Vec<char>)>,
    /// Preferred column for vertical motion.
    sticky_col: Option<usize>,
    /// First visible wrapped row, kept so the cursor stays in view.
    pub scroll: usize,
}

fn is_word(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

#[inline]
fn char_width(c: char) -> usize {
    if (' '..='~').contains(&c) { 1 } else { c.width().unwrap_or(0) }
}

impl Editor {
    pub fn text(&self) -> String {
        self.chars.iter().collect()
    }
    /// The text as chars, to compare without building a String.
    pub fn chars(&self) -> &[char] {
        &self.chars
    }
    pub fn is_empty(&self) -> bool {
        self.chars.is_empty()
    }
    pub fn cursor(&self) -> usize {
        self.cursor
    }
    pub fn set_text(&mut self, s: &str) {
        self.snapshot();
        self.chars = s.chars().collect();
        self.cursor = self.chars.len();
        self.sticky_col = None;
    }
    pub fn clear(&mut self) {
        if !self.chars.is_empty() {
            self.snapshot();
        }
        self.chars.clear();
        self.cursor = 0;
        self.sticky_col = None;
        self.browsing = None;
        self.scroll = 0;
    }
    /// Take the text for sending; records it in history and clears.
    pub fn take(&mut self) -> String {
        let s = self.text();
        if !s.trim().is_empty() && self.history.back().map(|h| h != &s).unwrap_or(true) {
            self.history.push_back(s.clone());
            if self.history.len() > 200 {
                self.history.pop_front();
            }
        }
        self.chars.clear();
        self.cursor = 0;
        self.undo.clear();
        self.browsing = None;
        self.sticky_col = None;
        self.scroll = 0;
        s
    }

    fn snapshot(&mut self) {
        self.undo.push_back((self.chars.clone(), self.cursor));
        if self.undo.len() > 100 {
            self.undo.pop_front();
        }
    }
    pub fn undo(&mut self) {
        if let Some((c, cur)) = self.undo.pop_back() {
            self.chars = c;
            self.cursor = cur.min(self.chars.len());
        }
    }

    // ------------------------------------------------------------ edits

    pub fn insert(&mut self, c: char) {
        self.snapshot_coalesced(c == '\n' || c == ' ');
        self.chars.insert(self.cursor, c);
        self.cursor = self.cursor.saturating_add(1);
        self.sticky_col = None;
        self.browsing = None;
    }
    /// Snapshot only at word boundaries so undo removes a word, not a char.
    fn snapshot_coalesced(&mut self, boundary: bool) {
        let last_is_boundary = self
            .cursor
            .checked_sub(1)
            .is_some_and(|p| matches!(self.chars.get(p), Some(' ') | Some('\n')));
        if boundary || last_is_boundary || self.undo.is_empty() {
            self.snapshot();
        }
    }
    pub fn insert_str(&mut self, s: &str) {
        self.snapshot();
        // One tail move for a paste, rather than one per pasted character.
        let chars: Vec<char> = s.chars().collect();
        let len = chars.len();
        self.chars.splice(self.cursor..self.cursor, chars);
        self.cursor = self.cursor.saturating_add(len);
        self.sticky_col = None;
        self.browsing = None;
    }
    /// A paste: a cmux link it ends in gets a trailing space (`paste_link.rs`, cmux#49121).
    pub fn insert_paste(&mut self, s: &str) {
        let next = self.chars.get(self.cursor).copied();
        self.insert_str(&crate::paste_link::spaced(s, next));
    }
    pub fn backspace(&mut self) {
        if self.cursor > 0 {
            self.snapshot_coalesced(false);
            self.cursor = self.cursor.saturating_sub(1);
            self.chars.remove(self.cursor);
        }
        self.sticky_col = None;
    }
    pub fn delete(&mut self) {
        if self.cursor < self.chars.len() {
            self.snapshot_coalesced(false);
            self.chars.remove(self.cursor);
        }
        self.sticky_col = None;
    }
    pub fn delete_word_back(&mut self) {
        let start = self.word_start_before(self.cursor);
        if start < self.cursor {
            self.snapshot();
            self.chars.drain(start..self.cursor);
            self.cursor = start;
        }
    }
    pub fn delete_word_forward(&mut self) {
        let end = self.word_end_after(self.cursor);
        if end > self.cursor {
            self.snapshot();
            self.chars.drain(self.cursor..end);
        }
    }
    pub fn kill_to_line_end(&mut self) {
        let end = self.line_end(self.cursor);
        if end == self.cursor && end < self.chars.len() {
            // At a line end: join with the next line, like readline.
            self.snapshot();
            self.chars.remove(self.cursor);
        } else if end > self.cursor {
            self.snapshot();
            self.chars.drain(self.cursor..end);
        }
    }
    pub fn kill_to_line_start(&mut self) {
        let start = self.line_start(self.cursor);
        if start < self.cursor {
            self.snapshot();
            self.chars.drain(start..self.cursor);
            self.cursor = start;
        }
    }

    // ---------------------------------------------------------- motions

    fn line_start(&self, pos: usize) -> usize {
        let mut p = pos.min(self.chars.len());
        while let Some(prev) = p.checked_sub(1) {
            if self.chars.get(prev).is_none_or(|c| *c == '\n') {
                break;
            }
            p = prev;
        }
        p
    }
    fn line_end(&self, pos: usize) -> usize {
        let mut p = pos.min(self.chars.len());
        while self.chars.get(p).is_some_and(|c| *c != '\n') {
            p = p.saturating_add(1);
        }
        p
    }
    fn word_start_before(&self, pos: usize) -> usize {
        let mut p = pos.min(self.chars.len());
        while let Some(prev) = p.checked_sub(1) {
            if self.chars.get(prev).is_none_or(|c| is_word(*c)) {
                break;
            }
            p = prev;
        }
        while let Some(prev) = p.checked_sub(1) {
            if self.chars.get(prev).is_none_or(|c| !is_word(*c)) {
                break;
            }
            p = prev;
        }
        p
    }
    fn word_end_after(&self, pos: usize) -> usize {
        let mut p = pos.min(self.chars.len());
        while self.chars.get(p).is_some_and(|c| !is_word(*c)) {
            p = p.saturating_add(1);
        }
        while self.chars.get(p).is_some_and(|c| is_word(*c)) {
            p = p.saturating_add(1);
        }
        p
    }
    pub fn left(&mut self) {
        self.cursor = self.cursor.saturating_sub(1);
        self.sticky_col = None;
    }
    pub fn right(&mut self) {
        self.cursor = self.cursor.saturating_add(1).min(self.chars.len());
        self.sticky_col = None;
    }
    pub fn word_left(&mut self) {
        self.cursor = self.word_start_before(self.cursor);
        self.sticky_col = None;
    }
    pub fn word_right(&mut self) {
        self.cursor = self.word_end_after(self.cursor);
        self.sticky_col = None;
    }
    pub fn home(&mut self) {
        self.cursor = self.line_start(self.cursor);
        self.sticky_col = None;
    }
    pub fn end(&mut self) {
        self.cursor = self.line_end(self.cursor);
        self.sticky_col = None;
    }
    pub fn to_start(&mut self) {
        self.cursor = 0;
        self.sticky_col = None;
    }
    pub fn to_end(&mut self) {
        self.cursor = self.chars.len();
        self.sticky_col = None;
    }

    fn col(&self, pos: usize) -> usize {
        pos.saturating_sub(self.line_start(pos))
    }
    /// Up across logical lines; at the first line, recall older history.
    pub fn up(&mut self) {
        let ls = self.line_start(self.cursor);
        if ls == 0 {
            self.history_older();
            return;
        }
        let col = self.sticky_col.unwrap_or_else(|| self.col(self.cursor));
        let prev_end = ls.saturating_sub(1);
        let prev_start = self.line_start(prev_end);
        self.cursor = prev_start.saturating_add(col).min(prev_end);
        self.sticky_col = Some(col);
    }
    /// Down across logical lines; at the last line, recall newer history.
    pub fn down(&mut self) {
        let le = self.line_end(self.cursor);
        if le >= self.chars.len() {
            self.history_newer();
            return;
        }
        let col = self.sticky_col.unwrap_or_else(|| self.col(self.cursor));
        let next_start = le.saturating_add(1);
        let next_end = self.line_end(next_start);
        self.cursor = next_start.saturating_add(col).min(next_end);
        self.sticky_col = Some(col);
    }

    fn history_older(&mut self) {
        if self.history.is_empty() {
            return;
        }
        let idx = match self.browsing {
            Some((i, _)) => i.saturating_sub(1),
            None => {
                self.browsing = Some((self.history.len(), self.chars.clone()));
                self.history.len().saturating_sub(1)
            }
        };
        if let Some((i, _)) = self.browsing.as_mut() {
            *i = idx;
        }
        let Some(entry) = self.history.get(idx) else { return };
        self.chars = entry.chars().collect();
        self.cursor = self.chars.len();
    }
    fn history_newer(&mut self) {
        let Some((i, draft)) = self.browsing.clone() else { return };
        let next = i.saturating_add(1);
        if next >= self.history.len() {
            self.chars = draft;
            self.cursor = self.chars.len();
            self.browsing = None;
        } else {
            self.browsing = Some((next, draft));
            let Some(entry) = self.history.get(next) else { return };
            self.chars = entry.chars().collect();
            self.cursor = self.chars.len();
        }
    }

    /// Enter: a trailing backslash means "newline, not send", like opencode.
    pub fn enter_means_newline(&self) -> bool {
        self.cursor == self.chars.len() && self.chars.last() == Some(&'\\')
    }
    pub fn replace_trailing_backslash_with_newline(&mut self) {
        if self.chars.last() == Some(&'\\') {
            self.snapshot();
            self.chars.pop();
            self.chars.push('\n');
            self.cursor = self.chars.len();
        }
    }

    // --------------------------------------------------------- layout

    /// Wrap into rows of at most `width` cells. Returns rows as
    /// (start_char, end_char) and the (row, col) of the cursor.
    pub fn layout(&self, width: usize) -> (Vec<(usize, usize)>, (usize, usize)) {
        let width = width.max(1);
        let len = self.chars.len();
        let est = len.checked_div(width).unwrap_or(0).saturating_add(2);
        let mut rows: Vec<(usize, usize)> = Vec::with_capacity(est);
        let mut cursor_rc = (0usize, 0usize);
        let mut row_start = 0usize;
        let mut col = 0usize;
        // Fast path when every character is printable ASCII or newline (width is always 1):
        // jump straight to newlines or width chunks in O(lines) instead of per-char checks.
        if self.chars.iter().all(|&c| c == '\n' || (' '..='~').contains(&c)) {
            let mut pos = 0usize;
            while pos < len {
                let tail = self.chars.get(pos..).unwrap_or_default();
                let nl_rel = tail.iter().position(|&c| c == '\n');
                let seg_len = nl_rel.unwrap_or(tail.len());
                let seg_end = pos.saturating_add(seg_len);
                let mut cur = pos;
                while seg_end.saturating_sub(cur) > width {
                    let next = cur.saturating_add(width);
                    if self.cursor >= cur && self.cursor < next {
                        cursor_rc = (rows.len(), self.cursor.saturating_sub(cur));
                    }
                    rows.push((cur, next));
                    cur = next;
                }
                let rem = seg_end.saturating_sub(cur);
                if nl_rel.is_some() {
                    if self.cursor >= cur && self.cursor <= seg_end {
                        cursor_rc = (rows.len(), self.cursor.saturating_sub(cur));
                    }
                    rows.push((cur, seg_end));
                    pos = seg_end.saturating_add(1);
                    row_start = pos;
                    col = 0;
                } else {
                    if self.cursor >= cur && self.cursor <= seg_end {
                        cursor_rc = (rows.len(), self.cursor.saturating_sub(cur));
                    }
                    row_start = cur;
                    col = rem;
                    pos = seg_end;
                }
            }
            if self.cursor == len && row_start == len {
                cursor_rc = (rows.len(), 0);
            }
            rows.push((row_start, len));
            if col == width {
                rows.push((len, len));
                if self.cursor == len {
                    cursor_rc = (rows.len().saturating_sub(1), 0);
                }
            }
            cursor_rc.1 = cursor_rc.1.min(width.saturating_sub(1));
            return (rows, cursor_rc);
        }
        for (i, &c) in self.chars.iter().enumerate() {
            if i == self.cursor {
                cursor_rc = (rows.len(), col);
            }
            if c == '\n' {
                rows.push((row_start, i));
                row_start = i.saturating_add(1);
                col = 0;
                continue;
            }
            let w = char_width(c);
            if col.saturating_add(w) > width {
                rows.push((row_start, i));
                row_start = i;
                col = 0;
                if i == self.cursor {
                    cursor_rc = (rows.len(), 0);
                }
            }
            col = col.saturating_add(w);
        }
        if self.cursor == len {
            cursor_rc = (rows.len(), col);
        }
        rows.push((row_start, len));
        // At an exact soft-wrap boundary the insertion cursor owns the
        // first cell of the next row, never the box border / scrollbar.
        if col == width {
            rows.push((len, len));
            if self.cursor == len {
                cursor_rc = (rows.len().saturating_sub(1), 0);
            }
        }
        cursor_rc.1 = cursor_rc.1.min(width.saturating_sub(1));
        (rows, cursor_rc)
    }

    pub fn row_text(&self, row: (usize, usize)) -> String {
        self.chars.get(row.0..row.1).unwrap_or_default().iter().collect()
    }

    /// Number of wrapped rows at `width`, for sizing the composer (zero heap allocations).
    pub fn rows_at(&self, width: usize) -> usize {
        let width = width.max(1);
        if self.chars.iter().all(|&c| c == '\n' || (' '..='~').contains(&c)) {
            let mut rows = 1usize;
            let mut seg = 0usize;
            for &c in &self.chars {
                if c == '\n' {
                    rows = rows
                        .saturating_add(seg.saturating_sub(1).checked_div(width).unwrap_or(0))
                        .saturating_add(1);
                    seg = 0;
                } else {
                    seg = seg.saturating_add(1);
                }
            }
            if seg > 0 {
                rows = rows.saturating_add(seg.checked_div(width).unwrap_or(0));
            }
            return rows;
        }
        let mut rows = 1usize;
        let mut col = 0usize;
        for &c in &self.chars {
            if c == '\n' {
                rows = rows.saturating_add(1);
                col = 0;
                continue;
            }
            let w = char_width(c);
            if col.saturating_add(w) > width {
                rows = rows.saturating_add(1);
                col = 0;
            }
            col = col.saturating_add(w);
        }
        if col == width {
            rows = rows.saturating_add(1);
        }
        rows
    }

    /// Move the cursor to the character nearest a (row, col) in the layout.
    pub fn click(&mut self, width: usize, row: usize, col: usize) {
        let (rows, _) = self.layout(width);
        let Some(&(s, e)) = rows.get(row) else {
            self.cursor = self.chars.len();
            return;
        };
        let mut pos = s;
        let mut c = 0usize;
        while pos < e {
            let Some(&ch) = self.chars.get(pos) else { break };
            let w = char_width(ch);
            if c.saturating_add(w) > col {
                break;
            }
            c = c.saturating_add(w);
            pos = pos.saturating_add(1);
        }
        self.cursor = pos;
        self.sticky_col = None;
    }
}

/// The editing keys every text input shares: the composer, the command
/// line, picker filters, form fields and dialogs. Enter, Esc and Tab are
/// left to the caller. Returns true when the key was consumed.
pub fn handle_key(ed: &mut Editor, key: KeyEvent) -> bool {
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    let alt = key.modifiers.contains(KeyModifiers::ALT);
    let sup = key.modifiers.contains(KeyModifiers::SUPER);
    match key.code {
        KeyCode::Backspace if alt || sup => ed.delete_word_back(),
        KeyCode::Backspace => ed.backspace(),
        KeyCode::Delete if alt => ed.delete_word_forward(),
        KeyCode::Delete => ed.delete(),
        KeyCode::Left if alt => ed.word_left(),
        KeyCode::Right if alt => ed.word_right(),
        KeyCode::Left if sup => ed.home(),
        KeyCode::Right if sup => ed.end(),
        KeyCode::Left => ed.left(),
        KeyCode::Right => ed.right(),
        KeyCode::Up => ed.up(),
        KeyCode::Down => ed.down(),
        KeyCode::Home => ed.home(),
        KeyCode::End => ed.end(),
        KeyCode::Char('a') if ctrl => ed.home(),
        KeyCode::Char('e') if ctrl => ed.end(),
        KeyCode::Char('b') if ctrl => ed.left(),
        KeyCode::Char('f') if ctrl => ed.right(),
        KeyCode::Char('b') if alt => ed.word_left(),
        KeyCode::Char('f') if alt => ed.word_right(),
        KeyCode::Char('d') if alt => ed.delete_word_forward(),
        KeyCode::Char('d') if ctrl => ed.delete(),
        KeyCode::Char('w') if ctrl => ed.delete_word_back(),
        KeyCode::Char('k') if ctrl => ed.kill_to_line_end(),
        KeyCode::Char('u') if ctrl => ed.kill_to_line_start(),
        KeyCode::Char('h') if ctrl => ed.backspace(),
        KeyCode::Char('z') if ctrl => ed.undo(),
        KeyCode::Char(c) if !ctrl && !alt && !sup => ed.insert(c),
        _ => return false,
    }
    true
}

#[cfg(test)]
mod perf_tests {
    use super::*;

    #[test]
    fn rows_at_matches_layout_len_across_ascii_boundaries_and_utf8() {
        for text in [
            "",
            "abc",
            "abcdefgh",
            "abcdefgh\n",
            "abcdefgh\nijklmnop",
            "hello world\nsecond line with more words to wrap",
            "wide 日本語 characters wrap cleanly",
        ] {
            let mut ed = Editor::default();
            ed.insert_str(text);
            for w in [1, 4, 8, 12, 40] {
                assert_eq!(
                    ed.rows_at(w),
                    ed.layout(w).0.len(),
                    "mismatch for text={text:?} width={w}"
                );
            }
        }
    }

    #[test]
    fn layout_rows_stay_cursor_independent_across_exact_width_newline() {
        let mut ed = Editor::default();
        ed.set_text("abcd\nx");
        let (base_rows, _) = ed.layout(4);
        assert_eq!(base_rows, vec![(0, 4), (5, 6)]);
        assert_eq!(ed.rows_at(4), 2);
        // Move cursor left through every position including col 4 (right before '\n').
        for expected_cursor in (0..=ed.chars().len()).rev() {
            ed.cursor = expected_cursor;
            let (rows, rc) = ed.layout(4);
            assert_eq!(rows, base_rows, "cursor={expected_cursor}");
            assert_eq!(ed.rows_at(4), rows.len(), "cursor={expected_cursor}");
            assert!(rc.0 < rows.len() && rc.1 < 4, "cursor={expected_cursor} rc={rc:?}");
        }
        // Explicitly move Left from 'x' across '\n' to pos 4.
        ed.cursor = 5;
        ed.left();
        assert_eq!(ed.cursor, 4);
        let (rows, rc) = ed.layout(4);
        assert_eq!(rows, vec![(0, 4), (5, 6)]);
        assert_eq!(rc, (0, 3));
    }
}
