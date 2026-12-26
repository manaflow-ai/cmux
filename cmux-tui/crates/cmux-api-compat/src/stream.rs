//! Forward-only recursive-descent JSON editor.
//!
//! It walks the input once, left to right, and writes the output as it goes.
//! A value whose path matches no trie node is located by a structural scan and
//! copied with one `extend_from_slice`: nothing in it can matter for
//! compatibility, so it is never parsed. Only members on a rule path are
//! looked at, and only subtrees with type changes or cross-parent moves are
//! parsed into values.
//!
//! The fast path does not validate the bytes it copies; the peer's own parser
//! still does. The parts the editor walks are checked and reported as
//! [`CompatError::Malformed`].

use serde_json::Value;

use crate::CompatError;
use crate::trie::{Node, SeenMask};

pub(crate) fn rewrite(root: &Node, input: &[u8], out: &mut Vec<u8>) -> Result<(), CompatError> {
    let mut editor = Editor { input, pos: 0, out };
    editor.ws();
    editor.value(Some(root))?;
    let tail = editor.pos;
    editor.ws();
    if editor.pos != input.len() {
        return Err(CompatError::Malformed(editor.pos));
    }
    // Keep framing whitespace (a trailing newline) as it was.
    if let Some(slice) = input.get(tail..) {
        editor.out.extend_from_slice(slice);
    }
    Ok(())
}

struct Editor<'a, 'o> {
    input: &'a [u8],
    pos: usize,
    out: &'o mut Vec<u8>,
}

const SWAR_ONES: u64 = 0x0101_0101_0101_0101;
const SWAR_HIGHS: u64 = 0x8080_8080_8080_8080;
const SWAR_QUOTES: u64 = (b'"' as u64) * SWAR_ONES;
const SWAR_SLASHES: u64 = (b'\\' as u64) * SWAR_ONES;
const SWAR_OPENS: u64 = (b'{' as u64) * SWAR_ONES;
const SWAR_CLOSES: u64 = (b'}' as u64) * SWAR_ONES;

/// Matches `"` or `\` across 8 bytes at once.
#[inline]
fn swar_quote_or_slash(word: u64) -> u64 {
    let q = word ^ SWAR_QUOTES;
    let s = word ^ SWAR_SLASHES;
    (q.wrapping_sub(SWAR_ONES) & !q & SWAR_HIGHS) | (s.wrapping_sub(SWAR_ONES) & !s & SWAR_HIGHS)
}

/// Matches `"`, `{`, `[`, `}`, or `]` across 8 bytes at once (`|` 0x20 maps `[`->`{` and `]`->`}`).
#[inline]
fn swar_structural(word: u64) -> u64 {
    let q = word ^ SWAR_QUOTES;
    let folded = word | (0x20 * SWAR_ONES);
    let o = folded ^ SWAR_OPENS;
    let c = folded ^ SWAR_CLOSES;
    (q.wrapping_sub(SWAR_ONES) & !q & SWAR_HIGHS)
        | (o.wrapping_sub(SWAR_ONES) & !o & SWAR_HIGHS)
        | (c.wrapping_sub(SWAR_ONES) & !c & SWAR_HIGHS)
}

impl Editor<'_, '_> {
    #[inline]
    fn ws(&mut self) {
        while let Some(&b) = self.input.get(self.pos) {
            if b > b' ' || !matches!(b, b' ' | b'\n' | b'\r' | b'\t') {
                break;
            }
            self.pos += 1;
        }
    }

    #[inline]
    fn peek(&self) -> Result<u8, CompatError> {
        self.input.get(self.pos).copied().ok_or(CompatError::Malformed(self.pos))
    }

    #[inline]
    fn expect_byte(&mut self, byte: u8) -> Result<(), CompatError> {
        if self.peek()? != byte {
            return Err(CompatError::Malformed(self.pos));
        }
        self.pos += 1;
        Ok(())
    }

    /// End (exclusive) of the string starting at `start` (on its quote), using 8-byte SWAR.
    #[inline]
    fn string_end(&self, start: usize) -> Result<usize, CompatError> {
        let bytes = self.input;
        let mut i = start + 1;
        loop {
            while let Some(chunk) = bytes.get(i..i + 8)
                && let Ok(arr) = <[u8; 8]>::try_from(chunk)
            {
                let hits = swar_quote_or_slash(u64::from_le_bytes(arr));
                if hits == 0 {
                    i += 8;
                } else {
                    i += (hits.trailing_zeros() / 8) as usize;
                    break;
                }
            }
            match bytes.get(i) {
                Some(b'"') => return Ok(i + 1),
                Some(b'\\') => i += 2,
                Some(_) => i += 1,
                None => return Err(CompatError::Malformed(start)),
            }
        }
    }

    /// End (exclusive) of a JSON key string starting at `start`, plus `(saw_escape, is_ascii)`.
    #[inline]
    fn scan_key_string(&self, start: usize) -> Result<(usize, bool, bool), CompatError> {
        let bytes = self.input;
        let mut i = start + 1;
        let mut saw_escape = false;
        let mut non_ascii: u64 = 0;
        loop {
            while let Some(chunk) = bytes.get(i..i + 8)
                && let Ok(arr) = <[u8; 8]>::try_from(chunk)
            {
                let word = u64::from_le_bytes(arr);
                let hits = swar_quote_or_slash(word);
                if hits == 0 {
                    non_ascii |= word & SWAR_HIGHS;
                    i += 8;
                } else {
                    let offset = (hits.trailing_zeros() / 8) as usize;
                    if offset > 0 {
                        let mask = (1u64 << (offset * 8)) - 1;
                        non_ascii |= word & mask & SWAR_HIGHS;
                    }
                    i += offset;
                    break;
                }
            }
            match bytes.get(i) {
                Some(b'"') => return Ok((i + 1, saw_escape, non_ascii == 0)),
                Some(b'\\') => {
                    saw_escape = true;
                    i += 2;
                }
                Some(&byte) => {
                    non_ascii |= u64::from(byte & 0x80);
                    i += 1;
                }
                None => return Err(CompatError::Malformed(start)),
            }
        }
    }

    /// End (exclusive) of the value starting at `self.pos`, without parsing it.
    fn value_end(&self) -> Result<usize, CompatError> {
        let bytes = self.input;
        let start = self.pos;
        match self.peek()? {
            b'"' => self.string_end(start),
            b'{' | b'[' => {
                let mut depth = 1usize;
                let mut i = start + 1;
                while i < bytes.len() {
                    while let Some(chunk) = bytes.get(i..i + 8)
                        && let Ok(arr) = <[u8; 8]>::try_from(chunk)
                    {
                        let hits = swar_structural(u64::from_le_bytes(arr));
                        if hits == 0 {
                            i += 8;
                        } else {
                            i += (hits.trailing_zeros() / 8) as usize;
                            break;
                        }
                    }
                    match bytes.get(i) {
                        Some(b'"') => i = self.string_end(i)?,
                        Some(b'{' | b'[') => {
                            depth += 1;
                            i += 1;
                        }
                        Some(b'}' | b']') => {
                            depth -= 1;
                            i += 1;
                            if depth == 0 {
                                return Ok(i);
                            }
                        }
                        Some(_) => i += 1,
                        None => break,
                    }
                }
                Err(CompatError::Malformed(start))
            }
            _ => {
                let mut i = start;
                while let Some(&b) = bytes.get(i) {
                    if matches!(b, b',' | b'}' | b']' | b' ' | b'\n' | b'\r' | b'\t') {
                        break;
                    }
                    i += 1;
                }
                if i == start {
                    return Err(CompatError::Malformed(start));
                }
                Ok(i)
            }
        }
    }

    #[inline]
    fn copy_value(&mut self) -> Result<(), CompatError> {
        let end = self.value_end()?;
        if let Some(slice) = self.input.get(self.pos..end) {
            self.out.extend_from_slice(slice);
        }
        self.pos = end;
        Ok(())
    }

    #[inline]
    fn skip_value(&mut self) -> Result<(), CompatError> {
        self.pos = self.value_end()?;
        Ok(())
    }

    fn value(&mut self, node: Option<&Node>) -> Result<(), CompatError> {
        let Some(node) = node.filter(|n| !n.is_identity()) else {
            return self.copy_value();
        };
        if !node.slow.is_empty() {
            return self.materialize(node);
        }
        match self.peek()? {
            b'{' => self.object(node),
            b'[' => self.array(node),
            _ => self.copy_value(),
        }
    }

    fn materialize(&mut self, node: &Node) -> Result<(), CompatError> {
        let end = self.value_end()?;
        let slice = self.input.get(self.pos..end).ok_or(CompatError::Malformed(self.pos))?;
        let mut value: Value =
            serde_json::from_slice(slice).map_err(|_| CompatError::Malformed(self.pos))?;
        node.apply_value(&mut value);
        serde_json::to_writer(&mut *self.out, &value)
            .map_err(|_| CompatError::Malformed(self.pos))?;
        self.pos = end;
        Ok(())
    }

    fn array(&mut self, node: &Node) -> Result<(), CompatError> {
        self.pos += 1;
        self.out.push(b'[');
        let element = node.wild.as_deref();
        self.ws();
        if self.peek()? == b']' {
            self.pos += 1;
            self.out.push(b']');
            return Ok(());
        }
        loop {
            self.ws();
            self.value(element)?;
            self.ws();
            match self.peek()? {
                b',' => {
                    self.pos += 1;
                    self.out.push(b',');
                }
                b']' => {
                    self.pos += 1;
                    self.out.push(b']');
                    return Ok(());
                }
                _ => return Err(CompatError::Malformed(self.pos)),
            }
        }
    }

    fn object(&mut self, node: &Node) -> Result<(), CompatError> {
        self.pos += 1;
        self.out.push(b'{');
        let mut first = true;
        let mut seen =
            if node.has_defaults { SeenMask::new(node.members.len()) } else { SeenMask::Small(0) };
        self.ws();
        if self.peek()? == b'}' {
            self.pos += 1;
        } else {
            loop {
                self.ws();
                if self.peek()? != b'"' {
                    return Err(CompatError::Malformed(self.pos));
                }
                let key_start = self.pos;
                let (key_end, saw_escape, is_ascii) = self.scan_key_string(key_start)?;
                let raw_key =
                    self.input.get(key_start..key_end).ok_or(CompatError::Malformed(key_start))?;
                self.pos = key_end;
                self.ws();
                self.expect_byte(b':')?;
                self.ws();
                let val_start = self.pos;
                let inner = raw_key
                    .get(1..raw_key.len().saturating_sub(1))
                    .ok_or(CompatError::Malformed(key_start))?;
                let (matched, dropped) = if !saw_escape && is_ascii {
                    let matched = node.lookup_bytes(inner);
                    let dropped = if matched.is_none() && !node.dropped.is_empty() {
                        std::str::from_utf8(inner).ok().is_some_and(|k| node.drops(k))
                    } else {
                        false
                    };
                    (matched, dropped)
                } else {
                    let decoded;
                    let key: &str = if saw_escape {
                        decoded = serde_json::from_slice::<String>(raw_key)
                            .map_err(|_| CompatError::Malformed(key_start))?;
                        &decoded
                    } else {
                        std::str::from_utf8(inner).map_err(|_| CompatError::Malformed(key_start))?
                    };
                    let matched = node.lookup(key);
                    let dropped = matched.is_none() && node.drops(key);
                    (matched, dropped)
                };
                match matched {
                    Some(index) => {
                        if node.has_defaults {
                            seen.set(index);
                        }
                        if let Some(member) = node.members.get(index) {
                            if member.output.is_some() {
                                if !first {
                                    self.out.push(b',');
                                }
                                first = false;
                                self.out.extend_from_slice(&member.output_json);
                                self.value(Some(&member.node))?;
                            } else {
                                self.skip_value()?;
                            }
                        }
                    }
                    None if dropped => self.skip_value()?,
                    None => {
                        if !first {
                            self.out.push(b',');
                        }
                        first = false;
                        // In compact JSON without a wildcard sub-trie, copy `"key":<value>` in one slice.
                        if node.wild.is_none()
                            && val_start == key_end + 1
                            && self.input.get(key_end) == Some(&b':')
                        {
                            let end = self.value_end()?;
                            if let Some(slice) = self.input.get(key_start..end) {
                                self.out.extend_from_slice(slice);
                            }
                            self.pos = end;
                        } else {
                            self.out.extend_from_slice(raw_key);
                            self.out.push(b':');
                            self.value(node.wild.as_deref())?;
                        }
                    }
                }
                self.ws();
                match self.peek()? {
                    b',' => self.pos += 1,
                    b'}' => {
                        self.pos += 1;
                        break;
                    }
                    _ => return Err(CompatError::Malformed(self.pos)),
                }
            }
        }
        if node.has_defaults {
            for (index, member) in node.members.iter().enumerate() {
                if seen.get(index) || member.output.is_none() {
                    continue;
                }
                if !member.default_entry_json.is_empty() {
                    if !first {
                        self.out.push(b',');
                    }
                    first = false;
                    self.out.extend_from_slice(&member.default_entry_json);
                } else if let Some(default) = &member.default {
                    if !first {
                        self.out.push(b',');
                    }
                    first = false;
                    self.out.extend_from_slice(&member.output_json);
                    serde_json::to_writer(&mut *self.out, default)
                        .map_err(|_| CompatError::Malformed(self.pos))?;
                }
            }
        }
        self.out.push(b'}');
        Ok(())
    }
}
