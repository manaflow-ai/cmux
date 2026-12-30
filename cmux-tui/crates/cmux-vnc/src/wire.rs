//! Big-endian reads with the limits every server-supplied length passes.

use std::io::Read;

use crate::error::{Result, VncError};

/// Largest text a server may send (reason strings, desktop names, cut text).
/// Larger cut text is read and dropped, never held.
pub const MAX_TEXT_BYTES: usize = 1 << 20;
/// Largest compressed payload of one Zlib, ZRLE or Tight rectangle.
pub const MAX_COMPRESSED_BYTES: usize = 64 << 20;

/// A buffered reader of server bytes.
pub struct WireReader<R> {
    inner: R,
}

impl<R: Read> WireReader<R> {
    pub fn new(inner: R) -> Self {
        Self { inner }
    }

    pub fn into_inner(self) -> R {
        self.inner
    }

    pub fn exact(&mut self, buf: &mut [u8]) -> Result<()> {
        self.inner.read_exact(buf)?;
        Ok(())
    }

    pub fn bytes(&mut self, len: usize) -> Result<Vec<u8>> {
        let mut buf = vec![0; len];
        self.exact(&mut buf)?;
        Ok(buf)
    }

    /// Reads exactly `len` bytes into `buf`, reusing its allocation.
    pub(crate) fn read_into(&mut self, buf: &mut Vec<u8>, len: usize) -> Result<()> {
        if buf.len() < len {
            buf.resize(len, 0);
        } else {
            buf.truncate(len);
        }
        self.exact(buf)
    }

    /// Reads one wire pixel (`bpp <= 4`) onto the stack without heap allocation.
    #[inline]
    pub(crate) fn pixel_bytes(&mut self, bpp: usize) -> Result<[u8; 4]> {
        let mut buf = [0u8; 4];
        let slice = buf
            .get_mut(..bpp)
            .ok_or_else(|| VncError::protocol("pixel byte length out of range"))?;
        self.exact(slice)?;
        Ok(buf)
    }

    pub fn u8(&mut self) -> Result<u8> {
        let mut b = [0; 1];
        self.exact(&mut b)?;
        Ok(b[0])
    }

    pub fn u16(&mut self) -> Result<u16> {
        let mut b = [0; 2];
        self.exact(&mut b)?;
        Ok(u16::from_be_bytes(b))
    }

    pub fn u32(&mut self) -> Result<u32> {
        let mut b = [0; 4];
        self.exact(&mut b)?;
        Ok(u32::from_be_bytes(b))
    }

    pub fn i32(&mut self) -> Result<i32> {
        let mut b = [0; 4];
        self.exact(&mut b)?;
        Ok(i32::from_be_bytes(b))
    }

    pub fn skip(&mut self, mut len: usize) -> Result<()> {
        let mut scratch = [0; 4096];
        while len > 0 {
            let take = len.min(scratch.len());
            self.exact(
                scratch.get_mut(..take).ok_or_else(|| VncError::protocol("skip buffer bounds"))?,
            )?;
            len = len.saturating_sub(take);
        }
        Ok(())
    }

    /// A `u32` length followed by that many Latin-1 bytes (RFB's string).
    pub fn text(&mut self, what: &str) -> Result<String> {
        let len = usize::try_from(self.u32()?).unwrap_or(usize::MAX);
        if len > MAX_TEXT_BYTES {
            return Err(VncError::protocol(format!("{what} of {len} bytes")));
        }
        Ok(latin1_owned(self.bytes(len)?))
    }

    /// A `u32` length and a compressed payload, bounded, into `buf`.
    pub(crate) fn compressed_into(&mut self, what: &str, buf: &mut Vec<u8>) -> Result<()> {
        let len = usize::try_from(self.u32()?).unwrap_or(usize::MAX);
        if len > MAX_COMPRESSED_BYTES {
            return Err(VncError::protocol(format!("{what} payload of {len} bytes")));
        }
        self.read_into(buf, len)
    }
}

/// RFB text is Latin-1 (ISO 8859-1): each byte is the code point.
pub fn latin1(bytes: &[u8]) -> String {
    if bytes.is_ascii()
        && let Ok(s) = std::str::from_utf8(bytes)
    {
        return s.to_owned();
    }
    let mut out = String::with_capacity(bytes.len());
    for &b in bytes {
        out.push(char::from(b));
    }
    out
}

/// Owned variant of [`latin1`] that reuses the `Vec<u8>` buffer in-place for ASCII input.
pub(crate) fn latin1_owned(bytes: Vec<u8>) -> String {
    if bytes.is_ascii() {
        match String::from_utf8(bytes) {
            Ok(s) => return s,
            Err(err) => return latin1(err.as_bytes()),
        }
    }
    latin1(&bytes)
}

/// Appends `text` encoded as Latin-1 to `out`; characters outside Latin-1 become `?`.
pub(crate) fn push_latin1(text: &str, out: &mut Vec<u8>) {
    if text.is_ascii() {
        out.extend_from_slice(text.as_bytes());
        return;
    }
    for c in text.chars() {
        out.push(u8::try_from(u32::from(c)).unwrap_or(b'?'));
    }
}

/// Encodes text as Latin-1 for ClientCutText; characters outside it become `?`.
#[cfg(test)]
pub fn to_latin1(text: &str) -> Vec<u8> {
    let mut out = Vec::with_capacity(text.len());
    push_latin1(text, &mut out);
    out
}
