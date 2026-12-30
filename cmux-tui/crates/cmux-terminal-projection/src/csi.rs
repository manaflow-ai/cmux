//! Stack-allocated CSI parameter parsing, SWAR ASCII run scanning, and
//! allocation-free decimal formatting for VT emission.

/// Inline capacity for semicolon-separated CSI parameters without colon sub-parameters.
const INLINE_PARAMS: usize = 16;
/// Inline capacity for colon sub-parameter values before spilling to heap.
const INLINE_SUB_VALS: usize = 32;
/// Inline capacity for colon sub-parameter groups before spilling to heap.
const INLINE_SUB_GROUPS: usize = 16;

/// Parsed CSI parameter groups (`;` separated, with `:` sub-parameters kept).
///
/// Almost every real CSI sequence (SGR, cursor motion, erases, DEC modes, including
/// `38;2;r;g;b` and `38:2::r:g:b`) parses completely on the stack with zero heap
/// allocations; oversized fuzz sequences spill cleanly to flat `Vec`s.
pub(crate) enum CsiParams {
    /// No `:` sub-parameters and at most `INLINE_PARAMS` `;`-separated parameters.
    Inline { vals: [u16; INLINE_PARAMS], len: usize },
    /// At least one `:` sub-parameter, fitting within the stack capacities.
    SubInline {
        flat: [u16; INLINE_SUB_VALS],
        groups: [(u8, u8); INLINE_SUB_GROUPS],
        group_len: usize,
    },
    /// Arbitrary-length fallback for oversized sequences.
    Spill { flat: Vec<u16>, groups: Vec<(usize, usize)> },
}

impl CsiParams {
    /// Parses the parameter byte slice between any private marker and intermediates.
    pub(crate) fn parse(bytes: &[u8]) -> Self {
        if bytes.is_empty() {
            return Self::Inline { vals: [0; INLINE_PARAMS], len: 0 };
        }
        if !bytes.contains(&b':') {
            let mut vals = [0u16; INLINE_PARAMS];
            let mut len = 0usize;
            let mut overflow = false;
            for part in bytes.split(|&b| b == b';') {
                if let Some(slot) = vals.get_mut(len) {
                    *slot = parse_u16_param(part);
                    len = len.saturating_add(1);
                } else {
                    overflow = true;
                    break;
                }
            }
            if !overflow {
                return Self::Inline { vals, len };
            }
        }
        // Either `:` sub-parameters are present or there are > INLINE_PARAMS groups.
        let mut flat = [0u16; INLINE_SUB_VALS];
        let mut groups = [(0u8, 0u8); INLINE_SUB_GROUPS];
        let mut flat_len = 0usize;
        let mut group_len = 0usize;
        let mut spill = false;
        for group in bytes.split(|&b| b == b';') {
            let start = flat_len;
            let mut count = 0usize;
            for sub in group.split(|&b| b == b':') {
                if let Some(slot) = flat.get_mut(flat_len) {
                    *slot = parse_u16_param(sub);
                    flat_len = flat_len.saturating_add(1);
                    count = count.saturating_add(1);
                } else {
                    spill = true;
                    break;
                }
            }
            if spill {
                break;
            }
            if let Some(gslot) = groups.get_mut(group_len) {
                *gslot = (
                    u8::try_from(start).unwrap_or(u8::MAX),
                    u8::try_from(count).unwrap_or(u8::MAX),
                );
                group_len = group_len.saturating_add(1);
            } else {
                spill = true;
                break;
            }
        }
        if !spill {
            return Self::SubInline { flat, groups, group_len };
        }
        let mut flat_vec = Vec::new();
        let mut groups_vec = Vec::new();
        for group in bytes.split(|&b| b == b';') {
            let start = flat_vec.len();
            for sub in group.split(|&b| b == b':') {
                flat_vec.push(parse_u16_param(sub));
            }
            groups_vec.push((start, flat_vec.len().saturating_sub(start)));
        }
        Self::Spill { flat: flat_vec, groups: groups_vec }
    }

    #[inline]
    pub(crate) fn len(&self) -> usize {
        match self {
            Self::Inline { len, .. } => *len,
            Self::SubInline { group_len, .. } => *group_len,
            Self::Spill { groups, .. } => groups.len(),
        }
    }

    /// First sub-parameter of group `i`, or `0` if absent.
    #[inline]
    pub(crate) fn first(&self, i: usize) -> u16 {
        match self {
            Self::Inline { vals, len } => {
                if i < *len {
                    vals.get(i).copied().unwrap_or(0)
                } else {
                    0
                }
            }
            Self::SubInline { flat, groups, group_len } => {
                if i < *group_len
                    && let Some(&(start, count)) = groups.get(i)
                    && count > 0
                {
                    flat.get(usize::from(start)).copied().unwrap_or(0)
                } else {
                    0
                }
            }
            Self::Spill { flat, groups } => groups
                .get(i)
                .filter(|&&(_, count)| count > 0)
                .and_then(|&(start, _)| flat.get(start))
                .copied()
                .unwrap_or(0),
        }
    }

    /// Slice of all sub-parameters in group `i` (empty slice if `i >= self.len()`).
    #[inline]
    pub(crate) fn group(&self, i: usize) -> &[u16] {
        match self {
            Self::Inline { vals, len } => {
                if i < *len {
                    vals.get(i..i.saturating_add(1)).unwrap_or_default()
                } else {
                    &[]
                }
            }
            Self::SubInline { flat, groups, group_len } => {
                if i < *group_len
                    && let Some(&(start, count)) = groups.get(i)
                {
                    let s = usize::from(start);
                    flat.get(s..s.saturating_add(usize::from(count))).unwrap_or_default()
                } else {
                    &[]
                }
            }
            Self::Spill { flat, groups } => groups
                .get(i)
                .and_then(|&(start, count)| flat.get(start..start.saturating_add(count)))
                .unwrap_or_default(),
        }
    }
}

/// Parses one CSI parameter token identically to
/// `std::str::from_utf8(v).ok().and_then(|s| s.parse::<u32>().ok()).map_or(0, |v| v.min(u16::MAX as u32) as u16)`.
#[inline]
pub(crate) fn parse_u16_param(v: &[u8]) -> u16 {
    let bytes = match v.first() {
        Some(b'+') => v.get(1..).unwrap_or_default(),
        Some(_) => v,
        None => return 0,
    };
    if bytes.is_empty() {
        return 0;
    }
    let mut acc: u32 = 0;
    for &b in bytes {
        let Some(digit) = b.checked_sub(b'0').filter(|&d| d <= 9) else {
            return 0;
        };
        let Some(next) = acc.checked_mul(10).and_then(|x| x.checked_add(u32::from(digit))) else {
            return 0;
        };
        acc = next;
    }
    u16::try_from(acc).unwrap_or(u16::MAX)
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
unsafe fn ascii_printable_len_avx2(bytes: &[u8]) -> (usize, bool) {
    use std::arch::x86_64::*;

    let v_lo = _mm256_set1_epi8(0x1f);
    let v_hi = _mm256_set1_epi8(0x7f);
    let mut offset = 0usize;
    for chunk in bytes.as_chunks::<32>().0 {
        // SAFETY: `chunk` is `&[u8; 32]`.
        let v = unsafe { _mm256_loadu_si256(chunk.as_ptr().cast::<__m256i>()) };
        // Signed i8 comparison: `b > 0x1f && b < 0x7f` is exact for `0x20..=0x7e`
        // (bytes `>= 0x80` are negative i8, `< 0x20` fail `> 0x1f`, `0x7f` fails `< 0x7f`).
        let ok = _mm256_and_si256(_mm256_cmpgt_epi8(v, v_lo), _mm256_cmpgt_epi8(v_hi, v));
        let bad = !_mm256_movemask_epi8(ok).cast_unsigned();
        if bad != 0 {
            return (
                offset.saturating_add(usize::try_from(bad.trailing_zeros()).unwrap_or(0)),
                true,
            );
        }
        offset = offset.saturating_add(32);
    }
    (offset, false)
}

/// Length of the leading printable ASCII (`0x20..=0x7e`) prefix of `bytes`,
/// using AVX2 32-byte/step when available and 8-byte SWAR otherwise.
#[inline]
pub(crate) fn ascii_printable_len(bytes: &[u8]) -> usize {
    const HI: u64 = 0x8080_8080_8080_8080;
    const LO20: u64 = 0x2020_2020_2020_2020;
    const ONE: u64 = 0x0101_0101_0101_0101;
    let mut offset = 0usize;
    #[cfg(target_arch = "x86_64")]
    if bytes.len() >= 32 && std::arch::is_x86_feature_detected!("avx2") {
        // SAFETY: runtime AVX2 feature verified above.
        let (n, done) = unsafe { ascii_printable_len_avx2(bytes) };
        if done {
            return n;
        }
        offset = n;
    }
    let rem = bytes.get(offset..).unwrap_or_default();
    let (chunks, tail) = rem.as_chunks::<8>();
    for chunk in chunks {
        let w = u64::from_le_bytes(*chunk);
        // All 8 bytes are in 0x20..=0x7e iff no byte has bit 7 set,
        // subtracting 0x20 does not borrow into bit 7, and adding 1 does not
        // carry into bit 7 (rejecting 0x7f).
        let non_ascii = (w & HI) | (w.wrapping_sub(LO20) & HI) | (w.wrapping_add(ONE) & HI);
        if non_ascii != 0 {
            return offset
                .saturating_add(usize::try_from(non_ascii.trailing_zeros() >> 3).unwrap_or(0));
        }
        offset = offset.saturating_add(8);
    }
    for &b in tail {
        if !(0x20..=0x7e).contains(&b) {
            return offset;
        }
        offset = offset.saturating_add(1);
    }
    offset
}

/// Appends `v` in ASCII base-10 directly to `out` without allocating.
#[inline]
pub(crate) fn push_u8_dec(out: &mut Vec<u8>, v: u8) {
    if v >= 100 {
        out.push(b'0'.wrapping_add(v.wrapping_div(100)));
        out.push(b'0'.wrapping_add(v.wrapping_div(10).wrapping_rem(10)));
        out.push(b'0'.wrapping_add(v.wrapping_rem(10)));
    } else if v >= 10 {
        out.push(b'0'.wrapping_add(v.wrapping_div(10)));
        out.push(b'0'.wrapping_add(v.wrapping_rem(10)));
    } else {
        out.push(b'0'.wrapping_add(v));
    }
}

/// Appends `v` in ASCII base-10 directly to `out` without allocating.
#[inline]
pub(crate) fn push_u64_dec(out: &mut Vec<u8>, mut v: u64) {
    if v < 10 {
        out.push(b'0'.wrapping_add(u8::try_from(v).unwrap_or(0)));
        return;
    }
    let mut buf = [0u8; 20];
    let mut i = buf.len();
    while v > 0 {
        i = i.saturating_sub(1);
        if let Some(slot) = buf.get_mut(i) {
            *slot = b'0'.wrapping_add(u8::try_from(v.wrapping_rem(10)).unwrap_or(0));
        }
        v = v.wrapping_div(10);
    }
    out.extend_from_slice(buf.get(i..).unwrap_or_default());
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ref_parse_u16(v: &[u8]) -> u16 {
        std::str::from_utf8(v)
            .ok()
            .and_then(|s| s.parse::<u32>().ok())
            .map_or(0, |v| v.min(u32::from(u16::MAX)) as u16)
    }

    fn ref_parse_params(bytes: &[u8]) -> Vec<Vec<u16>> {
        if bytes.is_empty() {
            return Vec::new();
        }
        bytes
            .split(|&b| b == b';')
            .map(|group| group.split(|&b| b == b':').map(ref_parse_u16).collect())
            .collect()
    }

    #[test]
    fn parse_u16_param_matches_std_on_edge_cases() {
        let cases: &[&[u8]] = &[
            b"",
            b"0",
            b"000",
            b"1",
            b"42",
            b"+",
            b"+0",
            b"+42",
            b"+65535",
            b"+65536",
            b"65535",
            b"65536",
            b"4294967295",
            b"4294967296",
            b"99999999999999999999",
            b"000000000000000000000000000005",
            b"-1",
            b" 5",
            b"5 ",
            b"1a",
            b"\xff\xfe",
        ];
        for &c in cases {
            assert_eq!(parse_u16_param(c), ref_parse_u16(c), "case {c:?}");
        }
    }

    #[test]
    fn csi_params_matches_reference_for_inline_subinline_and_spill() {
        let cases: &[&[u8]] = &[
            b"",
            b"0",
            b"1;31;48;2;30;30;46",
            b"4:3;58:2::9:8:7",
            b";;;",
            b":;::;38:5:200",
            b"1;2;3;4;5;6;7;8;9;10;11;12;13;14;15;16",
            b"1;2;3;4;5;6;7;8;9;10;11;12;13;14;15;16;17;18",
            b"1:2;3:4;5:6;7:8;9:10;11:12;13:14;15:16;17:18;19:20;21:22;23:24;25:26;27:28;29:30;31:32;33:34",
        ];
        for &raw in cases {
            let parsed = CsiParams::parse(raw);
            let want = ref_parse_params(raw);
            assert_eq!(parsed.len(), want.len(), "len for {raw:?}");
            for (i, group) in want.iter().enumerate() {
                assert_eq!(parsed.group(i), group.as_slice(), "group {i} for {raw:?}");
                assert_eq!(
                    parsed.first(i),
                    group.first().copied().unwrap_or(0),
                    "first {i} for {raw:?}"
                );
            }
            assert_eq!(parsed.first(want.len()), 0);
            assert!(parsed.group(want.len()).is_empty());
        }
    }

    #[test]
    fn ascii_printable_len_exhaustive_positions_and_bytes() {
        for pos in 0..=17usize {
            for b in 0u8..=255 {
                let mut buf = vec![b'A'; 20];
                if pos < buf.len() {
                    buf[pos] = b;
                }
                let expected =
                    buf.iter().position(|x| !(0x20..=0x7e).contains(x)).unwrap_or(buf.len());
                assert_eq!(ascii_printable_len(&buf), expected, "pos={pos}, byte=0x{b:02x}");
            }
        }
        assert_eq!(ascii_printable_len(b""), 0);
        assert_eq!(ascii_printable_len(b" ~"), 2);
    }

    #[test]
    fn decimal_writers_match_std_format() {
        for v in 0u8..=255 {
            let mut out = Vec::new();
            push_u8_dec(&mut out, v);
            assert_eq!(String::from_utf8(out).unwrap(), v.to_string());
        }
        for v in [0u64, 1, 9, 10, 99, 100, 999, 1000, 65535, 1_000_000, u64::MAX] {
            let mut out = Vec::new();
            push_u64_dec(&mut out, v);
            assert_eq!(String::from_utf8(out).unwrap(), v.to_string());
        }
    }
}
