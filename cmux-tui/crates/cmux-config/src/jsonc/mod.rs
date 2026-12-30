//! JSON with comments, the cmux.json authoring format: `//` and `/* */`
//! comments and trailing commas are allowed. Reads strip them; writes edit
//! the source text in place so comments, key order and formatting the user
//! wrote survive (port of Swift `JSONC`).

mod array;
mod edit;
mod lex;
mod tree;

use std::borrow::Cow;
use std::fmt;

use serde_json::Value;

use crate::value::canonical_in_place;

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

/// Borrows `source` without allocation when it contains no BOM, comments, or
/// trailing commas; otherwise strips them in bulk spans into a single UTF-8
/// `String`.
fn strip_cow(source: &str) -> Result<Cow<'_, str>, JsoncError> {
    let bytes = source.as_bytes();
    let start = lex::body_start(bytes);
    let mut output: Option<Vec<u8>> = None;
    let mut chunk_start = start;
    let mut index = start;

    while let Some(rest) = bytes.get(index..) {
        let Some(rel) = rest.iter().position(|&b| b == b'"' || b == b'/' || b == b',') else {
            break;
        };
        index = index.saturating_add(rel);
        match bytes.get(index) {
            Some(b'"') => {
                index = lex::string_end(bytes, index)?;
            }
            Some(b'/') => {
                if lex::is_comment_start(bytes, index) {
                    let end = lex::comment_end(bytes, index)?;
                    let buf = output.get_or_insert_with(|| Vec::with_capacity(bytes.len()));
                    buf.extend_from_slice(bytes.get(chunk_start..index).unwrap_or_default());
                    for &b in bytes.get(index..end).unwrap_or_default() {
                        if b == b'\n' {
                            buf.push(b'\n');
                        }
                    }
                    index = end;
                    chunk_start = end;
                } else {
                    index = index.saturating_add(1);
                }
            }
            Some(b',') => {
                let next_pos = index.saturating_add(1);
                let next = lex::skip_trivia(bytes, next_pos)?;
                if matches!(bytes.get(next), Some(b'}' | b']')) {
                    let buf = output.get_or_insert_with(|| Vec::with_capacity(bytes.len()));
                    buf.extend_from_slice(bytes.get(chunk_start..index).unwrap_or_default());
                    chunk_start = next_pos;
                }
                index = next_pos;
            }
            _ => break,
        }
    }

    match output {
        None => Ok(Cow::Borrowed(source.get(start..).unwrap_or(source))),
        Some(mut buf) => {
            buf.extend_from_slice(bytes.get(chunk_start..).unwrap_or_default());
            // `source` is valid UTF-8 and we only drop ASCII BOM, comments, and `,`.
            Ok(Cow::Owned(String::from_utf8(buf).unwrap_or_default()))
        }
    }
}

/// Strict JSON text for `source`: comments removed (their newlines kept, so
/// error positions stay meaningful), trailing commas dropped, a leading BOM
/// dropped. String contents are untouched.
pub fn strip(source: &str) -> Result<String, JsoncError> {
    strip_cow(source).map(Cow::into_owned)
}

/// Parses JSONC text. An empty or comment-only document is an empty object.
/// Numbers come back in canonical form (`value::canonical`).
pub fn parse(source: &str) -> Result<Value, JsoncError> {
    let strict = strip_cow(source)?;
    if strict.trim().is_empty() {
        return Ok(Value::Object(serde_json::Map::new()));
    }
    let mut parsed = serde_json::from_str::<Value>(&strict)
        .map_err(|error| JsoncError::Json(error.to_string()))?;
    canonical_in_place(&mut parsed);
    Ok(parsed)
}

/// UTF-8 byte offset of the opening quote of the key of the member at
/// `path` (the last member of a repeated key); `None` when `source` does not
/// parse or has no such member (Swift `JSONC.position(of:in:)`).
pub fn member_start(source: &str, path: &[String]) -> Option<usize> {
    tree::find_member_start(source.as_bytes(), path)
}

/// `source` with the value at `path` set to `value`, creating intermediate
/// objects as needed. Everything outside the edited value is preserved byte
/// for byte.
pub fn set(source: &str, path: &[String], value: &Value) -> Result<String, JsoncError> {
    edit::set(source, path, value)
}

/// `source` with the member at `path` removed. Unchanged when absent.
pub fn remove(source: &str, path: &[String]) -> Result<String, JsoncError> {
    edit::remove(source, path)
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
