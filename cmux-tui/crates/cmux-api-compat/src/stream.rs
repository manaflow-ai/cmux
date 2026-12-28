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

use serde_json::{Map, Value};

use crate::CompatError;
use crate::change::apply_op;
use crate::trie::{Node, PartialSlow, SeenMask};

pub(crate) fn rewrite(root: &Node, input: &[u8], out: &mut Vec<u8>) -> Result<(), CompatError> {
    let mut editor = Editor { input, pos: 0, out, scratch: Vec::new() };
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

pub(crate) struct Editor<'a, 'o> {
    pub(crate) input: &'a [u8],
    pub(crate) pos: usize,
    pub(crate) out: &'o mut Vec<u8>,
    scratch: Vec<u8>,
}

/// Byte classes for the structural scan (zero-indexing static LUT).
const PLAIN: u8 = 0;
const QUOTE: u8 = 1;
const OPEN: u8 = 2;
const CLOSE: u8 = 3;

const P: u8 = PLAIN;
const Q: u8 = QUOTE;
const O: u8 = OPEN;
const C: u8 = CLOSE;
#[rustfmt::skip]
static CLASS: [u8; 256] = [
    P, P, P, P, P, P, P, P, P, P, P, P, P, P, P, P,
    P, P, P, P, P, P, P, P, P, P, P, P, P, P, P, P,
    P, P, Q, P, P, P, P, P, P, P, P, P, P, P, P, P,
    P, P, P, P, P, P, P, P, P, P, P, P, P, P, P, P,
    P, P, P, P, P, P, P, P, P, P, P, P, P, P, P, P,
    P, P, P, P, P, P, P, P, P, P, P, O, P, C, P, P,
    P, P, P, P, P, P, P, P, P, P, P, P, P, P, P, P,
    P, P, P, P, P, P, P, P, P, P, P, O, P, C, P, P,
    P, P, P, P, P, P, P, P, P, P, P, P, P, P, P, P,
    P, P, P, P, P, P, P, P, P, P, P, P, P, P, P, P,
    P, P, P, P, P, P, P, P, P, P, P, P, P, P, P, P,
    P, P, P, P, P, P, P, P, P, P, P, P, P, P, P, P,
    P, P, P, P, P, P, P, P, P, P, P, P, P, P, P, P,
    P, P, P, P, P, P, P, P, P, P, P, P, P, P, P, P,
    P, P, P, P, P, P, P, P, P, P, P, P, P, P, P, P,
    P, P, P, P, P, P, P, P, P, P, P, P, P, P, P, P,
];

const F: bool = false;
const T: bool = true;
#[rustfmt::skip]
static PRIM_END: [bool; 256] = [
    F, F, F, F, F, F, F, F, F, T, T, F, F, T, F, F,
    F, F, F, F, F, F, F, F, F, F, F, F, F, F, F, F,
    T, F, F, F, F, F, F, F, F, F, F, F, T, F, F, F,
    F, F, F, F, F, F, F, F, F, F, F, F, F, F, F, F,
    F, F, F, F, F, F, F, F, F, F, F, F, F, F, F, F,
    F, F, F, F, F, F, F, F, F, F, F, F, F, T, F, F,
    F, F, F, F, F, F, F, F, F, F, F, F, F, F, F, F,
    F, F, F, F, F, F, F, F, F, F, F, F, F, T, F, F,
    F, F, F, F, F, F, F, F, F, F, F, F, F, F, F, F,
    F, F, F, F, F, F, F, F, F, F, F, F, F, F, F, F,
    F, F, F, F, F, F, F, F, F, F, F, F, F, F, F, F,
    F, F, F, F, F, F, F, F, F, F, F, F, F, F, F, F,
    F, F, F, F, F, F, F, F, F, F, F, F, F, F, F, F,
    F, F, F, F, F, F, F, F, F, F, F, F, F, F, F, F,
    F, F, F, F, F, F, F, F, F, F, F, F, F, F, F, F,
    F, F, F, F, F, F, F, F, F, F, F, F, F, F, F, F,
];

#[inline]
fn classify(b: u8) -> u8 {
    CLASS.get(usize::from(b)).copied().unwrap_or(PLAIN)
}

#[inline]
fn is_prim_end(b: u8) -> bool {
    PRIM_END.get(usize::from(b)).copied().unwrap_or(false)
}

const SWAR_ONES: u64 = 0x0101_0101_0101_0101;
const SWAR_HIGHS: u64 = 0x8080_8080_8080_8080;
const SWAR_QUOTES: u64 = (b'"' as u64).wrapping_mul(SWAR_ONES);
const SWAR_SLASHES: u64 = (b'\\' as u64).wrapping_mul(SWAR_ONES);
const SWAR_SPACES: u64 = (0x20u64).wrapping_mul(SWAR_ONES);

/// Matches byte `target` (splatted) across 8 bytes at once.
#[inline]
fn swar_eq(word: u64, splat: u64) -> u64 {
    let x = word ^ splat;
    x.wrapping_sub(SWAR_ONES) & !x & SWAR_HIGHS
}

/// Returns true if any byte in `word` is an ASCII control character (`< 0x20`).
#[inline]
fn swar_has_ctrl(word: u64) -> bool {
    (word.wrapping_sub(SWAR_SPACES) & !word & SWAR_HIGHS) != 0
}

#[inline]
fn flush_raw(
    input: &[u8],
    out: &mut Vec<u8>,
    raw_run: &mut Option<(usize, usize)>,
    first: &mut bool,
) {
    if let Some((rs, re)) = raw_run.take() {
        if !*first {
            out.push(b',');
        }
        *first = false;
        if let Some(slice) = input.get(rs..re) {
            out.extend_from_slice(slice);
        }
    }
}

/// True when `raw` is a canonical JSON primitive (`true`, `false`, `null`, or a
/// simple non-negative integer) whose byte form uniquely identifies its `Value`.
#[inline]
fn is_canonical_primitive(raw: &[u8]) -> bool {
    if raw == b"true" || raw == b"false" || raw == b"null" {
        return true;
    }
    let Some(&first) = raw.first() else {
        return false;
    };
    if raw.len() == 1 {
        return first.is_ascii_digit();
    }
    (b'1'..=b'9').contains(&first) && raw.len() <= 19 && raw.iter().all(u8::is_ascii_digit)
}

impl Editor<'_, '_> {
    #[inline]
    fn ws(&mut self) {
        while let Some(&b) = self.input.get(self.pos) {
            if b > b' ' || !matches!(b, b' ' | b'\n' | b'\r' | b'\t') {
                break;
            }
            self.pos = self.pos.wrapping_add(1);
        }
    }

    #[inline]
    pub(crate) fn peek(&self) -> Result<u8, CompatError> {
        self.input.get(self.pos).copied().ok_or(CompatError::Malformed(self.pos))
    }

    #[inline]
    fn expect_byte(&mut self, byte: u8) -> Result<(), CompatError> {
        if self.peek()? != byte {
            return Err(CompatError::Malformed(self.pos));
        }
        self.pos = self.pos.wrapping_add(1);
        Ok(())
    }

    /// End (exclusive) of the string starting at `start` (on its quote).
    #[inline]
    fn string_end(&self, start: usize) -> Result<usize, CompatError> {
        let bytes = self.input;
        let Some(rest) = bytes.get(start.wrapping_add(1)..) else {
            return Err(CompatError::Malformed(start));
        };
        let mut iter = rest.iter();
        while let Some(&b) = iter.next() {
            if b == b'"' {
                return Ok(bytes.len().wrapping_sub(iter.len()));
            }
            if b == b'\\' {
                iter.next();
            }
        }
        Err(CompatError::Malformed(start))
    }

    /// End (exclusive) of a JSON key string starting at `start`, plus `(saw_escape, is_ascii)`.
    #[inline]
    fn scan_key_string(&self, start: usize) -> Result<(usize, bool, bool), CompatError> {
        let bytes = self.input;
        let Some(rest) = bytes.get(start.wrapping_add(1)..) else {
            return Err(CompatError::Malformed(start));
        };
        let mut iter = rest.iter();
        let mut saw_escape = false;
        let mut high_bits: u8 = 0;
        while let Some(&b) = iter.next() {
            if b == b'"' {
                return Ok((
                    bytes.len().wrapping_sub(iter.len()),
                    saw_escape,
                    (high_bits & 0x80) == 0,
                ));
            }
            if b == b'\\' {
                saw_escape = true;
                iter.next();
            } else {
                high_bits |= b;
            }
        }
        Err(CompatError::Malformed(start))
    }

    /// End (exclusive) of a JSON string starting at `start`, plus `(saw_escape, is_ascii, saw_ctrl)`.
    #[inline]
    pub(crate) fn scan_string_meta(
        &self,
        start: usize,
    ) -> Result<(usize, bool, bool, bool), CompatError> {
        let bytes = self.input;
        let mut i = start.wrapping_add(1);
        let mut saw_escape = false;
        let mut non_ascii: u64 = 0;
        let mut saw_ctrl = false;
        loop {
            while let Some((&arr, _)) = bytes.get(i..).and_then(<[u8]>::split_first_chunk::<8>) {
                let word = u64::from_le_bytes(arr);
                let q = swar_eq(word, SWAR_QUOTES);
                let s = swar_eq(word, SWAR_SLASHES);
                let hits = q | s;
                if hits == 0 {
                    non_ascii |= word & SWAR_HIGHS;
                    if swar_has_ctrl(word) {
                        saw_ctrl = true;
                    }
                    i = i.wrapping_add(8);
                } else {
                    let offset = (hits.trailing_zeros() >> 3) as usize;
                    if offset > 0 {
                        let mask = (1u64 << (offset << 3)).wrapping_sub(1);
                        let prefix = word & mask;
                        non_ascii |= prefix & SWAR_HIGHS;
                        if swar_has_ctrl(prefix | (SWAR_SPACES & !mask)) {
                            saw_ctrl = true;
                        }
                    }
                    if s == 0 {
                        return Ok((
                            i.wrapping_add(offset).wrapping_add(1),
                            saw_escape,
                            non_ascii == 0,
                            saw_ctrl,
                        ));
                    }
                    i = i.wrapping_add(offset);
                    break;
                }
            }
            match bytes.get(i) {
                Some(b'"') => {
                    return Ok((i.wrapping_add(1), saw_escape, non_ascii == 0, saw_ctrl));
                }
                Some(b'\\') => {
                    saw_escape = true;
                    i = i.wrapping_add(2);
                }
                Some(&byte) => {
                    non_ascii |= u64::from(byte & 0x80);
                    if byte < 0x20 {
                        saw_ctrl = true;
                    }
                    i = i.wrapping_add(1);
                }
                None => return Err(CompatError::Malformed(start)),
            }
        }
    }

    /// End (exclusive) of the value starting at `self.pos`, without parsing it.
    pub(crate) fn value_end(&self) -> Result<usize, CompatError> {
        let bytes = self.input;
        let start = self.pos;
        match self.peek()? {
            b'"' => self.string_end(start),
            b'{' | b'[' => {
                let Some(rest) = bytes.get(start.wrapping_add(1)..) else {
                    return Err(CompatError::Malformed(start));
                };
                let mut iter = rest.iter();
                let mut depth = 1usize;
                while let Some(&b) = iter.next() {
                    match classify(b) {
                        PLAIN => {}
                        QUOTE => {
                            let mut closed = false;
                            while let Some(&sb) = iter.next() {
                                if sb == b'"' {
                                    closed = true;
                                    break;
                                }
                                if sb == b'\\' {
                                    iter.next();
                                }
                            }
                            if !closed {
                                return Err(CompatError::Malformed(start));
                            }
                        }
                        OPEN => depth = depth.wrapping_add(1),
                        _ => {
                            depth = depth.wrapping_sub(1);
                            if depth == 0 {
                                return Ok(bytes.len().wrapping_sub(iter.len()));
                            }
                        }
                    }
                }
                Err(CompatError::Malformed(start))
            }
            _ => {
                let Some(rest) = bytes.get(start..) else {
                    return Err(CompatError::Malformed(start));
                };
                let len = rest.iter().position(|&b| is_prim_end(b)).unwrap_or(rest.len());
                if len == 0 {
                    return Err(CompatError::Malformed(start));
                }
                Ok(start.wrapping_add(len))
            }
        }
    }

    #[inline]
    pub(crate) fn copy_value(&mut self) -> Result<(), CompatError> {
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
        if let Some(leaf) = &node.leaf_conv {
            return self.apply_leaf_conv(node, leaf);
        }
        if node.is_value_map_only() {
            return self.apply_value_map(node);
        }
        if let Some(partial) = &node.partial_slow {
            return match self.peek()? {
                b'{' => self.object_partial_slow(node, partial),
                b'[' => {
                    if node.wild.is_some() {
                        self.array(node)
                    } else {
                        self.copy_value()
                    }
                }
                _ => self.copy_value(),
            };
        }
        if !node.slow.is_empty() || !node.value_map.is_empty() {
            return self.materialize(node);
        }
        match self.peek()? {
            b'{' => self.object(node),
            b'[' => {
                if node.wild.is_some() {
                    self.array(node)
                } else {
                    self.copy_value()
                }
            }
            _ => self.copy_value(),
        }
    }

    /// Zero-parse fast path for leaf `RenameValue` chains; falls back to `serde_json`
    /// only for escaped strings, non-canonical numbers, objects, or arrays.
    fn apply_value_map(&mut self, node: &Node) -> Result<(), CompatError> {
        let start = self.pos;
        let first_byte = self.peek()?;
        if first_byte == b'"' {
            let (end, saw_escape, is_ascii, saw_ctrl) = self.scan_string_meta(start)?;
            let raw = self.input.get(start..end).ok_or(CompatError::Malformed(start))?;
            if !saw_escape && is_ascii && !saw_ctrl {
                for entry in &node.value_map {
                    if entry.from_json.as_slice() == raw {
                        self.out.extend_from_slice(&entry.to_json);
                        self.pos = end;
                        return Ok(());
                    }
                }
                self.out.extend_from_slice(raw);
                self.pos = end;
                return Ok(());
            }
            return self.apply_value_map_fallback(node, start, end);
        }
        let end = self.value_end()?;
        let raw = self.input.get(start..end).ok_or(CompatError::Malformed(start))?;
        if is_canonical_primitive(raw) {
            for entry in &node.value_map {
                if entry.from_json.as_slice() == raw {
                    self.out.extend_from_slice(&entry.to_json);
                    self.pos = end;
                    return Ok(());
                }
            }
            self.out.extend_from_slice(raw);
            self.pos = end;
            return Ok(());
        }
        self.apply_value_map_fallback(node, start, end)
    }

    #[cold]
    fn apply_value_map_fallback(
        &mut self,
        node: &Node,
        start: usize,
        end: usize,
    ) -> Result<(), CompatError> {
        let raw = self.input.get(start..end).ok_or(CompatError::Malformed(start))?;
        let value: Value =
            serde_json::from_slice(raw).map_err(|_| CompatError::Malformed(start))?;
        for entry in &node.value_map {
            if value == entry.from {
                self.out.extend_from_slice(&entry.to_json);
                self.pos = end;
                return Ok(());
            }
        }
        self.out.extend_from_slice(raw);
        self.pos = end;
        Ok(())
    }

    pub(crate) fn materialize(&mut self, node: &Node) -> Result<(), CompatError> {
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
        self.pos = self.pos.wrapping_add(1);
        self.out.push(b'[');
        let element = node.wild.as_deref();
        self.ws();
        if self.peek()? == b']' {
            self.pos = self.pos.wrapping_add(1);
            self.out.push(b']');
            return Ok(());
        }
        loop {
            self.ws();
            self.value(element)?;
            self.ws();
            match self.peek()? {
                b',' => {
                    self.pos = self.pos.wrapping_add(1);
                    self.out.push(b',');
                }
                b']' => {
                    self.pos = self.pos.wrapping_add(1);
                    self.out.push(b']');
                    return Ok(());
                }
                _ => return Err(CompatError::Malformed(self.pos)),
            }
        }
    }

    /// Streams an untouched object member, coalescing adjacent compact `"key":<value>` pairs
    /// into `raw_run` when there is no wildcard sub-trie.
    #[inline]
    fn passthrough_member(
        &mut self,
        node: &Node,
        key_span: (usize, usize),
        raw_key: &[u8],
        val_start: usize,
        raw_run: &mut Option<(usize, usize)>,
        first: &mut bool,
    ) -> Result<(), CompatError> {
        let (key_start, key_end) = key_span;
        if node.wild.is_none()
            && val_start == key_end.wrapping_add(1)
            && self.input.get(key_end) == Some(&b':')
        {
            let end = self.value_end()?;
            self.pos = end;
            match *raw_run {
                Some((rs, re))
                    if key_start == re.wrapping_add(1) && self.input.get(re) == Some(&b',') =>
                {
                    *raw_run = Some((rs, end));
                }
                _ => {
                    flush_raw(self.input, self.out, raw_run, first);
                    *raw_run = Some((key_start, end));
                }
            }
        } else {
            flush_raw(self.input, self.out, raw_run, first);
            if !*first {
                self.out.push(b',');
            }
            *first = false;
            self.out.extend_from_slice(raw_key);
            self.out.push(b':');
            self.value(node.wild.as_deref())?;
        }
        Ok(())
    }

    fn object(&mut self, node: &Node) -> Result<(), CompatError> {
        self.pos = self.pos.wrapping_add(1);
        self.out.push(b'{');
        let mut first = true;
        let mut raw_run: Option<(usize, usize)> = None;
        let mut seen =
            if node.has_defaults { SeenMask::new(node.members.len()) } else { SeenMask::Small(0) };
        self.ws();
        if self.peek()? == b'}' {
            self.pos = self.pos.wrapping_add(1);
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
                    let dropped = matched.is_none() && node.drops_bytes(inner);
                    (matched, dropped)
                } else {
                    let decoded;
                    let key_bytes: &[u8] = if saw_escape {
                        decoded = serde_json::from_slice::<String>(raw_key)
                            .map_err(|_| CompatError::Malformed(key_start))?;
                        decoded.as_bytes()
                    } else {
                        std::str::from_utf8(inner)
                            .map_err(|_| CompatError::Malformed(key_start))?;
                        inner
                    };
                    let matched = node.lookup_bytes(key_bytes);
                    let dropped = matched.is_none() && node.drops_bytes(key_bytes);
                    (matched, dropped)
                };
                match matched {
                    Some(index) => {
                        flush_raw(self.input, self.out, &mut raw_run, &mut first);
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
                    None if dropped => {
                        flush_raw(self.input, self.out, &mut raw_run, &mut first);
                        self.skip_value()?;
                    }
                    None => {
                        self.passthrough_member(
                            node,
                            (key_start, key_end),
                            raw_key,
                            val_start,
                            &mut raw_run,
                            &mut first,
                        )?;
                    }
                }
                self.ws();
                match self.peek()? {
                    b',' => self.pos = self.pos.wrapping_add(1),
                    b'}' => {
                        self.pos = self.pos.wrapping_add(1);
                        break;
                    }
                    _ => return Err(CompatError::Malformed(self.pos)),
                }
            }
        }
        flush_raw(self.input, self.out, &mut raw_run, &mut first);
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

    /// Rewrites an object whose `slow` ops touch only specific top-level keys:
    /// all other members stream verbatim (with coalesced raw copies), while only
    /// keys in `partial` are parsed into a tiny `Map` and transformed.
    fn object_partial_slow(
        &mut self,
        node: &Node,
        partial: &PartialSlow,
    ) -> Result<(), CompatError> {
        self.pos = self.pos.wrapping_add(1);
        self.out.push(b'{');
        let mut first = true;
        let mut raw_run: Option<(usize, usize)> = None;
        let mut seen =
            if node.has_defaults { SeenMask::new(node.members.len()) } else { SeenMask::Small(0) };
        let mut slow_map = Map::new();
        self.ws();
        if self.peek()? == b'}' {
            self.pos = self.pos.wrapping_add(1);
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
                let decoded;
                let key_bytes: &[u8] = if !saw_escape && is_ascii {
                    inner
                } else if saw_escape {
                    decoded = serde_json::from_slice::<String>(raw_key)
                        .map_err(|_| CompatError::Malformed(key_start))?;
                    decoded.as_bytes()
                } else {
                    std::str::from_utf8(inner).map_err(|_| CompatError::Malformed(key_start))?;
                    inner
                };
                let matched = node.lookup_bytes(key_bytes);
                let dropped = matched.is_none() && node.drops_bytes(key_bytes);
                match matched {
                    Some(index) => {
                        if node.has_defaults {
                            seen.set(index);
                        }
                        if let Some(member) = node.members.get(index) {
                            if let Some(output) = &member.output {
                                if member.output_in_slow {
                                    let val = self.parse_rewritten_value(Some(&member.node))?;
                                    slow_map.insert(output.clone(), val);
                                } else {
                                    flush_raw(self.input, self.out, &mut raw_run, &mut first);
                                    if !first {
                                        self.out.push(b',');
                                    }
                                    first = false;
                                    self.out.extend_from_slice(&member.output_json);
                                    self.value(Some(&member.node))?;
                                }
                            } else {
                                flush_raw(self.input, self.out, &mut raw_run, &mut first);
                                self.skip_value()?;
                            }
                        }
                    }
                    None if dropped => {
                        flush_raw(self.input, self.out, &mut raw_run, &mut first);
                        self.skip_value()?;
                    }
                    None => {
                        if partial.contains_bytes(key_bytes) {
                            let key_str = std::str::from_utf8(key_bytes)
                                .map_err(|_| CompatError::Malformed(key_start))?
                                .to_owned();
                            let val = self.parse_rewritten_value(node.wild.as_deref())?;
                            slow_map.insert(key_str, val);
                        } else {
                            self.passthrough_member(
                                node,
                                (key_start, key_end),
                                raw_key,
                                val_start,
                                &mut raw_run,
                                &mut first,
                            )?;
                        }
                    }
                }
                self.ws();
                match self.peek()? {
                    b',' => self.pos = self.pos.wrapping_add(1),
                    b'}' => {
                        self.pos = self.pos.wrapping_add(1);
                        break;
                    }
                    _ => return Err(CompatError::Malformed(self.pos)),
                }
            }
        }
        flush_raw(self.input, self.out, &mut raw_run, &mut first);
        if node.has_defaults {
            for (index, member) in node.members.iter().enumerate() {
                if seen.get(index) || member.output.is_none() {
                    continue;
                }
                if member.output_in_slow {
                    if let (Some(output), Some(default)) = (&member.output, &member.default) {
                        slow_map.insert(output.clone(), default.clone());
                    }
                } else if !member.default_entry_json.is_empty() {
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

        let mut slow_val = Value::Object(slow_map);
        for op in &node.slow {
            apply_op(&mut slow_val, op);
        }
        if let Value::Object(final_map) = slow_val {
            for (k, v) in &final_map {
                if !first {
                    self.out.push(b',');
                }
                first = false;
                let kb = k.as_bytes();
                if kb.iter().all(|&b| b >= 0x20 && b != b'"' && b != b'\\') {
                    self.out.push(b'"');
                    self.out.extend_from_slice(kb);
                    self.out.extend_from_slice(b"\":");
                } else {
                    serde_json::to_writer(&mut *self.out, k)
                        .map_err(|_| CompatError::Malformed(self.pos))?;
                    self.out.push(b':');
                }
                serde_json::to_writer(&mut *self.out, v)
                    .map_err(|_| CompatError::Malformed(self.pos))?;
            }
        }
        self.out.push(b'}');
        Ok(())
    }

    /// Parses the next value into `serde_json::Value`, applying `sub` if non-identity.
    fn parse_rewritten_value(&mut self, sub: Option<&Node>) -> Result<Value, CompatError> {
        let Some(sub) = sub.filter(|n| !n.is_identity()) else {
            let start = self.pos;
            let end = self.value_end()?;
            let slice = self.input.get(start..end).ok_or(CompatError::Malformed(start))?;
            let val: Value =
                serde_json::from_slice(slice).map_err(|_| CompatError::Malformed(start))?;
            self.pos = end;
            return Ok(val);
        };
        let start = self.pos;
        let mut scratch = std::mem::take(&mut self.scratch);
        scratch.clear();
        let mut sub_editor =
            Editor { input: self.input, pos: self.pos, out: &mut scratch, scratch: Vec::new() };
        sub_editor.value(Some(sub))?;
        self.pos = sub_editor.pos;
        let val =
            serde_json::from_slice::<Value>(&scratch).map_err(|_| CompatError::Malformed(start));
        self.scratch = scratch;
        val
    }
}
