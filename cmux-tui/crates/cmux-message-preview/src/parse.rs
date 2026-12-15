//! One pass over a message's lines: blocks (fences, tables, quotes, headings,
//! list items, rules) by line, then each line's inline Markdown. The same steps
//! as CmuxHomeCore's `PreviewParser` (Swift), read for read; only checked reads
//! (`get`), so no input can panic it.

use std::borrow::Cow;
use std::collections::HashMap;
use std::ops::Range;

use crate::{Image, Piece, Table, append_folded_into, folded};

/// Lookup table for bytes that may start Markdown syntax (`*_`#>[]!|<\~-+=`).
const IS_MARKER: [bool; 256] = {
    let mut t = [false; 256];
    let bytes = b"*_`#>[]!|<\\~-+=";
    let mut i = 0;
    while i < bytes.len() {
        t[bytes[i] as usize] = true;
        i += 1;
    }
    t
};

/// Lookup table for bytes that trigger inline Markdown processing (`\`![<*_~`).
const IS_INLINE_MARKER: [bool; 256] = {
    let mut t = [false; 256];
    let bytes = b"\\`![<*_~";
    let mut i = 0;
    while i < bytes.len() {
        t[bytes[i] as usize] = true;
        i += 1;
    }
    t
};

const NO_MATCH: u32 = u32::MAX;
const CACHE_SCAN_LIMIT: usize = 64;

pub(crate) fn parse(markdown: &str) -> (Vec<Piece>, Vec<Image>) {
    if !markdown.bytes().any(|b| IS_MARKER[usize::from(b)]) {
        let text = folded(markdown);
        let pieces = if text.is_empty() { Vec::new() } else { vec![Piece::Words(text)] };
        return (pieces, Vec::new());
    }
    let mut p = Parser::default();
    let normalized = if markdown.contains('\r') {
        Cow::Owned(markdown.replace("\r\n", "\n").replace('\r', "\n"))
    } else {
        Cow::Borrowed(markdown)
    };
    let mut lines = normalized.split('\n').peekable();
    let mut fence: Option<&str> = None;
    let mut scratch = String::new();
    if !markdown.contains('|') {
        p.words.reserve(markdown.len());
    }
    while let Some(line) = lines.next() {
        let trimmed = line.trim_start_matches([' ', '\t']);
        if let Some(open) = fence {
            if trimmed.starts_with(open) {
                fence = None;
            } else {
                p.append_folded(line);
            }
            continue;
        }
        if trimmed.starts_with("```") {
            fence = Some("```");
            continue;
        }
        if trimmed.starts_with("~~~") {
            fence = Some("~~~");
            continue;
        }
        if line.contains('|')
            && let Some(&next) = lines.peek()
            && let Some(columns) = delimiter_columns(next)
        {
            let header = cells(line);
            if header.len() == columns {
                let _ = lines.next();
                let mut rows = 0usize;
                while let Some(&row) = lines.peek() {
                    if !row.contains('|') || row.bytes().all(|b| b == b' ' || b == b'\t') {
                        break;
                    }
                    // Table body cells only contribute images (`![alt](src)`).
                    if row.contains("![") {
                        for cell in cells(row) {
                            if cell.contains("![") {
                                p.inline_into(&cell, None);
                            }
                        }
                    }
                    rows = rows.saturating_add(1);
                    let _ = lines.next();
                }
                p.flush();
                let columns = header
                    .iter()
                    .filter_map(|cell| {
                        scratch.clear();
                        p.inline_into(cell, Some(&mut scratch));
                        let title = folded(&scratch);
                        (!title.is_empty()).then_some(title)
                    })
                    .collect();
                p.pieces.push(Piece::Table(Table { columns, rows }));
                continue;
            }
        }
        let body = block_body(trimmed);
        if body.is_empty() {
            continue;
        }
        if !body.bytes().any(|b| IS_INLINE_MARKER[usize::from(b)]) {
            p.append_folded(body);
        } else {
            scratch.clear();
            scratch.reserve(body.len());
            p.inline_into(body, Some(&mut scratch));
            p.append_folded(&scratch);
        }
    }
    p.flush();
    (p.pieces, p.images)
}

#[derive(Default)]
struct Parser {
    pieces: Vec<Piece>,
    images: Vec<Image>,
    words: String,
}

#[derive(Default)]
struct InlineCache {
    /// Lazily populated map of backtick run length -> highest byte index in the line.
    bt_last_pos: Option<HashMap<usize, usize>>,
    /// Cached autolink `>` scan state: `(valid_after, next_gt, last_space_before_gt, last_colon_before_gt)`.
    angle: Option<AngleCache>,
    no_rbracket: bool,
    no_rparen: bool,
    bracket_matches: Option<Vec<u32>>,
    paren_matches: Option<Vec<u32>>,
}

struct AngleCache {
    next_gt: Option<usize>,
    last_space: Option<usize>,
    last_colon: Option<usize>,
}

impl Parser {
    /// Appends `s` directly into `self.words` with runs of whitespace folded to a single space.
    #[inline]
    fn append_folded(&mut self, s: &str) {
        append_folded_into(&mut self.words, s);
    }

    fn flush(&mut self) {
        if !self.words.is_empty() {
            self.pieces.push(Piece::Words(std::mem::take(&mut self.words)));
        }
    }

    /// One line's inline Markdown as its words: links by their labels,
    /// pictures left out (and listed), code by its text, emphasis and strike
    /// markers gone, backslash escapes resolved.
    fn inline_into(&mut self, s: &str, mut out: Option<&mut String>) {
        let bytes = s.as_bytes();
        let len = bytes.len();
        if !bytes.iter().any(|&b| IS_INLINE_MARKER[usize::from(b)]) {
            if let Some(o) = out {
                o.push_str(s);
            }
            return;
        }
        let mut cache = InlineCache::default();
        let mut i = 0usize;
        let word = |c: Option<char>| c.is_some_and(char::is_alphanumeric);
        let space = |c: Option<char>| c.is_none_or(char::is_whitespace);
        while let Some(&b) = bytes.get(i) {
            if !IS_INLINE_MARKER[usize::from(b)] {
                let start = i;
                i += 1;
                while let Some(&nb) = bytes.get(i) {
                    if IS_INLINE_MARKER[usize::from(nb)] {
                        break;
                    }
                    i += 1;
                }
                if let Some(o) = out.as_deref_mut()
                    && let Some(plain) = s.get(start..i)
                {
                    o.push_str(plain);
                }
                continue;
            }
            let next = bytes.get(i.saturating_add(1)).copied();
            match b {
                b'\\' if next.is_some_and(|c| c.is_ascii_punctuation()) => {
                    if let (Some(o), Some(escaped)) = (out.as_deref_mut(), next) {
                        o.push(escaped as char);
                    }
                    i = i.saturating_add(2);
                    continue;
                }
                b'`' => {
                    let run = run_of_byte(bytes, i, b'`');
                    let after_open = i.saturating_add(run);
                    let mut close = None;
                    let may_close = match &cache.bt_last_pos {
                        Some(map) => map.get(&run).is_some_and(|&last| last > i),
                        None => true,
                    };
                    if may_close {
                        let mut j = after_open;
                        while let Some(&c) = bytes.get(j) {
                            if c == b'`' {
                                let r = run_of_byte(bytes, j, b'`');
                                if r == run {
                                    close = Some(j);
                                    break;
                                }
                                j = j.saturating_add(r);
                            } else {
                                j = j.saturating_add(1);
                            }
                        }
                        if close.is_none() && cache.bt_last_pos.is_none() {
                            cache.bt_last_pos = Some(index_backtick_runs(bytes, after_open));
                        }
                    }
                    if let Some(close) = close {
                        if let Some(o) = out.as_deref_mut()
                            && let Some(code) = s.get(after_open..close)
                        {
                            o.push_str(code.trim_matches([' ', '\t']));
                        }
                        i = close.saturating_add(run);
                    } else {
                        i = after_open;
                    }
                    continue;
                }
                b'!' if next == Some(b'[') => {
                    if let Some((label, target, end)) =
                        find_link(s, i.saturating_add(1), &mut cache)
                    {
                        let alt = s.get(label).unwrap_or_default().to_owned();
                        let src = source(s.get(target).unwrap_or_default());
                        self.images.push(Image { alt, source: src });
                        i = end;
                        continue;
                    }
                }
                b'[' => {
                    if let Some((label, _, end)) = find_link(s, i, &mut cache) {
                        let label_str = s.get(label).unwrap_or_default();
                        self.inline_into(label_str, out.as_deref_mut());
                        i = end;
                        continue;
                    }
                }
                b'<' => {
                    // <https://…> autolink: the URL.
                    let after = i.saturating_add(1);
                    let needs_refresh = match &cache.angle {
                        None => true,
                        Some(ac) => ac.next_gt.is_some_and(|gt| gt < after),
                    };
                    if needs_refresh {
                        cache.angle = Some(scan_angle(bytes, after));
                    }
                    if let Some(ac) = &cache.angle
                        && let Some(close) = ac.next_gt
                        && close > after
                        && ac.last_colon.is_some_and(|co| co >= after)
                        && ac.last_space.is_none_or(|sp| sp < after)
                    {
                        if let Some(o) = out.as_deref_mut()
                            && let Some(inside) = s.get(after..close)
                        {
                            o.push_str(inside);
                        }
                        i = close.saturating_add(1);
                        continue;
                    }
                }
                b'*' | b'_' | b'~' => {
                    let run = run_of_byte(bytes, i, b);
                    let before = s.get(..i).and_then(|pre| pre.chars().next_back());
                    let after = s.get(i.saturating_add(run)..).and_then(|suf| suf.chars().next());
                    // An emphasis or strike marker opens before a word or closes after one; `_` inside a word
                    // (snake_case) and a lone `*` between spaces stay.
                    let opens = !space(after) && (space(before) || !word(before));
                    let closes = !space(before) && (space(after) || !word(after));
                    let intraword = word(before) && word(after);
                    let sized = if b == b'~' { run == 2 } else { run <= 3 };
                    if !(sized && (opens || closes) && !(b == b'_' && intraword))
                        && let Some(o) = out.as_deref_mut()
                        && let Some(raw) = s.get(i..i.saturating_add(run))
                    {
                        o.push_str(raw);
                    }
                    i = i.saturating_add(run);
                    continue;
                }
                _ => {}
            }
            if let Some(o) = out.as_deref_mut() {
                o.push(b as char);
            }
            i = i.saturating_add(1);
        }
        let _ = len;
    }
}

/// How many `b` in a row start at `i`.
#[inline]
fn run_of_byte(bytes: &[u8], i: usize, target: u8) -> usize {
    bytes.get(i..).map_or(0, |rest| rest.iter().take_while(|&&c| c == target).count())
}

/// Records the highest byte position of every backtick run length starting at or after `from`.
fn index_backtick_runs(bytes: &[u8], from: usize) -> HashMap<usize, usize> {
    let mut map = HashMap::new();
    let mut j = from;
    while let Some(&c) = bytes.get(j) {
        if c == b'`' {
            let r = run_of_byte(bytes, j, b'`');
            map.insert(r, j);
            j = j.saturating_add(r);
        } else {
            j = j.saturating_add(1);
        }
    }
    map
}

/// Scans forward from `from` for the next `>` and records the last `' '` and `':'` before it.
fn scan_angle(bytes: &[u8], from: usize) -> AngleCache {
    let Some(offset) = bytes.get(from..).and_then(|rest| rest.iter().position(|&c| c == b'>'))
    else {
        return AngleCache { next_gt: None, last_space: None, last_colon: None };
    };
    let gt = from.saturating_add(offset);
    let mut last_space = None;
    let mut last_colon = None;
    if let Some(seg) = bytes.get(from..gt) {
        for (idx, &c) in seg.iter().enumerate() {
            if c == b' ' {
                last_space = Some(from.saturating_add(idx));
            } else if c == b':' {
                last_colon = Some(from.saturating_add(idx));
            }
        }
    }
    AngleCache { next_gt: Some(gt), last_space, last_colon }
}

/// Advance past `\` and the immediately following UTF-8 scalar (matching `j += 2` on `&[char]`).
#[inline]
fn skip_escape(s: &str, j: usize) -> usize {
    let next = j.saturating_add(1);
    let char_len = s.get(next..).and_then(|rest| rest.chars().next()).map_or(0, char::len_utf8);
    next.saturating_add(char_len)
}

/// Single-pass O(N) balanced `[` -> `]` index table respecting `\.` escapes.
fn build_bracket_matches(s: &str) -> Vec<u32> {
    let bytes = s.as_bytes();
    let mut matches = vec![NO_MATCH; bytes.len()];
    let mut stack: Vec<usize> = Vec::new();
    let mut j = 0usize;
    while let Some(&c) = bytes.get(j) {
        if c == b'\\' {
            j = skip_escape(s, j);
            continue;
        }
        if c == b'[' {
            stack.push(j);
        } else if c == b']'
            && let Some(open) = stack.pop()
            && let Some(slot) = matches.get_mut(open)
        {
            *slot = j as u32;
        }
        j = j.saturating_add(1);
    }
    matches
}

/// Single-pass O(N) balanced `(` -> `)` index table.
fn build_paren_matches(bytes: &[u8]) -> Vec<u32> {
    let mut matches = vec![NO_MATCH; bytes.len()];
    let mut stack: Vec<usize> = Vec::new();
    for (j, &c) in bytes.iter().enumerate() {
        if c == b'(' {
            stack.push(j);
        } else if c == b')'
            && let Some(open) = stack.pop()
            && let Some(slot) = matches.get_mut(open)
        {
            *slot = j as u32;
        }
    }
    matches
}

/// `[label](target)` at byte index `i` (the `[`): byte ranges of label and target plus the index
/// after the `)`; None when it is not a link.
fn find_link(
    s: &str,
    i: usize,
    cache: &mut InlineCache,
) -> Option<(Range<usize>, Range<usize>, usize)> {
    let bytes = s.as_bytes();
    if bytes.get(i) != Some(&b'[') || cache.no_rbracket {
        return None;
    }
    let close = if let Some(table) = &cache.bracket_matches {
        let m = *table.get(i)?;
        if m == NO_MATCH {
            return None;
        }
        m as usize
    } else {
        let mut depth = 0usize;
        let mut j = i;
        let mut found = None;
        let mut saw_rbracket = false;
        let mut steps = 0usize;
        while let Some(&c) = bytes.get(j) {
            if c == b'\\' {
                j = skip_escape(s, j);
                steps = steps.saturating_add(2);
                continue;
            }
            if c == b'[' {
                depth = depth.saturating_add(1);
            } else if c == b']' {
                saw_rbracket = true;
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    found = Some(j);
                    break;
                }
            }
            j = j.saturating_add(1);
            steps = steps.saturating_add(1);
            if steps > CACHE_SCAN_LIMIT && bytes.len() < NO_MATCH as usize {
                if !saw_rbracket && !bytes.get(j..).is_some_and(|rest| rest.contains(&b']')) {
                    cache.no_rbracket = true;
                    return None;
                }
                let table = build_bracket_matches(s);
                let m = table.get(i).copied().unwrap_or(NO_MATCH);
                cache.bracket_matches = Some(table);
                if m == NO_MATCH {
                    return None;
                }
                found = Some(m as usize);
                break;
            }
        }
        if found.is_none() && !saw_rbracket {
            cache.no_rbracket = true;
        }
        found?
    };

    let open_paren = close.saturating_add(1);
    if bytes.get(open_paren) != Some(&b'(') || cache.no_rparen {
        return None;
    }

    let close_paren = if let Some(table) = &cache.paren_matches {
        let m = *table.get(open_paren)?;
        if m == NO_MATCH {
            return None;
        }
        m as usize
    } else {
        let mut k = close.saturating_add(2);
        let mut parens = 1usize;
        let mut found = None;
        let mut saw_rparen = false;
        let mut steps = 0usize;
        while let Some(&c) = bytes.get(k) {
            if c == b'(' {
                parens = parens.saturating_add(1);
            } else if c == b')' {
                saw_rparen = true;
                parens = parens.saturating_sub(1);
                if parens == 0 {
                    found = Some(k);
                    break;
                }
            }
            k = k.saturating_add(1);
            steps = steps.saturating_add(1);
            if steps > CACHE_SCAN_LIMIT && bytes.len() < NO_MATCH as usize {
                if !saw_rparen && !bytes.get(k..).is_some_and(|rest| rest.contains(&b')')) {
                    cache.no_rparen = true;
                    return None;
                }
                let table = build_paren_matches(bytes);
                let m = table.get(open_paren).copied().unwrap_or(NO_MATCH);
                cache.paren_matches = Some(table);
                if m == NO_MATCH {
                    return None;
                }
                found = Some(m as usize);
                break;
            }
        }
        if found.is_none() && !saw_rparen {
            cache.no_rparen = true;
        }
        found?
    };

    Some((
        i.saturating_add(1)..close,
        close.saturating_add(2)..close_paren,
        close_paren.saturating_add(1),
    ))
}

/// A line without its block markers: quote marks, a heading's hashes, a
/// bullet and a task box (a numbered item keeps its number, which says
/// something). A rule or a setext underline has no words.
fn block_body(line: &str) -> &str {
    let mut s = line;
    while let Some(rest) = s.strip_prefix('>') {
        s = rest.trim_start_matches(' ');
    }
    let mut bare = s.bytes().filter(|&b| b != b' ');
    if let Some(c) = bare.next()
        && matches!(c, b'-' | b'*' | b'_' | b'=')
        && bare.next() == Some(c)
        && bare.next() == Some(c)
        && bare.all(|x| x == c)
    {
        return "";
    }
    if s.starts_with('#') {
        let hashes = s.bytes().take_while(|&b| b == b'#').count();
        if (1..=6).contains(&hashes) {
            let rest = s.get(hashes..).unwrap_or_default();
            if rest.starts_with(' ') || rest.is_empty() {
                return rest.trim_start_matches(' ').trim_end_matches(['#', ' ']);
            }
        }
    }
    for bullet in ["- ", "* ", "+ "] {
        if let Some(rest) = s.strip_prefix(bullet) {
            s = rest;
            break;
        }
    }
    for task in ["[ ] ", "[x] ", "[X] "] {
        if let Some(rest) = s.strip_prefix(task) {
            s = rest;
        }
    }
    s
}

/// The column count of a table's delimiter row (`| --- | :-: |`), or None (zero allocations).
fn delimiter_columns(line: &str) -> Option<usize> {
    let bytes = line.as_bytes();
    if !bytes.contains(&b'-') || !(bytes.contains(&b'|') || bytes.contains(&b':')) {
        return None;
    }
    // Escapes and backticks can never appear in a valid delimiter cell (every non-colon char is '-').
    if bytes.contains(&b'\\') || bytes.contains(&b'`') {
        return None;
    }
    let content = line.trim();
    let mut parts = line.split('|');
    let mut first = parts.next()?;
    let mut count = 0usize;
    let is_blank = |s: &str| s.bytes().all(|b| b == b' ' || b == b'\t');
    let is_delim_cell = |cell: &str| {
        let c = cell.trim();
        let c = c.strip_prefix(':').unwrap_or(c);
        let c = c.strip_suffix(':').unwrap_or(c);
        !c.is_empty() && c.bytes().all(|x| x == b'-')
    };

    if content.starts_with('|') && is_blank(first) {
        first = parts.next()?;
    }

    let mut prev = first;
    for next in parts {
        if !is_delim_cell(prev) {
            return None;
        }
        count = count.saturating_add(1);
        prev = next;
    }
    if !(content.ends_with('|') && is_blank(prev)) {
        if !is_delim_cell(prev) {
            return None;
        }
        count = count.saturating_add(1);
    }
    (count > 0).then_some(count)
}

/// A table row's cells, trimmed, its outer pipes dropped; `\|` and a pipe
/// inside a code span stay in the cell.
fn cells(line: &str) -> Vec<String> {
    let mut cells: Vec<String> = Vec::new();
    let bytes = line.as_bytes();
    let mut code = false;
    let mut start = 0usize;
    let mut i = 0usize;
    while let Some(&b) = bytes.get(i) {
        if b == b'\\' {
            i = skip_escape(line, i);
            continue;
        }
        if b == b'`' {
            code = !code;
            i = i.saturating_add(1);
            continue;
        }
        if b == b'|' && !code {
            cells.push(line.get(start..i).unwrap_or_default().to_owned());
            i = i.saturating_add(1);
            start = i;
            continue;
        }
        i = i.saturating_add(1);
    }
    cells.push(line.get(start..).unwrap_or_default().to_owned());
    let blank = |c: &String| c.bytes().all(|x| x == b' ' || x == b'\t');
    let content = line.trim();
    if content.starts_with('|') && cells.first().is_some_and(blank) {
        cells.remove(0);
    }
    if content.ends_with('|') && !content.ends_with("\\|") && cells.last().is_some_and(blank) {
        cells.pop();
    }
    for cell in &mut cells {
        let trimmed = cell.trim_matches([' ', '\t']);
        if trimmed.len() != cell.len() {
            *cell = trimmed.to_owned();
        }
    }
    cells
}

/// A link target's source: without a title (`src "title"`) and angle brackets.
fn source(target: &str) -> String {
    let t = target.trim();
    if let Some(rest) = t.strip_prefix('<')
        && let Some(end) = rest.find('>')
    {
        return rest.get(..end).unwrap_or_default().to_string();
    }
    t.split(' ').next().unwrap_or_default().to_string()
}
