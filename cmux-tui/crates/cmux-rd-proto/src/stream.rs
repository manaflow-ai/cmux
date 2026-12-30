use crate::error::DecodeError;

/// Stream frame type of a control message (JSON).
pub const STREAM_CONTROL: u8 = 1;
/// Stream frame type of one datagram (header and payload) carried on the stream.
pub const STREAM_DATAGRAM: u8 = 2;
/// Stream frame type of one bulk chunk (file bytes; rd change C5): see
/// [`crate::BulkFrame`]. Sent only when both sides list the `bulk` cap: an
/// older deframer refuses the type and ends the session.
pub const STREAM_BULK: u8 = 3;
/// Size of the stream frame prefix: `u8 type`, `u32 len`.
pub const STREAM_PREFIX_LEN: usize = 5;
/// Largest stream frame payload.
pub const MAX_STREAM_FRAME: usize = 1 << 20;

/// Appends one stream frame (`u8 type`, `u32 len`, payload) to `out`.
///
/// The stream carrier (one reliable byte stream through the overlay) carries
/// control messages and datagrams in these frames until the overlay datagram
/// service is available on a path.
#[inline]
pub fn encode_stream_frame(kind: u8, payload: &[u8], out: &mut Vec<u8>) -> Result<(), DecodeError> {
    if !matches!(kind, STREAM_CONTROL | STREAM_DATAGRAM | STREAM_BULK) {
        return Err(DecodeError::Invalid("stream frame type"));
    }
    if payload.len() > MAX_STREAM_FRAME {
        return Err(DecodeError::Invalid("stream frame length"));
    }
    let len =
        u32::try_from(payload.len()).map_err(|_| DecodeError::Invalid("stream frame length"))?;
    let [l0, l1, l2, l3] = len.to_le_bytes();
    out.reserve(STREAM_PREFIX_LEN.saturating_add(payload.len()));
    out.extend_from_slice(&[kind, l0, l1, l2, l3]);
    out.extend_from_slice(payload);
    Ok(())
}

/// Splits a byte stream into stream frames. Bytes may arrive in any chunks;
/// the deframer holds at most one chunk plus one partial frame. Frames are
/// read at an offset and the consumed prefix is dropped once per
/// [`Self::extend`], so many small frames in one chunk cost linear time.
#[derive(Debug, Default)]
pub struct StreamDeframer {
    buf: Vec<u8>,
    /// Start of the first unread byte in `buf`.
    read: usize,
    failed: bool,
}

impl StreamDeframer {
    /// Adds received bytes.
    #[inline]
    pub fn extend(&mut self, bytes: &[u8]) {
        if self.failed {
            return;
        }
        if self.read > 0 {
            let rem = self.buf.len().saturating_sub(self.read);
            if rem == 0 {
                self.buf.clear();
            } else {
                self.buf.copy_within(self.read.., 0);
                self.buf.truncate(rem);
            }
            self.read = 0;
        }
        self.buf.extend_from_slice(bytes);
    }

    /// Returns the next complete frame `(type, payload)`, `Ok(None)` when more
    /// bytes are needed, or an error for an unknown type or an oversized
    /// length. After an error the stream is unusable and every later call
    /// returns the error again.
    #[inline]
    pub fn next_frame(&mut self) -> Result<Option<(u8, Vec<u8>)>, DecodeError> {
        if self.failed {
            return Err(DecodeError::Invalid("stream"));
        }
        let rest = self.buf.get(self.read..).unwrap_or_default();
        let Some(([kind, l0, l1, l2, l3], body)) = rest.split_first_chunk::<STREAM_PREFIX_LEN>()
        else {
            return Ok(None);
        };
        let kind = *kind;
        let len = usize::try_from(u32::from_le_bytes([*l0, *l1, *l2, *l3])).unwrap_or(usize::MAX);
        if !matches!(kind, STREAM_CONTROL | STREAM_DATAGRAM | STREAM_BULK) || len > MAX_STREAM_FRAME
        {
            self.failed = true;
            self.buf = Vec::new();
            self.read = 0;
            return Err(DecodeError::Invalid("stream"));
        }
        let Some(payload) = body.get(..len) else {
            return Ok(None);
        };
        let payload = payload.to_vec();
        // `len` is at most MAX_STREAM_FRAME and `read` at most `buf.len()`.
        self.read = self.read.saturating_add(STREAM_PREFIX_LEN).saturating_add(len);
        if self.read == self.buf.len() {
            self.buf.clear();
            self.read = 0;
        }
        Ok(Some((kind, payload)))
    }

    /// Bytes held for a partial frame.
    #[inline]
    pub fn buffered(&self) -> usize {
        self.buf.len().saturating_sub(self.read)
    }
}
