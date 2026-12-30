//! Zero-DOM streaming fast path for pure leaf scalar/wrapper `Conversion` pipelines.

use crate::CompatError;
use crate::stream::Editor;
use crate::trie::{LeafScalarConv, Node};

/// True when `bytes` is a canonical JSON integer that fits comfortably in `i64`
/// (<= 18 digits, no leading zero, not `-0`, no fraction or exponent).
#[inline]
fn is_canonical_small_int(bytes: &[u8]) -> bool {
    let Some(&first) = bytes.first() else {
        return false;
    };
    if first == b'0' {
        return bytes.len() == 1;
    }
    let digits = if first == b'-' {
        let Some(rest) = bytes.get(1..) else {
            return false;
        };
        let Some(&d0) = rest.first() else {
            return false;
        };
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

impl Editor<'_, '_> {
    /// Zero-DOM streaming fast path for pure leaf scalar/wrapper `Conversion` pipelines;
    /// falls back to `materialize` for escapes, floats, and overflow-sized numbers.
    pub(crate) fn apply_leaf_conv(
        &mut self,
        node: &Node,
        leaf: &LeafScalarConv,
    ) -> Result<(), CompatError> {
        match leaf {
            LeafScalarConv::NumberToString => {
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
            LeafScalarConv::StringToNumber => {
                let start = self.pos;
                if self.peek()? != b'"' {
                    return self.copy_value();
                }
                let (end, saw_escape, is_ascii, saw_ctrl) = self.scan_string_meta(start)?;
                if !saw_escape
                    && is_ascii
                    && !saw_ctrl
                    && let Some(raw) = self.input.get(start..end)
                    && let Some(inner) =
                        self.input.get(start.wrapping_add(1)..end.saturating_sub(1))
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
            LeafScalarConv::StringToNumberThenString => {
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
                    let (end, saw_escape, is_ascii, saw_ctrl) = self.scan_string_meta(start)?;
                    if !saw_escape
                        && is_ascii
                        && !saw_ctrl
                        && let Some(raw) = self.input.get(start..end)
                        && let Some(inner) =
                            self.input.get(start.wrapping_add(1)..end.saturating_sub(1))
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
            LeafScalarConv::BoolToNumber => {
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
            LeafScalarConv::NumberToBool => {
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
            LeafScalarConv::Wrap => {
                self.out.push(b'[');
                self.copy_value()?;
                self.out.push(b']');
                Ok(())
            }
            LeafScalarConv::Nest { prefix_json } => {
                self.out.push(b'{');
                self.out.extend_from_slice(prefix_json);
                self.copy_value()?;
                self.out.push(b'}');
                Ok(())
            }
        }
    }
}
