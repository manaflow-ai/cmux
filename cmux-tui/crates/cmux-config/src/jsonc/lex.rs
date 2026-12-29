//! Byte-level lexing helpers of the JSONC editor (Swift `JSONC` private helpers).

use super::JsoncError;

pub(super) const BOM: [u8; 3] = [0xEF, 0xBB, 0xBF];

#[inline]
pub(super) fn body_start(bytes: &[u8]) -> usize {
    if bytes.starts_with(&BOM) { 3 } else { 0 }
}

#[inline]
pub(super) fn is_delimiter(byte: u8) -> bool {
    matches!(byte, b',' | b'}' | b']' | b'/' | b' ' | b'\t' | b'\n' | b'\r')
}

#[inline]
fn starts_comment(bytes: &[u8], index: usize) -> bool {
    matches!(bytes.get(index..index.saturating_add(2)), Some([b'/', b'/' | b'*']))
}

#[inline]
pub(super) fn is_comment_start(bytes: &[u8], index: usize) -> bool {
    starts_comment(bytes, index)
}

/// Offset just past the string literal that starts at `start`.
#[inline]
pub(super) fn string_end(bytes: &[u8], start: usize) -> Result<usize, JsoncError> {
    let mut index = start.saturating_add(1);
    while let Some(rest) = bytes.get(index..) {
        let Some(rel) = rest.iter().position(|&b| b == b'"' || b == b'\\') else {
            return Err(JsoncError::UnterminatedString);
        };
        index = index.saturating_add(rel);
        match bytes.get(index) {
            Some(b'\\') => index = index.saturating_add(2),
            Some(b'"') => return Ok(index.saturating_add(1)),
            _ => return Err(JsoncError::UnterminatedString),
        }
    }
    Err(JsoncError::UnterminatedString)
}

/// Offset just past the comment that starts at `start` (a line comment ends
/// before its newline).
#[inline]
pub(super) fn comment_end(bytes: &[u8], start: usize) -> Result<usize, JsoncError> {
    let after_open = start.saturating_add(2);
    if bytes.get(start.saturating_add(1)) == Some(&b'/') {
        let rest = bytes.get(after_open..).unwrap_or_default();
        return match rest.iter().position(|&b| b == b'\n') {
            Some(rel) => Ok(after_open.saturating_add(rel)),
            None => Ok(bytes.len()),
        };
    }
    let mut index = after_open;
    while let Some(rest) = bytes.get(index..) {
        let Some(rel) = rest.iter().position(|&b| b == b'*') else {
            return Err(JsoncError::UnterminatedComment);
        };
        let star = index.saturating_add(rel);
        if bytes.get(star.saturating_add(1)) == Some(&b'/') {
            return Ok(star.saturating_add(2));
        }
        index = star.saturating_add(1);
    }
    Err(JsoncError::UnterminatedComment)
}

/// Offset of the first byte after whitespace and comments.
#[inline]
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
        } else if matches!(bytes.get(index..index.saturating_add(2)), Some([b'/', b'/'])) {
            let rest = bytes.get(index.saturating_add(2)..).unwrap_or_default();
            return match rest.iter().position(|&b| b == b'\n') {
                Some(rel) => index.saturating_add(2).saturating_add(rel),
                None => bytes.len(),
            };
        } else {
            break;
        }
    }
    start
}

/// The spaces and tabs that start the line containing `offset`.
pub(super) fn line_indent(bytes: &[u8], offset: usize) -> String {
    let prefix = bytes.get(..offset).unwrap_or_default();
    let line_start = prefix.iter().rposition(|&b| b == b'\n').map_or(0, |nl| nl.saturating_add(1));
    let tail = bytes.get(line_start..).unwrap_or_default();
    let indent_len = tail.iter().take_while(|&&b| b == b' ' || b == b'\t').count();
    let slice = tail.get(..indent_len).unwrap_or_default();
    // Every byte in `slice` is ASCII space or tab.
    String::from_utf8(slice.to_vec()).unwrap_or_default()
}

/// The start of `offset`'s line when only blanks precede it there, else `offset`.
pub(super) fn line_start_if_blank(bytes: &[u8], offset: usize) -> usize {
    let mut index = offset;
    while let Some(prev) = index.checked_sub(1) {
        match bytes.get(prev) {
            Some(b' ' | b'\t') => index = prev,
            Some(b'\n') => return index,
            _ => return offset,
        }
    }
    0
}

/// Just past the newline when only blanks follow `offset` on its line, the
/// end of the text when nothing follows, else `offset`.
pub(super) fn line_end_if_blank(bytes: &[u8], offset: usize) -> usize {
    let mut index = offset;
    while matches!(bytes.get(index), Some(b' ' | b'\t' | b'\r')) {
        index = index.saturating_add(1);
    }
    if bytes.get(index) == Some(&b'\n') {
        return index.saturating_add(1);
    }
    if index == bytes.len() { index } else { offset }
}
