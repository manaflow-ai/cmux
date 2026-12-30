//! "Import from this .env": the names and values a `.env` file sets, read without running anything.
//!
//! Accepted lines: `NAME=value`, `export NAME=value`, single-quoted (literal), double-quoted (with `\n`, `\t`, `\"`,
//! `\\` escapes, and a value that spans lines), unquoted (a ` #` comment ends it, surrounding spaces trimmed).
//! Blank lines and `#` comments are skipped. A line that is none of these is reported by its line number only, never
//! its text, since it may hold a value. `${OTHER}` is kept literally: nothing is expanded.

use std::collections::HashMap;
use zeroize::Zeroizing;

/// One entry of the file. `value` is wiped when dropped and never printed.
pub struct Entry {
    pub name: String,
    pub value: Zeroizing<String>,
    /// The 1-based line the entry starts on.
    pub line: usize,
}

impl std::fmt::Debug for Entry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Entry({} line {} {})", self.name, self.line, crate::mask(&self.value))
    }
}

/// What a read found: the entries in file order (a name set twice keeps its last value, at its first place), and
/// the lines it could not read.
#[derive(Debug, Default)]
pub struct Parsed {
    pub entries: Vec<Entry>,
    pub skipped_lines: Vec<usize>,
}

fn is_name(name: &str) -> bool {
    let mut bytes = name.bytes();
    bytes.next().is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
        && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_')
        && name.len() <= 128
}

pub fn parse(text: &str) -> Parsed {
    const MAP_THRESHOLD: usize = 16;

    let mut out = Parsed::default();
    let mut small_names: [&str; MAP_THRESHOLD] = [""; MAP_THRESHOLD];
    let mut index_by_name: Option<HashMap<&str, usize>> = None;
    let mut lines = text.lines().enumerate();
    while let Some((idx, raw)) = lines.next() {
        let number = idx.saturating_add(1);
        let line = raw.trim_start();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let line = line.strip_prefix("export ").map(str::trim_start).unwrap_or(line);
        let Some((name, rest)) = line.split_once('=') else {
            out.skipped_lines.push(number);
            continue;
        };
        let name = name.trim_end();
        if !is_name(name) {
            out.skipped_lines.push(number);
            continue;
        }
        let rest = rest.trim_start();
        let value = if let Some(body) = rest.strip_prefix('\'') {
            match body.find('\'') {
                Some(end) => Zeroizing::new(body.get(..end).unwrap_or_default().to_owned()),
                None => {
                    out.skipped_lines.push(number);
                    continue;
                }
            }
        } else if let Some(body) = rest.strip_prefix('"') {
            // A double-quoted value may span lines until its closing quote.
            let mut escaped = false;
            if let Some(end) = closing_quote_from(body.as_bytes(), 0, &mut escaped) {
                unescape(body.get(..end).unwrap_or_default())
            } else {
                let mut joined = Zeroizing::new(body.to_owned());
                let mut closed = None;
                for (_, next_line) in lines.by_ref() {
                    let scan_from = joined.len();
                    joined.push('\n');
                    joined.push_str(next_line);
                    closed = closing_quote_from(joined.as_bytes(), scan_from, &mut escaped);
                    if closed.is_some() {
                        break;
                    }
                }
                match closed {
                    Some(end) => unescape(joined.get(..end).unwrap_or_default()),
                    None => {
                        out.skipped_lines.push(number);
                        continue;
                    }
                }
            }
        } else {
            let end = find_inline_comment(rest).unwrap_or(rest.len());
            Zeroizing::new(rest.get(..end).unwrap_or_default().trim_end().to_owned())
        };

        let existing_idx = if let Some(map) = &index_by_name {
            map.get(name).copied()
        } else {
            out.entries.iter().position(|e| e.name == name)
        };
        if let Some(pos) = existing_idx {
            if let Some(existing) = out.entries.get_mut(pos) {
                existing.value = value;
            }
        } else {
            let new_idx = out.entries.len();
            if let Some(map) = &mut index_by_name {
                map.insert(name, new_idx);
            } else if let Some(slot) = small_names.get_mut(new_idx) {
                *slot = name;
            } else {
                let mut map = HashMap::with_capacity(MAP_THRESHOLD.saturating_mul(2));
                for (i, &prev) in small_names.iter().enumerate() {
                    map.insert(prev, i);
                }
                map.insert(name, new_idx);
                index_by_name = Some(map);
            }
            out.entries.push(Entry { name: name.to_owned(), value, line: number });
        }
    }
    out
}

/// The byte index of the first unescaped `"`.
/// Scans from `start` while carrying escape state across lines.
fn closing_quote_from(bytes: &[u8], start: usize, escaped: &mut bool) -> Option<usize> {
    let tail = bytes.get(start..)?;
    for (offset, &b) in tail.iter().enumerate() {
        match b {
            b'\\' if !*escaped => *escaped = true,
            b'"' if !*escaped => return start.checked_add(offset),
            _ => *escaped = false,
        }
    }
    None
}

fn unescape(s: &str) -> Zeroizing<String> {
    if !s.as_bytes().contains(&b'\\') {
        return Zeroizing::new(s.to_owned());
    }
    let mut out = Zeroizing::new(String::with_capacity(s.len()));
    let bytes = s.as_bytes();
    let mut chunk_start = 0usize;
    let mut i = 0usize;
    while let Some(&b) = bytes.get(i) {
        if b != b'\\' {
            i = i.saturating_add(1);
            continue;
        }
        out.push_str(s.get(chunk_start..i).unwrap_or_default());
        let next_pos = i.saturating_add(1);
        match s.get(next_pos..).and_then(|tail| tail.chars().next()) {
            Some('n') => {
                out.push('\n');
                i = next_pos.saturating_add(1);
            }
            Some('t') => {
                out.push('\t');
                i = next_pos.saturating_add(1);
            }
            Some('r') => {
                out.push('\r');
                i = next_pos.saturating_add(1);
            }
            Some(other) => {
                out.push(other);
                i = next_pos.saturating_add(other.len_utf8());
            }
            None => {
                out.push('\\');
                i = next_pos;
            }
        }
        chunk_start = i;
    }
    out.push_str(s.get(chunk_start..).unwrap_or_default());
    out
}

/// Byte index of the first ` #` inline comment marker, scanning for `#` first.
#[inline]
fn find_inline_comment(s: &str) -> Option<usize> {
    let bytes = s.as_bytes();
    for (i, &b) in bytes.iter().enumerate() {
        if b == b'#' && i > 0 && bytes.get(i.saturating_sub(1)) == Some(&b' ') {
            return Some(i.saturating_sub(1));
        }
    }
    None
}
