//! Allocation-free integer, hex, JSON string, and ring checksum helpers.

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

/// Appends base-10 ASCII digits of `value` to `out` without formatting or heap allocation.
pub(crate) fn push_u64(out: &mut Vec<u8>, mut value: u64) {
    let mut buf = [0u8; 20];
    let mut i = buf.len();
    loop {
        i = i.saturating_sub(1);
        let digit = u8::try_from(value % 10).unwrap_or(0);
        value /= 10;
        if let Some(slot) = buf.get_mut(i) {
            *slot = b'0'.wrapping_add(digit);
        }
        if value == 0 {
            break;
        }
    }
    if let Some(slice) = buf.get(i..) {
        out.extend_from_slice(slice);
    }
}

/// Formats `value` as base-10 ASCII digits into `buf`, returning the populated suffix slice.
pub(crate) fn u64_decimal_bytes(buf: &mut [u8; 20], mut value: u64) -> &[u8] {
    let mut i = buf.len();
    loop {
        i = i.saturating_sub(1);
        let digit = u8::try_from(value % 10).unwrap_or(0);
        value /= 10;
        if let Some(slot) = buf.get_mut(i) {
            *slot = b'0'.wrapping_add(digit);
        }
        if value == 0 {
            break;
        }
    }
    buf.get(i..).unwrap_or_default()
}

/// Encodes `value` as 16 lowercase hexadecimal digits.
pub(crate) fn hex_u64(value: u64) -> String {
    let mut buf = [0u8; 16];
    write_hex_u64(&mut buf, value);
    String::from_utf8(buf.to_vec()).unwrap_or_default()
}

/// Encodes `(a, b)` as 32 lowercase hexadecimal digits.
pub(crate) fn hex_u64_pair(a: u64, b: u64) -> String {
    let mut buf = [0u8; 32];
    let (hi, lo) = buf.split_at_mut(16);
    if let Ok(hi) = <&mut [u8; 16]>::try_from(hi) {
        write_hex_u64(hi, a);
    }
    if let Ok(lo) = <&mut [u8; 16]>::try_from(lo) {
        write_hex_u64(lo, b);
    }
    String::from_utf8(buf.to_vec()).unwrap_or_default()
}

fn write_hex_u64(out: &mut [u8; 16], mut value: u64) {
    for slot in out.iter_mut().rev() {
        let nibble = usize::from(u8::try_from(value & 0xf).unwrap_or(0));
        *slot = HEX_LOWER.get(nibble).copied().unwrap_or(b'0');
        value >>= 4;
    }
}

/// Returns true when `s` needs no JSON string escaping (every byte is >= 0x20 and neither `"` nor `\`).
#[inline]
pub(crate) fn is_plain_json_str(s: &str) -> bool {
    s.as_bytes().iter().all(|&b| b >= 0x20 && b != b'"' && b != b'\\')
}

/// Appends a JSON-encoded string literal for `s` to `out`, matching `serde_json::to_writer`.
pub(crate) fn push_json_str(out: &mut Vec<u8>, s: &str) -> serde_json::Result<()> {
    if is_plain_json_str(s) {
        out.reserve(s.len().saturating_add(2));
        out.push(b'"');
        out.extend_from_slice(s.as_bytes());
        out.push(b'"');
        Ok(())
    } else {
        serde_json::to_writer(out, s)
    }
}

/// Returns the exact JSON-encoded byte length of `s` (including surrounding quotes).
pub(crate) fn json_str_len(s: &str) -> serde_json::Result<usize> {
    if is_plain_json_str(s) {
        return Ok(s.len().saturating_add(2));
    }
    struct Counter(usize);
    impl std::io::Write for Counter {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.0 = self.0.saturating_add(buf.len());
            Ok(buf.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let mut counter = Counter(0);
    serde_json::to_writer(&mut counter, s)?;
    Ok(counter.0)
}

/// Decodes 4 ASCII hexadecimal digits starting at `bytes[at..at+4]`.
#[inline]
pub(crate) fn hex4(bytes: &[u8], at: usize) -> Option<u32> {
    let slice = bytes.get(at..at.checked_add(4)?)?;
    let mut acc = 0u32;
    for &b in slice {
        let digit = match b {
            b'0'..=b'9' => u32::from(b.wrapping_sub(b'0')),
            b'a'..=b'f' => u32::from(b.wrapping_sub(b'a')).wrapping_add(10),
            b'A'..=b'F' => u32::from(b.wrapping_sub(b'A')).wrapping_add(10),
            _ => return None,
        };
        acc = (acc << 4) | digit;
    }
    Some(acc)
}

/// Streaming, chunk-independent 64-bit integrity checksum for in-memory ring spans.
#[derive(Clone, Copy)]
pub(crate) struct FastChecksum {
    state: u64,
    total_len: u64,
    tail: [u8; 8],
    tail_len: usize,
}

impl FastChecksum {
    const SEED: u64 = 0x517c_c1b7_2722_0a95;
    const K1: u64 = 0x9e37_79b9_7f4a_7c15;
    const K2: u64 = 0x94d0_49bb_1331_11eb;

    #[inline]
    pub(crate) fn new() -> Self {
        Self { state: Self::SEED, total_len: 0, tail: [0u8; 8], tail_len: 0 }
    }

    #[inline]
    pub(crate) fn hash_slice(bytes: &[u8]) -> u64 {
        let mut h = Self::new();
        h.write(bytes);
        h.finish()
    }

    #[inline]
    fn mix(state: u64, word: u64) -> u64 {
        (state ^ word.wrapping_mul(Self::K1)).rotate_left(27).wrapping_mul(Self::K2)
    }

    #[inline]
    pub(crate) fn write(&mut self, mut bytes: &[u8]) {
        self.total_len = self.total_len.wrapping_add(bytes.len() as u64);
        if self.tail_len != 0 {
            let need = 8usize.saturating_sub(self.tail_len);
            let take = need.min(bytes.len());
            if let (Some(dst), Some(src)) = (
                self.tail.get_mut(self.tail_len..self.tail_len.saturating_add(take)),
                bytes.get(..take),
            ) {
                dst.copy_from_slice(src);
            }
            self.tail_len = self.tail_len.saturating_add(take);
            bytes = bytes.get(take..).unwrap_or_default();
            if self.tail_len == 8 {
                self.state = Self::mix(self.state, u64::from_le_bytes(self.tail));
                self.tail_len = 0;
            }
        }
        let chunks = bytes.chunks_exact(8);
        let rem = chunks.remainder();
        for chunk in chunks {
            if let Ok(arr) = <[u8; 8]>::try_from(chunk) {
                self.state = Self::mix(self.state, u64::from_le_bytes(arr));
            }
        }
        if !rem.is_empty() {
            if let Some(dst) = self.tail.get_mut(..rem.len()) {
                dst.copy_from_slice(rem);
            }
            self.tail_len = rem.len();
        }
    }

    #[inline]
    pub(crate) fn finish(&self) -> u64 {
        let mut h = self.state;
        if self.tail_len != 0 {
            let mut last = [0u8; 8];
            if let (Some(dst), Some(src)) =
                (last.get_mut(..self.tail_len), self.tail.get(..self.tail_len))
            {
                dst.copy_from_slice(src);
            }
            h = Self::mix(h, u64::from_le_bytes(last));
        }
        h ^= self.total_len;
        h = (h ^ (h >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        h = (h ^ (h >> 27)).wrapping_mul(Self::K2);
        h ^ (h >> 31)
    }
}

/// Appends a comma separator if `ops` is non-empty.
#[inline]
pub(crate) fn push_comma(ops: &mut Vec<u8>) {
    if !ops.is_empty() {
        ops.push(b',');
    }
}

/// Appends a settled/open row delta op without temporary `format!` allocations.
pub(crate) fn push_op_row(
    ops: &mut Vec<u8>,
    kind: &str,
    seq: u64,
    row: &[u8],
    body_len: Option<u64>,
) {
    push_comma(ops);
    ops.reserve(kind.len().saturating_add(row.len()).saturating_add(64));
    ops.extend_from_slice(b"{\"op\":\"");
    ops.extend_from_slice(kind.as_bytes());
    ops.extend_from_slice(b"\",\"seq\":");
    push_u64(ops, seq);
    ops.extend_from_slice(b",\"row\":");
    ops.extend_from_slice(row);
    if let Some(len) = body_len {
        ops.extend_from_slice(b",\"bodyLen\":");
        push_u64(ops, len);
    }
    ops.push(b'}');
}

/// Appends an open-row text delta op without temporary `format!` allocations.
pub(crate) fn push_op_text(ops: &mut Vec<u8>, seq: u64, row: u64, escaped: &[u8]) {
    push_comma(ops);
    ops.extend_from_slice(b"{\"op\":\"text\",\"seq\":");
    push_u64(ops, seq);
    ops.extend_from_slice(b",\"rowId\":");
    push_u64(ops, row);
    ops.extend_from_slice(b",\"text\":\"");
    ops.extend_from_slice(escaped);
    ops.extend_from_slice(b"\"}");
}

/// Wraps pre-encoded ops with a pre-quoted `encoded_sid` and optional `replay` tag.
pub(crate) fn delta_frame(
    encoded_sid: &[u8],
    replay: Option<&str>,
    ops: &[u8],
) -> Result<crate::wire::Frame, crate::wire::FrameError> {
    let replay_len = replay.map_or(0, |r| r.len().saturating_add(12));
    let cap =
        ops.len().saturating_add(encoded_sid.len()).saturating_add(replay_len).saturating_add(17);
    let mut payload = Vec::with_capacity(cap);
    payload.extend_from_slice(b"{\"sid\":");
    payload.extend_from_slice(encoded_sid);
    if let Some(replay) = replay {
        payload.extend_from_slice(b",\"replay\":\"");
        payload.extend_from_slice(replay.as_bytes());
        payload.push(b'"');
    }
    payload.extend_from_slice(b",\"ops\":[");
    payload.extend_from_slice(ops);
    payload.extend_from_slice(b"]}");
    crate::wire::Frame::new(crate::wire::FrameKind::Delta, payload)
}

/// Returns `UNIX_EPOCH` elapsed nanoseconds truncated cleanly to `u64` (for seed mixing).
pub(crate) fn unix_nanos_u64() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_nanos() & u128::from(u64::MAX)).unwrap_or(0))
}

/// Returns `Instant::now() + duration` saturating at `Instant::now()` on overflow.
pub(crate) fn instant_after(duration: std::time::Duration) -> std::time::Instant {
    let now = std::time::Instant::now();
    now.checked_add(duration).unwrap_or(now)
}

/// Reads `bytes` from `file` at `offset` using `pread64` on Unix (one syscall, no `lseek`).
pub(crate) fn file_read_exact_at(
    file: &mut std::fs::File,
    offset: u64,
    bytes: &mut [u8],
) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        std::os::unix::fs::FileExt::read_exact_at(file, bytes, offset)
    }
    #[cfg(not(unix))]
    {
        use std::io::{Read, Seek, SeekFrom};
        file.seek(SeekFrom::Start(offset))?;
        file.read_exact(bytes)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn push_u64_matches_format() {
        for n in [0, 1, 9, 10, 42, 999, 1000, u64::MAX / 2, u64::MAX] {
            let mut out = Vec::new();
            push_u64(&mut out, n);
            assert_eq!(String::from_utf8(out).unwrap(), n.to_string());
        }
    }

    #[test]
    fn hex_helpers_match_format() {
        for (a, b) in [(0, 0), (1, 0xdead_beef), (u64::MAX, 0x0123_4567_89ab_cdef)] {
            assert_eq!(hex_u64(a), format!("{a:016x}"));
            assert_eq!(hex_u64_pair(a, b), format!("{a:016x}{b:016x}"));
        }
    }

    #[test]
    fn json_str_matches_serde_json() {
        for s in ["", "sid-1", "chat:abc_123", "a\"b\\c\n\t\x00\x1f雪🚀"] {
            let expected = serde_json::to_vec(s).unwrap();
            let mut actual = Vec::new();
            push_json_str(&mut actual, s).unwrap();
            assert_eq!(actual, expected);
            assert_eq!(json_str_len(s).unwrap(), expected.len());
        }
    }

    #[test]
    fn fast_checksum_is_chunk_independent_and_detects_single_bit_flips() {
        let mut data = Vec::with_capacity(257);
        for i in 0..257usize {
            data.push((i.wrapping_mul(31).wrapping_add(7) & 0xff) as u8);
        }
        let whole = FastChecksum::hash_slice(&data);
        for step in [1usize, 2, 3, 5, 7, 8, 9, 13, 64, 257] {
            let mut h = FastChecksum::new();
            for chunk in data.chunks(step) {
                h.write(chunk);
            }
            assert_eq!(h.finish(), whole, "chunk size {step}");
        }
        for idx in [0usize, 1, 7, 8, 128, 255, 256] {
            let mut mutated = data.clone();
            mutated[idx] ^= 1;
            assert_ne!(FastChecksum::hash_slice(&mutated), whole, "flip at {idx}");
        }
    }
}
