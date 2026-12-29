//! Edits of a root array (keybindings.json): element spans, append, remove
//! and replace, with comments and formatting outside the edited element
//! preserved byte for byte.

use serde_json::Value;

use super::JsoncError;
use super::lex::{
    body_start, line_end_if_blank, line_indent, line_start_if_blank, same_line_trivia_end,
    skip_trivia, string_end,
};

/// One element of the root array: its value span and the comma after it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Element {
    pub start: usize,
    pub end: usize,
    pub comma_after: Option<usize>,
}

pub(super) struct RootArray {
    pub open: usize,
    pub close: usize,
    pub elements: Vec<Element>,
}

/// The root array, or `None` for an empty or comment-only document.
pub(super) fn root_array(bytes: &[u8]) -> Result<Option<RootArray>, JsoncError> {
    let open = skip_trivia(bytes, body_start(bytes))?;
    let Some(&open_byte) = bytes.get(open) else {
        return Ok(None);
    };
    if open_byte != b'[' {
        return Err(JsoncError::Malformed { offset: open });
    }
    let mut elements = Vec::new();
    let mut index = skip_trivia(bytes, open.saturating_add(1))?;
    while bytes.get(index) != Some(&b']') {
        let end = value_end(bytes, index)?;
        if end == index {
            // An empty element (`[,]`) is not JSON.
            return Err(JsoncError::Malformed { offset: index });
        }
        let after = skip_trivia(bytes, end)?;
        let comma_after = (bytes.get(after) == Some(&b',')).then_some(after);
        elements.push(Element { start: index, end, comma_after });
        index = skip_trivia(bytes, comma_after.map_or(after, |comma| comma.saturating_add(1)))?;
        if comma_after.is_none() && bytes.get(index) != Some(&b']') {
            return Err(JsoncError::Malformed { offset: index });
        }
    }
    let after_close = index.saturating_add(1);
    if skip_trivia(bytes, after_close)? != bytes.len() {
        return Err(JsoncError::Malformed { offset: after_close });
    }
    Ok(Some(RootArray { open, close: index, elements }))
}

/// The end of the value that starts at `start`: nested brackets are
/// balanced, strings and comments skipped.
fn value_end(bytes: &[u8], start: usize) -> Result<usize, JsoncError> {
    let mut depth = 0usize;
    let mut index = start;
    while let Some(&byte) = bytes.get(index) {
        match byte {
            b'"' => index = string_end(bytes, index)?,
            b'{' | b'[' => {
                depth = depth.saturating_add(1);
                index = index.saturating_add(1);
            }
            b'}' | b']' if depth == 0 => return Ok(index),
            b'}' | b']' => {
                depth = depth.saturating_sub(1);
                index = index.saturating_add(1);
                if depth == 0 {
                    return Ok(index);
                }
            }
            b',' if depth == 0 => return Ok(index),
            b'/' if super::lex::is_comment_start(bytes, index) => {
                if depth == 0 {
                    return Ok(index);
                }
                index = super::lex::comment_end(bytes, index)?;
            }
            b' ' | b'\t' | b'\n' | b'\r' if depth == 0 => return Ok(index),
            _ => index = index.saturating_add(1),
        }
    }
    if depth == 0 { Ok(index) } else { Err(JsoncError::Malformed { offset: index }) }
}

fn render(value: &Value, indent: &str) -> String {
    let text = serde_json::to_string_pretty(value).unwrap_or_else(|_| "null".into());
    text.replace('\n', &format!("\n{indent}"))
}

/// `source` with `value` appended to the root array. An empty or
/// comment-only document keeps its text and gets a one-element array after
/// it; an empty array keeps the comments inside it.
pub(super) fn append(source: &str, value: &Value) -> Result<String, JsoncError> {
    let bytes = source.as_bytes();
    let Some(array) = root_array(bytes)? else {
        let separator = if source.is_empty() || source.ends_with('\n') { "" } else { "\n" };
        return Ok(format!("{source}{separator}[\n  {}\n]\n", render(value, "  ")));
    };
    let Some(last) = array.elements.last() else {
        let indent = line_indent(bytes, array.open) + "  ";
        let at = line_start_if_blank(bytes, array.close);
        if at == 0 || bytes.get(at.saturating_sub(1)) == Some(&b'\n') {
            // `]` starts its line: the entry goes on the line before it.
            let insert = format!("{indent}{}\n", render(value, &indent));
            return Ok(splice(source, at, at, &insert));
        }
        let closing = line_indent(bytes, array.close);
        let insert = format!("\n{indent}{}\n{closing}", render(value, &indent));
        return Ok(splice(source, array.close, array.close, &insert));
    };
    let indent = line_indent(bytes, last.start);
    let rendered = render(value, &indent);
    match last.comma_after {
        Some(comma) => {
            let tail = same_line_trivia_end(bytes, comma.saturating_add(1));
            Ok(splice(source, tail, tail, &format!("\n{indent}{rendered}")))
        }
        None => {
            // The comma goes right after the value; a comment on its line stays there.
            let tail = same_line_trivia_end(bytes, last.end);
            let with_comma = splice(source, last.end, last.end, ",");
            let insert_at = tail.saturating_add(1);
            Ok(splice(&with_comma, insert_at, insert_at, &format!("\n{indent}{rendered}")))
        }
    }
}

/// `source` with element `index` of the root array removed.
pub(super) fn remove(source: &str, index: usize) -> Result<String, JsoncError> {
    let bytes = source.as_bytes();
    let array = root_array(bytes)?.ok_or(JsoncError::Malformed { offset: 0 })?;
    let element = *array.elements.get(index).ok_or(JsoncError::Malformed { offset: 0 })?;
    let end = match element.comma_after {
        Some(comma) => comma.saturating_add(1),
        None => element.end,
    };
    let start = line_start_if_blank(bytes, element.start);
    let end = line_end_if_blank(bytes, same_line_trivia_end(bytes, end));
    let removed = splice(source, start, end, "");
    // The last element without a comma: drop only the previous element's
    // comma byte, so a comment after it stays.
    match (element.comma_after, index.checked_sub(1).and_then(|prev| array.elements.get(prev))) {
        (None, Some(previous)) => match previous.comma_after {
            Some(comma) if comma < start => {
                Ok(splice(&removed, comma, comma.saturating_add(1), ""))
            }
            _ => Ok(removed),
        },
        _ => Ok(removed),
    }
}

/// `source` with element `index` of the root array replaced by `value`.
pub(super) fn replace(source: &str, index: usize, value: &Value) -> Result<String, JsoncError> {
    let bytes = source.as_bytes();
    let array = root_array(bytes)?.ok_or(JsoncError::Malformed { offset: 0 })?;
    let element = array.elements.get(index).ok_or(JsoncError::Malformed { offset: 0 })?;
    let indent = line_indent(bytes, element.start);
    Ok(splice(source, element.start, element.end, &render(value, &indent)))
}

fn splice(source: &str, start: usize, end: usize, insert: &str) -> String {
    let mut out = String::with_capacity(source.len().saturating_add(insert.len()));
    if let Some(head) = source.get(..start) {
        out.push_str(head);
    }
    out.push_str(insert);
    if let Some(tail) = source.get(end..) {
        out.push_str(tail);
    }
    out
}
