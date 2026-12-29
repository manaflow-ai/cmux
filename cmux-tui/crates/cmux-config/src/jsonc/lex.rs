//! Byte-level lexing helpers of the JSONC editor (Swift `JSONC` private helpers).

use super::JsoncError;

pub(super) const BOM: [u8; 3] = [0xEF, 0xBB, 0xBF];

pub(super) fn body_start(bytes: &[u8]) -> usize {
    if bytes.starts_with(&BOM) { 3 } else { 0 }
}

pub(super) fn is_delimiter(byte: u8) -> bool {
    matches!(byte, b',' | b'}' | b']' | b'/' | b' ' | b'\t' | b'\n' | b'\r')
}

#[inline]
fn starts_comment(bytes: &[u8], index: usize) -> bool {
    bytes.get(index) == Some(&b'/')
        && matches!(bytes.get(index.saturating_add(1)), Some(b'/' | b'*'))
}

#[inline]
pub(super) fn is_comment_start(bytes: &[u8], index: usize) -> bool {
    starts_comment(bytes, index)
}

/// Offset just past the string literal that starts at `start`.
pub(super) fn string_end(bytes: &[u8], start: usize) -> Result<usize, JsoncError> {
    let mut index = start.saturating_add(1);
    while let Some(&byte) = bytes.get(index) {
        match byte {
            b'\\' => index = index.saturating_add(2),
            b'"' => return Ok(index.saturating_add(1)),
            _ => index = index.saturating_add(1),
        }
    }
    Err(JsoncError::UnterminatedString)
}

/// Offset just past the comment that starts at `start` (a line comment ends
/// before its newline).
pub(super) fn comment_end(bytes: &[u8], start: usize) -> Result<usize, JsoncError> {
    if bytes.get(start.saturating_add(1)) == Some(&b'/') {
        let from = start.saturating_add(2);
        return Ok(bytes
            .get(from..)
            .and_then(|rest| rest.iter().position(|&b| b == b'\n'))
            .map_or(bytes.len(), |rel| from.saturating_add(rel)));
    }
    let mut index = start.saturating_add(2);
    while let Some(rest) = bytes.get(index..) {
        let Some(rel) = rest.iter().position(|&b| b == b'*') else {
            break;
        };
        let at = index.saturating_add(rel);
        if bytes.get(at.saturating_add(1)) == Some(&b'/') {
            return Ok(at.saturating_add(2));
        }
        index = at.saturating_add(1);
    }
    Err(JsoncError::UnterminatedComment)
}

/// Offset of the first byte after whitespace and comments.
pub(super) fn skip_trivia(bytes: &[u8], start: usize) -> Result<usize, JsoncError> {
    let mut index = start;
    while let Some(&byte) = bytes.get(index) {
        if matches!(byte, b' ' | b'\t' | b'\n' | b'\r') {
            index = index.saturating_add(1);
        } else if starts_comment(bytes, index) {
            index = comment_end(bytes, index)?;
        } else {
            break;
        }
    }
    Ok(index)
}

/// End of spaces and a line comment that follow `start` on the same line;
/// `start` itself when no comment follows.
pub(super) fn same_line_trivia_end(bytes: &[u8], start: usize) -> usize {
    let mut index = start;
    while let Some(&byte) = bytes.get(index) {
        if byte == b' ' || byte == b'\t' {
            index = index.saturating_add(1);
        } else if byte == b'/' && bytes.get(index.saturating_add(1)) == Some(&b'/') {
            let from = index.saturating_add(2);
            return bytes
                .get(from..)
                .and_then(|rest| rest.iter().position(|&b| b == b'\n'))
                .map_or(bytes.len(), |rel| from.saturating_add(rel));
        } else {
            break;
        }
    }
    start
}

/// The spaces and tabs that start the line containing `offset`.
pub(super) fn line_indent(bytes: &[u8], offset: usize) -> String {
    let prefix = bytes.get(..offset).unwrap_or(bytes);
    let line_start =
        prefix.iter().rposition(|&b| b == b'\n').map_or(0, |pos| pos.saturating_add(1));
    let mut end = line_start;
    while let Some(&b) = bytes.get(end) {
        if b == b' ' || b == b'\t' {
            end = end.saturating_add(1);
        } else {
            break;
        }
    }
    String::from_utf8_lossy(bytes.get(line_start..end).unwrap_or_default()).into_owned()
}

/// The start of `offset`'s line when only blanks precede it there, else `offset`.
pub(super) fn line_start_if_blank(bytes: &[u8], offset: usize) -> usize {
    let mut index = offset;
    while index > 0 && matches!(bytes.get(index.saturating_sub(1)), Some(b' ' | b'\t')) {
        index = index.saturating_sub(1);
    }
    if index == 0 || bytes.get(index.saturating_sub(1)) == Some(&b'\n') { index } else { offset }
}

/// Just past the newline when only blanks follow `offset` on its line, the
/// end of the text when nothing follows, else `offset`.
pub(super) fn line_end_if_blank(bytes: &[u8], offset: usize) -> usize {
    let mut index = offset;
    while let Some(&b) = bytes.get(index) {
        if matches!(b, b' ' | b'\t' | b'\r') {
            index = index.saturating_add(1);
        } else {
            break;
        }
    }
    if bytes.get(index) == Some(&b'\n') {
        return index.saturating_add(1);
    }
    if index == bytes.len() { index } else { offset }
}
