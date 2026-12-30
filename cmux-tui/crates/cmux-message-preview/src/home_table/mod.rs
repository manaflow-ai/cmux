//! A Markdown pipe table in a Home reply, found, parsed and read the way the Mac app's Home
//! transcript draws it: the Rust port of MessagesLabHome's `HomeTable.swift` (`HomeTableSplitter`,
//! `HomeTableCell`, `HomePlanCard`, `HomeTableColumns`) and the GitHub link reading of
//! `ChiefPlanPullRequest`.
//!
//! Home draws a reply's table as a card of its own at the chat's full width (Leo 2026-10-20: a
//! three-column table squeezed into a bubble wrapped every cell into a tall column of words), or,
//! when it is an assignment list (who does what, with an owner column of subagent ids), as the
//! Chief's plan card. These are the values only; the app draws them.
//!
//! Text is read as Swift reads it: by extended grapheme cluster wherever Swift walks a `String`'s
//! `Character`s, by Unicode scalar where Swift trims with a `CharacterSet`, and with Swift's
//! `.whitespaces` set (tab and the space separators, category Zs). Bold ranges count UTF-16 code
//! units, as an `NSRange` does.

mod plan;

use unicode_segmentation::UnicodeSegmentation;

pub use plan::{
    OWNER_HEADERS, PlanRow, STATUS_HEADERS, WrittenState, column_widths, note, owner_id, plan_card,
    pull_request_key, pull_request_url, written_state,
};

/// Tables larger than this stay text (a pasted CSV is not a card).
pub const MAX_ROWS: usize = 200;
/// Tables wider than this stay text.
pub const MAX_COLUMNS: usize = 12;
/// The narrowest a shared column gets ([`column_widths`]).
pub const MIN_COLUMN: f64 = 56.0;
/// The source scheme of a table picture that is one of the message's attachments.
pub const ATTACHMENT_SCHEME: &str = "cmux-attachment:";

/// A column's alignment, from its delimiter row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Alignment {
    Leading,
    Center,
    Trailing,
}

impl Alignment {
    /// Swift's raw value (`HomeTable.Alignment`).
    pub fn name(self) -> &'static str {
        match self {
            Self::Leading => "leading",
            Self::Center => "center",
            Self::Trailing => "trailing",
        }
    }
}

/// A parsed table: its header cells and body rows as Markdown, as written.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Table {
    pub header: Vec<String>,
    pub alignments: Vec<Alignment>,
    /// Body rows, each padded or cut to the header's column count.
    pub rows: Vec<Vec<String>>,
}

impl Table {
    pub fn columns(&self) -> usize {
        self.header.len()
    }

    /// Every cell, the header's first.
    fn cells(&self) -> impl Iterator<Item = &String> {
        self.header.iter().chain(self.rows.iter().flatten())
    }
}

/// A piece of a reply: text as written, or a table with the exact Markdown it came from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Segment {
    Text(String),
    Table { table: Table, raw: String },
}

/// Swift's `CharacterSet.whitespaces`: tab and category Zs.
pub(super) fn is_ws(c: char) -> bool {
    matches!(
        c,
        '\t' | ' ' | '\u{a0}' | '\u{1680}' | '\u{2000}'
            ..='\u{200a}' | '\u{202f}' | '\u{205f}' | '\u{3000}'
    )
}

pub(super) fn trim_ws(s: &str) -> &str {
    s.trim_matches(is_ws)
}

/// True when every byte is ASCII and not `\r` (so each byte is one extended grapheme cluster and
/// one UTF-16 code unit).
#[inline]
pub(super) fn is_ascii_single_graphemes(s: &str) -> bool {
    s.bytes().all(|b| b < 0x80 && b != b'\r')
}

pub(super) fn graphemes(s: &str) -> Vec<&str> {
    s.graphemes(true).collect()
}

/// `text` cut at its pipe tables: the text between them as written, each table parsed (a table
/// Home refuses, too long or too wide or with no body row, joins the text again). A table inside
/// a ```` ``` ```` or `~~~` fence is code and stays text.
pub fn segments(text: &str) -> Vec<Segment> {
    if !text.as_bytes().contains(&b'|') {
        return vec![Segment::Text(text.to_owned())];
    }
    let mut spans: Vec<(usize, usize)> = Vec::new();
    let mut pos = 0usize;
    for line in text.split('\n') {
        let end = pos.saturating_add(line.len());
        spans.push((pos, end));
        pos = end.saturating_add(1);
    }
    let line_at = |idx: usize| -> Option<&str> {
        let &(start, end) = spans.get(idx)?;
        text.get(start..end)
    };
    let mut out = Vec::new();
    let mut pending_start: Option<usize> = None;
    let mut fence = None;
    let flush = |pending_start: &mut Option<usize>, end_idx: usize, out: &mut Vec<Segment>| {
        if let Some(start_idx) = pending_start.take()
            && let (Some(&(s, _)), Some(&(_, e))) =
                (spans.get(start_idx), spans.get(end_idx.saturating_sub(1)))
            && let Some(slice) = text.get(s..e)
        {
            out.push(Segment::Text(slice.to_owned()));
        }
    };
    let mut i = 0usize;
    while let Some(line) = line_at(i) {
        let trimmed = trim_ws(line);
        if let Some(open) = fence {
            pending_start.get_or_insert(i);
            if trimmed.starts_with(open) {
                fence = None;
            }
            i = i.saturating_add(1);
            continue;
        }
        if let Some(marker) = ["```", "~~~"].into_iter().find(|marker| trimmed.starts_with(*marker))
        {
            fence = Some(marker);
            pending_start.get_or_insert(i);
            i = i.saturating_add(1);
            continue;
        }
        if line.as_bytes().contains(&b'|')
            && let Some(next) = line_at(i.saturating_add(1))
            && next.as_bytes().contains(&b'|')
            && next.as_bytes().contains(&b'-')
            && let Some(header) = cells(line)
            && header.len() >= 2
            && let Some(alignments) = delimiter(next, header.len())
        {
            let mut rows = Vec::new();
            let mut j = i.saturating_add(2);
            while let Some(row) = line_at(j) {
                if !row.as_bytes().contains(&b'|') || trim_ws(row).is_empty() {
                    break;
                }
                let Some(row_cells) = cells(row) else { break };
                rows.push(fit(row_cells, header.len()));
                j = j.saturating_add(1);
            }
            if !rows.is_empty()
                && rows.len() <= MAX_ROWS
                && header.len() <= MAX_COLUMNS
                && let (Some(&(s, _)), Some(&(_, e))) =
                    (spans.get(i), spans.get(j.saturating_sub(1)))
                && let Some(raw_slice) = text.get(s..e)
            {
                flush(&mut pending_start, i, &mut out);
                out.push(Segment::Table {
                    table: Table { header, alignments, rows },
                    raw: raw_slice.to_owned(),
                });
                i = j;
                continue;
            }
        }
        pending_start.get_or_insert(i);
        i = i.saturating_add(1);
    }
    flush(&mut pending_start, spans.len(), &mut out);
    out
}

/// A row's cells: the line must hold a pipe outside code spans and escapes; the outer pipes are
/// optional. `None` for a line that is not a table row.
pub fn cells(line: &str) -> Option<Vec<String>> {
    if !line.contains('|') {
        return None;
    }
    let trimmed = trim_ws(line);
    if is_ascii_single_graphemes(trimmed) {
        return cells_ascii(trimmed);
    }
    let graphemes = graphemes(trimmed);
    let mut s = graphemes.as_slice();
    if !s.contains(&"|") {
        return None;
    }
    if let ["|", rest @ ..] = s {
        s = rest;
    }
    if let [rest @ .., "|"] = s
        && rest.last() != Some(&"\\")
    {
        s = rest;
    }
    let mut cells = Vec::new();
    let mut cell = String::new();
    let mut code = false;
    let mut escaped = false;
    for &ch in s {
        if escaped {
            if ch != "|" {
                cell.push('\\');
            }
            cell.push_str(ch);
            escaped = false;
            continue;
        }
        match ch {
            "\\" => escaped = true,
            "`" => {
                code = !code;
                cell.push_str(ch);
            }
            "|" if !code => {
                cells.push(trim_ws(&cell).to_owned());
                cell.clear();
            }
            _ => cell.push_str(ch),
        }
    }
    if escaped {
        cell.push('\\');
    }
    cells.push(trim_ws(&cell).to_owned());
    (cells.len() >= 2).then_some(cells)
}

fn cells_ascii(trimmed: &str) -> Option<Vec<String>> {
    let mut s = trimmed;
    if let Some(rest) = s.strip_prefix('|') {
        s = rest;
    }
    if let Some(rest) = s.strip_suffix('|')
        && !rest.ends_with('\\')
    {
        s = rest;
    }
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(6);
    if !bytes.contains(&b'\\') && !bytes.contains(&b'`') {
        for part in s.split('|') {
            out.push(part.trim_matches([' ', '\t']).to_owned());
        }
        return (out.len() >= 2).then_some(out);
    }
    let mut cell = String::new();
    let mut code = false;
    let mut escaped = false;
    let mut run_start = 0usize;
    for (idx, &b) in bytes.iter().enumerate() {
        if escaped {
            if b != b'|' {
                cell.push('\\');
            }
            cell.push(b as char);
            escaped = false;
            run_start = idx.saturating_add(1);
            continue;
        }
        match b {
            b'\\' => {
                if let Some(plain) = s.get(run_start..idx) {
                    cell.push_str(plain);
                }
                escaped = true;
                run_start = idx.saturating_add(1);
            }
            b'`' => {
                code = !code;
            }
            b'|' if !code => {
                if let Some(plain) = s.get(run_start..idx) {
                    cell.push_str(plain);
                }
                out.push(cell.trim_matches([' ', '\t']).to_owned());
                cell.clear();
                run_start = idx.saturating_add(1);
            }
            _ => {}
        }
    }
    if let Some(plain) = s.get(run_start..) {
        cell.push_str(plain);
    }
    if escaped {
        cell.push('\\');
    }
    out.push(cell.trim_matches([' ', '\t']).to_owned());
    (out.len() >= 2).then_some(out)
}

/// The delimiter row (`|---|:---:|--:|`) for `columns` columns: each column's alignment.
pub fn delimiter(line: &str, columns: usize) -> Option<Vec<Alignment>> {
    if !line.as_bytes().contains(&b'|') || !line.as_bytes().contains(&b'-') {
        return None;
    }
    let trimmed = trim_ws(line);
    if is_ascii_single_graphemes(trimmed)
        && !trimmed.as_bytes().contains(&b'\\')
        && !trimmed.as_bytes().contains(&b'`')
    {
        let mut s = trimmed;
        if let Some(rest) = s.strip_prefix('|') {
            s = rest;
        }
        if let Some(rest) = s.strip_suffix('|') {
            s = rest;
        }
        let mut out = Vec::with_capacity(columns);
        for part in s.split('|') {
            let cell = part.trim_matches([' ', '\t']);
            let left = cell.starts_with(':');
            let right = cell.ends_with(':');
            let dashes = cell.trim_matches(':');
            if dashes.is_empty() || !dashes.bytes().all(|b| b == b'-') {
                return None;
            }
            out.push(match (left, right) {
                (true, true) => Alignment::Center,
                (_, true) => Alignment::Trailing,
                _ => Alignment::Leading,
            });
        }
        return (out.len() == columns && columns >= 2).then_some(out);
    }
    let cells = cells(line)?;
    if cells.len() != columns {
        return None;
    }
    let mut out = Vec::with_capacity(columns);
    for cell in &cells {
        let left = cell.starts_with(':');
        let right = cell.ends_with(':');
        let dashes = cell.trim_matches(':');
        if dashes.is_empty() || !dashes.bytes().all(|b| b == b'-') {
            return None;
        }
        out.push(match (left, right) {
            (true, true) => Alignment::Center,
            (_, true) => Alignment::Trailing,
            _ => Alignment::Leading,
        });
    }
    Some(out)
}

fn fit(mut cells: Vec<String>, count: usize) -> Vec<String> {
    cells.resize(count, String::new());
    cells
}

/// A picture a cell names: `![alt](source)`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Image {
    pub alt: String,
    pub source: String,
}

/// A table cell's Markdown as the card shows it: the text without emphasis and code marks, its
/// links' titles in place, the links it carries and the pictures it names.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Cell {
    pub text: String,
    /// `(location, length)` in `text`'s UTF-16 code units of each `**bold**` run.
    pub bold: Vec<(usize, usize)>,
    /// Each link as Foundation's `URL(string:)` writes it back (`absoluteString`).
    pub links: Vec<String>,
    /// The pictures, in the cell's order (their syntax is not in `text`).
    pub images: Vec<Image>,
}

/// The first index at or after `from` of `target` in `chars`.
fn find(chars: &[&str], from: usize, target: &str) -> Option<usize> {
    chars.get(from..)?.iter().position(|c| *c == target).map(|p| p.saturating_add(from))
}

#[inline]
fn find_byte(bytes: &[u8], from: usize, target: u8) -> Option<usize> {
    bytes.get(from..)?.iter().position(|&b| b == target).map(|p| p.saturating_add(from))
}

/// Concatenates `source` graphemes with leading/trailing `' '`, `'<'`, `'>'` stripped in a
/// single allocation.
fn concat_trimmed_source(source: &[&str]) -> String {
    let mut start = 0usize;
    let mut end = source.len();
    while let Some(&g) = source.get(start) {
        if matches!(g, " " | "<" | ">") {
            start = start.saturating_add(1);
        } else {
            break;
        }
    }
    while end > start {
        let prev = end.saturating_sub(1);
        if matches!(source.get(prev).copied(), Some(" " | "<" | ">")) {
            end = prev;
        } else {
            break;
        }
    }
    let slice = source.get(start..end).unwrap_or_default();
    let cap: usize = slice.iter().fold(0usize, |acc, g| acc.saturating_add(g.len()));
    let mut out = String::with_capacity(cap);
    for &g in slice {
        out.push_str(g);
    }
    // Edge case: a combining grapheme starting/ending with space/`<`/`>` (never happens for ASCII
    // delimiters unless followed by a combining mark, in which case `trim_matches` is a no-op on
    // the trailing mark). Match `trim_matches([' ', '<', '>'])` exactly if any outer char matches.
    let trimmed = out.trim_matches([' ', '<', '>']);
    if trimmed.len() == out.len() { out } else { trimmed.to_owned() }
}

/// Parses one cell's Markdown (Swift `HomeTableCell(markdown:)`).
pub fn cell(markdown: &str) -> Cell {
    if is_ascii_single_graphemes(markdown) {
        return cell_ascii(markdown);
    }
    let chars = graphemes(markdown);
    let mut text = String::with_capacity(markdown.len());
    let mut len16 = 0usize;
    let mut bold = Vec::new();
    let mut links: Vec<String> = Vec::new();
    let mut images = Vec::new();
    let mut bold_start: Option<usize> = None;
    let mut no_rbracket = false;
    let mut no_rparen = false;
    let push = |text: &mut String, len16: &mut usize, s: &str| {
        text.push_str(s);
        *len16 = len16.saturating_add(s.encode_utf16().count());
    };
    let mut i = 0;
    while let Some(&ch) = chars.get(i) {
        if (ch == "*" || ch == "_") && chars.get(i.saturating_add(1)) == Some(&ch) {
            match bold_start.take() {
                Some(start) => bold.push((start, len16.saturating_sub(start))),
                None => bold_start = Some(len16),
            }
            i = i.saturating_add(2);
            continue;
        }
        if ch == "`" {
            i = i.saturating_add(1);
            continue;
        }
        // ![alt](source): a picture; not text.
        if ch == "!" && chars.get(i.saturating_add(1)) == Some(&"[") && !no_rbracket && !no_rparen {
            match find(&chars, i.saturating_add(2), "]") {
                None => no_rbracket = true,
                Some(close) if chars.get(close.saturating_add(1)) == Some(&"(") => {
                    match find(&chars, close.saturating_add(2), ")") {
                        None => no_rparen = true,
                        Some(end) => {
                            if let (Some(alt), Some(source)) = (
                                chars.get(i.saturating_add(2)..close),
                                chars.get(close.saturating_add(2)..end),
                            ) {
                                let alt = alt.concat();
                                let source = concat_trimmed_source(source);
                                images.push(Image { alt, source });
                                i = end.saturating_add(1);
                                continue;
                            }
                        }
                    }
                }
                _ => {}
            }
        }
        // [title](url)
        if ch == "[" && !no_rbracket && !no_rparen {
            match find(&chars, i.saturating_add(1), "]") {
                None => no_rbracket = true,
                Some(close) if chars.get(close.saturating_add(1)) == Some(&"(") => {
                    match find(&chars, close.saturating_add(2), ")") {
                        None => no_rparen = true,
                        Some(end) => {
                            if let (Some(title), Some(target)) = (
                                chars.get(i.saturating_add(1)..close),
                                chars.get(close.saturating_add(2)..end),
                            ) && let Some(url) = url_with_scheme(&target.concat())
                            {
                                for &g in title {
                                    push(&mut text, &mut len16, g);
                                }
                                links.push(url);
                                i = end.saturating_add(1);
                                continue;
                            }
                        }
                    }
                }
                _ => {}
            }
        }
        push(&mut text, &mut len16, ch);
        i = i.saturating_add(1);
    }
    // A bare link (`https://…`) counts too.
    if text.contains("https://") {
        for word in split_graphemes(&text, |g| g == " " || g == "," || g == ";") {
            let w = word.trim_matches(['(', ')', '<', '>', '.']);
            if w.starts_with("https://")
                && let Some(url) = url_with_scheme(w)
                && !links.contains(&url)
            {
                links.push(url);
            }
        }
    }
    Cell { text: trim_ws(&text).to_owned(), bold, links, images }
}

fn cell_ascii(markdown: &str) -> Cell {
    let bytes = markdown.as_bytes();
    let has_syntax = bytes.iter().any(|&b| matches!(b, b'*' | b'_' | b'`' | b'!' | b'['));
    if !has_syntax {
        let mut links = Vec::new();
        if markdown.contains("https://") {
            collect_bare_links_ascii(markdown, &mut links);
        }
        return Cell {
            text: markdown.trim_matches([' ', '\t']).to_owned(),
            bold: Vec::new(),
            links,
            images: Vec::new(),
        };
    }

    let mut text = String::with_capacity(markdown.len());
    let mut bold = Vec::new();
    let mut links: Vec<String> = Vec::new();
    let mut images = Vec::new();
    let mut bold_start: Option<usize> = None;
    let mut no_rbracket = false;
    let mut no_rparen = false;
    let mut i = 0usize;
    while let Some(&b) = bytes.get(i) {
        if !matches!(b, b'*' | b'_' | b'`' | b'!' | b'[') {
            let start = i;
            i = i.saturating_add(1);
            while let Some(&nb) = bytes.get(i) {
                if matches!(nb, b'*' | b'_' | b'`' | b'!' | b'[') {
                    break;
                }
                i = i.saturating_add(1);
            }
            if let Some(plain) = markdown.get(start..i) {
                text.push_str(plain);
            }
            continue;
        }
        if (b == b'*' || b == b'_') && bytes.get(i.saturating_add(1)) == Some(&b) {
            let len16 = text.len();
            match bold_start.take() {
                Some(start) => bold.push((start, len16.saturating_sub(start))),
                None => bold_start = Some(len16),
            }
            i = i.saturating_add(2);
            continue;
        }
        if b == b'`' {
            i = i.saturating_add(1);
            continue;
        }
        if b == b'!' && bytes.get(i.saturating_add(1)) == Some(&b'[') && !no_rbracket && !no_rparen
        {
            match find_byte(bytes, i.saturating_add(2), b']') {
                None => no_rbracket = true,
                Some(close) if bytes.get(close.saturating_add(1)) == Some(&b'(') => {
                    match find_byte(bytes, close.saturating_add(2), b')') {
                        None => no_rparen = true,
                        Some(end) => {
                            if let (Some(alt), Some(source)) = (
                                markdown.get(i.saturating_add(2)..close),
                                markdown.get(close.saturating_add(2)..end),
                            ) {
                                images.push(Image {
                                    alt: alt.to_owned(),
                                    source: source.trim_matches([' ', '<', '>']).to_owned(),
                                });
                                i = end.saturating_add(1);
                                continue;
                            }
                        }
                    }
                }
                _ => {}
            }
        }
        if b == b'[' && !no_rbracket && !no_rparen {
            match find_byte(bytes, i.saturating_add(1), b']') {
                None => no_rbracket = true,
                Some(close) if bytes.get(close.saturating_add(1)) == Some(&b'(') => {
                    match find_byte(bytes, close.saturating_add(2), b')') {
                        None => no_rparen = true,
                        Some(end) => {
                            if let (Some(title), Some(target)) = (
                                markdown.get(i.saturating_add(1)..close),
                                markdown.get(close.saturating_add(2)..end),
                            ) && let Some(url) = url_with_scheme(target)
                            {
                                text.push_str(title);
                                links.push(url);
                                i = end.saturating_add(1);
                                continue;
                            }
                        }
                    }
                }
                _ => {}
            }
        }
        text.push(b as char);
        i = i.saturating_add(1);
    }
    if text.contains("https://") {
        collect_bare_links_ascii(&text, &mut links);
    }
    let trimmed = text.trim_matches([' ', '\t']);
    let final_text = if trimmed.len() == text.len() { text } else { trimmed.to_owned() };
    Cell { text: final_text, bold, links, images }
}

/// Lightweight cell parse for [`plan_card`]: extracts only plain text and
/// links without allocating bold ranges or image records.
pub(super) struct PlanCell {
    pub(super) text: String,
    pub(super) links: Vec<String>,
}

pub(super) fn cell_for_plan(markdown: &str) -> PlanCell {
    if !is_ascii_single_graphemes(markdown) {
        let parsed = cell(markdown);
        return PlanCell { text: parsed.text, links: parsed.links };
    }
    let bytes = markdown.as_bytes();
    let has_syntax = bytes.iter().any(|&b| matches!(b, b'*' | b'_' | b'`' | b'!' | b'['));
    if !has_syntax {
        let mut links = Vec::new();
        if markdown.contains("https://") {
            collect_bare_links_ascii(markdown, &mut links);
        }
        return PlanCell { text: markdown.trim_matches([' ', '\t']).to_owned(), links };
    }
    let mut text = String::with_capacity(markdown.len());
    let mut links: Vec<String> = Vec::new();
    let mut no_rbracket = false;
    let mut no_rparen = false;
    let mut i = 0usize;
    while let Some(&b) = bytes.get(i) {
        if !matches!(b, b'*' | b'_' | b'`' | b'!' | b'[') {
            let start = i;
            i = i.saturating_add(1);
            while let Some(&nb) = bytes.get(i) {
                if matches!(nb, b'*' | b'_' | b'`' | b'!' | b'[') {
                    break;
                }
                i = i.saturating_add(1);
            }
            if let Some(plain) = markdown.get(start..i) {
                text.push_str(plain);
            }
            continue;
        }
        if (b == b'*' || b == b'_') && bytes.get(i.saturating_add(1)) == Some(&b) {
            i = i.saturating_add(2);
            continue;
        }
        if b == b'`' {
            i = i.saturating_add(1);
            continue;
        }
        if b == b'!' && bytes.get(i.saturating_add(1)) == Some(&b'[') && !no_rbracket && !no_rparen
        {
            match find_byte(bytes, i.saturating_add(2), b']') {
                None => no_rbracket = true,
                Some(close) if bytes.get(close.saturating_add(1)) == Some(&b'(') => {
                    match find_byte(bytes, close.saturating_add(2), b')') {
                        None => no_rparen = true,
                        Some(end) => {
                            i = end.saturating_add(1);
                            continue;
                        }
                    }
                }
                _ => {}
            }
        }
        if b == b'[' && !no_rbracket && !no_rparen {
            match find_byte(bytes, i.saturating_add(1), b']') {
                None => no_rbracket = true,
                Some(close) if bytes.get(close.saturating_add(1)) == Some(&b'(') => {
                    match find_byte(bytes, close.saturating_add(2), b')') {
                        None => no_rparen = true,
                        Some(end) => {
                            if let (Some(title), Some(target)) = (
                                markdown.get(i.saturating_add(1)..close),
                                markdown.get(close.saturating_add(2)..end),
                            ) && let Some(url) = url_with_scheme(target)
                            {
                                text.push_str(title);
                                links.push(url);
                                i = end.saturating_add(1);
                                continue;
                            }
                        }
                    }
                }
                _ => {}
            }
        }
        text.push(b as char);
        i = i.saturating_add(1);
    }
    if text.contains("https://") {
        collect_bare_links_ascii(&text, &mut links);
    }
    let trimmed = text.trim_matches([' ', '\t']);
    let final_text = if trimmed.len() == text.len() { text } else { trimmed.to_owned() };
    PlanCell { text: final_text, links }
}

fn collect_bare_links_ascii(text: &str, links: &mut Vec<String>) {
    for word in text.split([' ', ',', ';']) {
        if word.is_empty() {
            continue;
        }
        let w = word.trim_matches(['(', ')', '<', '>', '.']);
        if w.starts_with("https://")
            && let Some(url) = url_with_scheme(w)
            && !links.contains(&url)
        {
            links.push(url);
        }
    }
}

/// `s` split at the graphemes `sep` matches, empty pieces left out (Swift `split(whereSeparator:)`).
pub(super) fn split_graphemes(s: &str, sep: impl Fn(&str) -> bool) -> Vec<String> {
    let mut out = Vec::new();
    let mut piece = String::new();
    for g in s.graphemes(true) {
        if sep(g) {
            if !piece.is_empty() {
                out.push(std::mem::take(&mut piece));
            }
        } else {
            piece.push_str(g);
        }
    }
    if !piece.is_empty() {
        out.push(piece);
    }
    out
}

/// Counts non-empty segments separated by `" "` (matching `split_graphemes(s, |g| g == " ").len()`).
pub(super) fn count_space_words(s: &str) -> usize {
    if is_ascii_single_graphemes(s) {
        return s.split(' ').filter(|p| !p.is_empty()).count();
    }
    let mut count = 0usize;
    let mut in_word = false;
    for g in s.graphemes(true) {
        if g == " " {
            in_word = false;
        } else if !in_word {
            in_word = true;
            count = count.saturating_add(1);
        }
    }
    count
}

const HEX_UPPER: &[u8; 16] = b"0123456789ABCDEF";

#[inline]
fn hex_upper(nibble: u8) -> char {
    char::from(HEX_UPPER.get(usize::from(nibble & 0x0f)).copied().unwrap_or(b'0'))
}

const URL_KEEP_LUT: [u8; 256] = [
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 1, 0, 1, 1, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 1, 0, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 1, 0, 1,
    0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 1, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
];

#[inline]
fn is_url_keep_byte(raw: &[u8], i: usize, b: u8) -> bool {
    URL_KEEP_LUT.get(usize::from(b)).copied().unwrap_or(0) != 0
        || (b == b'%'
            && raw.get(i.saturating_add(1)).is_some_and(u8::is_ascii_hexdigit)
            && raw.get(i.saturating_add(2)).is_some_and(u8::is_ascii_hexdigit))
}

/// `target` as Foundation's `URL(string:)` (macOS 14 and later, which percent-encodes characters a
/// URL cannot hold) writes it back, when it parses and has a scheme; `None` otherwise.
fn url_with_scheme(target: &str) -> Option<String> {
    let (scheme, _) = target.split_once(':')?;
    let mut bytes = scheme.bytes();
    if !bytes.next()?.is_ascii_alphabetic()
        || !bytes.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
    {
        return None;
    }
    let raw = target.as_bytes();
    if raw.iter().enumerate().all(|(i, &b)| is_url_keep_byte(raw, i, b)) {
        return Some(target.to_owned());
    }
    let mut out = String::with_capacity(target.len().saturating_add(6));
    for (i, &b) in raw.iter().enumerate() {
        if is_url_keep_byte(raw, i, b) {
            out.push(b as char);
        } else {
            out.push('%');
            out.push(hex_upper(b >> 4));
            out.push(hex_upper(b & 15));
        }
    }
    Some(out)
}

/// The attachment hashes `text`'s tables show in their cells (each draws there, not again below
/// the text), in sorted order.
pub fn attachment_hashes(text: &str) -> Vec<String> {
    if !text.contains(ATTACHMENT_SCHEME) {
        return Vec::new();
    }
    let mut out = std::collections::BTreeSet::new();
    for segment in segments(text) {
        let Segment::Table { table, .. } = segment else { continue };
        for c in table.cells() {
            if !c.contains(ATTACHMENT_SCHEME) {
                continue;
            }
            for image in cell(c).images {
                if let Some(hash) = image.source.strip_prefix(ATTACHMENT_SCHEME) {
                    out.insert(hash.to_owned());
                }
            }
        }
    }
    out.into_iter().collect()
}
