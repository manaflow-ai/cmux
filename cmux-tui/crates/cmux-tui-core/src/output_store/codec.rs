//! Shared low-overhead byte, compression, and file-I/O helpers for the terminal output store.

use std::cell::RefCell;
use std::fs;
use std::io::{self, Read as _};
use std::path::Path;

use flate2::read::GzDecoder;
use flate2::{Compress, Compression, Crc, Decompress, FlushCompress, FlushDecompress, Status};

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";
const GZIP_HEADER: [u8; 10] = [0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 255];
const GZIP_MIN_BYTES: usize = 18;

thread_local! {
    static GZIP_COMPRESS: RefCell<Compress> =
        RefCell::new(Compress::new(Compression::fast(), false));
    static GZIP_DECOMPRESS: RefCell<Decompress> = RefCell::new(Decompress::new(false));
}

/// Encodes 8 bytes as 16 lowercase ASCII hex bytes on the stack (zero heap allocations).
pub(super) fn encode_hex_8(bytes: [u8; 8]) -> [u8; 16] {
    let mut out = [0_u8; 16];
    let mut i = 0_usize;
    while i < 8 {
        if let Some(&b) = bytes.get(i) {
            let hi = usize::from(b >> 4);
            let lo = usize::from(b & 0x0f);
            let dst = i.saturating_mul(2);
            if let (Some(slot), Some(&ch)) = (out.get_mut(dst), HEX_LOWER.get(hi)) {
                *slot = ch;
            }
            if let (Some(slot), Some(&ch)) = (out.get_mut(dst.saturating_add(1)), HEX_LOWER.get(lo))
            {
                *slot = ch;
            }
        }
        i = i.saturating_add(1);
    }
    out
}

/// Formats 8 bytes as a 16-byte lowercase hex `String` with a single exact allocation.
pub(super) fn hex_8_string(bytes: [u8; 8]) -> String {
    let hex = encode_hex_8(bytes);
    String::from_utf8(hex.to_vec()).unwrap_or_default()
}

/// Appends an RFC 1952 gzip stream of `input` directly into `out`, reusing the thread-local
/// deflate compressor to avoid per-frame compressor state allocations.
pub(super) fn gzip_compress_into(input: &[u8], out: &mut Vec<u8>) -> io::Result<()> {
    let mut crc = Crc::new();
    crc.update(input);
    let checksum = crc.sum();
    let amount = crc.amount();

    out.reserve(GZIP_MIN_BYTES.saturating_add(input.len().min(64 * 1024)));
    out.extend_from_slice(&GZIP_HEADER);

    GZIP_COMPRESS.with(|cell| -> io::Result<()> {
        let mut compress = cell.borrow_mut();
        compress.reset();
        let mut consumed = 0_usize;
        loop {
            if out.len() == out.capacity() {
                let extra = input.len().saturating_sub(consumed).clamp(4096, 64 * 1024);
                out.reserve(extra);
            }
            let before_in = compress.total_in();
            let before_out = out.len();
            let remaining = input.get(consumed..).unwrap_or_default();
            let status = compress
                .compress_vec(remaining, out, FlushCompress::Finish)
                .map_err(io::Error::other)?;
            let advanced = usize::try_from(compress.total_in().saturating_sub(before_in))
                .unwrap_or(usize::MAX);
            consumed = consumed.saturating_add(advanced);
            match status {
                Status::StreamEnd => break,
                Status::Ok | Status::BufError => {
                    if out.len() == before_out && advanced == 0 {
                        out.reserve(4096);
                    }
                }
            }
        }
        Ok(())
    })?;

    out.extend_from_slice(&checksum.to_le_bytes());
    out.extend_from_slice(&amount.to_le_bytes());
    Ok(())
}

/// Decompresses an RFC 1952 gzip payload into `out` (clearing `out` first), enforcing
/// `out.len() <= max_bytes` and verifying CRC32 + ISIZE. Reuses the thread-local inflate
/// state for standard 10-byte headers and falls back to `GzDecoder` for extended flags or
/// multi-member gzip streams.
pub(super) fn gzip_decompress_into_bounded(
    input: &[u8],
    max_bytes: usize,
    out: &mut Vec<u8>,
) -> bool {
    out.clear();
    if input.len() >= GZIP_MIN_BYTES
        && input.get(..4) == Some(&[0x1f, 0x8b, 8, 0])
        && let Some(deflate_and_trailer) = input.get(10..)
    {
            match decompress_raw_single_member(deflate_and_trailer, max_bytes, out) {
                SingleMember::Ok => return true,
                SingleMember::CorruptOrTooLarge => {
                    out.clear();
                    return false;
                }
                SingleMember::Fallback => {
                    out.clear();
                }
            }
    }
    let limit = (max_bytes as u64).saturating_add(1);
    GzDecoder::new(input).take(limit).read_to_end(out).is_ok() && out.len() <= max_bytes
}

enum SingleMember {
    Ok,
    CorruptOrTooLarge,
    Fallback,
}

fn decompress_raw_single_member(
    deflate_and_trailer: &[u8],
    max_bytes: usize,
    out: &mut Vec<u8>,
) -> SingleMember {
    let limit = max_bytes.saturating_add(1);
    let consumed = GZIP_DECOMPRESS.with(|cell| -> Option<usize> {
        let mut decompress = cell.borrow_mut();
        decompress.reset(false);
        let mut pos = 0_usize;
        loop {
            if out.len() > max_bytes {
                return None;
            }
            if out.len() == out.capacity() {
                let target = out.capacity().saturating_mul(2).max(4096).min(limit);
                let add = target.saturating_sub(out.len()).max(1);
                out.reserve(add);
            }
            let before_in = decompress.total_in();
            let before_out = out.len();
            let rem = deflate_and_trailer.get(pos..)?;
            let status = decompress.decompress_vec(rem, out, FlushDecompress::None).ok()?;
            let advanced = usize::try_from(decompress.total_in().saturating_sub(before_in)).ok()?;
            pos = pos.saturating_add(advanced);
            match status {
                Status::StreamEnd => return Some(pos),
                Status::Ok | Status::BufError => {
                    if out.len() > max_bytes {
                        return None;
                    }
                    if out.len() == before_out && advanced == 0 {
                        if out.len() == out.capacity() {
                            out.reserve(4096);
                        } else {
                            return None;
                        }
                    }
                }
            }
        }
    });
    let Some(consumed) = consumed else {
        return SingleMember::CorruptOrTooLarge;
    };
    if out.len() > max_bytes {
        return SingleMember::CorruptOrTooLarge;
    }
    let Some(trailer) = deflate_and_trailer.get(consumed..) else {
        return SingleMember::CorruptOrTooLarge;
    };
    if trailer.len() > 8 {
        return SingleMember::Fallback;
    }
    let (Some(crc_bytes), Some(isize_bytes)) = (
        trailer.get(..4).and_then(|s| <[u8; 4]>::try_from(s).ok()),
        trailer.get(4..8).and_then(|s| <[u8; 4]>::try_from(s).ok()),
    ) else {
        return SingleMember::CorruptOrTooLarge;
    };
    let expected_crc = u32::from_le_bytes(crc_bytes);
    let expected_isize = u32::from_le_bytes(isize_bytes);
    let mut crc = Crc::new();
    crc.update(out);
    if crc.sum() == expected_crc && crc.amount() == expected_isize {
        SingleMember::Ok
    } else {
        SingleMember::CorruptOrTooLarge
    }
}

/// Opens `path` once, checks `fstat` length against `max_bytes`, and reads its full contents
/// into an exact-capacity `Vec<u8>`. Eliminates the separate `fs::metadata` syscall.
pub(super) fn read_file_bounded(path: &Path, max_bytes: u64) -> Option<Vec<u8>> {
    let mut file = fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    if len > max_bytes {
        return None;
    }
    let cap = usize::try_from(len).ok()?;
    let mut out = Vec::with_capacity(cap);
    file.read_to_end(&mut out).ok()?;
    if out.len() as u64 > max_bytes {
        return None;
    }
    Some(out)
}

/// Reads exactly `buf.len()` bytes starting at `offset` in `file`. Uses `pread64` on Unix to
/// avoid `lseek` syscalls.
pub(super) fn read_exact_at_file(file: &fs::File, offset: u64, buf: &mut [u8]) -> io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::FileExt as _;
        file.read_exact_at(buf, offset)
    }
    #[cfg(not(unix))]
    {
        use std::io::{Seek as _, SeekFrom};
        let mut handle = file;
        handle.seek(SeekFrom::Start(offset))?;
        handle.read_exact(buf)
    }
}

/// Runs `open`; if it fails with `NotFound`, creates `directory` and retries `open` once.
/// Avoids a redundant `create_dir_all` (`mkdir` EEXIST) syscall on every steady-state write.
pub(super) fn open_create_in_dir<T>(
    directory: &Path,
    mut open: impl FnMut() -> io::Result<T>,
) -> io::Result<T> {
    match open() {
        Ok(value) => Ok(value),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            fs::create_dir_all(directory)?;
            open()
        }
        Err(error) => Err(error),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write as _;

    #[test]
    fn hex_8_matches_format_lowercase() {
        assert_eq!(hex_8_string([0x00, 0x0a, 0x1f, 0x8b, 0xde, 0xad, 0xbe, 0xef]), "000a1f8bdeadbeef");
        assert_eq!(
            hex_8_string([0xe3, 0xb0, 0xc4, 0x42, 0x98, 0xfc, 0x1c, 0x14]),
            "e3b0c44298fc1c14"
        );
    }

    #[test]
    fn gzip_roundtrip_bounds_crc_and_multimember_fallback() {
        let mut gz = Vec::new();
        gzip_compress_into(b"", &mut gz).unwrap();
        let mut out = Vec::new();
        assert!(gzip_decompress_into_bounded(&gz, 16, &mut out));
        assert!(out.is_empty());

        let sample = b"hello terminal output ".repeat(512);
        gz.clear();
        gzip_compress_into(&sample, &mut gz).unwrap();
        assert!(gzip_decompress_into_bounded(&gz, sample.len(), &mut out));
        assert_eq!(out, sample);
        // Reject payload exceeding max_bytes.
        assert!(!gzip_decompress_into_bounded(&gz, sample.len() - 1, &mut out));
        // Reject corrupted CRC.
        let mut bad = gz.clone();
        let last = bad.len() - 1;
        bad[last] ^= 0xff;
        assert!(!gzip_decompress_into_bounded(&bad, sample.len(), &mut out));
        // Multi-member gzip falls back to GzDecoder and decodes both members.
        let mut multi = Vec::new();
        let mut e1 = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        e1.write_all(b"part1-").unwrap();
        multi.extend_from_slice(&e1.finish().unwrap());
        let mut e2 = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        e2.write_all(b"part2").unwrap();
        multi.extend_from_slice(&e2.finish().unwrap());
        assert!(gzip_decompress_into_bounded(&multi, 64, &mut out));
        assert_eq!(out, b"part1-part2");
    }
}
