//! Bulk chunks (rd change C5): file bytes (uploads and downloads of a
//! service such as the remote browser) on the reliable stream as frame type
//! [`crate::STREAM_BULK`], so file bytes never ride JSON. Payload: `u64
//! transfer`, `u64 offset`, then the bytes. Flow control and pacing live in
//! cmux-rd-core::bulk.

use crate::error::DecodeError;

/// Size of the chunk prefix (`u64 transfer`, `u64 offset`).
pub const BULK_PREFIX_LEN: usize = 16;
/// Most bytes in one chunk: a bulk frame is at most 64 KiB, so control
/// messages behind it wait for at most one frame.
pub const MAX_BULK_CHUNK: usize = 64 * 1024 - BULK_PREFIX_LEN;

/// One chunk of a transfer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BulkFrame {
    pub transfer: u64,
    /// Byte offset of `bytes` in the transfer.
    pub offset: u64,
    pub bytes: Vec<u8>,
}

impl BulkFrame {
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(BULK_PREFIX_LEN.saturating_add(self.bytes.len()));
        let [t0, t1, t2, t3, t4, t5, t6, t7] = self.transfer.to_le_bytes();
        let [o0, o1, o2, o3, o4, o5, o6, o7] = self.offset.to_le_bytes();
        out.extend_from_slice(&[t0, t1, t2, t3, t4, t5, t6, t7, o0, o1, o2, o3, o4, o5, o6, o7]);
        out.extend_from_slice(&self.bytes);
        out
    }

    /// Parses a chunk; refuses one larger than [`MAX_BULK_CHUNK`].
    pub fn decode(bytes: &[u8]) -> Result<Self, DecodeError> {
        let Some((&[t0, t1, t2, t3, t4, t5, t6, t7, o0, o1, o2, o3, o4, o5, o6, o7], rest)) =
            bytes.split_first_chunk::<BULK_PREFIX_LEN>()
        else {
            return Err(DecodeError::Truncated { need: BULK_PREFIX_LEN, have: bytes.len() });
        };
        if rest.len() > MAX_BULK_CHUNK {
            return Err(DecodeError::Invalid("bulk chunk length"));
        }
        Ok(Self {
            transfer: u64::from_le_bytes([t0, t1, t2, t3, t4, t5, t6, t7]),
            offset: u64::from_le_bytes([o0, o1, o2, o3, o4, o5, o6, o7]),
            bytes: rest.to_vec(),
        })
    }
}
