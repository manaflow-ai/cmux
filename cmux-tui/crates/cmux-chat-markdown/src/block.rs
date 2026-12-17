//! Blocks: lines, containers (quotes, lists) and leaves (code, headings, rules, tables,
//! paragraphs with leading link reference definitions).

use std::borrow::Cow;

use crate::chars::{
    self, at, collect, contains_grapheme, graphemes, is_space_or_newline, trim_spaces,
};
use crate::inline_fast::closing_ticks_tracked;
use crate::{Align, Block, Item, Kind, LinkPolicy, List, Refs, Table, Text, inline, style};

/// Containers nested deeper than this stay literal paragraphs.
const MAX_DEPTH: usize = 32;

/// A source line as Unicode scalars, with column arithmetic (tabs stop every 4 columns).
#[derive(Clone, Debug, Default)]
pub(crate) struct Line {
    s: Vec<char>,
}

/// Lines split at LF, CRLF and CR. A final newline does not add an empty line.
///
/// Each line's scalars are allocated once at their final size: a line's byte length bounds its
/// scalar count, so `Vec::with_capacity` replaces the 4, 8, 16, ... regrowth a line pushed into
/// an empty `Vec` paid (about five reallocations and copies for an 80-column line).
pub(crate) fn split_lines(text: &str) -> Vec<Line> {
    let lf = text.bytes().filter(|&b| b == b'\n').count();
    let mut out = Vec::with_capacity(lf.saturating_add(1));
    let mut rest = text;
    while let Some((line, tail)) = next_line(rest) {
        out.push(line_of(line));
        rest = tail;
    }
    out
}

/// A borrowed line and the remaining text, using the parser's line endings.
fn next_line(text: &str) -> Option<(&str, &str)> {
    if text.is_empty() {
        return None;
    }
    let Some(pos) = text.bytes().position(|b| b == b'\n' || b == b'\r') else {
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

/// Skip complete source lines without allocating their Unicode scalars.
pub(crate) fn line_suffix(mut text: &str, from: usize) -> &str {
    for _ in 0..from {
        let Some((_, rest)) = next_line(text) else {
            return "";
        };
        text = rest;
    }
    text
}

fn line_of(s: &str) -> Line {
    let mut v = Vec::with_capacity(s.len());
    v.extend(s.chars());
    Line { s: v }
}

impl Line {
    fn new(s: Vec<char>) -> Self {
        Line { s }
    }

    fn is_blank(&self) -> bool {
        self.s.iter().all(|&c| c == ' ' || c == '\t')
    }

    /// Columns of leading whitespace.
    fn indent(&self) -> usize {
        let mut col = 0usize;
        for &c in &self.s {
            match c {
                ' ' => col = col.saturating_add(1),
                '\t' => col = col.saturating_add(tab_width(col)),
                _ => break,
            }
        }
        col
    }

    /// The line with `cols` columns of leading whitespace removed (a partly used tab leaves
    /// spaces). Removes at most the leading whitespace.
    fn drop_offset(&self, cols: usize) -> (usize, usize) {
        let mut col = 0usize;
        let mut i = 0usize;
        while col < cols {
            match at(&self.s, i) {
                Some(' ') => {
                    col = col.saturating_add(1);
                    i = i.saturating_add(1);
                }
                Some('\t') => {
                    let w = tab_width(col);
                    if col.saturating_add(w) > cols {
                        let rest = col.saturating_add(w).saturating_sub(cols);
                        return (i.saturating_add(1), rest);
                    }
                    col = col.saturating_add(w);
                    i = i.saturating_add(1);
                }
                _ => break,
            }
        }
        (i, 0)
    }

    fn slice_dropping(&self, cols: usize) -> Cow<'_, [char]> {
        if cols == 0 {
            return Cow::Borrowed(&self.s);
        }
        let (i, pad) = self.drop_offset(cols);
        if pad == 0 {
            Cow::Borrowed(self.tail(i))
        } else {
            let tail = self.tail(i);
            let mut s = Vec::with_capacity(pad.saturating_add(tail.len()));
            s.resize(pad, ' ');
            s.extend_from_slice(tail);
            Cow::Owned(s)
        }
    }

    fn push_dropping(&self, cols: usize, out: &mut String) {
        let (i, pad) = if cols == 0 { (0, 0) } else { self.drop_offset(cols) };
        for _ in 0..pad {
            out.push(' ');
        }
        out.extend(self.tail(i).iter());
    }

    fn dropping(&self, cols: usize) -> Line {
        Line::new(self.slice_dropping(cols).into_owned())
    }

    fn tail(&self, from: usize) -> &[char] {
        self.s.get(from..).unwrap_or_default()
    }

    fn trimmed_leading(&self) -> Line {
        let i = self.s.iter().take_while(|&&c| c == ' ' || c == '\t').count();
        Line::new(self.tail(i).to_vec())
    }
}

/// Columns from `col` to the next tab stop (every 4 columns).
fn tab_width(col: usize) -> usize {
    4usize.saturating_sub(col.checked_rem(4).unwrap_or(0))
}

struct Ctx<'a> {
    known: Option<&'a Refs>,
    policy: &'a dyn LinkPolicy,
}

impl Ctx<'_> {
    fn inline(&self, s: &str, breaks: bool) -> Text {
        inline::parse(s, breaks, self.known, self.policy)
    }

    fn inline_owned(&self, s: String, breaks: bool) -> Text {
        inline::parse_owned(s, breaks, self.known, self.policy)
    }
}

/// Parse lines of one container into blocks.
pub(crate) fn parse(
    lines: &[Line],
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
    fn add(&mut self, kind: Kind, from: usize, to: usize) {
        let blank_before = self.blank && !self.blocks.is_empty();
        let lines = if self.top_level { (from, to) } else { (0, 0) };
        self.blocks.push(Block { kind, rich: true, blank_before, lines });
        self.blank = false;
    }
}

fn parse_in(
    cx: &Ctx<'_>,
    lines: &[Line],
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
            while let Some(l) = lines.get(i).filter(|l| l.is_blank() || l.indent() >= 4) {
                let _ = l;
                i = i.saturating_add(1);
            }
            while i > start && lines.get(i.saturating_sub(1)).is_some_and(Line::is_blank) {
                i = i.saturating_sub(1);
            }
            let mut text = String::new();
            for (idx, l) in lines.get(start..i).unwrap_or_default().iter().enumerate() {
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
        let t = line.slice_dropping(ind);
        // Fenced code.
        if let Some(f) = fence(&t) {
            let mut code = String::new();
            let mut first_line = true;
            let mut closed = false;
            i = i.saturating_add(1);
            while let Some(l) = lines.get(i) {
                let li = l.indent();
                if li < 4
                    && let Some(c) = fence(&l.slice_dropping(li))
                    && c.ch == f.ch
                    && c.count >= f.count
                    && c.info.is_empty()
                {
                    closed = true;
                    i = i.saturating_add(1);
                    break;
                }
                if !first_line {
                    code.push('\n');
                }
                first_line = false;
                l.push_dropping(ind, &mut code);
                i = i.saturating_add(1);
            }
            let lang = first_word(&f.info);
            out.add(Kind::Code { lang, text: code, fenced: true, closed }, start, i);
            continue;
        }
        if let Some((level, text)) = atx_heading(&t) {
            i = i.saturating_add(1);
            out.add(Kind::Heading(level, cx.inline_owned(text, true)), start, i);
            continue;
        }
        if is_rule(&t) {
            i = i.saturating_add(1);
            out.add(Kind::Rule, start, i);
            continue;
        }
        if nest && t.first() == Some(&'>') {
            let mut inner: Vec<Line> = Vec::new();
            let mut last_paragraph = false;
            while let Some(l) = lines.get(i) {
                let li = l.indent();
                let d = l.slice_dropping(li);
                if li < 4 && d.first() == Some(&'>') {
                    let after_gt = d.get(1..).unwrap_or_default();
                    let q = match after_gt.first() {
                        Some(&' ') => Line::new(after_gt.get(1..).unwrap_or_default().to_vec()),
                        Some(&'\t') => Line::new(after_gt.to_vec()).dropping(1),
                        _ => Line::new(after_gt.to_vec()),
                    };
                    // Through nested quote markers: lazy lines continue the deepest paragraph.
                    let prefix = q.s.iter().take_while(|&&c| matches!(c, ' ' | '\t' | '>')).count();
                    let deep = q.tail(prefix);
                    last_paragraph = !deep.iter().all(|&c| c == ' ' || c == '\t')
                        && !starts_block(deep)
                        && q.indent() < 4;
                    inner.push(q);
                    i = i.saturating_add(1);
                } else if last_paragraph && !l.is_blank() && !starts_block(&d) {
                    inner.push(l.clone()); // lazy continuation
                    i = i.saturating_add(1);
                } else {
                    break;
                }
            }
            let blocks = parse_in(cx, &inner, refs, false, next_depth);
            out.add(Kind::Quote(blocks), start, i);
            continue;
        }
        if nest && let Some(m) = list_marker(&t, false) {
            let blank_before_list = out.blank;
            let mut blank_after = false;
            let mut items: Vec<Item> = Vec::new();
            let mut loose = false;
            let mut start_number = m.number;
            let (ordered, delim) = (m.ordered, m.delim);
            while let Some(l) = lines.get(i) {
                let li = l.indent();
                if li >= 4 {
                    break;
                }
                let Some(mk) = list_marker(&l.slice_dropping(li), false) else { break };
                if mk.ordered != ordered || mk.delim != delim {
                    break;
                }
                if items.is_empty() {
                    start_number = mk.number;
                }
                let content_indent = li.saturating_add(mk.width);
                let first_blank = mk.first.is_blank();
                let mut body: Vec<Line> = vec![mk.first];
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
                        last_paragraph = !starts_block(&d.slice_dropping(di)) || di >= 4;
                        body.push(d);
                        i = i.saturating_add(1);
                        continue;
                    }
                    let d2 = l2.slice_dropping(l2.indent());
                    // A list marker below the content column is the next item (or a new list),
                    // never lazy text.
                    if list_marker(&d2, false).is_some() {
                        break;
                    }
                    if !saw_blank && last_paragraph && !starts_block(&d2) {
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
                items.push(Item { marker: mk.marker, task, blocks });
                if trailing > 0 {
                    // A blank line then another item of this list: loose.
                    let next_item = lines.get(i).is_some_and(|next| {
                        let ni = next.indent();
                        ni < 4
                            && list_marker(&next.slice_dropping(ni), false)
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
        // a table header).
        let mut joined = String::with_capacity(t.len());
        joined.extend(t.iter());
        let mut last_para = (i, ind);
        i = i.saturating_add(1);
        let mut setext = 0u8;
        let mut table_at: Option<(usize, Vec<String>, Vec<Align>)> = None;
        while let Some(l) = lines.get(i) {
            if l.is_blank() {
                break;
            }
            let li = l.indent();
            let d = l.slice_dropping(li);
            if li < 4
                && let Some(level) = setext_level(&d)
            {
                setext = level;
                i = i.saturating_add(1);
                break;
            }
            if li < 4 && starts_block(&d) {
                break;
            }
            if let Some((header, aligns)) = table_head(lines, i) {
                table_at = Some((i, header, aligns));
                break;
            }
            joined.push('\n');
            joined.extend(d.iter());
            last_para = (i, li);
            i = i.saturating_add(1);
        }
        // Leading link reference definitions.
        let text = definitions(joined, refs);
        if setext > 0 {
            if !text.is_empty() {
                out.add(Kind::Heading(setext, cx.inline(&text, true)), start, i);
            } else {
                let mut last = String::new();
                if let Some(l) = lines.get(last_para.0) {
                    l.push_dropping(last_para.1, &mut last);
                }
                out.add(Kind::Paragraph(cx.inline(&last, true)), start, i);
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

struct Fence {
    ch: char,
    count: usize,
    info: String,
}

fn fence(t: &[char]) -> Option<Fence> {
    let &c = t.first().filter(|&&c| c == '`' || c == '~')?;
    let n = t.iter().take_while(|&&x| x == c).count();
    if n < 3 {
        return None;
    }
    let raw_info = collect(t.get(n..).unwrap_or_default());
    let info = trim_spaces(&raw_info).to_owned();
    if c == '`' && contains_grapheme(&info, "`") {
        return None;
    }
    Some(Fence { ch: c, count: n, info })
}

/// `info.split(separator: " ").first`: the first run of characters other than " ".
fn first_word(info: &str) -> String {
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

fn atx_heading(t: &[char]) -> Option<(u8, String)> {
    if t.first() != Some(&'#') {
        return None;
    }
    let n = t.iter().take_while(|&&c| c == '#').count();
    if !(1..=6).contains(&n) {
        return None;
    }
    if !matches!(at(t, n), None | Some(' ' | '\t')) {
        return None;
    }
    let raw_body = collect(t.get(n..).unwrap_or_default());
    let body = trim_spaces(&raw_body).to_owned();
    // Closing sequence: spaces then #s at the end (the regex `#+$`, whose `$` also matches
    // before a final line terminator).
    if let Some(cut) = closing_hashes(&body) {
        let before = body.get(..cut).unwrap_or_default();
        let last = graphemes(before).last().copied();
        if before.is_empty() || last == Some(" ") || last == Some("\t") {
            return Some((u8::try_from(n).unwrap_or(1), trim_spaces(before).to_owned()));
        }
    }
    Some((u8::try_from(n).unwrap_or(1), body))
}

/// The byte offset where `#+$` matches in `s`, if it does.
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

fn is_rule(t: &[char]) -> bool {
    let Some(&c) = t.first().filter(|&&c| c == '-' || c == '*' || c == '_') else { return false };
    let mut n = 0usize;
    for &x in t {
        if x == c {
            n = n.saturating_add(1);
        } else if x != ' ' && x != '\t' {
            return false;
        }
    }
    n >= 3
}

fn setext_level(t: &[char]) -> Option<u8> {
    let &c = t.first().filter(|&&c| c == '=' || c == '-')?;
    let mut rest = t.iter().skip_while(|&&x| x == c);
    if rest.all(|&x| x == ' ' || x == '\t') { Some(if c == '=' { 1 } else { 2 }) } else { None }
}

struct Marker {
    ordered: bool,
    delim: char,
    number: i64,
    marker: String,
    width: usize,
    first: Line,
}

/// A list item marker at the start of `t` (indentation removed).
fn list_marker(t: &[char], interrupts_paragraph: bool) -> Option<Marker> {
    let &c = t.first()?;
    let (marker_len, ordered, number, delim) = if c == '-' || c == '+' || c == '*' {
        (1usize, false, 1i64, c)
    } else if c.is_ascii_digit() {
        let j = t.iter().take(10).take_while(|c| c.is_ascii_digit()).count();
        if j > 9 {
            return None;
        }
        let d = at(t, j).filter(|&d| d == '.' || d == ')')?;
        let mut number = 0i64;
        for &digit in t.get(..j).unwrap_or_default() {
            number = number.saturating_mul(10).saturating_add(i64::from(digit as u8 - b'0'));
        }
        (j.saturating_add(1), true, number, d)
    } else {
        return None;
    };
    let tail = t.get(marker_len..).unwrap_or_default();
    if let Some(&r) = tail.first()
        && r != ' '
        && r != '\t'
    {
        return None;
    }
    let blank = tail.iter().all(|&x| x == ' ' || x == '\t');
    if interrupts_paragraph && (blank || (ordered && number != 1)) {
        return None;
    }
    let rest = Line::new(tail.to_vec());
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
        marker: collect(t.get(..marker_len).unwrap_or_default()),
        width: marker_len.saturating_add(sp),
        first,
    })
}

/// Whether a line (indentation removed) starts a block that ends a paragraph.
fn starts_block(t: &[char]) -> bool {
    match t.first() {
        Some(&'`' | &'~') => fence(t).is_some(),
        Some(&'#') => atx_heading(t).is_some(),
        Some(&'>') => true,
        Some(&'-' | &'*') => is_rule(t) || list_marker(t, true).is_some(),
        Some(&'_') => is_rule(t),
        Some(&'+') => list_marker(t, true).is_some(),
        Some(c) if c.is_ascii_digit() => list_marker(t, true).is_some(),
        _ => false,
    }
}

fn task_prefix(p: &Text) -> Option<(bool, Text)> {
    if !p.string.starts_with('[') {
        return None;
    }
    let u: Vec<u16> = p.string.encode_utf16().collect();
    let g = |i: usize| u.get(i).copied();
    if u.len() < 3
        || g(0) != Some(91)
        || g(2) != Some(93)
        || !(u.len() == 3 || matches!(g(3), Some(32 | 9 | 10)))
    {
        return None;
    }
    let checked = match g(1) {
        Some(32) => false,
        Some(120 | 88) => true,
        _ => return None,
    };
    let cut = u.len().min(4);
    let string = String::from_utf16_lossy(u.get(cut..).unwrap_or_default());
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

// MARK: Tables

fn split_row(line: &Line) -> Vec<String> {
    let mut start = line.s.iter().take_while(|&&c| c == ' ' || c == '\t').count();
    let mut end = line.s.len();
    while end > start && matches!(line.s.get(end.saturating_sub(1)), Some(&' ' | &'\t')) {
        end = end.saturating_sub(1);
    }
    let t = line.s.get(start..end).unwrap_or_default();
    let _ = &mut start;
    let mut cells = Vec::new();
    let mut cur = String::with_capacity(t.len().min(64));
    let mut i = usize::from(t.first() == Some(&'|'));
    let mut ticks = 0usize; // open code span's backtick count
    while let Some(c) = at(t, i) {
        let next = at(t, i.saturating_add(1));
        if c == '\\' && next == Some('|') {
            cur.push('|');
            i = i.saturating_add(2);
            continue;
        }
        if c == '\\'
            && let Some(next) = next
        {
            cur.push(c);
            cur.push(next);
            i = i.saturating_add(2);
            continue;
        }
        if c == '`' {
            let n = t.get(i..).unwrap_or_default().iter().take_while(|&&x| x == '`').count();
            if ticks == 0 {
                if has_closing_ticks(t, i.saturating_add(n), n) {
                    ticks = n;
                }
            } else if n == ticks {
                ticks = 0;
            }
            cur.extend(std::iter::repeat_n('`', n));
            i = i.saturating_add(n);
            continue;
        }
        if c == '|' && ticks == 0 {
            cells.push(trim_spaces(&cur).to_owned());
            cur.clear();
            i = i.saturating_add(1);
            continue;
        }
        cur.push(c);
        i = i.saturating_add(1);
    }
    let last = trim_spaces(&cur).to_owned();
    let escaped_end = t.len() >= 2 && at(t, t.len().saturating_sub(2)) == Some('\\');
    if !last.is_empty() || t.last() != Some(&'|') || escaped_end {
        cells.push(last);
    }
    cells
}

fn has_closing_ticks(t: &[char], from: usize, count: usize) -> bool {
    closing_ticks_tracked(t, from, count).is_ok()
}

fn delimiter_row(line: &Line) -> Option<Vec<Align>> {
    let ind = line.indent();
    if ind >= 4 {
        return None;
    }
    let t = line.slice_dropping(ind);
    if !t.contains(&'-') || !t.iter().all(|&c| matches!(c, '|' | '-' | ':' | ' ' | '\t')) {
        return None;
    }
    let cells = split_row(line);
    if cells.is_empty() {
        return None;
    }
    let mut aligns = Vec::with_capacity(cells.len());
    for c in &cells {
        let s = trim_spaces(c);
        if s.is_empty() || !s.chars().all(|c| c == '-' || c == ':') || !s.contains('-') {
            return None;
        }
        let core = s.trim_matches(':');
        if core.is_empty() || !core.chars().all(|c| c == '-') {
            return None;
        }
        let (l, r) = (s.starts_with(':'), s.ends_with(':'));
        aligns.push(match (l, r) {
            (true, true) => Align::Center,
            (false, true) => Align::Right,
            (true, false) => Align::Left,
            (false, false) => Align::None,
        });
    }
    // A single column needs a pipe (else "---" is a setext underline or a rule).
    if cells.len() == 1 && !t.contains(&'|') {
        return None;
    }
    Some(aligns)
}

/// Whether a table starts at line `i`: a header row with a pipe, then a delimiter row with the
/// same cell count.
fn table_head(lines: &[Line], i: usize) -> Option<(Vec<String>, Vec<Align>)> {
    let h = lines.get(i)?;
    let below = lines.get(i.saturating_add(1))?;
    if h.indent() >= 4 || !h.s.contains(&'|') {
        return None;
    }
    let aligns = delimiter_row(below)?;
    let header = split_row(h);
    (header.len() == aligns.len()).then_some((header, aligns))
}

/// The table at line `i` (with parsed header & alignments) and the line after it.
fn table_with_head(
    cx: &Ctx<'_>,
    lines: &[Line],
    i: usize,
    header: Vec<String>,
    aligns: Vec<Align>,
) -> (Table, usize) {
    let mut rows: Vec<Vec<Text>> = Vec::new();
    let mut cols = aligns.len();
    let mut j = i.saturating_add(2);
    while let Some(l) = lines.get(j) {
        if l.is_blank() {
            break;
        }
        let li = l.indent();
        if li < 4 && starts_block(&l.slice_dropping(li)) {
            break;
        }
        let cells: Vec<Text> =
            split_row(l).into_iter().map(|c| cx.inline_owned(c, false)).collect();
        cols = cols.max(cells.len());
        rows.push(cells);
        j = j.saturating_add(1);
    }
    // Rows keep every cell: missing cells are empty, extra cells add columns (no data lost).
    let mut al = aligns;
    al.resize(cols.max(al.len()), Align::None);
    let mut head: Vec<Text> = header.into_iter().map(|c| cx.inline_owned(c, false)).collect();
    head.resize(cols.max(head.len()), Text::default());
    for r in &mut rows {
        r.resize(cols.max(r.len()), Text::default());
    }
    (Table { aligns: al, header: head, rows }, j)
}

// MARK: Link reference definitions

/// Removes leading `[label]: dest "title"` definitions from a paragraph's text.
fn definitions(text: String, refs: &mut Refs) -> String {
    if !text.starts_with('[') {
        return text;
    }
    let g = graphemes(&text);
    let is = |k: usize, s: &str| g.get(k).is_some_and(|x| *x == s);
    let find = |from: usize, pred: &dyn Fn(&str) -> bool| -> Option<usize> {
        g.get(from..)
            .unwrap_or_default()
            .iter()
            .position(|x| pred(x))
            .map(|p| p.saturating_add(from))
    };
    let join =
        |lo: usize, hi: usize| -> String { g.get(lo..hi.max(lo)).unwrap_or_default().concat() };
    let end = g.len();
    let mut r = 0usize;
    while is(r, "[") {
        let Some(close) = find(r, &|x| x == "]") else { break };
        if !is(close.saturating_add(1), ":") {
            break;
        }
        let label = join(r.saturating_add(1), close);
        if label.chars().all(is_space_or_newline)
            || g.get(r.saturating_add(1)..close).is_some_and(|l| l.contains(&"["))
        {
            break;
        }
        let mut j = close.saturating_add(2);
        while is(j, " ") || is(j, "\t") || is(j, "\n") {
            j = j.saturating_add(1);
        }
        let dest;
        if is(j, "<") {
            let Some(e) = find(j, &|x| x == ">") else { break };
            dest = join(j.saturating_add(1), e);
            j = e.saturating_add(1);
        } else {
            let e = find(j, &|x| x == " " || x == "\n" || x == "\t").unwrap_or(end);
            dest = join(j, e);
            j = e;
        }
        if dest.is_empty() {
            break;
        }
        // Optional title on the same line; then the line must end.
        let mut title = None;
        let mut k = j;
        while is(k, " ") || is(k, "\t") {
            k = k.saturating_add(1);
        }
        let q = match g.get(k) {
            Some(&"\"") => Some("\""),
            Some(&"'") => Some("'"),
            Some(&"(") => Some(")"),
            _ => None,
        };
        if let Some(q) = q
            && let Some(e) = find(k.saturating_add(1), &|x| x == q)
        {
            title = Some(join(k.saturating_add(1), e));
            k = e.saturating_add(1);
        }
        while is(k, " ") || is(k, "\t") {
            k = k.saturating_add(1);
        }
        if !(k >= end || is(k, "\n")) {
            break;
        }
        refs.insert_first(Refs::normalize(&label), (inline::unescape(&dest), title));
        r = if k >= end { end } else { k.saturating_add(1) };
    }
    join(r, end)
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
