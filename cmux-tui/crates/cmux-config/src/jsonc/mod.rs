//! JSON with comments, the cmux.json authoring format: `//` and `/* */`
//! comments and trailing commas are allowed. Reads strip them; writes edit
//! the source text in place so comments, key order and formatting the user
//! wrote survive (port of Swift `JSONC`).

mod array;
mod edit;
mod lex;
mod tree;

use std::fmt;

use serde_json::Value;

use crate::value::canonical;

/// Why a JSONC text could not be read or edited.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum JsoncError {
    UnterminatedComment,
    UnterminatedString,
    Malformed {
        offset: usize,
    },
    /// Strict JSON parsing failed after stripping.
    Json(String),
    /// The document's root is not an object, so a key path cannot be set.
    RootIsNotObject,
    /// An edit needs at least one path component.
    EmptyPath,
}

impl fmt::Display for JsoncError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            JsoncError::UnterminatedComment => f.write_str("unterminated comment"),
            JsoncError::UnterminatedString => f.write_str("unterminated string"),
            JsoncError::Malformed { offset } => write!(f, "malformed JSON at byte {offset}"),
            JsoncError::Json(message) => f.write_str(message),
            JsoncError::RootIsNotObject => f.write_str("root is not an object"),
            JsoncError::EmptyPath => f.write_str("empty key path"),
        }
    }
}

impl std::error::Error for JsoncError {}

/// Strict JSON text for `source`: comments removed (their newlines kept, so
/// error positions stay meaningful), trailing commas dropped, a leading BOM
/// dropped. String contents are untouched.
pub fn strip(source: &str) -> Result<String, JsoncError> {
    let bytes = source.as_bytes();
    let mut output = Vec::with_capacity(bytes.len());
    let mut index = lex::body_start(bytes);
    while index < bytes.len() {
        let byte = bytes[index];
        if byte == b'"' {
            let end = lex::string_end(bytes, index)?;
            output.extend_from_slice(&bytes[index..end]);
            index = end;
        } else if lex::is_comment_start(bytes, index) {
            let end = lex::comment_end(bytes, index)?;
            output.extend(bytes[index..end].iter().filter(|b| **b == b'\n'));
            index = end;
        } else if byte == b',' {
            let next = lex::skip_trivia(bytes, index + 1)?;
            if !matches!(bytes.get(next), Some(b'}' | b']')) {
                output.push(byte);
            }
            index += 1;
        } else {
            output.push(byte);
            index += 1;
        }
    }
    Ok(String::from_utf8_lossy(&output).into_owned())
}

/// Parses JSONC text. An empty or comment-only document is an empty object.
/// Numbers come back in canonical form (`value::canonical`).
pub fn parse(source: &str) -> Result<Value, JsoncError> {
    let strict = strip(source)?;
    if strict.trim().is_empty() {
        return Ok(Value::Object(serde_json::Map::new()));
    }
    serde_json::from_str::<Value>(&strict)
        .map(canonical)
        .map_err(|error| JsoncError::Json(error.to_string()))
}

/// UTF-8 byte offset of the opening quote of the key of the member at
/// `path` (the last member of a repeated key); `None` when `source` does not
/// parse or has no such member (Swift `JSONC.position(of:in:)`).
pub fn member_start(source: &str, path: &[String]) -> Option<usize> {
    let mut node = tree::parse_root(source.as_bytes()).ok()??;
    let mut start = None;
    for key in path {
        let tree::Node::Object(object) = node else { return None };
        let member = object.members.into_iter().rev().find(|member| &member.key == key)?;
        start = Some(member.key_start);
        node = member.node;
    }
    start
}

/// `source` with the value at `path` set to `value`, creating intermediate
/// objects as needed. Everything outside the edited value is preserved byte
/// for byte.
pub fn set(source: &str, path: &[String], value: &Value) -> Result<String, JsoncError> {
    edit::set(source, path, value)
}

/// `source` with the member at `path` removed, each copy of it when its object holds it more than
/// once: the last one counts, so an earlier one left there would take its place. Unchanged when absent.
pub fn remove(source: &str, path: &[String]) -> Result<String, JsoncError> {
    let mut text = source.to_owned();
    // Each pass takes one member of a finite object out.
    loop {
        let next = edit::remove(&text, path)?;
        if next == text {
            return Ok(text);
        }
        text = next;
    }
}

/// Each member that a later member of the same name in its object replaces, at any depth: its path and
/// its value. [`parse`] does not show them.
pub fn replaced(source: &str) -> Result<Vec<(Vec<String>, Value)>, JsoncError> {
    let mut found = Vec::new();
    if let Some(tree::Node::Object(root)) = tree::parse_root(source.as_bytes())? {
        replaced_in(source, &root, &mut Vec::new(), &mut found)?;
    }
    Ok(found)
}

fn replaced_in(
    source: &str,
    object: &tree::ObjectNode,
    path: &mut Vec<String>,
    found: &mut Vec<(Vec<String>, Value)>,
) -> Result<(), JsoncError> {
    let mut later = std::collections::HashSet::new();
    for member in object.members.iter().rev() {
        path.push(member.key.clone());
        if !later.insert(member.key.as_str())
            && let Some(text) = source.get(member.value_start..member.value_end)
        {
            found.push((path.clone(), parse(text)?));
        }
        if let tree::Node::Object(child) = &member.node {
            replaced_in(source, child, path, found)?;
        }
        path.pop();
    }
    Ok(())
}

/// The value spans of the root array's elements (keybindings.json); empty
/// for an empty or comment-only document. Fails when the root is not an array.
pub fn array_spans(source: &str) -> Result<Vec<(usize, usize)>, JsoncError> {
    let array = array::root_array(source.as_bytes())?;
    Ok(array
        .map(|array| array.elements.iter().map(|element| (element.start, element.end)).collect())
        .unwrap_or_default())
}

/// `source` with `value` appended to the root array.
pub fn array_append(source: &str, value: &Value) -> Result<String, JsoncError> {
    array::append(source, value)
}

/// `source` with element `index` of the root array removed.
pub fn array_remove(source: &str, index: usize) -> Result<String, JsoncError> {
    array::remove(source, index)
}

/// `source` with element `index` of the root array replaced by `value`.
pub fn array_replace(source: &str, index: usize, value: &Value) -> Result<String, JsoncError> {
    array::replace(source, index, value)
}
