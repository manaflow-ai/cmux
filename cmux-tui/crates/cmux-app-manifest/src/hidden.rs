//! Characters that hide what code does (extensibility-DESIGN.md 12.1 item 12,
//! step 11): an app's script and its manifest strings are refused when they
//! carry one.
//!
//! - Text-direction controls (U+202A..U+202E, U+2066..U+2069) and the
//!   direction marks (U+200E, U+200F, U+061C) reorder what a reader sees
//!   without changing what a parser reads (the "Trojan Source" class).
//! - Zero-width and invisible characters (U+200B, U+2060..U+2064) and the
//!   tag and supplementary variation-selector blocks (U+E0000..U+E007F,
//!   U+E0100..U+E01EF) carry text no reader sees; an editor extension's
//!   malicious update hid its payload in them.
//!
//! Kept: U+200C and U+200D (needed by Persian, Indic scripts and emoji),
//! U+FE00..U+FE0F (an emoji's presentation), and U+FEFF in a script, where a
//! byte-order mark or a regex that strips one is ordinary. A manifest string
//! refuses U+FEFF too: it never needs one.

use serde_json::Value;

use crate::issue::{Issue, escape};

/// Where a script or a manifest string is read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Context {
    /// A script or other source file.
    Code,
    /// A string in a manifest (names, descriptions, ids, labels).
    ManifestString,
}

/// One hidden character: 1-based line and column (in characters), and its
/// code point as `U+XXXX`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Hidden {
    pub line: u32,
    pub column: u32,
    pub code_point: String,
}

impl Hidden {
    /// What it is, never the text around it.
    pub fn describe(&self) -> &'static str {
        describe(self.code_point.as_str())
    }
}

/// Whether `character` is refused in `context`.
pub fn is_hidden(character: char, context: Context) -> bool {
    match character {
        '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}' => true,
        '\u{200E}' | '\u{200F}' | '\u{061C}' => true,
        '\u{200B}' | '\u{2060}'..='\u{2064}' => true,
        '\u{E0000}'..='\u{E007F}' | '\u{E0100}'..='\u{E01EF}' => true,
        '\u{FEFF}' => context == Context::ManifestString,
        _ => false,
    }
}

/// True only when `bytes` contains a UTF-8 lead byte that can start a hidden code point:
/// - `0xD8`: U+061C
/// - `0xE2`: U+200B, U+200E, U+200F, U+202A..=U+202E, U+2060..=U+2064, U+2066..=U+2069
/// - `0xEF`: U+FEFF (ManifestString only)
/// - `0xF3`: U+E0000..=U+E007F, U+E0100..=U+E01EF
///
/// In valid UTF-8, continuation bytes are `0x80..=0xBF`, so these lead bytes cannot be missed.
#[inline]
fn may_contain_hidden(bytes: &[u8], context: Context) -> bool {
    let check_bom = context == Context::ManifestString;
    bytes.iter().any(|&b| matches!(b, 0xD8 | 0xE2 | 0xF3) || (check_bom && b == 0xEF))
}

/// The first hidden character in `text`, if any.
pub fn first_hidden(text: &str, context: Context) -> Option<Hidden> {
    if text.is_ascii() || !may_contain_hidden(text.as_bytes(), context) {
        return None;
    }
    for (index, line) in text.split('\n').enumerate() {
        if line.is_ascii() || !may_contain_hidden(line.as_bytes(), context) {
            continue;
        }
        for (column, character) in line.chars().enumerate() {
            if is_hidden(character, context) {
                return Some(Hidden {
                    line: u32::try_from(index).unwrap_or(u32::MAX).saturating_add(1),
                    column: u32::try_from(column).unwrap_or(u32::MAX).saturating_add(1),
                    code_point: format!("U+{:04X}", u32::from(character)),
                });
            }
        }
    }
    None
}

fn describe(code_point: &str) -> &'static str {
    match code_point {
        "U+202A" | "U+202B" | "U+202C" | "U+202D" | "U+202E" | "U+2066" | "U+2067" | "U+2068"
        | "U+2069" | "U+200E" | "U+200F" | "U+061C" => "an invisible text-direction character",
        _ => "an invisible character",
    }
}

#[derive(Clone, Copy)]
enum PathSeg<'a> {
    Key(&'a str),
    Index(usize),
}

fn format_pointer(path: &[PathSeg<'_>]) -> String {
    use std::fmt::Write as _;
    let mut out = String::with_capacity(path.len().saturating_mul(12));
    for seg in path {
        out.push('/');
        match seg {
            PathSeg::Key(key) => out.push_str(&escape(key)),
            PathSeg::Index(index) => {
                let _ = write!(out, "{index}");
            }
        }
    }
    out
}

/// Every manifest string (keys too) that carries a hidden character, one
/// issue per string, addressed by its JSON pointer. The value is never
/// quoted.
pub(crate) fn manifest_issues(manifest: &Value) -> Vec<Issue> {
    let mut out = Vec::new();
    let mut path = Vec::with_capacity(8);
    walk(manifest, &mut path, &mut out);
    out
}

fn walk<'a>(value: &'a Value, path: &mut Vec<PathSeg<'a>>, out: &mut Vec<Issue>) {
    match value {
        Value::String(text) => push(text, path, out),
        Value::Array(items) => {
            for (index, item) in items.iter().enumerate() {
                path.push(PathSeg::Index(index));
                walk(item, path, out);
                path.pop();
            }
        }
        Value::Object(map) => {
            for (key, item) in map {
                // A key is reported at its object: the pointer would carry
                // the hidden character itself.
                if let Some(hidden) = first_hidden(key, Context::ManifestString) {
                    push_hidden(hidden, path, out);
                    continue;
                }
                path.push(PathSeg::Key(key.as_str()));
                walk(item, path, out);
                path.pop();
            }
        }
        Value::Null | Value::Bool(_) | Value::Number(_) => {}
    }
}

fn push(text: &str, path: &[PathSeg<'_>], out: &mut Vec<Issue>) {
    if let Some(hidden) = first_hidden(text, Context::ManifestString) {
        push_hidden(hidden, path, out);
    }
}

fn push_hidden(hidden: Hidden, path: &[PathSeg<'_>], out: &mut Vec<Issue>) {
    out.push(Issue::error(
        format_pointer(path),
        "text.hidden",
        format!(
            "has {} ({}); what you read is not what it says",
            hidden.describe(),
            hidden.code_point
        ),
    ));
}

/// The issue for a script (`at` is the manifest pointer that names it,
/// `file` its package path) that carries a hidden character.
pub(crate) fn script_issue(at: &str, file: &str, text: &str) -> Option<Issue> {
    let hidden = first_hidden(text, Context::Code)?;
    Some(Issue::error(
        at,
        "text.hidden",
        format!(
            "{file}:{}:{} has {} ({}); what you read is not what runs",
            hidden.line,
            hidden.column,
            hidden.describe(),
            hidden.code_point
        ),
    ))
}

#[cfg(test)]
#[path = "hidden_tests.rs"]
mod tests;
