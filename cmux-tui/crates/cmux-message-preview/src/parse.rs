//! One pass over a message's lines: blocks (fences, tables, quotes, headings,
//! list items, rules) by line, then each line's inline Markdown. The same steps
//! as CmuxHomeCore's `PreviewParser` (Swift), read for read; only checked reads
//! (`get`), so no input can panic it.

use std::collections::HashMap;
use std::ops::Range;

use crate::{
    FoldWriter, Image, Piece, Table, Words, append_folded, folded, format_images_count,
    format_pieces_text,
};

const MARKER_ANY: u8 = 1;
const MARKER_INLINE: u8 = 2;
const MARKER_IMAGE_ONLY: u8 = 4;

/// 256-byte lookup table for Markdown marker classification.
const MARKER_LUT: [u8; 256] = [
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 7, 0, 1, 0, 0, 0, 0, 0, 0, 3, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 1, 1, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7, 7, 1, 0, 3,
    7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 3, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
];

#[inline]
fn is_marker(b: u8) -> bool {
    (MARKER_LUT.get(usize::from(b)).copied().unwrap_or(0) & MARKER_ANY) != 0
}

#[inline]
fn is_inline_marker(b: u8) -> bool {
    (MARKER_LUT.get(usize::from(b)).copied().unwrap_or(0) & MARKER_INLINE) != 0
}

#[inline]
fn is_image_only_marker(b: u8) -> bool {
    (MARKER_LUT.get(usize::from(b)).copied().unwrap_or(0) & MARKER_IMAGE_ONLY) != 0
}

const NO_MATCH: u32 = u32::MAX;
const CACHE_SCAN_LIMIT: usize = 64;

/// Zero-allocation line splitter normalizing `\r\n` and bare `\r` to `\n`.
/// Uses `str::split('\n')` for LF/CRLF chunks and only splits interior `\r`
/// when a line actually contains a bare carriage return.
struct NormalizedLines<'a> {
    lf: std::str::Split<'a, char>,
    pending_cr: Option<std::str::Split<'a, char>>,
}

impl<'a> NormalizedLines<'a> {
    #[inline]
    fn new(markdown: &'a str) -> Self {
        Self { lf: markdown.split('\n'), pending_cr: None }
    }
}

impl<'a> Iterator for NormalizedLines<'a> {
    type Item = &'a str;

    #[inline]
    fn next(&mut self) -> Option<Self::Item> {
        if let Some(cr) = &mut self.pending_cr {
            if let Some(piece) = cr.next() {
                return Some(piece);
            }
            self.pending_cr = None;
        }
        let raw = self.lf.next()?;
        let line = raw.strip_suffix('\r').unwrap_or(raw);
        if line.as_bytes().contains(&b'\r') {
            let mut cr = line.split('\r');
            let first = cr.next();
            self.pending_cr = Some(cr);
            first
        } else {
            Some(line)
        }
    }
}

enum Lines<'a> {
    Lf(std::str::Split<'a, char>),
    Cr(NormalizedLines<'a>),
}

impl<'a> Lines<'a> {
    #[inline]
    fn new(markdown: &'a str) -> Self {
        if markdown.as_bytes().contains(&b'\r') {
            Self::Cr(NormalizedLines::new(markdown))
        } else {
            Self::Lf(markdown.split('\n'))
        }
    }
}

impl<'a> Iterator for Lines<'a> {
    type Item = &'a str;

    #[inline]
    fn next(&mut self) -> Option<Self::Item> {
        match self {
            Self::Lf(it) => it.next(),
            Self::Cr(it) => it.next(),
        }
    }
}

pub(crate) fn parse(markdown: &str) -> (Vec<Piece>, Vec<Image>) {
    if !markdown.bytes().any(is_marker) {
        let text = folded(markdown);
        let pieces = if text.is_empty() { Vec::new() } else { vec![Piece::Words(text)] };
        return (pieces, Vec::new());
    }
    let mut p = Parser::new(true);
    let mut header_buf = Vec::new();
    let mut row_buf = Vec::new();
    p.parse_markdown(markdown, &mut header_buf, &mut row_buf);
    (p.pieces, p.images)
}

/// Reusable previewer for `crate::lines`: avoids allocating `Parser` buffers or
/// `Image` strings on every line.
#[derive(Default)]
pub(crate) struct LinePreviewer {
    parser: Parser,
}

impl LinePreviewer {
    /// Preview a single non-table, non-fence line (already known to contain no
    /// `\n` or `\r` and not start with ```` ``` ```` or `~~~`).
    pub(crate) fn preview_single_line(&mut self, line: &str, words: &Words) -> String {
        if !line.bytes().any(is_marker) {
            return folded(line);
        }
        let trimmed = line.trim_start_matches([' ', '\t']);
        let body = block_body(trimmed);
        if body.is_empty() {
            return String::new();
        }
        if !body.bytes().any(is_inline_marker) {
            return folded(body);
        }
        self.parser.image_count = 0;
        self.parser.collect_images = false;
        let mut out = String::with_capacity(body.len());
        {
            let mut fw = FoldWriter::new(&mut out);
            self.parser.inline_folded(body, Some(&mut fw));
        }
        if !out.is_empty() || self.parser.image_count == 0 {
            out
        } else {
            format_images_count(self.parser.image_count, words)
        }
    }

    /// Preview a multi-line block (such as a buffered pipe table).
    pub(crate) fn preview_block(&mut self, markdown: &str, words: &Words) -> String {
        if !markdown.bytes().any(is_marker) {
            return folded(markdown);
        }
        self.parser.reset(false);
        let mut header_buf = Vec::new();
        let mut row_buf = Vec::new();
        self.parser.parse_markdown(markdown, &mut header_buf, &mut row_buf);
        if let [Piece::Words(text)] = self.parser.pieces.as_mut_slice() {
            return std::mem::take(text);
        }
        format_pieces_text(&self.parser.pieces, self.parser.image_count, words)
    }
}

#[derive(Default)]
struct Parser {
    pieces: Vec<Piece>,
    images: Vec<Image>,
    words: String,
    image_count: usize,
    collect_images: bool,
}

#[derive(Default)]
struct InlineCache {
    no_rbracket: bool,
    no_rparen: bool,
    slow: Option<Box<SlowInlineCache>>,
}

#[derive(Default)]
struct SlowInlineCache {
    /// Lazily populated map of backtick run length -> highest byte index in the line.
    bt_last_pos: Option<HashMap<usize, usize>>,
    /// Cached autolink `>` scan state.
    angle: Option<AngleCache>,
    bracket_matches: Option<Vec<u32>>,
    paren_matches: Option<Vec<u32>>,
}

impl InlineCache {
    #[inline]
    fn slow_mut(&mut self) -> &mut SlowInlineCache {
        self.slow.get_or_insert_with(|| Box::new(SlowInlineCache::default()))
    }
}

struct AngleCache {
    next_gt: Option<usize>,
    last_space: Option<usize>,
    last_colon: Option<usize>,
}

impl Parser {
    fn new(collect_images: bool) -> Self {
        Self { collect_images, ..Self::default() }
    }

    fn reset(&mut self, collect_images: bool) {
        self.pieces.clear();
        self.images.clear();
        self.words.clear();
        self.image_count = 0;
        self.collect_images = collect_images;
    }

    fn parse_markdown<'a>(
        &mut self,
        markdown: &'a str,
        header_buf: &mut Vec<&'a str>,
        row_buf: &mut Vec<&'a str>,
    ) {
        let mut lines = Lines::new(markdown).peekable();
        let mut fence: Option<&str> = None;
        if !markdown.as_bytes().contains(&b'|') {
            self.words.reserve(markdown.len());
        } else {
            self.words.reserve(markdown.len().min(512));
        }
        while let Some(line) = lines.next() {
            let trimmed = line.trim_start_matches([' ', '\t']);
            if let Some(open) = fence {
                if trimmed.starts_with(open) {
                    fence = None;
                } else {
                    self.append_folded(line);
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
            if line.as_bytes().contains(&b'|')
                && let Some(&next) = lines.peek()
                && let Some(columns) = delimiter_columns(next)
            {
                cells_into(line, header_buf);
                if header_buf.len() == columns {
                    let _ = lines.next();
                    let mut rows = 0usize;
                    while let Some(&row) = lines.peek() {
                        if !row.as_bytes().contains(&b'|')
                            || row.bytes().all(|b| b == b' ' || b == b'\t')
                        {
                            break;
                        }
                        // Table body cells only contribute images (`![alt](src)`).
                        if row.contains("![") {
                            cells_into(row, row_buf);
                            for &cell in row_buf.iter() {
                                if cell.contains("![") {
                                    self.inline_folded(cell, None);
                                }
                            }
                        }
                        rows = rows.saturating_add(1);
                        let _ = lines.next();
                    }
                    self.flush();
                    let mut col_titles = Vec::with_capacity(header_buf.len());
                    for &cell in header_buf.iter() {
                        let mut title = String::with_capacity(cell.len());
                        if !cell.bytes().any(is_inline_marker) {
                            append_folded(&mut title, cell);
                        } else {
                            let mut fw = FoldWriter::new(&mut title);
                            self.inline_folded(cell, Some(&mut fw));
                        }
                        if !title.is_empty() {
                            col_titles.push(title);
                        }
                    }
                    self.pieces.push(Piece::Table(Table { columns: col_titles, rows }));
                    continue;
                }
            }
            let body = block_body(trimmed);
            if body.is_empty() {
                continue;
            }
            if !body.bytes().any(is_inline_marker) {
                self.append_folded(body);
            } else {
                let mut words = std::mem::take(&mut self.words);
                words.reserve(body.len());
                {
                    let mut fw = FoldWriter::new(&mut words);
                    self.inline_folded(body, Some(&mut fw));
                }
                self.words = words;
            }
        }
        self.flush();
    }

    /// Appends `s` directly into `self.words` with runs of whitespace folded to a single space.
    #[inline]
    fn append_folded(&mut self, s: &str) {
        append_folded(&mut self.words, s);
    }

    fn flush(&mut self) {
        if !self.words.is_empty() {
            self.pieces.push(Piece::Words(std::mem::take(&mut self.words)));
        }
    }

    /// One line's inline Markdown folded directly into `out`: links by their
    /// labels, pictures left out (and listed), code by its text, emphasis and
    /// strike markers gone, backslash escapes resolved.
    fn inline_folded(&mut self, s: &str, mut out: Option<&mut FoldWriter<'_>>) {
        let bytes = s.as_bytes();
        let image_only = out.is_none();
        if image_only {
            if !bytes.iter().any(|&b| is_image_only_marker(b)) {
                return;
            }
        } else if !bytes.iter().any(|&b| is_inline_marker(b)) {
            if let Some(o) = out {
                o.push_str(s);
            }
            return;
        }
        let mut cache = InlineCache::default();
        let mut i = 0usize;
        while let Some(&b) = bytes.get(i) {
            if image_only {
                if !is_image_only_marker(b) {
                    i = i.saturating_add(1);
                    while let Some(&nb) = bytes.get(i) {
                        if is_image_only_marker(nb) {
                            break;
                        }
                        i = i.saturating_add(1);
                    }
                    continue;
                }
            } else if !is_inline_marker(b) {
                let start = i;
                i = i.saturating_add(1);
                while let Some(&nb) = bytes.get(i) {
                    if is_inline_marker(nb) {
                        break;
                    }
                    i = i.saturating_add(1);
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
                        o.push_char(escaped as char);
                    }
                    i = i.saturating_add(2);
                    continue;
                }
                b'`' => {
                    let run = run_of_byte(bytes, i, b'`');
                    let after_open = i.saturating_add(run);
                    let mut close = None;
                    let may_close = match cache.slow.as_ref().and_then(|sc| sc.bt_last_pos.as_ref())
                    {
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
                        if close.is_none()
                            && cache.slow.as_ref().is_none_or(|sc| sc.bt_last_pos.is_none())
                        {
                            cache.slow_mut().bt_last_pos =
                                Some(index_backtick_runs(bytes, after_open));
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
                        self.image_count = self.image_count.saturating_add(1);
                        if self.collect_images {
                            let alt = s.get(label).unwrap_or_default().to_owned();
                            let src = source(s.get(target).unwrap_or_default()).to_owned();
                            self.images.push(Image { alt, source: src });
                        }
                        i = end;
                        continue;
                    }
                }
                b'[' => {
                    if let Some((label, _, end)) = find_link(s, i, &mut cache) {
                        let label_str = s.get(label).unwrap_or_default();
                        self.inline_folded(label_str, out.as_deref_mut());
                        i = end;
                        continue;
                    }
                }
                b'<' if !image_only => {
                    // <https://…> autolink: the URL.
                    let after = i.saturating_add(1);
                    let needs_refresh = match cache.slow.as_ref().and_then(|sc| sc.angle.as_ref()) {
                        None => true,
                        Some(ac) => ac.next_gt.is_some_and(|gt| gt < after),
                    };
                    if needs_refresh {
                        cache.slow_mut().angle = Some(scan_angle(bytes, after));
                    }
                    if let Some(ac) = cache.slow.as_ref().and_then(|sc| sc.angle.as_ref())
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
                b'*' | b'_' | b'~' if !image_only => {
                    let run = run_of_byte(bytes, i, b);
                    let (before_space, before_word) = neighbor_before(s, bytes, i);
                    let (after_space, after_word) = neighbor_after(s, bytes, i.saturating_add(run));
                    // An emphasis or strike marker opens before a word or closes after one; `_` inside a word
                    // (snake_case) and a lone `*` between spaces stay.
                    let opens = !after_space && (before_space || !before_word);
                    let closes = !before_space && (after_space || !after_word);
                    let intraword = before_word && after_word;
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
                o.push_char(b as char);
            }
            i = i.saturating_add(1);
        }
    }
}

#[inline]
fn neighbor_before(s: &str, bytes: &[u8], i: usize) -> (bool, bool) {
    if i == 0 {
        return (true, false);
    }
    if let Some(&pb) = bytes.get(i.saturating_sub(1))
        && pb < 0x80
    {
        return (matches!(pb, b' ' | b'\t'..=b'\r'), pb.is_ascii_alphanumeric());
    }
    match s.get(..i).and_then(|pre| pre.chars().next_back()) {
        None => (true, false),
        Some(c) => (c.is_whitespace(), c.is_alphanumeric()),
    }
}

#[inline]
fn neighbor_after(s: &str, bytes: &[u8], pos: usize) -> (bool, bool) {
    let Some(&nb) = bytes.get(pos) else {
        return (true, false);
    };
    if nb < 0x80 {
        return (matches!(nb, b' ' | b'\t'..=b'\r'), nb.is_ascii_alphanumeric());
    }
    match s.get(pos..).and_then(|suf| suf.chars().next()) {
        None => (true, false),
        Some(c) => (c.is_whitespace(), c.is_alphanumeric()),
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
    if let Some(&b) = s.as_bytes().get(next)
        && b < 0x80
    {
        return next.saturating_add(1);
    }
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
            *slot = u32::try_from(j).unwrap_or(NO_MATCH);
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
            *slot = u32::try_from(j).unwrap_or(NO_MATCH);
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
    if cache.no_rbracket {
        return None;
    }

    let close = if let Some(table) = cache.slow.as_ref().and_then(|sc| sc.bracket_matches.as_ref())
    {
        let m = *table.get(i)?;
        if m == NO_MATCH {
            return None;
        }
        m as usize
    } else {
        let mut depth = 0usize;
        let mut j = i;
        let mut steps = 0usize;
        let mut saw_rbracket = false;
        let mut found = None;
        while let Some(&c) = bytes.get(j) {
            if c == b'\\' {
                j = skip_escape(s, j);
            } else {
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
            }
            steps = steps.saturating_add(1);
            if steps >= CACHE_SCAN_LIMIT {
                let table = build_bracket_matches(s);
                let m = table.get(i).copied().unwrap_or(NO_MATCH);
                cache.slow_mut().bracket_matches = Some(table);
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

    if bytes.get(close.saturating_add(1)) != Some(&b'(') || cache.no_rparen {
        return None;
    }
    let open_paren = close.saturating_add(1);

    let close_paren =
        if let Some(table) = cache.slow.as_ref().and_then(|sc| sc.paren_matches.as_ref()) {
            let m = *table.get(open_paren)?;
            if m == NO_MATCH {
                return None;
            }
            m as usize
        } else {
            let mut depth = 0usize;
            let mut j = open_paren;
            let mut steps = 0usize;
            let mut saw_rparen = false;
            let mut found = None;
            while let Some(&c) = bytes.get(j) {
                if c == b'(' {
                    depth = depth.saturating_add(1);
                } else if c == b')' {
                    saw_rparen = true;
                    depth = depth.saturating_sub(1);
                    if depth == 0 {
                        found = Some(j);
                        break;
                    }
                }
                j = j.saturating_add(1);
                steps = steps.saturating_add(1);
                if steps >= CACHE_SCAN_LIMIT {
                    let table = build_paren_matches(bytes);
                    let m = table.get(open_paren).copied().unwrap_or(NO_MATCH);
                    cache.slow_mut().paren_matches = Some(table);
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
    let mut has_dash = false;
    let mut has_pipe_or_colon = false;
    let mut has_non_ascii = false;
    for &b in bytes {
        match b {
            b'-' => has_dash = true,
            b'|' | b':' => has_pipe_or_colon = true,
            b' ' | b'\t' | b'\r' | 0x0b | 0x0c => {}
            0x80.. => has_non_ascii = true,
            _ => return None,
        }
    }
    if !has_dash || !has_pipe_or_colon {
        return None;
    }
    if !has_non_ascii {
        delimiter_columns_with(line, |s| s.trim_matches([' ', '\t', '\r', '\x0b', '\x0c']))
    } else {
        delimiter_columns_with(line, str::trim)
    }
}

#[inline]
fn delimiter_columns_with(line: &str, trim: impl Fn(&str) -> &str) -> Option<usize> {
    let content = trim(line);
    let mut parts = line.split('|');
    let mut first = parts.next()?;
    let mut count = 0usize;
    let is_blank = |s: &str| s.bytes().all(|b| b == b' ' || b == b'\t');
    let is_delim_cell = |cell: &str| {
        let c = trim(cell);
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
/// inside a code span stay in the cell. Reuses `out` with zero `String`
/// allocations.
fn cells_into<'a>(line: &'a str, out: &mut Vec<&'a str>) {
    out.clear();
    let bytes = line.as_bytes();
    let mut code = false;
    let content = line.trim();
    let mut i = 0usize;
    if content.starts_with('|') {
        while let Some(&b) = bytes.get(i) {
            if b == b' ' || b == b'\t' {
                i = i.saturating_add(1);
            } else {
                break;
            }
        }
        if bytes.get(i) == Some(&b'|') {
            i = i.saturating_add(1);
        } else {
            i = 0;
        }
    }
    let mut start = i;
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
            out.push(line.get(start..i).unwrap_or_default());
            i = i.saturating_add(1);
            start = i;
            continue;
        }
        i = i.saturating_add(1);
    }
    out.push(line.get(start..).unwrap_or_default());
    let blank = |c: &&str| c.bytes().all(|x| x == b' ' || x == b'\t');
    if content.ends_with('|') && !content.ends_with("\\|") && out.last().is_some_and(blank) {
        out.pop();
    }
    for cell in out.iter_mut() {
        *cell = cell.trim_matches([' ', '\t']);
    }
}

/// A link target's source: without a title (`src "title"`) and angle brackets.
#[inline]
fn source(target: &str) -> &str {
    let t = target.trim();
    if let Some(rest) = t.strip_prefix('<')
        && let Some(end) = rest.find('>')
    {
        return rest.get(..end).unwrap_or_default();
    }
    t.split(' ').next().unwrap_or_default()
}
