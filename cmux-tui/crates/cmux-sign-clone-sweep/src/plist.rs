//! Reads one string of an `Info.plist`'s top-level dictionary, XML or binary
//! (`bplist00`). Enough for `CFBundleIdentifier` and `CFBundleExecutable`; no
//! dependency, every read bounds-checked, nothing panics on any input. Only the
//! top-level dictionary answers, in both forms.

/// The string value of `key` in the plist `data`'s top-level dictionary.
pub fn plist_string(data: &[u8], key: &str) -> Option<String> {
    if data.starts_with(b"bplist00") {
        return binary_string(data, key);
    }
    xml_string(std::str::from_utf8(data).ok()?, key)
}

/// One XML token: an element's start, end or empty form (by name), or text.
#[derive(Debug, PartialEq, Eq)]
enum Token<'a> {
    Open(&'a str),
    Close(&'a str),
    Empty(&'a str),
    Text(&'a str),
}

/// Streaming XML tokenizer that skips XML declarations, DOCTYPEs, comments, and
/// whitespace-only text on the fly without allocating a token vector.
struct Tokenizer<'a> {
    rest: &'a str,
}

impl<'a> Tokenizer<'a> {
    #[inline]
    fn new(text: &'a str) -> Self {
        Self { rest: text }
    }

    /// Returns `Ok(Some(token))` for the next token, `Ok(None)` at clean EOF,
    /// or `Err(())` when the document is malformed or contains an internal DTD subset.
    #[inline]
    fn next_token(&mut self) -> Result<Option<Token<'a>>, ()> {
        loop {
            let rest = self.rest.trim_ascii_start();
            let bytes = rest.as_bytes();
            let Some(&first) = bytes.first() else {
                self.rest = rest;
                return Ok(None);
            };
            if first == b'<' {
                let second = bytes.get(1).copied();
                match second {
                    Some(b'/') => {
                        let after = rest.get(2..).ok_or(())?;
                        let gt = after.as_bytes().iter().position(|&b| b == b'>').ok_or(())?;
                        let name = after.get(..gt).ok_or(())?;
                        self.rest = after.get(gt.wrapping_add(1)..).ok_or(())?;
                        let trimmed = if name.is_ascii() { name.trim_ascii() } else { name.trim() };
                        return Ok(Some(Token::Close(trimmed)));
                    }
                    Some(b'!') => {
                        if let Some(after) = rest.strip_prefix("<!--") {
                            self.rest = after.split_once("-->").ok_or(())?.1;
                        } else {
                            let after = rest.get(2..).ok_or(())?;
                            let gt = after.as_bytes().iter().position(|&b| b == b'>').ok_or(())?;
                            let inside = after.get(..gt).ok_or(())?;
                            // An internal DTD subset could define entities: not an Info.plist.
                            if inside.as_bytes().contains(&b'[') {
                                return Err(());
                            }
                            self.rest = after.get(gt.wrapping_add(1)..).ok_or(())?;
                        }
                    }
                    Some(b'?') => {
                        let after = rest.get(2..).ok_or(())?;
                        self.rest = after.split_once("?>").ok_or(())?.1;
                    }
                    _ => {
                        let after = rest.get(1..).ok_or(())?;
                        let gt = after.as_bytes().iter().position(|&b| b == b'>').ok_or(())?;
                        let inside = after.get(..gt).ok_or(())?;
                        self.rest = after.get(gt.wrapping_add(1)..).ok_or(())?;
                        let (inside, empty) = match inside.strip_suffix('/') {
                            Some(inside) => (inside, true),
                            None => (inside, false),
                        };
                        let name = if inside.is_ascii() {
                            let s = inside.trim_ascii_start();
                            let end = s
                                .as_bytes()
                                .iter()
                                .position(u8::is_ascii_whitespace)
                                .unwrap_or(s.len());
                            s.get(..end).filter(|n| !n.is_empty()).ok_or(())?
                        } else {
                            inside.split_whitespace().next().ok_or(())?
                        };
                        return Ok(Some(if empty {
                            Token::Empty(name)
                        } else {
                            Token::Open(name)
                        }));
                    }
                }
            } else {
                let end = bytes.iter().position(|&b| b == b'<').unwrap_or(bytes.len());
                let (text, next) = rest.split_at_checked(end).ok_or(())?;
                self.rest = next;
                if text.is_ascii() {
                    if !text.trim_ascii().is_empty() {
                        return Ok(Some(Token::Text(text)));
                    }
                } else if !text.trim().is_empty() {
                    return Ok(Some(Token::Text(text)));
                }
            }
        }
    }
}

#[inline]
fn decode_entity(entity: &str) -> Option<char> {
    match entity {
        "amp" => Some('&'),
        "lt" => Some('<'),
        "gt" => Some('>'),
        "quot" => Some('"'),
        "apos" => Some('\''),
        _ => None,
    }
}

/// Text with the five predefined entities decoded; `None` for any other `&`.
fn unescape(text: &str) -> Option<String> {
    if !text.as_bytes().contains(&b'&') {
        return Some(text.to_owned());
    }
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some((before, after)) = rest.split_once('&') {
        out.push_str(before);
        let (entity, next) = after.split_once(';')?;
        out.push(decode_entity(entity)?);
        rest = next;
    }
    out.push_str(rest);
    Some(out)
}

/// Validates that any `&...;` sequences in `text` are predefined entities,
/// without allocating.
#[inline]
fn validate_entities(mut rest: &str) -> bool {
    if !rest.as_bytes().contains(&b'&') {
        return true;
    }
    while let Some((_, after)) = rest.split_once('&') {
        let Some((entity, next)) = after.split_once(';') else {
            return false;
        };
        if decode_entity(entity).is_none() {
            return false;
        }
        rest = next;
    }
    true
}

/// Returns `Some(true)` if `unescape(raw) == Some(key)`, `Some(false)` if valid
/// and unequal, or `None` if `raw` contains an unknown/unterminated entity,
/// without allocating.
#[inline]
fn key_matches(mut raw: &str, mut key: &str) -> Option<bool> {
    if !raw.as_bytes().contains(&b'&') {
        return Some(raw == key);
    }
    let mut matched = true;
    while let Some((before, after)) = raw.split_once('&') {
        let (entity, next) = after.split_once(';')?;
        let decoded = decode_entity(entity)?;
        if matched {
            if let Some(rest_key) = key.strip_prefix(before).and_then(|k| k.strip_prefix(decoded)) {
                key = rest_key;
            } else {
                matched = false;
            }
        }
        raw = next;
    }
    Some(matched && key == raw)
}

/// Text up to the end of `name`: `Some("")` when there is none.
#[inline]
fn text_until<'a>(tokens: &mut Tokenizer<'a>, name: &str) -> Option<&'a str> {
    match tokens.next_token().ok()?? {
        Token::Close(close) if close == name => Some(""),
        Token::Text(text) => match tokens.next_token().ok()?? {
            Token::Close(close) if close == name => Some(text),
            _ => None,
        },
        _ => None,
    }
}

/// Skips a nested non-empty XML element whose opening tag `root` was already read,
/// using a fixed stack buffer for shallow nesting and spilling to `spill` only past depth 16.
fn skip_nested<'a>(
    tokens: &mut Tokenizer<'a>,
    root: &'a str,
    spill: &mut Vec<&'a str>,
) -> Option<()> {
    let mut inline = [""; 16];
    let mut inline_len = 1usize;
    inline[0] = root;
    spill.clear();
    loop {
        let top = if let Some(&s) = spill.last() {
            s
        } else if let Some(idx) = inline_len.checked_sub(1) {
            *inline.get(idx)?
        } else {
            return Some(());
        };
        match tokens.next_token().ok()?? {
            Token::Open(inner) => {
                if spill.is_empty()
                    && let Some(slot) = inline.get_mut(inline_len)
                {
                    *slot = inner;
                    inline_len = inline_len.saturating_add(1);
                } else {
                    spill.push(inner);
                }
            }
            Token::Close(close) if close == top => {
                if spill.is_empty() {
                    inline_len = inline_len.saturating_sub(1);
                } else {
                    spill.pop();
                }
            }
            Token::Close(_) => return None,
            Token::Empty(_) | Token::Text(_) => {}
        }
    }
}

/// One value after a key: when `capture` is true, returns `Some(Some(text))` for a
/// string and `Some(None)` for any other well-formed value; when `capture` is false,
/// validates and skips the value with zero string allocations.
fn value<'a>(
    tokens: &mut Tokenizer<'a>,
    capture: bool,
    spill: &mut Vec<&'a str>,
) -> Option<Option<String>> {
    match tokens.next_token().ok()?? {
        Token::Open("string") => {
            let raw = text_until(tokens, "string")?.trim();
            if capture {
                Some(Some(unescape(raw)?))
            } else if validate_entities(raw) {
                Some(None)
            } else {
                None
            }
        }
        Token::Empty("string") => Some(if capture { Some(String::new()) } else { None }),
        Token::Empty(_) => Some(None),
        Token::Open(name) => {
            skip_nested(tokens, name, spill)?;
            Some(None)
        }
        _ => None,
    }
}

/// The XML reader: `<plist>` holding one `<dict>`, read key by key at the top
/// level only, so a key in a nested dictionary, an array or a comment never
/// answers. A malformed document or a key given twice answers `None`.
fn xml_string(text: &str, key: &str) -> Option<String> {
    let mut tokens = Tokenizer::new(text);
    if tokens.next_token().ok()?? != Token::Open("plist")
        || tokens.next_token().ok()?? != Token::Open("dict")
    {
        return None;
    }
    let mut found: Option<Option<String>> = None;
    let mut spill: Vec<&str> = Vec::new();
    loop {
        match tokens.next_token().ok()?? {
            Token::Close("dict") => break,
            Token::Open("key") => {
                let name = text_until(&mut tokens, "key")?.trim();
                let is_match = key_matches(name, key)?;
                let item = value(&mut tokens, is_match, &mut spill)?;
                if is_match {
                    if found.is_some() {
                        return None;
                    }
                    found = Some(item);
                }
            }
            _ => return None,
        }
    }
    if tokens.next_token().ok()?? != Token::Close("plist") || tokens.next_token().ok()?.is_some() {
        return None;
    }
    found.flatten()
}

/// A big-endian unsigned integer of `size` bytes at `offset`.
#[inline]
fn read_uint(data: &[u8], offset: usize, size: usize) -> Option<u64> {
    let bytes = data.get(offset..offset.checked_add(size)?)?;
    match bytes {
        [b0] => Some(u64::from(*b0)),
        [b0, b1] => Some(u64::from(u16::from_be_bytes([*b0, *b1]))),
        [b0, b1, b2, b3] => Some(u64::from(u32::from_be_bytes([*b0, *b1, *b2, *b3]))),
        [b0, b1, b2, b3, b4, b5, b6, b7] => {
            Some(u64::from_be_bytes([*b0, *b1, *b2, *b3, *b4, *b5, *b6, *b7]))
        }
        _ if !bytes.is_empty() && bytes.len() <= 8 => {
            Some(bytes.iter().fold(0u64, |acc, b| (acc << 8) | u64::from(*b)))
        }
        _ => None,
    }
}

/// A big-endian unsigned integer as a `usize`.
#[inline]
fn read_usize(data: &[u8], offset: usize, size: usize) -> Option<usize> {
    usize::try_from(read_uint(data, offset, size)?).ok()
}

/// The binary plist reader: the trailer, the offset table, the top dictionary.
fn binary_string(data: &[u8], key: &str) -> Option<String> {
    let trailer = data.len().checked_sub(32)?;
    let offset_size = usize::from(*data.get(trailer.checked_add(6)?)?);
    let ref_size = usize::from(*data.get(trailer.checked_add(7)?)?);
    let objects = read_usize(data, trailer.checked_add(8)?, 8)?;
    let top = read_usize(data, trailer.checked_add(16)?, 8)?;
    let table = read_usize(data, trailer.checked_add(24)?, 8)?;
    let object_offset = |index: usize| -> Option<usize> {
        if index >= objects {
            return None;
        }
        read_usize(data, table.checked_add(index.checked_mul(offset_size)?)?, offset_size)
    };
    // A marker's count: its low nibble, or the integer object after it when 0xF.
    let count = |at: usize| -> Option<(usize, usize)> {
        let marker = *data.get(at)?;
        if marker & 0x0F != 0x0F {
            return Some((usize::from(marker & 0x0F), at.checked_add(1)?));
        }
        let int_marker = *data.get(at.checked_add(1)?)?;
        if int_marker >> 4 != 0x1 || int_marker & 0x0F > 3 {
            return None;
        }
        let size = 1usize << (int_marker & 0x0F);
        let start = at.checked_add(2)?;
        Some((read_usize(data, start, size)?, start.checked_add(size)?))
    };
    let key_bytes = key.as_bytes();
    let key_equals_at = |index: usize| -> bool {
        let Some(at) = object_offset(index) else {
            return false;
        };
        let Some(&marker) = data.get(at) else {
            return false;
        };
        let Some((len, start)) = count(at) else {
            return false;
        };
        match marker >> 4 {
            0x5 => {
                len == key_bytes.len()
                    && start
                        .checked_add(len)
                        .and_then(|end| data.get(start..end))
                        .is_some_and(|bytes| bytes == key_bytes)
            }
            0x6 => {
                let Some(byte_len) = len.checked_mul(2) else {
                    return false;
                };
                let Some(bytes) = start.checked_add(byte_len).and_then(|end| data.get(start..end))
                else {
                    return false;
                };
                let mut key_chars = key.chars();
                for decoded in char::decode_utf16(bytes.chunks_exact(2).map(|pair| match pair {
                    [high, low] => u16::from_be_bytes([*high, *low]),
                    _ => 0,
                })) {
                    let Ok(ch) = decoded else {
                        return false;
                    };
                    if key_chars.next() != Some(ch) {
                        return false;
                    }
                }
                key_chars.next().is_none()
            }
            _ => false,
        }
    };
    let string_at = |index: usize| -> Option<String> {
        let at = object_offset(index)?;
        let marker = *data.get(at)?;
        let (len, start) = count(at)?;
        match marker >> 4 {
            0x5 => {
                let bytes = data.get(start..start.checked_add(len)?)?;
                std::str::from_utf8(bytes).ok().map(str::to_owned)
            }
            0x6 => {
                let bytes = data.get(start..start.checked_add(len.checked_mul(2)?)?)?;
                char::decode_utf16(bytes.chunks_exact(2).map(|pair| match pair {
                    [high, low] => u16::from_be_bytes([*high, *low]),
                    _ => 0,
                }))
                .collect::<Result<String, _>>()
                .ok()
            }
            _ => None,
        }
    };
    let dict = object_offset(top)?;
    if *data.get(dict)? >> 4 != 0xD {
        return None;
    }
    let (entries, keys) = count(dict)?;
    let values = keys.checked_add(entries.checked_mul(ref_size)?)?;
    for i in 0..entries {
        let at = i.checked_mul(ref_size)?;
        let key_ref = read_usize(data, keys.checked_add(at)?, ref_size)?;
        if key_equals_at(key_ref) {
            return string_at(read_usize(data, values.checked_add(at)?, ref_size)?);
        }
    }
    None
}
