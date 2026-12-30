//! Minimal JSONC structure tree for the comment-preserving editor: objects
//! record their members' byte spans, everything else is just an extent.

use std::borrow::Cow;

use super::JsoncError;
use super::lex::{body_start, is_delimiter, skip_trivia, string_end};

pub(super) struct Member<'a> {
    pub key: Cow<'a, str>,
    pub key_start: usize,
    pub value_start: usize,
    pub value_end: usize,
    pub node: Node<'a>,
    /// Offset of the comma that follows the value, if any.
    pub comma_after: Option<usize>,
}

pub(super) struct ObjectNode<'a> {
    pub open: usize,
    pub members: Vec<Member<'a>>,
}

pub(super) enum Node<'a> {
    Object(ObjectNode<'a>),
    Scalar,
}

/// The root node, or `None` for an empty or comment-only document.
pub(super) fn parse_root(bytes: &[u8]) -> Result<Option<Node<'_>>, JsoncError> {
    let index = skip_trivia(bytes, body_start(bytes))?;
    if index >= bytes.len() {
        return Ok(None);
    }
    let (node, end) = parse_value(bytes, index)?;
    if skip_trivia(bytes, end)? != bytes.len() {
        return Err(JsoncError::Malformed { offset: end });
    }
    Ok(Some(node))
}

/// Zero-allocation byte-offset lookup for the opening quote of the last member
/// at `path`, validating the entire JSONC document identically to [`parse_root`].
pub(super) fn find_member_start(bytes: &[u8], path: &[String]) -> Option<usize> {
    let (first_key, rest) = path.split_first()?;
    let index = skip_trivia(bytes, body_start(bytes)).ok()?;
    if bytes.get(index) != Some(&b'{') {
        return None;
    }
    let (end, first_match) = scan_object_for_key(bytes, index, first_key).ok()?;
    if skip_trivia(bytes, end).ok()? != bytes.len() {
        return None;
    }
    let (mut key_start, mut value_start) = first_match?;
    for key in rest {
        if bytes.get(value_start) != Some(&b'{') {
            return None;
        }
        let (_, next_match) = scan_object_for_key(bytes, value_start, key).ok()?;
        let (next_key_start, next_value_start) = next_match?;
        key_start = next_key_start;
        value_start = next_value_start;
    }
    Some(key_start)
}

fn scan_object_for_key(
    bytes: &[u8],
    open: usize,
    target_key: &str,
) -> Result<(usize, Option<(usize, usize)>), JsoncError> {
    let mut index = skip_trivia(bytes, open.saturating_add(1))?;
    let mut last_match: Option<(usize, usize)> = None;
    loop {
        match bytes.get(index) {
            None => return Err(JsoncError::Malformed { offset: index }),
            Some(b'}') => return Ok((index.saturating_add(1), last_match)),
            Some(b'"') => {}
            Some(_) => return Err(JsoncError::Malformed { offset: index }),
        }
        let key_end = string_end(bytes, index)?;
        let raw_key = bytes.get(index..key_end).unwrap_or_default();
        let matched = key_matches(raw_key, target_key);
        let mut cursor = skip_trivia(bytes, key_end)?;
        if bytes.get(cursor) != Some(&b':') {
            return Err(JsoncError::Malformed { offset: cursor });
        }
        cursor = skip_trivia(bytes, cursor.saturating_add(1))?;
        let value_end = skip_value(bytes, cursor)?;
        if matched {
            last_match = Some((index, cursor));
        }
        index = skip_trivia(bytes, value_end)?;
        match bytes.get(index) {
            None => return Err(JsoncError::Malformed { offset: index }),
            Some(b',') => index = skip_trivia(bytes, index.saturating_add(1))?,
            Some(b'}') => {}
            Some(_) => return Err(JsoncError::Malformed { offset: index }),
        }
    }
}

#[inline]
fn key_matches(raw: &[u8], target: &str) -> bool {
    let inner = raw.len().checked_sub(1).and_then(|end| raw.get(1..end)).unwrap_or_default();
    if !inner.iter().any(|&b| b == b'\\' || b < 0x20) {
        return inner == target.as_bytes();
    }
    decode_json_key(raw) == target
}

fn skip_value(bytes: &[u8], start: usize) -> Result<usize, JsoncError> {
    let Some(&first) = bytes.get(start) else {
        return Err(JsoncError::Malformed { offset: start });
    };
    match first {
        b'{' => skip_object(bytes, start),
        b'[' => skip_array(bytes, start),
        b'"' => string_end(bytes, start),
        _ => {
            let tail = bytes.get(start..).unwrap_or_default();
            let len = tail.iter().take_while(|&&b| !is_delimiter(b)).count();
            if len == 0 {
                return Err(JsoncError::Malformed { offset: start });
            }
            Ok(start.saturating_add(len))
        }
    }
}

fn skip_object(bytes: &[u8], open: usize) -> Result<usize, JsoncError> {
    let mut index = skip_trivia(bytes, open.saturating_add(1))?;
    loop {
        match bytes.get(index) {
            None => return Err(JsoncError::Malformed { offset: index }),
            Some(b'}') => return Ok(index.saturating_add(1)),
            Some(b'"') => {}
            Some(_) => return Err(JsoncError::Malformed { offset: index }),
        }
        let key_end = string_end(bytes, index)?;
        let mut cursor = skip_trivia(bytes, key_end)?;
        if bytes.get(cursor) != Some(&b':') {
            return Err(JsoncError::Malformed { offset: cursor });
        }
        cursor = skip_trivia(bytes, cursor.saturating_add(1))?;
        let value_end = skip_value(bytes, cursor)?;
        index = skip_trivia(bytes, value_end)?;
        match bytes.get(index) {
            None => return Err(JsoncError::Malformed { offset: index }),
            Some(b',') => index = skip_trivia(bytes, index.saturating_add(1))?,
            Some(b'}') => {}
            Some(_) => return Err(JsoncError::Malformed { offset: index }),
        }
    }
}

fn skip_array(bytes: &[u8], start: usize) -> Result<usize, JsoncError> {
    let mut index = skip_trivia(bytes, start.saturating_add(1))?;
    if bytes.get(index) == Some(&b']') {
        return Ok(index.saturating_add(1));
    }
    loop {
        let end = skip_value(bytes, index)?;
        index = skip_trivia(bytes, end)?;
        match bytes.get(index) {
            Some(b',') => {
                index = skip_trivia(bytes, index.saturating_add(1))?;
                if bytes.get(index) == Some(&b']') {
                    return Ok(index.saturating_add(1));
                }
            }
            Some(b']') => return Ok(index.saturating_add(1)),
            _ => return Err(JsoncError::Malformed { offset: index }),
        }
    }
}

fn parse_value(bytes: &[u8], start: usize) -> Result<(Node<'_>, usize), JsoncError> {
    let Some(&first) = bytes.get(start) else {
        return Err(JsoncError::Malformed { offset: start });
    };
    match first {
        b'{' => parse_object(bytes, start),
        b'[' => Ok((Node::Scalar, skip_array(bytes, start)?)),
        b'"' => Ok((Node::Scalar, string_end(bytes, start)?)),
        _ => {
            let tail = bytes.get(start..).unwrap_or_default();
            let len = tail.iter().take_while(|&&b| !is_delimiter(b)).count();
            if len == 0 {
                return Err(JsoncError::Malformed { offset: start });
            }
            Ok((Node::Scalar, start.saturating_add(len)))
        }
    }
}

#[inline]
fn decode_json_key(raw: &[u8]) -> Cow<'_, str> {
    let inner = raw.len().checked_sub(1).and_then(|end| raw.get(1..end)).unwrap_or_default();
    // Fast path for unescaped UTF-8 keys without control characters (99.9% of keys).
    if !inner.iter().any(|&b| b == b'\\' || b < 0x20)
        && let Ok(text) = std::str::from_utf8(inner)
    {
        return Cow::Borrowed(text);
    }
    let key_text = String::from_utf8_lossy(raw);
    Cow::Owned(serde_json::from_str::<String>(&key_text).unwrap_or_default())
}

fn parse_object(bytes: &[u8], open: usize) -> Result<(Node<'_>, usize), JsoncError> {
    let mut members = Vec::new();
    let mut index = skip_trivia(bytes, open.saturating_add(1))?;
    // Every pass consumes input of a finite in-memory buffer.
    loop {
        match bytes.get(index) {
            None => return Err(JsoncError::Malformed { offset: index }),
            Some(b'}') => {
                return Ok((Node::Object(ObjectNode { open, members }), index.saturating_add(1)));
            }
            Some(b'"') => {}
            Some(_) => return Err(JsoncError::Malformed { offset: index }),
        }
        let key_end = string_end(bytes, index)?;
        let key = decode_json_key(bytes.get(index..key_end).unwrap_or_default());
        let mut cursor = skip_trivia(bytes, key_end)?;
        if bytes.get(cursor) != Some(&b':') {
            return Err(JsoncError::Malformed { offset: cursor });
        }
        cursor = skip_trivia(bytes, cursor.saturating_add(1))?;
        let (node, value_end) = parse_value(bytes, cursor)?;
        let mut member = Member {
            key,
            key_start: index,
            value_start: cursor,
            value_end,
            node,
            comma_after: None,
        };
        index = skip_trivia(bytes, value_end)?;
        match bytes.get(index) {
            None => return Err(JsoncError::Malformed { offset: index }),
            Some(b',') => {
                member.comma_after = Some(index);
                index = skip_trivia(bytes, index.saturating_add(1))?;
            }
            Some(b'}') => {}
            Some(_) => return Err(JsoncError::Malformed { offset: index }),
        }
        members.push(member);
    }
}
