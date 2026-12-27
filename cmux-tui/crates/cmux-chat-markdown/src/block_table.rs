//! GFM pipe table parsing and leading link reference definitions for `block.rs`.

use std::borrow::Cow;

use crate::block::{Ctx, Line, starts_block};
use crate::chars::{graphemes, is_space_or_newline, trim_spaces};
use crate::inline_fast::{closing_ticks_tracked_bytes, find_byte, run_bytes};
use crate::inline_pieces::unescape;
use crate::{Align, Refs, Table, Text};

// MARK: Tables

fn split_row<'a>(line: Line<'a>) -> Vec<Cow<'a, str>> {
    let mut cells = Vec::new();
    split_row_into(line, &mut cells);
    cells
}

fn split_row_into<'a>(line: Line<'a>, cells: &mut Vec<Cow<'a, str>>) {
    cells.clear();
    let bytes = line.s.as_bytes();
    let mut start = 0usize;
    while matches!(bytes.get(start), Some(&b' ' | &b'\t')) {
        start = start.saturating_add(1);
    }
    let mut end = bytes.len();
    while end > start && matches!(bytes.get(end.saturating_sub(1)), Some(&b' ' | &b'\t')) {
        end = end.saturating_sub(1);
    }
    let t = line.s.get(start..end).unwrap_or_default();
    let tb = t.as_bytes();
    // Fast path: no escapes and no backticks -> borrow every cell slice with zero allocation.
    if find_byte(tb, b'\\').is_none() && find_byte(tb, b'`').is_none() {
        if t == "|" {
            return;
        }
        let mut inner = t.strip_prefix('|').unwrap_or(t);
        if let Some(stripped) = inner.strip_suffix('|') {
            inner = stripped;
        }
        for part in inner.split('|') {
            cells.push(Cow::Borrowed(trim_spaces(part)));
        }
        return;
    }
    let mut cur: Option<String> = None;
    let mut i = usize::from(tb.first() == Some(&b'|'));
    let mut cell_start = i;
    let mut ticks = 0usize; // open code span's backtick count
    while let Some(&b) = tb.get(i) {
        if b == b'\\' {
            if tb.get(i.saturating_add(1)) == Some(&b'|') {
                let buf = cur.get_or_insert_with(|| {
                    let prefix = t.get(cell_start..i).unwrap_or_default();
                    let mut s = String::with_capacity(prefix.len().saturating_add(16));
                    s.push_str(prefix);
                    s
                });
                buf.push('|');
                i = i.saturating_add(2);
                continue;
            }
            if let Some(next_ch) = t.get(i.saturating_add(1)..).and_then(|r| r.chars().next()) {
                let step = 1usize.saturating_add(next_ch.len_utf8());
                if let Some(buf) = cur.as_mut() {
                    buf.push_str(t.get(i..i.saturating_add(step)).unwrap_or_default());
                }
                i = i.saturating_add(step);
                continue;
            }
        }
        if b == b'`' {
            let n = run_bytes(tb, i, b'`');
            if ticks == 0 {
                if closing_ticks_tracked_bytes(tb, i.saturating_add(n), n).is_ok() {
                    ticks = n;
                }
            } else if n == ticks {
                ticks = 0;
            }
            if let Some(buf) = cur.as_mut() {
                buf.push_str(t.get(i..i.saturating_add(n)).unwrap_or_default());
            }
            i = i.saturating_add(n);
            continue;
        }
        if b == b'|' && ticks == 0 {
            let cell = match cur.take() {
                Some(buf) => Cow::Owned(trim_spaces(&buf).to_owned()),
                None => Cow::Borrowed(trim_spaces(t.get(cell_start..i).unwrap_or_default())),
            };
            cells.push(cell);
            i = i.saturating_add(1);
            cell_start = i;
            continue;
        }
        if let Some(buf) = cur.as_mut() {
            if b < 0x80 {
                buf.push(char::from(b));
                i = i.saturating_add(1);
            } else if let Some(ch) = t.get(i..).and_then(|r| r.chars().next()) {
                buf.push(ch);
                i = i.saturating_add(ch.len_utf8());
            } else {
                break;
            }
        } else {
            i = i.saturating_add(1);
        }
    }
    let last_cow = match cur {
        Some(buf) => Cow::Owned(trim_spaces(&buf).to_owned()),
        None => Cow::Borrowed(trim_spaces(t.get(cell_start..).unwrap_or_default())),
    };
    let escaped_end = t.ends_with("\\|");
    if !last_cow.is_empty() || tb.last() != Some(&b'|') || escaped_end {
        cells.push(last_cow);
    }
}

/// Zero-allocation delimiter row parser (avoids `split_row` heap allocations).
fn delimiter_row(line: Line<'_>) -> Option<Vec<Align>> {
    if line.indent() >= 4 {
        return None;
    }
    let t = line.trimmed_leading_str();
    let tb = t.as_bytes();
    let mut has_dash = false;
    let mut has_pipe = false;
    for &b in tb {
        match b {
            b'-' => has_dash = true,
            b'|' => has_pipe = true,
            b':' | b' ' | b'\t' => {}
            _ => return None,
        }
    }
    if !has_dash {
        return None;
    }
    let trimmed = t.trim_end_matches([' ', '\t']);
    let mut inner = trimmed.strip_prefix('|').unwrap_or(trimmed);
    if let Some(stripped) = inner.strip_suffix('|') {
        inner = stripped;
        if inner.is_empty() && trimmed == "|" {
            return None;
        }
    }
    let mut aligns = Vec::new();
    for part in inner.split('|') {
        let s = part.trim_matches([' ', '\t']);
        let sb = s.as_bytes();
        if sb.is_empty() {
            return None;
        }
        let l = sb.first() == Some(&b':');
        let r = sb.last() == Some(&b':');
        let core = s.trim_matches(':');
        if core.is_empty() || !core.as_bytes().iter().all(|&b| b == b'-') {
            return None;
        }
        aligns.push(match (l, r) {
            (true, true) => Align::Center,
            (false, true) => Align::Right,
            (true, false) => Align::Left,
            (false, false) => Align::None,
        });
    }
    if aligns.is_empty() || (aligns.len() == 1 && !has_pipe) {
        return None;
    }
    Some(aligns)
}

/// Whether a table starts at line `i`: a header row with a pipe, then a delimiter row with the
/// same cell count.
pub(crate) fn table_head<'a>(
    lines: &[Line<'a>],
    i: usize,
) -> Option<(Vec<Cow<'a, str>>, Vec<Align>)> {
    let h = lines.get(i)?;
    let below = lines.get(i.saturating_add(1))?;
    if h.indent() >= 4 || find_byte(h.s.as_bytes(), b'|').is_none() {
        return None;
    }
    let aligns = delimiter_row(*below)?;
    let header = split_row(*h);
    (header.len() == aligns.len()).then_some((header, aligns))
}

/// The table at line `i` (with parsed header & alignments) and the line after it.
pub(crate) fn table_with_head(
    cx: &Ctx<'_>,
    lines: &[Line<'_>],
    i: usize,
    header: Vec<Cow<'_, str>>,
    aligns: Vec<Align>,
) -> (Table, usize) {
    let mut rows: Vec<Vec<Text>> = Vec::new();
    let mut row_buf: Vec<Cow<'_, str>> = Vec::with_capacity(aligns.len());
    let mut cols = aligns.len();
    let mut j = i.saturating_add(2);
    while let Some(l) = lines.get(j) {
        if l.is_blank() {
            break;
        }
        let li = l.indent();
        if li < 4 && starts_block(l.trimmed_leading_str()) {
            break;
        }
        split_row_into(*l, &mut row_buf);
        let cells: Vec<Text> = row_buf.drain(..).map(|c| cx.inline_cow(c, false)).collect();
        cols = cols.max(cells.len());
        rows.push(cells);
        j = j.saturating_add(1);
    }
    // Rows keep every cell: missing cells are empty, extra cells add columns (no data lost).
    let mut al = aligns;
    al.resize(cols.max(al.len()), Align::None);
    let mut head: Vec<Text> = header.into_iter().map(|c| cx.inline_cow(c, false)).collect();
    head.resize(cols.max(head.len()), Text::default());
    for r in &mut rows {
        r.resize(cols.max(r.len()), Text::default());
    }
    (Table { aligns: al, header: head, rows }, j)
}

// MARK: Link reference definitions

/// Removes leading `[label]: dest "title"` definitions from a paragraph's text.
pub(crate) fn definitions<'a>(text: Cow<'a, str>, refs: &mut Refs) -> Cow<'a, str> {
    if !text.starts_with('[') {
        return text;
    }
    if text.is_ascii() && find_byte(text.as_bytes(), b'\r').is_none() {
        let cut = definitions_ascii(&text, refs);
        if cut == 0 {
            return text;
        }
        return match text {
            Cow::Borrowed(s) => Cow::Borrowed(s.get(cut..).unwrap_or_default()),
            Cow::Owned(s) => Cow::Owned(s.get(cut..).unwrap_or_default().to_owned()),
        };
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
        refs.insert_first(Refs::normalize(&label), (unescape(&dest), title));
        r = if k >= end { end } else { k.saturating_add(1) };
    }
    Cow::Owned(join(r, end))
}

/// ASCII fast path for `definitions`: returns the byte offset after all consumed definitions.
fn definitions_ascii(text: &str, refs: &mut Refs) -> usize {
    let bytes = text.as_bytes();
    let end = bytes.len();
    let mut r = 0usize;
    while bytes.get(r) == Some(&b'[') {
        let Some(close_rel) = bytes.get(r..).and_then(|t| t.iter().position(|&b| b == b']')) else {
            break;
        };
        let close = r.saturating_add(close_rel);
        if bytes.get(close.saturating_add(1)) != Some(&b':') {
            break;
        }
        let label = text.get(r.saturating_add(1)..close).unwrap_or_default();
        let lb = label.as_bytes();
        if lb.iter().all(|&b| matches!(b, b'\t'..=b'\r' | b' ')) || lb.contains(&b'[') {
            break;
        }
        let mut j = close.saturating_add(2);
        while matches!(bytes.get(j), Some(&b' ' | &b'\t' | &b'\n')) {
            j = j.saturating_add(1);
        }
        let dest;
        if bytes.get(j) == Some(&b'<') {
            let Some(e_rel) = bytes.get(j..).and_then(|t| t.iter().position(|&b| b == b'>')) else {
                break;
            };
            let e = j.saturating_add(e_rel);
            dest = text.get(j.saturating_add(1)..e).unwrap_or_default();
            j = e.saturating_add(1);
        } else {
            let e = bytes
                .get(j..)
                .and_then(|t| t.iter().position(|&b| matches!(b, b' ' | b'\n' | b'\t')))
                .map_or(end, |p| j.saturating_add(p));
            dest = text.get(j..e).unwrap_or_default();
            j = e;
        }
        if dest.is_empty() {
            break;
        }
        let mut title = None;
        let mut k = j;
        while matches!(bytes.get(k), Some(&b' ' | &b'\t')) {
            k = k.saturating_add(1);
        }
        let q = match bytes.get(k) {
            Some(&b'"') => Some(b'"'),
            Some(&b'\'') => Some(b'\''),
            Some(&b'(') => Some(b')'),
            _ => None,
        };
        if let Some(q) = q
            && let Some(e_rel) =
                bytes.get(k.saturating_add(1)..).and_then(|t| t.iter().position(|&b| b == q))
        {
            let e = k.saturating_add(1).saturating_add(e_rel);
            title = Some(text.get(k.saturating_add(1)..e).unwrap_or_default().to_owned());
            k = e.saturating_add(1);
        }
        while matches!(bytes.get(k), Some(&b' ' | &b'\t')) {
            k = k.saturating_add(1);
        }
        if !(k >= end || bytes.get(k) == Some(&b'\n')) {
            break;
        }
        refs.insert_first(Refs::normalize(label), (unescape(dest), title));
        r = if k >= end { end } else { k.saturating_add(1) };
    }
    r
}
