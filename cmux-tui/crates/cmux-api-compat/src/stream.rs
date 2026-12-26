//! Forward-only recursive-descent JSON editor.
//!
//! It walks the input once, left to right, and writes the output as it goes.
//! A value whose path matches no trie node is located by a SWAR structural scan
//! and copied with one `extend_from_slice`: nothing in it can matter for
//! compatibility, so it is never parsed. Consecutive untouched object members
//! are coalesced into a single bulk copy, pure leaf conversions stream without
//! `serde_json::Value` allocation, and object-local moves only parse the
//! specific keys they touch.
//!
//! The fast path does not validate the bytes it copies; the peer's own parser
//! still does. The parts the editor walks are checked and reported as
//! [`CompatError::Malformed`].

use serde_json::{Map, Value};

use crate::CompatError;
use crate::change::LeafConv;
use crate::trie::{ExecMode, KeyAction, Node, PartialSlow, SlowOp};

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
    if let Some(rest) = input.get(tail..) {
        editor.out.extend_from_slice(rest);
    }
    Ok(())
}

struct Editor<'a, 'o> {
    input: &'a [u8],
    pos: usize,
    out: &'o mut Vec<u8>,
    scratch: Vec<u8>,
}

const LO_BITS: u64 = 0x0101_0101_0101_0101;
const HI_BITS: u64 = 0x8080_8080_8080_8080;
const QUOTE_WORD: u64 = 0x2222_2222_2222_2222;
const BACKSLASH_WORD: u64 = 0x5c5c_5c5c_5c5c_5c5c;
const CASE_BIT_WORD: u64 = 0x2020_2020_2020_2020;
const OPEN_OR_WORD: u64 = 0x7b7b_7b7b_7b7b_7b7b;
const CLOSE_OR_WORD: u64 = 0x7d7d_7d7d_7d7d_7d7d;

#[inline(always)]
fn has_zero_byte(x: u64) -> u64 {
    x.wrapping_sub(LO_BITS) & !x & HI_BITS
}

/// Packs the high bit (bit 7) of each of the 8 bytes of `high_bits` into an 8-bit
/// bitmask where bit `k` corresponds to byte `k` (zero-carry SWAR movemask).
#[inline(always)]
fn movemask8(high_bits: u64) -> u8 {
    ((high_bits >> 7).wrapping_mul(0x0102_0408_1020_4080) >> 56) as u8
}

#[inline]
fn is_canonical_small_int(bytes: &[u8]) -> bool {
    let Some(&first) = bytes.first() else { return false };
    if first == b'0' {
        return bytes.len() == 1;
    }
    let digits = if first == b'-' {
        let Some(rest) = bytes.get(1..) else { return false };
        let Some(&d0) = rest.first() else { return false };
        if !matches!(d0, b'1'..=b'9') {
            return false;
        }
        rest
    } else if matches!(first, b'1'..=b'9') {
        bytes
    } else {
        return false;
    };
    digits.len() <= 18 && digits.iter().all(u8::is_ascii_digit)
}

/// Bitmask tracking which active defaults (`0..default_count`) are still missing.
enum DefaultTracker {
    None,
    Mask(u64),
    Overflow(u64, Vec<bool>),
}

impl DefaultTracker {
    #[inline]
    fn new(default_count: usize) -> Self {
        if default_count == 0 {
            Self::None
        } else if default_count <= 64 {
            let mask = if default_count == 64 { u64::MAX } else { (1u64 << default_count) - 1 };
            Self::Mask(mask)
        } else {
            Self::Overflow(u64::MAX, vec![true; default_count - 64])
        }
    }

    #[inline]
    fn mark_seen(&mut self, index: usize) {
        match self {
            Self::None => {}
            Self::Mask(mask) => {
                if index < 64 {
                    *mask &= !(1u64 << index);
                }
            }
            Self::Overflow(mask, rest) => {
                if index < 64 {
                    *mask &= !(1u64 << index);
                } else if let Some(missing) = rest.get_mut(index - 64) {
                    *missing = false;
                }
            }
        }
    }

    #[inline]
    fn for_each_missing<F: FnMut(usize) -> Result<(), CompatError>>(
        &self,
        mut f: F,
    ) -> Result<(), CompatError> {
        match self {
            Self::None => Ok(()),
            Self::Mask(mask) => {
                let mut m = *mask;
                while m != 0 {
                    let idx = m.trailing_zeros() as usize;
                    m &= m - 1;
                    f(idx)?;
                }
                Ok(())
            }
            Self::Overflow(mask, rest) => {
                let mut m = *mask;
                while m != 0 {
                    let idx = m.trailing_zeros() as usize;
                    m &= m - 1;
                    f(idx)?;
                }
                for (offset, &missing) in rest.iter().enumerate() {
                    if missing {
                        f(64 + offset)?;
                    }
                }
                Ok(())
            }
        }
    }
}

impl Editor<'_, '_> {
    #[inline]
    fn ws(&mut self) {
        while let Some(&b) = self.input.get(self.pos) {
            if b > b' ' || !matches!(b, b' ' | b'\n' | b'\r' | b'\t') {
                return;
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

    /// Scans a JSON string starting at `start` (on its opening `"`).
    /// Returns `(end_exclusive, has_escape, has_non_ascii)`.
    #[inline]
    fn string_end_info(&self, start: usize) -> Result<(usize, bool, bool), CompatError> {
        let bytes = self.input;
        let len = bytes.len();
        let mut i = start + 1;
        let mut has_escape = false;
        let mut non_ascii_acc = 0u64;
        while i + 8 <= len {
            let Some(chunk) = bytes.get(i..i + 8) else { break };
            let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
            let word = u64::from_le_bytes(arr);
            let q = has_zero_byte(word ^ QUOTE_WORD);
            let bs = has_zero_byte(word ^ BACKSLASH_WORD);
            let mask = q | bs;
            if mask == 0 {
                non_ascii_acc |= word & HI_BITS;
                i += 8;
                continue;
            }
            let tz = mask.trailing_zeros();
            let offset = (tz as usize) >> 3;
            if (q & (1u64 << tz)) != 0 {
                if offset > 0 {
                    let prefix_mask = (1u64 << (offset * 8)) - 1;
                    non_ascii_acc |= word & HI_BITS & prefix_mask;
                }
                return Ok((i + offset + 1, has_escape, non_ascii_acc != 0));
            }
            has_escape = true;
            i += offset + 2;
        }
        while let Some(&b) = bytes.get(i) {
            if b == b'"' {
                return Ok((i + 1, has_escape, non_ascii_acc != 0));
            }
            if b == b'\\' {
                has_escape = true;
                i += 2;
            } else {
                non_ascii_acc |= u64::from(b & 0x80);
                i += 1;
            }
        }
        Err(CompatError::Malformed(start))
    }

    /// End (exclusive) of the string starting at `start` (on its quote).
    #[inline]
    fn string_end(&self, start: usize) -> Result<usize, CompatError> {
        let bytes = self.input;
        let len = bytes.len();
        let mut i = start + 1;
        while i + 8 <= len {
            let Some(chunk) = bytes.get(i..i + 8) else { break };
            let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
            let word = u64::from_le_bytes(arr);
            let q = has_zero_byte(word ^ QUOTE_WORD);
            let bs = has_zero_byte(word ^ BACKSLASH_WORD);
            let mask = q | bs;
            if mask == 0 {
                i += 8;
                continue;
            }
            let tz = mask.trailing_zeros();
            let offset = (tz as usize) >> 3;
            if (q & (1u64 << tz)) != 0 {
                return Ok(i + offset + 1);
            }
            i += offset + 2;
        }
        while let Some(&b) = bytes.get(i) {
            if b == b'"' {
                return Ok(i + 1);
            }
            if b == b'\\' {
                i += 2;
            } else {
                i += 1;
            }
        }
        Err(CompatError::Malformed(start))
    }

    /// End (exclusive) of the value starting at `self.pos`, without parsing it.
    ///
    /// For compound `{...}` / `[...]` values, scans 8 bytes per iteration using
    /// a branchless SWAR prefix-XOR quote mask so strings never trigger per-quote
    /// branches or `string_end` calls unless a chunk contains a backslash.
    fn value_end(&self) -> Result<usize, CompatError> {
        let bytes = self.input;
        let len = bytes.len();
        let start = self.pos;
        match self.peek()? {
            b'"' => self.string_end(start),
            b'{' | b'[' => {
                let mut depth = 1usize;
                let mut i = start + 1;
                let mut prev_in_str = 0u8;
                while i + 8 <= len {
                    let Some(chunk) = bytes.get(i..i + 8) else { break };
                    let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
                    let word = u64::from_le_bytes(arr);
                    if has_zero_byte(word ^ BACKSLASH_WORD) == 0 {
                        let q_word = has_zero_byte(word ^ QUOTE_WORD);
                        if q_word == 0 && prev_in_str != 0 {
                            i += 8;
                            continue;
                        }
                        let w_or = word | CASE_BIT_WORD;
                        let open_word = has_zero_byte(w_or ^ OPEN_OR_WORD);
                        let close_word = has_zero_byte(w_or ^ CLOSE_OR_WORD);
                        if (open_word | close_word) == 0 {
                            if q_word != 0 {
                                prev_in_str ^= 0u8.wrapping_sub((q_word.count_ones() & 1) as u8);
                            }
                            i += 8;
                            continue;
                        }
                        if q_word == 0 {
                            // `prev_in_str` is 0 here, so every brace/bracket in this word is real.
                            let opens = open_word.count_ones() as usize;
                            let closes = close_word.count_ones() as usize;
                            if closes == 0 {
                                depth += opens;
                                i += 8;
                                continue;
                            }
                            if depth > closes {
                                depth = depth + opens - closes;
                                i += 8;
                                continue;
                            }
                            let open_bits = movemask8(open_word);
                            let close_bits = movemask8(close_word);
                            let mut structural = open_bits | close_bits;
                            while structural != 0 {
                                let tz = structural.trailing_zeros();
                                let bit = 1u8 << tz;
                                if (open_bits & bit) != 0 {
                                    depth += 1;
                                } else {
                                    depth -= 1;
                                    if depth == 0 {
                                        return Ok(i + tz as usize + 1);
                                    }
                                }
                                structural &= structural - 1;
                            }
                            i += 8;
                            continue;
                        }
                        let q_bits = movemask8(q_word);
                        let mut p = q_bits;
                        p ^= p << 1;
                        p ^= p << 2;
                        p ^= p << 4;
                        let inside_string = p ^ prev_in_str;
                        prev_in_str = 0u8.wrapping_sub(inside_string >> 7);

                        let open_bits = movemask8(open_word) & !inside_string;
                        let close_bits = movemask8(close_word) & !inside_string;
                        if close_bits == 0 {
                            depth += open_bits.count_ones() as usize;
                            i += 8;
                            continue;
                        }
                        let closes = close_bits.count_ones() as usize;
                        if depth > closes {
                            depth = depth + open_bits.count_ones() as usize - closes;
                            i += 8;
                            continue;
                        }
                        let mut structural = open_bits | close_bits;
                        while structural != 0 {
                            let tz = structural.trailing_zeros();
                            let bit = 1u8 << tz;
                            if (open_bits & bit) != 0 {
                                depth += 1;
                            } else {
                                depth -= 1;
                                if depth == 0 {
                                    return Ok(i + tz as usize + 1);
                                }
                            }
                            structural &= structural - 1;
                        }
                        i += 8;
                    } else {
                        let limit = (i + 8).min(len);
                        while i < limit {
                            let Some(&b) = bytes.get(i) else { break };
                            if prev_in_str != 0 {
                                if b == b'"' {
                                    prev_in_str = 0;
                                    i += 1;
                                } else if b == b'\\' {
                                    i += 2;
                                } else {
                                    i += 1;
                                }
                            } else {
                                match b {
                                    b'"' => {
                                        prev_in_str = 0xFF;
                                        i += 1;
                                    }
                                    b'{' | b'[' => {
                                        depth += 1;
                                        i += 1;
                                    }
                                    b'}' | b']' => {
                                        depth -= 1;
                                        i += 1;
                                        if depth == 0 {
                                            return Ok(i);
                                        }
                                    }
                                    _ => i += 1,
                                }
                            }
                        }
                    }
                }
                while let Some(&b) = bytes.get(i) {
                    if prev_in_str != 0 {
                        if b == b'"' {
                            prev_in_str = 0;
                            i += 1;
                        } else if b == b'\\' {
                            i += 2;
                        } else {
                            i += 1;
                        }
                    } else {
                        match b {
                            b'"' => {
                                prev_in_str = 0xFF;
                                i += 1;
                            }
                            b'{' | b'[' => {
                                depth += 1;
                                i += 1;
                            }
                            b'}' | b']' => {
                                depth -= 1;
                                i += 1;
                                if depth == 0 {
                                    return Ok(i);
                                }
                            }
                            _ => i += 1,
                        }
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
        match &node.exec_mode {
            ExecMode::Stream => match self.peek()? {
                b'{' => self.object_stream(node),
                b'[' => {
                    if node.wild.is_some() {
                        self.array(node)
                    } else {
                        self.copy_value()
                    }
                }
                _ => self.copy_value(),
            },
            ExecMode::LeafConv => self.leaf_conv(node),
            ExecMode::PartialObject(partial) => match self.peek()? {
                b'{' => self.object_partial_slow(node, partial),
                b'[' => {
                    if node.wild.is_some() {
                        self.array(node)
                    } else {
                        self.copy_value()
                    }
                }
                _ => self.copy_value(),
            },
            ExecMode::FullMaterialize => self.materialize(node),
        }
    }

    /// Streams pure leaf conversions without building a `serde_json::Value` DOM
    /// for common scalar JSON values; falls back to `materialize` for escapes,
    /// floats, and compound literals.
    fn leaf_conv(&mut self, node: &Node) -> Result<(), CompatError> {
        let [SlowOp::LeafConv(convs)] = node.slow.as_slice() else {
            return self.materialize(node);
        };
        match convs.as_slice() {
            [LeafConv::ValueMap(entries)] => {
                let start = self.pos;
                let b = self.peek()?;
                if b == b'"' {
                    let (end, has_escape, _) = self.string_end_info(start)?;
                    if !has_escape && let Some(raw) = self.input.get(start..end) {
                        for entry in entries {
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
                } else if matches!(b, b't' | b'f' | b'n') {
                    let end = self.value_end()?;
                    if let Some(raw) = self.input.get(start..end)
                        && matches!(raw, b"true" | b"false" | b"null")
                    {
                        for entry in entries {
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
                } else if b == b'-' || b.is_ascii_digit() {
                    let end = self.value_end()?;
                    if let Some(raw) = self.input.get(start..end)
                        && is_canonical_small_int(raw)
                    {
                        for entry in entries {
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
                }
                self.materialize(node)
            }
            [LeafConv::NumberToString] => {
                let start = self.pos;
                let b = self.peek()?;
                if b != b'-' && !b.is_ascii_digit() {
                    return self.copy_value();
                }
                let end = self.value_end()?;
                if let Some(raw) = self.input.get(start..end)
                    && is_canonical_small_int(raw)
                {
                    self.out.push(b'"');
                    self.out.extend_from_slice(raw);
                    self.out.push(b'"');
                    self.pos = end;
                    return Ok(());
                }
                self.materialize(node)
            }
            [LeafConv::StringToNumber] => {
                let start = self.pos;
                if self.peek()? != b'"' {
                    return self.copy_value();
                }
                let (end, has_escape, _) = self.string_end_info(start)?;
                if !has_escape
                    && let Some(raw) = self.input.get(start..end)
                    && let Some(inner) = self.input.get(start + 1..end - 1)
                {
                    if is_canonical_small_int(inner) {
                        self.out.extend_from_slice(inner);
                        self.pos = end;
                        return Ok(());
                    }
                    if inner.first().is_none_or(|&c| c != b'-' && !c.is_ascii_digit()) {
                        self.out.extend_from_slice(raw);
                        self.pos = end;
                        return Ok(());
                    }
                }
                self.materialize(node)
            }
            [LeafConv::StringToNumber, LeafConv::NumberToString] => {
                let start = self.pos;
                let b = self.peek()?;
                if b == b'-' || b.is_ascii_digit() {
                    let end = self.value_end()?;
                    if let Some(raw) = self.input.get(start..end)
                        && is_canonical_small_int(raw)
                    {
                        self.out.push(b'"');
                        self.out.extend_from_slice(raw);
                        self.out.push(b'"');
                        self.pos = end;
                        return Ok(());
                    }
                    return self.materialize(node);
                }
                if b == b'"' {
                    let (end, has_escape, _) = self.string_end_info(start)?;
                    if !has_escape
                        && let Some(raw) = self.input.get(start..end)
                        && let Some(inner) = self.input.get(start + 1..end - 1)
                        && (is_canonical_small_int(inner)
                            || inner.first().is_none_or(|&c| c != b'-' && !c.is_ascii_digit()))
                    {
                        self.out.extend_from_slice(raw);
                        self.pos = end;
                        return Ok(());
                    }
                    return self.materialize(node);
                }
                self.copy_value()
            }
            [LeafConv::BoolToNumber] => {
                let start = self.pos;
                let b = self.peek()?;
                if b != b't' && b != b'f' {
                    return self.copy_value();
                }
                let end = self.value_end()?;
                match self.input.get(start..end) {
                    Some(b"true") => {
                        self.out.push(b'1');
                        self.pos = end;
                        Ok(())
                    }
                    Some(b"false") => {
                        self.out.push(b'0');
                        self.pos = end;
                        Ok(())
                    }
                    _ => self.materialize(node),
                }
            }
            [LeafConv::NumberToBool] => {
                let start = self.pos;
                let b = self.peek()?;
                if b != b'-' && !b.is_ascii_digit() {
                    return self.copy_value();
                }
                let end = self.value_end()?;
                if let Some(raw) = self.input.get(start..end)
                    && is_canonical_small_int(raw)
                {
                    if raw == b"0" {
                        self.out.extend_from_slice(b"false");
                    } else {
                        self.out.extend_from_slice(b"true");
                    }
                    self.pos = end;
                    return Ok(());
                }
                self.materialize(node)
            }
            [LeafConv::Wrap] => {
                self.out.push(b'[');
                self.copy_value()?;
                self.out.push(b']');
                Ok(())
            }
            [LeafConv::Nest { prefix_json, .. }] => {
                self.out.push(b'{');
                self.out.extend_from_slice(prefix_json);
                self.copy_value()?;
                self.out.push(b'}');
                Ok(())
            }
            _ => self.materialize(node),
        }
    }

    fn materialize(&mut self, node: &Node) -> Result<(), CompatError> {
        let end = self.value_end()?;
        let Some(slice) = self.input.get(self.pos..end) else {
            return Err(CompatError::Malformed(self.pos));
        };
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

    #[inline]
    fn flush_span(&mut self, span: &mut Option<(usize, usize)>, first: &mut bool) {
        if let Some((start, end)) = span.take()
            && let Some(slice) = self.input.get(start..end)
        {
            if !*first {
                self.out.push(b',');
            }
            *first = false;
            self.out.extend_from_slice(slice);
        }
    }

    fn object_stream(&mut self, node: &Node) -> Result<(), CompatError> {
        self.pos += 1;
        self.out.push(b'{');
        let mut first = true;
        let mut span: Option<(usize, usize)> = None;
        let mut tracker = DefaultTracker::new(node.default_count);
        let wild = node.wild.as_deref();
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
                let (key_end, has_escape, has_non_ascii) = self.string_end_info(key_start)?;
                let Some(raw_key) = self.input.get(key_start..key_end) else {
                    return Err(CompatError::Malformed(key_start));
                };
                self.pos = key_end;
                self.ws();
                self.expect_byte(b':')?;
                self.ws();
                let val_start = self.pos;
                let decoded;
                let key_bytes: &[u8] = if has_escape {
                    decoded = serde_json::from_slice::<String>(raw_key)
                        .map_err(|_| CompatError::Malformed(key_start))?;
                    decoded.as_bytes()
                } else {
                    let Some(inner) = self.input.get(key_start + 1..key_end - 1) else {
                        return Err(CompatError::Malformed(key_start));
                    };
                    if has_non_ascii && std::str::from_utf8(inner).is_err() {
                        return Err(CompatError::Malformed(key_start));
                    }
                    inner
                };
                match node.classify_key(key_bytes) {
                    KeyAction::Member(index) => {
                        tracker.mark_seen(index);
                        if let Some(member) = node.members.get(index) {
                            if member.output.is_some() {
                                self.flush_span(&mut span, &mut first);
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
                    KeyAction::Drop => self.skip_value()?,
                    KeyAction::Pass => {
                        if wild.is_none() {
                            let val_end = self.value_end()?;
                            self.pos = val_end;
                            if val_start == key_end + 1 {
                                if let Some((_, end)) = span.as_mut()
                                    && key_start == *end + 1
                                    && self.input.get(*end) == Some(&b',')
                                {
                                    *end = val_end;
                                } else {
                                    self.flush_span(&mut span, &mut first);
                                    span = Some((key_start, val_end));
                                }
                            } else {
                                self.flush_span(&mut span, &mut first);
                                if !first {
                                    self.out.push(b',');
                                }
                                first = false;
                                self.out.extend_from_slice(raw_key);
                                self.out.push(b':');
                                if let Some(val_slice) = self.input.get(val_start..val_end) {
                                    self.out.extend_from_slice(val_slice);
                                }
                            }
                        } else {
                            self.flush_span(&mut span, &mut first);
                            if !first {
                                self.out.push(b',');
                            }
                            first = false;
                            self.out.extend_from_slice(raw_key);
                            self.out.push(b':');
                            self.value(wild)?;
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
        self.flush_span(&mut span, &mut first);
        tracker.for_each_missing(|index| {
            if let Some(member) = node.members.get(index)
                && !member.default_entry_json.is_empty()
            {
                if !first {
                    self.out.push(b',');
                }
                first = false;
                self.out.extend_from_slice(&member.default_entry_json);
            }
            Ok(())
        })?;
        self.out.push(b'}');
        Ok(())
    }

    /// Rewrites an object whose slow ops touch only specific top-level keys:
    /// every other member streams untouched (with passthrough span coalescing),
    /// while only the slow keys are parsed into a tiny `Map` and transformed.
    fn object_partial_slow(
        &mut self,
        node: &Node,
        partial: &PartialSlow,
    ) -> Result<(), CompatError> {
        self.pos += 1;
        self.out.push(b'{');
        let mut first = true;
        let mut span: Option<(usize, usize)> = None;
        let mut tracker = DefaultTracker::new(node.default_count);
        let wild = node.wild.as_deref();
        let mut slow_map = Map::new();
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
                let (key_end, has_escape, has_non_ascii) = self.string_end_info(key_start)?;
                let Some(raw_key) = self.input.get(key_start..key_end) else {
                    return Err(CompatError::Malformed(key_start));
                };
                self.pos = key_end;
                self.ws();
                self.expect_byte(b':')?;
                self.ws();
                let val_start = self.pos;
                let decoded;
                let key_bytes: &[u8] = if has_escape {
                    decoded = serde_json::from_slice::<String>(raw_key)
                        .map_err(|_| CompatError::Malformed(key_start))?;
                    decoded.as_bytes()
                } else {
                    let Some(inner) = self.input.get(key_start + 1..key_end - 1) else {
                        return Err(CompatError::Malformed(key_start));
                    };
                    if has_non_ascii && std::str::from_utf8(inner).is_err() {
                        return Err(CompatError::Malformed(key_start));
                    }
                    inner
                };
                match node.classify_key(key_bytes) {
                    KeyAction::Member(index) => {
                        tracker.mark_seen(index);
                        if let Some(member) = node.members.get(index) {
                            if let Some(output) = &member.output {
                                if member.output_in_slow {
                                    let val = self.parse_rewritten_value(Some(&member.node))?;
                                    slow_map.insert(output.clone(), val);
                                } else {
                                    self.flush_span(&mut span, &mut first);
                                    if !first {
                                        self.out.push(b',');
                                    }
                                    first = false;
                                    self.out.extend_from_slice(&member.output_json);
                                    self.value(Some(&member.node))?;
                                }
                            } else {
                                self.skip_value()?;
                            }
                        }
                    }
                    KeyAction::Drop => self.skip_value()?,
                    KeyAction::Pass => {
                        if partial.contains(key_bytes) {
                            let key_str = std::str::from_utf8(key_bytes)
                                .map_err(|_| CompatError::Malformed(key_start))?
                                .to_owned();
                            let val = self.parse_rewritten_value(wild)?;
                            slow_map.insert(key_str, val);
                        } else if wild.is_none() {
                            let val_end = self.value_end()?;
                            self.pos = val_end;
                            if val_start == key_end + 1 {
                                if let Some((_, end)) = span.as_mut()
                                    && key_start == *end + 1
                                    && self.input.get(*end) == Some(&b',')
                                {
                                    *end = val_end;
                                } else {
                                    self.flush_span(&mut span, &mut first);
                                    span = Some((key_start, val_end));
                                }
                            } else {
                                self.flush_span(&mut span, &mut first);
                                if !first {
                                    self.out.push(b',');
                                }
                                first = false;
                                self.out.extend_from_slice(raw_key);
                                self.out.push(b':');
                                if let Some(val_slice) = self.input.get(val_start..val_end) {
                                    self.out.extend_from_slice(val_slice);
                                }
                            }
                        } else {
                            self.flush_span(&mut span, &mut first);
                            if !first {
                                self.out.push(b',');
                            }
                            first = false;
                            self.out.extend_from_slice(raw_key);
                            self.out.push(b':');
                            self.value(wild)?;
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
        self.flush_span(&mut span, &mut first);
        tracker.for_each_missing(|index| {
            if let Some(member) = node.members.get(index)
                && let (Some(output), Some(default)) = (&member.output, &member.default)
            {
                if member.output_in_slow {
                    slow_map.insert(output.clone(), default.clone());
                } else if !member.default_entry_json.is_empty() {
                    if !first {
                        self.out.push(b',');
                    }
                    first = false;
                    self.out.extend_from_slice(&member.default_entry_json);
                }
            }
            Ok(())
        })?;

        let mut slow_val = Value::Object(slow_map);
        for op in &node.slow {
            op.apply(&mut slow_val);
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
            let Some(slice) = self.input.get(start..end) else {
                return Err(CompatError::Malformed(start));
            };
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
