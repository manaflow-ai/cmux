//! JSONC to JSON, the dialect cmux-next.json is written in. Shared by the Mac's settings readers
//! (cmux-tui-util) and the phone host (cmux-mobile-host), so both read one file the same way.
//!
//! Every read is `get`, never an index or a slice: the crate's panic ratchet baseline is 0.

#[derive(Clone, Copy)]
enum PendingComma {
    None,
    /// Comma still in the uncopied input slice at `comma_index` (`start <= comma_index`).
    InInput(usize),
    /// A comment appeared after the comma; whitespace between the comma and the current
    /// uncopied slice is buffered in `deferred_ws`.
    AfterComment,
}

/// JSONC to JSON: drops `//` and `/* */` comments, then trailing commas,
/// outside strings (the dialect the app's `JSONC` parser reads).
pub fn strip_jsonc(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut output: Option<String> = None;
    let mut deferred_ws = String::new();
    let mut pending = PendingComma::None;
    let (mut index, mut start) = (0usize, 0usize);

    while let Some(rest) = bytes.get(index..) {
        if rest.is_empty() {
            break;
        }
        if matches!(pending, PendingComma::None) {
            let mut adv = 0usize;
            for &b in rest {
                if matches!(b, b'"' | b'/' | b',') {
                    break;
                }
                adv = adv.saturating_add(1);
            }
            index = index.saturating_add(adv);
            let Some(&byte) = bytes.get(index) else {
                break;
            };
            match byte {
                b'"' => {
                    index = skip_string(bytes, index.saturating_add(1));
                }
                b'/' => match bytes.get(index.saturating_add(1)) {
                    Some(b'/') => {
                        let out = output.get_or_insert_with(|| String::with_capacity(text.len()));
                        keep(out, text, start, index);
                        let scan_from = index.saturating_add(2);
                        index = match text.get(scan_from..).and_then(|s| s.find('\n')) {
                            Some(rel) => scan_from.saturating_add(rel),
                            None => bytes.len(),
                        };
                        start = index;
                    }
                    Some(b'*') => {
                        let out = output.get_or_insert_with(|| String::with_capacity(text.len()));
                        keep(out, text, start, index);
                        index = skip_block_comment(text, bytes, index.saturating_add(2));
                        start = index;
                    }
                    _ => index = index.saturating_add(1),
                },
                b',' => {
                    pending = PendingComma::InInput(index);
                    index = index.saturating_add(1);
                }
                _ => index = index.saturating_add(1),
            }
            continue;
        }

        // Pending comma active: skip ASCII whitespace with zero bounds checks.
        let mut ws = 0usize;
        for &b in rest {
            if !b.is_ascii_whitespace() {
                break;
            }
            ws = ws.saturating_add(1);
        }
        index = index.saturating_add(ws);
        let Some(&byte) = bytes.get(index) else {
            break;
        };
        match byte {
            b'}' | b']' => {
                match pending {
                    PendingComma::None => {}
                    PendingComma::InInput(comma_index) => {
                        let out = output.get_or_insert_with(|| String::with_capacity(text.len()));
                        keep(out, text, start, comma_index);
                        start = comma_index.saturating_add(1);
                    }
                    PendingComma::AfterComment => {
                        let out = output.get_or_insert_with(|| String::with_capacity(text.len()));
                        out.push_str(&deferred_ws);
                        deferred_ws.clear();
                    }
                }
                pending = PendingComma::None;
                index = index.saturating_add(1);
            }
            b'/' if matches!(bytes.get(index.saturating_add(1)), Some(b'/' | b'*')) => {
                let is_line_comment = bytes.get(index.saturating_add(1)) == Some(&b'/');
                let out = output.get_or_insert_with(|| String::with_capacity(text.len()));
                match pending {
                    PendingComma::None => {}
                    PendingComma::InInput(comma_index) => {
                        keep(out, text, start, comma_index);
                        keep(&mut deferred_ws, text, comma_index.saturating_add(1), index);
                        pending = PendingComma::AfterComment;
                    }
                    PendingComma::AfterComment => {
                        keep(&mut deferred_ws, text, start, index);
                    }
                }
                if is_line_comment {
                    let scan_from = index.saturating_add(2);
                    index = match text.get(scan_from..).and_then(|s| s.find('\n')) {
                        Some(rel) => scan_from.saturating_add(rel),
                        None => bytes.len(),
                    };
                } else {
                    index = skip_block_comment(text, bytes, index.saturating_add(2));
                }
                start = index;
            }
            b',' => {
                if matches!(pending, PendingComma::AfterComment) {
                    let out = output.get_or_insert_with(|| String::with_capacity(text.len()));
                    out.push(',');
                    out.push_str(&deferred_ws);
                    deferred_ws.clear();
                    keep(out, text, start, index);
                    start = index;
                }
                pending = PendingComma::InInput(index);
                index = index.saturating_add(1);
            }
            b'"' => {
                if matches!(pending, PendingComma::AfterComment) {
                    let out = output.get_or_insert_with(|| String::with_capacity(text.len()));
                    out.push(',');
                    out.push_str(&deferred_ws);
                    deferred_ws.clear();
                }
                pending = PendingComma::None;
                index = skip_string(bytes, index.saturating_add(1));
            }
            _ => {
                if matches!(pending, PendingComma::AfterComment) {
                    let out = output.get_or_insert_with(|| String::with_capacity(text.len()));
                    out.push(',');
                    out.push_str(&deferred_ws);
                    deferred_ws.clear();
                }
                pending = PendingComma::None;
                index = index.saturating_add(1);
            }
        }
    }

    let Some(mut out) = output else {
        return text.to_owned();
    };
    if matches!(pending, PendingComma::AfterComment) {
        out.push(',');
        out.push_str(&deferred_ws);
    }
    keep(&mut out, text, start, text.len());
    out
}

/// Copies `text[start..end]` (clamped) onto `output`. Only ASCII bytes
/// (comment markers, commas) are ever left out, so each kept run starts and
/// ends on a character boundary and slices directly without UTF-8 re-validation.
fn keep(output: &mut String, text: &str, start: usize, end: usize) {
    if let Some(run) = text.get(start..end.min(text.len())) {
        output.push_str(run);
    }
}

/// The index just past the string whose body starts at `index` (after its opening quote).
fn skip_string(bytes: &[u8], index: usize) -> usize {
    let Some(rest) = bytes.get(index..) else {
        return bytes.len();
    };
    let mut iter = rest.iter();
    let mut consumed = 0usize;
    while let Some(&byte) = iter.next() {
        consumed = consumed.saturating_add(1);
        if byte == b'"' {
            return index.saturating_add(consumed);
        }
        if byte == b'\\' && iter.next().is_some() {
            consumed = consumed.saturating_add(1);
        }
    }
    bytes.len()
}

/// The index just past the closing `*/` of a block comment starting at `index` (after `/*`).
fn skip_block_comment(text: &str, bytes: &[u8], mut index: usize) -> usize {
    while let Some(rest) = text.get(index..) {
        let Some(rel) = rest.find('*') else {
            return bytes.len();
        };
        index = index.saturating_add(rel);
        if bytes.get(index.saturating_add(1)) == Some(&b'/') {
            return index.saturating_add(2).min(bytes.len());
        }
        index = index.saturating_add(1);
    }
    bytes.len()
}

#[cfg(test)]
#[path = "jsonc_tests.rs"]
mod tests;
