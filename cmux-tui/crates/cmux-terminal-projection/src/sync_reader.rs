//! Binary wire reader and varint/zigzag helpers for viewport sync payloads.

use crate::style::Color;
use crate::terminal::{NARROW, SPACER_HEAD, WIDE, WIDE_TAIL};

use super::{T_EMPTY, T_SPACER_HEAD, T_TAIL, T_TAIL_TEXT, T_TEXT, T_WIDE};
use crate::sync::{SyncError, SyncStyle, usize_to_u64};

pub(in crate::sync) struct Reader<'a> {
    buf: &'a [u8],
    pub(in crate::sync) pos: usize,
}

impl<'a> Reader<'a> {
    #[inline]
    pub(in crate::sync) fn new(buf: &'a [u8]) -> Self {
        Reader { buf, pos: 0 }
    }

    #[inline]
    pub(in crate::sync) fn remaining(&self) -> usize {
        self.buf.len().saturating_sub(self.pos)
    }

    #[inline]
    pub(in crate::sync) fn peek(&self) -> Result<u8, SyncError> {
        self.buf.get(self.pos).copied().ok_or(SyncError::Truncated)
    }

    #[inline]
    pub(in crate::sync) fn u8(&mut self) -> Result<u8, SyncError> {
        let b = self.peek()?;
        self.pos = self.pos.saturating_add(1);
        Ok(b)
    }

    #[inline]
    pub(in crate::sync) fn take(&mut self, n: usize) -> Result<&'a [u8], SyncError> {
        let end = self.pos.checked_add(n).ok_or(SyncError::Truncated)?;
        let out = self.buf.get(self.pos..end).ok_or(SyncError::Truncated)?;
        self.pos = end;
        Ok(out)
    }

    #[inline]
    pub(in crate::sync) fn array<const N: usize>(&mut self) -> Result<[u8; N], SyncError> {
        let bytes = self.take(N)?;
        let mut out = [0; N];
        out.copy_from_slice(bytes);
        Ok(out)
    }

    #[inline]
    pub(in crate::sync) fn varint(&mut self) -> Result<u64, SyncError> {
        let first = self.u8()?;
        if first & 0x80 == 0 {
            return Ok(u64::from(first));
        }
        let mut value = u64::from(first & 0x7f);
        for shift in (7..64).step_by(7) {
            let b = self.u8()?;
            value |= u64::from(b & 0x7f) << shift;
            if b & 0x80 == 0 {
                return Ok(value);
            }
        }
        Err(SyncError::Malformed("varint"))
    }

    /// A varint no larger than `max`.
    #[inline]
    pub(in crate::sync) fn small(
        &mut self,
        max: u64,
        what: &'static str,
    ) -> Result<u64, SyncError> {
        let v = self.varint()?;
        if v > max {
            return Err(SyncError::Malformed(what));
        }
        Ok(v)
    }

    pub(in crate::sync) fn string(&mut self) -> Result<String, SyncError> {
        let len_u64 = self.small(usize_to_u64(self.remaining()), "length")?;
        let len = usize::try_from(len_u64).map_err(|_| SyncError::Malformed("length"))?;
        let bytes = self.take(len)?;
        String::from_utf8(bytes.to_vec()).map_err(|_| SyncError::Malformed("utf-8"))
    }

    pub(in crate::sync) fn string_into(&mut self, dst: &mut String) -> Result<(), SyncError> {
        let len_u64 = self.small(usize_to_u64(self.remaining()), "length")?;
        let len = usize::try_from(len_u64).map_err(|_| SyncError::Malformed("length"))?;
        let bytes = self.take(len)?;
        let s = std::str::from_utf8(bytes).map_err(|_| SyncError::Malformed("utf-8"))?;
        dst.clear();
        dst.push_str(s);
        Ok(())
    }

    pub(in crate::sync) fn color(&mut self) -> Result<Color, SyncError> {
        match self.u8()? {
            0 => Ok(Color::Default),
            1 => Ok(Color::Indexed(self.u8()?)),
            2 => {
                let [r, g, b] = self.array::<3>()?;
                Ok(Color::Rgb(r, g, b))
            }
            _ => Err(SyncError::Malformed("color")),
        }
    }

    pub(in crate::sync) fn style(&mut self) -> Result<SyncStyle, SyncError> {
        let mask = self.u8()?;
        let mut s = SyncStyle::default();
        if mask & 1 != 0 {
            s.fg = self.color()?;
        }
        if mask & 2 != 0 {
            s.bg = self.color()?;
        }
        if mask & 4 != 0 {
            s.underline_color = self.color()?;
        }
        if mask & 8 != 0 {
            let flags = self.small(u64::from(u16::MAX), "flags")?;
            s.flags = u16::try_from(flags).map_err(|_| SyncError::Malformed("flags"))?;
        }
        if mask & 16 != 0 {
            s.underline = self.u8()?;
        }
        if mask & 32 != 0 {
            s.link = self.string()?;
        }
        Ok(s)
    }

    /// One cell token (a kind prefix, then its text) decoded into `dst`,
    /// reusing `dst`'s heap capacity across overwritten cells.
    #[inline]
    pub(in crate::sync) fn cell_into(&mut self, dst: &mut String) -> Result<u8, SyncError> {
        let first = self.peek()?;
        // Hot path: narrow printable single-byte ASCII cell (disjoint from 0x00..=0x07).
        if (0x20..0x80).contains(&first) {
            self.pos = self.pos.saturating_add(1);
            dst.clear();
            dst.push(char::from(first));
            return Ok(NARROW);
        }
        let width = match first {
            T_WIDE => WIDE,
            T_TAIL => {
                self.pos = self.pos.saturating_add(1);
                dst.clear();
                return Ok(WIDE_TAIL);
            }
            T_TAIL_TEXT => WIDE_TAIL,
            T_SPACER_HEAD => SPACER_HEAD,
            _ => NARROW,
        };
        if width != NARROW {
            self.pos = self.pos.saturating_add(1);
        }
        match self.peek()? {
            T_EMPTY => {
                self.pos = self.pos.saturating_add(1);
                dst.clear();
            }
            T_TEXT => {
                self.pos = self.pos.saturating_add(1);
                self.string_into(dst)?;
            }
            b if (0x20..0x80).contains(&b) => {
                self.pos = self.pos.saturating_add(1);
                dst.clear();
                dst.push(char::from(b));
            }
            b if b >= 0x80 => {
                let len = match b {
                    0xc0..=0xdf => 2,
                    0xe0..=0xef => 3,
                    0xf0..=0xf7 => 4,
                    _ => return Err(SyncError::Malformed("utf-8")),
                };
                let bytes = self.take(len)?;
                let s = std::str::from_utf8(bytes).map_err(|_| SyncError::Malformed("utf-8"))?;
                dst.clear();
                dst.push_str(s);
            }
            _ => return Err(SyncError::Malformed("cell token")),
        }
        Ok(width)
    }
}

#[inline]
pub(in crate::sync) fn zigzag(v: i64) -> u64 {
    ((v << 1) ^ (v >> 63)).cast_unsigned()
}

#[inline]
pub(in crate::sync) fn unzigzag(v: u64) -> i64 {
    (v >> 1).cast_signed() ^ 0i64.wrapping_sub((v & 1).cast_signed())
}

#[inline]
pub(in crate::sync) fn put_varint(out: &mut Vec<u8>, mut v: u64) {
    if v < 0x80 {
        out.push(u8::try_from(v).unwrap_or(0));
        return;
    }
    loop {
        let b = u8::try_from(v & 0x7f).unwrap_or(0);
        v >>= 7;
        if v == 0 {
            out.push(b);
            return;
        }
        out.push(b | 0x80);
    }
}

#[inline]
pub(in crate::sync) fn varint_len(v: u64) -> usize {
    if v < 0x80 {
        return 1;
    }
    let bits = 64u32.saturating_sub(v.leading_zeros());
    usize::try_from(bits.div_ceil(7)).unwrap_or(10)
}
