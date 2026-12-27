//! Blocks: lines, containers (quotes, lists) and leaves (code, headings, rules, tables,
//! paragraphs with leading link reference definitions).
//!
//! Lines borrow directly from the source `&str` (`Line<'a>`) with a virtual `pad` count for
//! split tab stops, eliminating per-line `Vec<char>` allocations and UTF-8/UTF-32 roundtrips.

use std::borrow::Cow;

use crate::block_table::{definitions, table_head, table_with_head};
use crate::chars::{self, contains_grapheme, graphemes, trim_spaces};
use crate::inline_fast::{find_lf_or_cr, run_bytes};
use crate::{Align, Block, Item, Kind, LinkPolicy, List, Refs, Text, inline, style};

/// Containers nested deeper than this stay literal paragraphs.
const MAX_DEPTH: usize = 32;

/// A borrowed source line with virtual leading spaces (`pad`) for partly consumed tabs.
/// Zero heap allocations and `Copy`.
#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct Line<'a> {
    pub(crate) pad: usize,
    pub(crate) s: &'a str,
}

/// Lines split at LF, CRLF and CR. A final newline does not add an empty line.
pub(crate) fn split_lines(text: &str) -> Vec<Line<'_>> {
    let mut out = Vec::with_capacity((text.len() / 40).max(8));
    let mut rest = text;
    while let Some((line, tail)) = next_line(rest) {
        out.push(Line { pad: 0, s: line });
        rest = tail;
    }
    out
}

/// A borrowed line and the remaining text, using the parser's line endings.
#[inline]
fn next_line(text: &str) -> Option<(&str, &str)> {
    if text.is_empty() {
        return None;
    }
    let Some(pos) = find_lf_or_cr(text.as_bytes()) else {
        return Some((text, ""));
    };
    let (line, tail) = text.split_at_checked(pos)?;
    let rest = tail
        .strip_prefix("\r\n")
        .or_else(|| tail.strip_prefix('\n'))
        .or_else(|| tail.strip_prefix('\r'))
        .unwrap_or_default();
    Some((line, rest))
}

/// Skip complete source lines without allocating.
pub(crate) fn line_suffix(mut text: &str, from: usize) -> &str {
    for _ in 0..from {
        let Some((_, rest)) = next_line(text) else {
            return "";
        };
        text = rest;
    }
    text
}

impl<'a> Line<'a> {
    #[inline]
    fn from_str(s: &'a str) -> Self {
        Line { pad: 0, s }
    }

    #[inline]
    pub(crate) fn is_blank(&self) -> bool {
        self.s.as_bytes().iter().all(|&b| b == b' ' || b == b'\t')
    }

    /// Columns of leading whitespace (tabs stop every 4 columns).
    #[inline]
    pub(crate) fn indent(&self) -> usize {
        let mut col = self.pad;
        for &b in self.s.as_bytes() {
            match b {
                b' ' => col = col.saturating_add(1),
                b'\t' => col = col.saturating_add(tab_width(col)),
                _ => break,
            }
        }
        col
    }

    /// Leading whitespace removed, as a borrowed `&str` (equivalent to `slice_dropping(indent)`).
    #[inline]
    pub(crate) fn trimmed_leading_str(&self) -> &'a str {
        let bytes = self.s.as_bytes();
        let mut i = 0usize;
        while let Some(&b) = bytes.get(i) {
            if b == b' ' || b == b'\t' {
                i = i.saturating_add(1);
            } else {
                break;
            }
        }
        self.s.get(i..).unwrap_or_default()
    }

    #[inline]
    fn trimmed_leading(&self) -> Line<'a> {
        Line { pad: 0, s: self.trimmed_leading_str() }
    }

    /// The line with `cols` columns of leading whitespace removed (a partly used tab leaves
    /// virtual leading spaces in `pad`). Removes at most the leading whitespace.
    #[inline]
    fn dropping(&self, cols: usize) -> Line<'a> {
        if cols <= self.pad {
            return Line { pad: self.pad.saturating_sub(cols), s: self.s };
        }
        let mut col = self.pad;
        let bytes = self.s.as_bytes();
        let mut i = 0usize;
        while col < cols {
            match bytes.get(i) {
                Some(&b' ') => {
                    col = col.saturating_add(1);
                    i = i.saturating_add(1);
                }
                Some(&b'\t') => {
                    let w = tab_width(col);
                    if col.saturating_add(w) > cols {
                        let rest = col.saturating_add(w).saturating_sub(cols);
                        return Line {
                            pad: rest,
                            s: self.s.get(i.saturating_add(1)..).unwrap_or_default(),
                        };
                    }
                    col = col.saturating_add(w);
                    i = i.saturating_add(1);
                }
                _ => break,
            }
        }
        Line { pad: 0, s: self.s.get(i..).unwrap_or_default() }
    }

    #[inline]
    fn push_dropping(&self, cols: usize, out: &mut String) {
        let d = if cols == 0 { *self } else { self.dropping(cols) };
        if d.pad > 0 {
            out.extend(std::iter::repeat_n(' ', d.pad));
        }
        out.push_str(d.s);
    }

    #[inline]
    fn byte_len_hint(&self) -> usize {
        self.pad.saturating_add(self.s.len())
    }
}

/// Columns from `col` to the next tab stop (every 4 columns).
#[inline]
fn tab_width(col: usize) -> usize {
    4usize.saturating_sub(col & 3)
}

pub(crate) struct Ctx<'a> {
    known: Option<&'a Refs>,
    policy: &'a dyn LinkPolicy,
}

impl Ctx<'_> {
    #[inline]
    fn inline(&self, s: &str, breaks: bool) -> Text {
        inline::parse(s, breaks, self.known, self.policy)
    }

    #[inline]
    pub(crate) fn inline_cow(&self, s: Cow<'_, str>, breaks: bool) -> Text {
        match s {
            Cow::Borrowed(b) => inline::parse(b, breaks, self.known, self.policy),
            Cow::Owned(o) => inline::parse_owned(o, breaks, self.known, self.policy),
        }
    }
}

/// Parse lines of one container into blocks.
pub(crate) fn parse(
    lines: &[Line<'_>],
    refs: &mut Refs,
    known: Option<&Refs>,
    top_level: bool,
    depth: usize,
    policy: &dyn LinkPolicy,
) -> Vec<Block> {
    let cx = Ctx { known, policy };
    parse_in(&cx, lines, refs, top_level, depth)
}

struct Out {
    blocks: Vec<Block>,
    blank: bool,
    top_level: bool,
}

impl Out {
    #[inline]
    fn add(&mut self, kind: Kind, from: usize, to: usize) {
        let blank_before = self.blank && !self.blocks.is_empty();
        let lines = if self.top_level { (from, to) } else { (0, 0) };
        self.blocks.push(Block { kind, rich: true, blank_before, lines });
        self.blank = false;
    }
}

fn parse_in(
    cx: &Ctx<'_>,
    lines: &[Line<'_>],
    refs: &mut Refs,
    top_level: bool,
    depth: usize,
) -> Vec<Block> {
    let mut out = Out { blocks: Vec::new(), blank: false, top_level };
    let mut i = 0usize;
    // Pathological nesting: past MAX_DEPTH, containers stay literal paragraphs.
    let nest = depth < MAX_DEPTH;
    let next_depth = depth.saturating_add(1);
    while let Some(line) = lines.get(i) {
        if line.is_blank() {
            out.blank = true;
            i = i.saturating_add(1);
            continue;
        }
        let start = i;
        let ind = line.indent();
        // Indented code.
        if ind >= 4 {
            while lines.get(i).is_some_and(|l| l.is_blank() || l.indent() >= 4) {
                i = i.saturating_add(1);
            }
            while i > start && lines.get(i.saturating_sub(1)).is_some_and(Line::is_blank) {
                i = i.saturating_sub(1);
            }
            let slice = lines.get(start..i).unwrap_or_default();
            let cap: usize = slice.iter().map(|l| l.byte_len_hint().saturating_add(1)).sum();
            let mut text = String::with_capacity(cap);
            for (idx, l) in slice.iter().enumerate() {
                if idx > 0 {
                    text.push('\n');
                }
                l.push_dropping(4, &mut text);
            }
            out.add(
                Kind::Code { lang: String::new(), text, fenced: false, closed: true },
                start,
                i,
            );
            continue;
        }
        let t = line.trimmed_leading_str();
        // Fenced code.
        if let Some(f) = fence(t) {
            let body_start = i.saturating_add(1);
            let mut closed = false;
            i = body_start;
            let mut cap = 0usize;
            while let Some(l) = lines.get(i) {
                let maybe_close = l.pad > 0
                    || matches!(l.s.as_bytes().first(), Some(&b) if b == f.ch || b == b' ' || b == b'\t');
                if maybe_close {
                    let li = l.indent();
                    if li < 4
                        && let Some(c) = fence(l.trimmed_leading_str())
                        && c.ch == f.ch
                        && c.count >= f.count
                        && c.info.is_empty()
                    {
                        closed = true;
                        break;
                    }
                }
                cap = cap.saturating_add(l.byte_len_hint().saturating_add(1));
                i = i.saturating_add(1);
            }
            let body_end = i;
            if closed {
                i = i.saturating_add(1);
            }
            let mut code = String::with_capacity(cap);
            for (idx, l) in lines.get(body_start..body_end).unwrap_or_default().iter().enumerate() {
                if idx > 0 {
                    code.push('\n');
                }
                l.push_dropping(ind, &mut code);
            }
            let lang = first_word(f.info);
            out.add(Kind::Code { lang, text: code, fenced: true, closed }, start, i);
            continue;
        }
        if let Some((level, text)) = atx_heading(t) {
            i = i.saturating_add(1);
            out.add(Kind::Heading(level, cx.inline(text, true)), start, i);
            continue;
        }
        if is_rule(t) {
            i = i.saturating_add(1);
            out.add(Kind::Rule, start, i);
            continue;
        }
        if nest && t.as_bytes().first() == Some(&b'>') {
            let mut inner: Vec<Line<'_>> = Vec::new();
            let mut last_paragraph = false;
            while let Some(l) = lines.get(i) {
                let li = l.indent();
                let d = l.trimmed_leading_str();
                if li < 4 && d.as_bytes().first() == Some(&b'>') {
                    let after_gt = d.get(1..).unwrap_or_default();
                    let q = match after_gt.as_bytes().first() {
                        Some(&b' ') => Line::from_str(after_gt.get(1..).unwrap_or_default()),
                        Some(&b'\t') => Line::from_str(after_gt).dropping(1),
                        _ => Line::from_str(after_gt),
                    };
                    // Through nested quote markers: lazy lines continue the deepest paragraph.
                    let deep = q.s.trim_start_matches([' ', '\t', '>']);
                    last_paragraph = !deep.is_empty() && !starts_block(deep) && q.indent() < 4;
                    inner.push(q);
                    i = i.saturating_add(1);
                } else if last_paragraph && !l.is_blank() && !starts_block(d) {
                    inner.push(*l); // lazy continuation
                    i = i.saturating_add(1);
                } else {
                    break;
                }
            }
            let blocks = parse_in(cx, &inner, refs, false, next_depth);
            out.add(Kind::Quote(blocks), start, i);
            continue;
        }
        if nest && let Some(m) = list_marker(t, false) {
            let blank_before_list = out.blank;
            let mut blank_after = false;
            let mut items: Vec<Item> = Vec::new();
            let mut loose = false;
            let mut start_number = m.number;
            let (ordered, delim) = (m.ordered, m.delim);
            let mut body: Vec<Line<'_>> = Vec::new();
            while let Some(l) = lines.get(i) {
                let li = l.indent();
                if li >= 4 {
                    break;
                }
                let Some(mk) = list_marker(l.trimmed_leading_str(), false) else { break };
                if mk.ordered != ordered || mk.delim != delim {
                    break;
                }
                if items.is_empty() {
                    start_number = mk.number;
                }
                let content_indent = li.saturating_add(mk.width);
                let first_blank = mk.first.is_blank();
                body.clear();
                body.push(mk.first);
                i = i.saturating_add(1);
                let mut last_paragraph = !first_blank;
                let mut saw_blank = first_blank;
                let mut inner_blank = false;
                while let Some(l2) = lines.get(i) {
                    if l2.is_blank() {
                        // An item may start with at most one blank line.
                        if body.len() == 1 && body.first().is_some_and(Line::is_blank) {
                            break;
                        }
                        body.push(Line::default());
                        i = i.saturating_add(1);
                        saw_blank = true;
                        last_paragraph = false;
                        continue;
                    }
                    if l2.indent() >= content_indent {
                        if saw_blank && body.iter().any(|b| !b.is_blank()) {
                            inner_blank = true;
                        }
                        saw_blank = false;
                        let d = l2.dropping(content_indent);
                        let di = d.indent();
                        last_paragraph = !starts_block(d.trimmed_leading_str()) || di >= 4;
                        body.push(d);
                        i = i.saturating_add(1);
                        continue;
                    }
                    let d2 = l2.trimmed_leading_str();
                    // A list marker below the content column is the next item (or a new list),
                    // never lazy text.
                    if list_marker(d2, false).is_some() {
                        break;
                    }
                    if !saw_blank && last_paragraph && !starts_block(d2) {
                        body.push(l2.trimmed_leading()); // lazy continuation
                        i = i.saturating_add(1);
                        continue;
                    }
                    break;
                }
                // Trailing blank lines belong between items, not to this item.
                let mut trailing = 0usize;
                while body.len() > 1 && body.last().is_some_and(Line::is_blank) {
                    body.pop();
                    trailing = trailing.saturating_add(1);
                }
                if inner_blank {
                    loose = true;
                }
                let mut blocks = parse_in(cx, &body, refs, false, next_depth);
                let mut task = None;
                if let Some(first) = blocks.first_mut()
                    && let Kind::Paragraph(p) = &first.kind
                    && let Some((checked, rest)) = task_prefix(p)
                {
                    task = Some(checked);
                    first.kind = Kind::Paragraph(rest);
                }
                items.push(Item { marker: mk.marker.to_owned(), task, blocks });
                if trailing > 0 {
                    // A blank line then another item of this list: loose.
                    let next_item = lines.get(i).is_some_and(|next| {
                        let ni = next.indent();
                        ni < 4
                            && list_marker(next.trimmed_leading_str(), false)
                                .is_some_and(|n| n.ordered == ordered && n.delim == delim)
                    });
                    if next_item {
                        loose = true;
                    } else {
                        blank_after = true;
                        break;
                    }
                }
            }
            out.blank = blank_before_list;
            out.add(Kind::List(List { ordered, start: start_number, loose, items }), start, i);
            out.blank = blank_after;
            continue;
        }
        // Table: a header row, then a delimiter row with the same cell count.
        if let Some((header, aligns)) = table_head(lines, i) {
            let (table, end) = table_with_head(cx, lines, i, header, aligns);
            i = end;
            out.add(Kind::Table(table), start, i);
            continue;
        }
        // Paragraph (maybe link reference definitions, maybe a setext heading, maybe ending in
        // a table header). Keep single-line paragraphs zero-copy via `Cow::Borrowed`.
        let first_t = t;
        let mut joined: Option<String> = None;
        let mut last_para = (i, ind);
        i = i.saturating_add(1);
        let mut setext = 0u8;
        let mut table_at: Option<(usize, Vec<Cow<'_, str>>, Vec<Align>)> = None;
        while let Some(l) = lines.get(i) {
            if l.is_blank() {
                break;
            }
            let li = l.indent();
            let d = l.trimmed_leading_str();
            if li < 4
                && let Some(level) = setext_level(d)
            {
                setext = level;
                i = i.saturating_add(1);
                break;
            }
            if li < 4 && starts_block(d) {
                break;
            }
            if let Some((header, aligns)) = table_head(lines, i) {
                table_at = Some((i, header, aligns));
                break;
            }
            let buf = joined.get_or_insert_with(|| {
                let mut s =
                    String::with_capacity(first_t.len().saturating_add(d.len()).saturating_add(1));
                s.push_str(first_t);
                s
            });
            buf.push('\n');
            buf.push_str(d);
            last_para = (i, li);
            i = i.saturating_add(1);
        }
        // Leading link reference definitions.
        let raw_para = match joined {
            Some(s) => Cow::Owned(s),
            None => Cow::Borrowed(first_t),
        };
        let text = definitions(raw_para, refs);
        if setext > 0 {
            if !text.is_empty() {
                out.add(Kind::Heading(setext, cx.inline_cow(text, true)), start, i);
            } else {
                let last =
                    lines.get(last_para.0).map(Line::trimmed_leading_str).unwrap_or_default();
                out.add(Kind::Paragraph(cx.inline(last, true)), start, i);
            }
        } else if !text.is_empty() {
            let p = cx.inline(&text, true);
            let rich = paragraph_is_rich(&p, &text);
            out.add(Kind::Paragraph(p), start, i);
            if let Some(last) = out.blocks.last_mut() {
                last.rich = rich;
            }
        }
        if let Some((at_line, header, aligns)) = table_at {
            let s2 = i;
            let (table, end) = table_with_head(cx, lines, at_line, header, aligns);
            i = end;
            out.add(Kind::Table(table), s2, i);
        }
    }
    out.blocks
}

/// A paragraph is plain when its only runs are bare links (the plain path detects those too)
/// and its display text equals its source apart from whitespace.
pub(crate) fn paragraph_is_rich(t: &Text, source: &str) -> bool {
    if t.spans.iter().any(|s| s.style != style::LINK) {
        return true;
    }
    // Most paragraphs retain their exact text. Avoid building two squeezed strings.
    if t.string == source {
        return false;
    }
    // Removing ASCII whitespace from UTF-8 bytes preserves scalar boundaries.
    let keep = |b: &u8| !matches!(*b, b' ' | b'\t' | b'\n');
    if t.string.bytes().filter(keep).eq(source.bytes().filter(keep)) {
        return false;
    }
    if t.string.is_ascii() && source.is_ascii() {
        return true;
    }
    // Keep canonical equivalence for the remaining Unicode comparisons.
    let squeeze =
        |s: &str| s.chars().filter(|&c| c != ' ' && c != '\t' && c != '\n').collect::<String>();
    !chars::canon_eq(&squeeze(&t.string), &squeeze(source))
}

// MARK: Leaf recognizers

struct Fence<'a> {
    ch: u8,
    count: usize,
    info: &'a str,
}

#[inline]
fn fence(t: &str) -> Option<Fence<'_>> {
    let bytes = t.as_bytes();
    let &c = bytes.first().filter(|&&b| b == b'`' || b == b'~')?;
    let n = run_bytes(bytes, 0, c);
    if n < 3 {
        return None;
    }
    let info = trim_spaces(t.get(n..).unwrap_or_default());
    if c == b'`' && contains_grapheme(info, "`") {
        return None;
    }
    Some(Fence { ch: c, count: n, info })
}

/// `info.split(separator: " ").first`: the first run of characters other than " ".
fn first_word(info: &str) -> String {
    if info.is_empty() {
        return String::new();
    }
    if info.is_ascii() {
        return info.split(' ').find(|w| !w.is_empty()).unwrap_or_default().to_owned();
    }
    let mut out = String::new();
    for g in graphemes(info) {
        if g == " " {
            if out.is_empty() {
                continue;
            }
            break;
        }
        out.push_str(g);
    }
    out
}

#[inline]
fn atx_heading(t: &str) -> Option<(u8, &str)> {
    let bytes = t.as_bytes();
    if bytes.first() != Some(&b'#') {
        return None;
    }
    let n = run_bytes(bytes, 0, b'#');
    if !(1..=6).contains(&n) {
        return None;
    }
    if !matches!(bytes.get(n), None | Some(&b' ' | &b'\t')) {
        return None;
    }
    let body = trim_spaces(t.get(n..).unwrap_or_default());
    // Closing sequence: spaces then #s at the end (the regex `#+$`, whose `$` also matches
    // before a final line terminator).
    if let Some(cut) = closing_hashes(body) {
        let before = body.get(..cut).unwrap_or_default();
        let preceded_by_ws = if before.is_empty() {
            true
        } else if before.is_ascii() {
            matches!(before.as_bytes().last(), Some(&b' ' | &b'\t'))
        } else {
            matches!(graphemes(before).last().copied(), Some(" " | "\t"))
        };
        if preceded_by_ws {
            return Some((u8::try_from(n).unwrap_or(1), trim_spaces(before)));
        }
    }
    Some((u8::try_from(n).unwrap_or(1), body))
}

/// The byte offset where `#+$` matches in `s`, if it does.
#[inline]
fn closing_hashes(s: &str) -> Option<usize> {
    let mut end = s.len();
    if let Some(c) = s.chars().next_back()
        && chars::is_line_terminator(c)
    {
        end = end.saturating_sub(c.len_utf8());
    }
    let core = s.get(..end)?;
    let run = core.len().saturating_sub(core.trim_end_matches('#').len());
    if run > 0 { Some(end.saturating_sub(run)) } else { None }
}

#[inline]
fn is_rule(t: &str) -> bool {
    let bytes = t.as_bytes();
    let Some(&c) = bytes.first().filter(|&&b| matches!(b, b'-' | b'*' | b'_')) else {
        return false;
    };
    let mut n = 0usize;
    for &x in bytes {
        if x == c {
            n = n.saturating_add(1);
        } else if x != b' ' && x != b'\t' {
            return false;
        }
    }
    n >= 3
}

#[inline]
fn setext_level(t: &str) -> Option<u8> {
    let bytes = t.as_bytes();
    let &c = bytes.first().filter(|&&b| b == b'=' || b == b'-')?;
    let run = run_bytes(bytes, 0, c);
    if bytes.get(run..).unwrap_or_default().iter().all(|&x| x == b' ' || x == b'\t') {
        Some(if c == b'=' { 1 } else { 2 })
    } else {
        None
    }
}

struct Marker<'a> {
    ordered: bool,
    delim: u8,
    number: i64,
    marker: &'a str,
    width: usize,
    first: Line<'a>,
}

/// A list item marker at the start of `t` (indentation removed).
#[inline]
fn list_marker<'a>(t: &'a str, interrupts_paragraph: bool) -> Option<Marker<'a>> {
    let bytes = t.as_bytes();
    let &c = bytes.first()?;
    let (marker_len, ordered, number, delim) = if matches!(c, b'-' | b'+' | b'*') {
        (1usize, false, 1i64, c)
    } else if c.is_ascii_digit() {
        let j = bytes.iter().take(10).take_while(|b| b.is_ascii_digit()).count();
        if j > 9 {
            return None;
        }
        let &d = bytes.get(j).filter(|&&d| d == b'.' || d == b')')?;
        let mut number = 0i64;
        for &digit in bytes.get(..j).unwrap_or_default() {
            number =
                number.saturating_mul(10).saturating_add(i64::from(digit.saturating_sub(b'0')));
        }
        (j.saturating_add(1), true, number, d)
    } else {
        return None;
    };
    let tail = t.get(marker_len..).unwrap_or_default();
    if let Some(&r) = tail.as_bytes().first()
        && r != b' '
        && r != b'\t'
    {
        return None;
    }
    let rest = Line::from_str(tail);
    let blank = rest.is_blank();
    if interrupts_paragraph && (blank || (ordered && number != 1)) {
        return None;
    }
    // Content indent: marker + 1..4 spaces; 5 or more means 1 (the rest is indented code).
    let mut sp = if blank { 1 } else { rest.indent() };
    if !(1..=4).contains(&sp) {
        sp = 1;
    }
    let first = if blank { Line::default() } else { rest.dropping(sp) };
    Some(Marker {
        ordered,
        delim,
        number,
        marker: t.get(..marker_len).unwrap_or_default(),
        width: marker_len.saturating_add(sp),
        first,
    })
}

/// Whether a line (indentation removed) starts a block that ends a paragraph.
#[inline]
pub(crate) fn starts_block(t: &str) -> bool {
    match t.as_bytes().first() {
        Some(&b'`' | &b'~') => fence(t).is_some(),
        Some(&b'#') => atx_heading(t).is_some(),
        Some(&b'>') => true,
        Some(&b'-' | &b'*') => is_rule(t) || list_marker(t, true).is_some(),
        Some(&b'_') => is_rule(t),
        Some(&b'+' | b'0'..=b'9') => list_marker(t, true).is_some(),
        _ => false,
    }
}

fn task_prefix(p: &Text) -> Option<(bool, Text)> {
    let bytes = p.string.as_bytes();
    if bytes.len() < 3 || bytes.first() != Some(&b'[') || bytes.get(2) != Some(&b']') {
        return None;
    }
    if !(bytes.len() == 3 || matches!(bytes.get(3), Some(&b' ' | &b'\t' | &b'\n'))) {
        return None;
    }
    let checked = match bytes.get(1) {
        Some(&b' ') => false,
        Some(&b'x' | &b'X') => true,
        _ => return None,
    };
    // The 3 or 4 prefix bytes are all ASCII, so byte offset == UTF-16 code-unit offset.
    let cut = bytes.len().min(4);
    let string = p.string.get(cut..).unwrap_or_default().to_owned();
    let spans = p
        .spans
        .iter()
        .filter_map(|s| {
            let lo = s.location.max(cut);
            let hi = s.location.saturating_add(s.length);
            (hi > lo).then(|| crate::Span {
                location: lo.saturating_sub(cut),
                length: hi.saturating_sub(lo),
                style: s.style,
                link: s.link.clone(),
                image: s.image.clone(),
            })
        })
        .collect();
    Some((checked, Text { string, spans }))
}

#[cfg(test)]
mod plain_paragraph_tests {
    use super::*;

    #[test]
    fn whitespace_and_canonical_equivalence_keep_paragraphs_plain() {
        for (display, source, rich) in [
            ("hello world", "hello world", false),
            ("a b", "a\t\nb", false),
            ("é", "e\u{301}", false),
            ("e\u{301}", "é", false),
            ("K", "\u{212a}", false),
            ("a\u{a0}b", "a b", true),
            ("😀", "😀\t", false),
            ("abc", "abd", true),
            ("a\rb", "ab", true),
            ("", " \t\n", false),
        ] {
            let text = Text { string: display.to_owned(), spans: Vec::new() };
            assert_eq!(paragraph_is_rich(&text, source), rich, "{display:?} / {source:?}");
        }
    }
}
