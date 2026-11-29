//! Gzip members for the output store's files (tail frames, snapshots,
//! segment frames), on one deflate state per thread.
//!
//! `GzEncoder::new` builds a new deflate state for each member: about
//! 300 KB allocated and zeroed, then freed. The tail writes one member per
//! printing terminal per [`super::TAIL_FLUSH_INTERVAL`], so 25 agent TUIs
//! streaming made the writer thread take about 8,900 page faults a second
//! and spend 30% of a core in the kernel (Linux duress, 25 Claude Code-like
//! terminals at 20 frames a second). This keeps the state and resets it.
//! The member is a plain gzip member (RFC 1952, the header `GzEncoder`
//! writes at `Compression::fast()`), so every reader decodes it as before.

use std::cell::RefCell;
use std::io;

use flate2::{Compress, Compression, Crc, FlushCompress, Status};

/// The gzip header `GzEncoder` writes at `Compression::fast()`: no name, no
/// time, extra flags 4 (fastest), OS 255 (unknown).
const HEADER: [u8; 10] = [0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 4, 255];

thread_local! {
    static DEFLATE: RefCell<Option<Compress>> = const { RefCell::new(None) };
}

/// `bytes` as one gzip member at `Compression::fast()`.
pub(super) fn member(bytes: &[u8]) -> io::Result<Vec<u8>> {
    DEFLATE.with(|cell| {
        let mut cell = cell.borrow_mut();
        let deflate = cell.get_or_insert_with(|| Compress::new(Compression::fast(), false));
        deflate.reset();
        let mut out = Vec::with_capacity(HEADER.len() + bytes.len() / 2 + 64);
        out.extend_from_slice(&HEADER);
        loop {
            let consumed = usize::try_from(deflate.total_in()).unwrap_or(usize::MAX);
            let rest = bytes.get(consumed..).unwrap_or_default();
            if out.capacity() - out.len() < 64 {
                out.reserve(out.capacity().max(64));
            }
            let status = deflate.compress_vec(rest, &mut out, FlushCompress::Finish)?;
            if status == Status::StreamEnd {
                break;
            }
        }
        let mut crc = Crc::new();
        crc.update(bytes);
        out.extend_from_slice(&crc.sum().to_le_bytes());
        // ISIZE: the input length modulo 2^32.
        out.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
        Ok(out)
    })
}

#[cfg(test)]
#[path = "gzip_tests.rs"]
mod tests;
