//! Word-at-a-time and SIMD scans the VT trackers use to jump over byte runs
//! that cannot change their idle state.
//!
//! Every scan is exact: a word test may report a candidate that is not a
//! match (it then checks the bytes one by one), but it never misses one.

const ONES: u64 = 0x0101_0101_0101_0101;
const HIGH: u64 = 0x8080_8080_8080_8080;

/// True when some byte of `word` is zero.
#[inline(always)]
fn has_zero(word: u64) -> bool {
    word.wrapping_sub(ONES) & !word & HIGH != 0
}

/// True when some byte of `word` equals `byte`.
#[inline(always)]
fn has_byte(word: u64, byte: u8) -> bool {
    has_zero(word ^ ONES.wrapping_mul(u64::from(byte)))
}

/// True when some byte of `word` is below `limit` (`limit <= 0x80`).
#[inline(always)]
fn has_less(word: u64, limit: u8) -> bool {
    word.wrapping_sub(ONES.wrapping_mul(u64::from(limit))) & !word & HIGH != 0
}

#[inline(always)]
fn find(
    data: &[u8],
    from: usize,
    word_may_match: impl Fn(u64) -> bool,
    matches: impl Fn(u8) -> bool,
) -> usize {
    let mut index = from;
    while let Some(&bytes) = data.get(index..).and_then(<[u8]>::first_chunk::<8>) {
        let word = u64::from_le_bytes(bytes);
        if word_may_match(word) {
            break;
        }
        index = index.wrapping_add(8);
    }
    while let Some(&byte) = data.get(index) {
        if matches(byte) {
            break;
        }
        index = index.wrapping_add(1);
    }
    index
}

/// Index of the first ESC or byte >= 0x80 at or after `from`, or `data.len()`.
#[inline]
pub(crate) fn find_esc_or_high(data: &[u8], from: usize) -> usize {
    let at = wide::find::<true>(data, from);
    find(
        data,
        at,
        |word| word & HIGH != 0 || has_byte(word, 0x1b),
        |byte| byte == 0x1b || byte >= 0x80,
    )
}

/// Index of the first byte >= 0x80 at or after `from`, or `data.len()`.
#[inline]
pub(crate) fn find_high(data: &[u8], from: usize) -> usize {
    let at = wide::find::<false>(data, from);
    find(data, at, |word| word & HIGH != 0, |byte| byte >= 0x80)
}

/// Index of the first ESC, LF, VT, FF (or byte >= 0x80 when `HIGH_BYTE`) at or
/// after `from`, or `data.len()`.
#[inline]
fn find_line_end_or_esc<const HIGH_BYTE: bool>(data: &[u8], from: usize) -> usize {
    let at = wide::find_line_end_or_esc::<HIGH_BYTE>(data, from);
    find(
        data,
        at,
        |word| (HIGH_BYTE && word & HIGH != 0) || has_less(word, 0x20),
        |byte| matches!(byte, 0x1b | b'\n' | 0x0b | 0x0c) || (HIGH_BYTE && byte >= 0x80),
    )
}

#[path = "byte_scan_wide.rs"]
mod wide;

/// Whether `byte` is a CSI final no tracker acts on (cursor motion, erase,
/// insert/delete, scroll, SGR, ...): `@ABCDEFGHIJKLMPSTXZ` and
/// `` `abdefgm ``. Excluded on purpose: modes (h l), save/restore (s r),
/// soft reset and DECRQM (p), DECSCUSR (q), reports and queries (c n t u x).
/// One range test per CSI; a test holds it equal to that list.
#[inline(always)]
fn is_inert_csi_final(byte: u8) -> bool {
    matches!(
        byte,
        b'@'..=b'M' | b'P' | b'S' | b'T' | b'X' | b'Z' | b'`' | b'a' | b'b' | b'd'..=b'g' | b'm'
    )
}

/// Length of the complete inert CSI sequence at `data[at..]` (`ESC [`,
/// parameters from `0-9 ; :` only, then a final [`is_inert_csi_final`] accepts),
/// or 0 when the bytes there are not one.
#[inline]
fn inert_csi_len(data: &[u8], at: usize) -> usize {
    if data.get(at.saturating_add(1)) != Some(&b'[') {
        return 0;
    }
    let mut end = at.saturating_add(2);
    while let Some(&byte) = data.get(end) {
        if matches!(byte, b'0'..=b'9' | b';' | b':') {
            end = end.wrapping_add(1);
        } else {
            break;
        }
    }
    match data.get(end) {
        Some(&fin) if is_inert_csi_final(fin) => end.saturating_add(1).saturating_sub(at),
        _ => 0,
    }
}

/// Length of the complete, strictly valid UTF-8 multibyte code point at
/// `data[at..]`, or 0. Strict means the same DFA libghostty decodes with:
/// the second byte after E0, ED, F0 and F4 has the narrower ranges.
#[cfg(test)]
#[inline]
fn utf8_len(data: &[u8], at: usize) -> usize {
    let Some(&lead) = data.get(at) else {
        return 0;
    };
    let (len, second) = match lead {
        0xc2..=0xdf => (2usize, 0x80u8..=0xbf),
        0xe0 => (3, 0xa0..=0xbf),
        0xe1..=0xec | 0xee..=0xef => (3, 0x80..=0xbf),
        0xed => (3, 0x80..=0x9f),
        0xf0 => (4, 0x90..=0xbf),
        0xf1..=0xf3 => (4, 0x80..=0xbf),
        0xf4 => (4, 0x80..=0x8f),
        _ => return 0,
    };
    let Some(end) = at.checked_add(len) else {
        return 0;
    };
    let Some(tail) = data.get(at.saturating_add(1)..end) else {
        return 0;
    };
    let Some((&second_byte, rest)) = tail.split_first() else {
        return 0;
    };
    if !second.contains(&second_byte) {
        return 0;
    }
    if rest.iter().all(|b| matches!(b, 0x80..=0xbf)) { len } else { 0 }
}

/// Index of the first byte at or after `from` outside printable ASCII
/// (0x20..=0x7e), or `data.len()`. A control string's body (a Kitty upload's
/// keys and base64, an OSC's text) is one such run, and it ends at the ESC,
/// BEL, CAN, SUB or C1 byte the trackers act on.
#[inline]
pub(crate) fn printable_run_end(data: &[u8], from: usize) -> usize {
    let outside = |byte: u8| byte.wrapping_sub(0x20) >= 0x5f;
    let mut at = wide::find_non_printable(data, from);
    while let Some(&byte) = data.get(at) {
        if outside(byte) {
            break;
        }
        at = at.wrapping_add(1);
    }
    at
}

/// End of the longest run starting at `from` that leaves every VT tracker
/// idle when all of them start idle, with no other effect than the boundary
/// tracker's idempotent `clear_pending`: ASCII other than ESC (and other
/// than LF, VT, FF unless `line_ends_neutral`), complete valid UTF-8 code
/// points, and complete inert CSI sequences.
pub(crate) fn neutral_run_end(data: &[u8], from: usize, line_ends_neutral: bool) -> usize {
    if line_ends_neutral {
        return neutral_run_end_by_escape(data, from);
    }
    let mut at = from;
    loop {
        at = find_line_end_or_esc::<true>(data, at);
        let Some(&byte) = data.get(at) else { return at };
        if byte == 0x1b {
            let csi = inert_csi_len(data, at);
            if csi == 0 {
                return at;
            }
            at = at.saturating_add(csi);
            continue;
        }
        if byte < 0x80 {
            return at;
        }
        let stop = find_line_end_or_esc::<false>(data, at);
        if let Err(error) = simdutf8::compat::from_utf8(data.get(at..stop).unwrap_or_default()) {
            return at.saturating_add(error.valid_up_to());
        }
        at = stop;
    }
}

/// [`neutral_run_end`] with line ends neutral: one pass that stops only at
/// ESC and bytes >= 0x80 (64-byte SIMD blocks then 16 bytes a step), steps over
/// a complete inert CSI there, and ends at the first ESC that is not one. A
/// frame of SGR-colored text has an ESC every few bytes, so the walk makes no
/// call per ESC-to-ESC segment.
///
/// From a byte >= 0x80 the bytes up to the next ESC are neutral exactly when
/// they are valid UTF-8 (`simdutf8` accepts the same code points as
/// libghostty's strict Hoehrmann DFA: no overlong forms, surrogates or values
/// past U+10FFFF), and its `valid_up_to` stops before an invalid or incomplete
/// code point, where the byte walk stops too. Non-ASCII text (CJK, box drawing,
/// emoji) is then validated 16-64 bytes a step instead of one code point at a
/// time.
fn neutral_run_end_by_escape(data: &[u8], from: usize) -> usize {
    let mut at = from;
    loop {
        at = block::skip(data, at);
        at = find_esc_or_high(data, at);
        let Some(&byte) = data.get(at) else { return at };
        if byte == 0x1b {
            let csi = inert_csi_len(data, at);
            if csi == 0 {
                return at;
            }
            at = at.saturating_add(csi);
            continue;
        }
        let rest = data.get(at..).unwrap_or_default();
        let esc = memchr::memchr(0x1b, rest).map_or(data.len(), |offset| at.saturating_add(offset));
        if let Err(error) = simdutf8::compat::from_utf8(data.get(at..esc).unwrap_or_default()) {
            return at.saturating_add(error.valid_up_to());
        }
        at = esc;
    }
}

/// 64 bytes a step for ASCII and ESC-dense text:
/// - Plain ASCII blocks (zero ESCs and zero bytes >= 0x80) skip 64 bytes in a
///   single movemask without computing CSI masks.
/// - ESC-dense blocks (SGR-colored text) compute all five 64-bit masks from a
///   single 4x16-byte load and check every CSI in the block at once:
///   - each ESC must start `ESC [` (`starts`);
///   - adding each start's first parameter position (`starts << 2`) to the
///     parameter mask carries through that CSI's parameter run and lands on the
///     first byte after it, its final (`(S + P) & !P`, one bit a start);
///   - every final must be inert ([`is_inert_csi_final`]): `m` from its mask,
///     any other from the byte.
pub(super) mod block {
    use super::is_inert_csi_final;

    pub(super) struct Masks {
        pub(super) esc: u64,
        pub(super) bracket: u64,
        pub(super) param: u64,
        pub(super) final_m: u64,
        pub(super) high: u64,
    }

    /// Index after the 64-byte blocks from `from` that hold only neutral
    /// bytes and complete inert CSIs, and no byte >= 0x80; `from` if the
    /// first block does not start that way.
    #[cfg(target_arch = "x86_64")]
    #[inline]
    pub(in crate::terminal) fn skip(data: &[u8], from: usize) -> usize {
        use std::arch::x86_64::{
            _mm_cmpeq_epi8, _mm_loadu_si128, _mm_min_epu8, _mm_movemask_epi8, _mm_or_si128,
            _mm_set1_epi8, _mm_sub_epi8,
        };
        let mut rest = data.get(from..).unwrap_or_default();
        let mut advanced = 0usize;
        // SAFETY: SSE2 is in the x86_64 baseline, and `first_chunk::<64>`
        // guarantees 64 readable bytes at `block.as_ptr()`.
        unsafe {
            let esc_v = _mm_set1_epi8(0x1b);
            let bracket_v = _mm_set1_epi8(b'[' as i8);
            let final_m_v = _mm_set1_epi8(b'm' as i8);
            let zero_v = _mm_set1_epi8(b'0' as i8);
            let eleven_v = _mm_set1_epi8(11);
            while let Some(block) = rest.first_chunk::<64>() {
                let p = block.as_ptr();
                let v0 = _mm_loadu_si128(p.cast());
                let v1 = _mm_loadu_si128(p.add(16).cast());
                let v2 = _mm_loadu_si128(p.add(32).cast());
                let v3 = _mm_loadu_si128(p.add(48).cast());
                let e0 = _mm_cmpeq_epi8(v0, esc_v);
                let e1 = _mm_cmpeq_epi8(v1, esc_v);
                let e2 = _mm_cmpeq_epi8(v2, esc_v);
                let e3 = _mm_cmpeq_epi8(v3, esc_v);
                let eh = _mm_or_si128(
                    _mm_or_si128(_mm_or_si128(v0, e0), _mm_or_si128(v1, e1)),
                    _mm_or_si128(_mm_or_si128(v2, e2), _mm_or_si128(v3, e3)),
                );
                if _mm_movemask_epi8(eh) == 0 {
                    advanced = advanced.wrapping_add(64);
                    rest = rest.get(64..).unwrap_or_default();
                    continue;
                }
                let esc = mask4_x86(e0, e1, e2, e3);
                let high = mask4_x86(v0, v1, v2, v3);
                if esc == 0 {
                    advanced = advanced.wrapping_add(high.trailing_zeros() as usize);
                    break;
                }
                let bracket = mask4_x86(
                    _mm_cmpeq_epi8(v0, bracket_v),
                    _mm_cmpeq_epi8(v1, bracket_v),
                    _mm_cmpeq_epi8(v2, bracket_v),
                    _mm_cmpeq_epi8(v3, bracket_v),
                );
                let d0 = _mm_sub_epi8(v0, zero_v);
                let d1 = _mm_sub_epi8(v1, zero_v);
                let d2 = _mm_sub_epi8(v2, zero_v);
                let d3 = _mm_sub_epi8(v3, zero_v);
                let param = mask4_x86(
                    _mm_cmpeq_epi8(_mm_min_epu8(d0, eleven_v), d0),
                    _mm_cmpeq_epi8(_mm_min_epu8(d1, eleven_v), d1),
                    _mm_cmpeq_epi8(_mm_min_epu8(d2, eleven_v), d2),
                    _mm_cmpeq_epi8(_mm_min_epu8(d3, eleven_v), d3),
                );
                let final_m = mask4_x86(
                    _mm_cmpeq_epi8(v0, final_m_v),
                    _mm_cmpeq_epi8(v1, final_m_v),
                    _mm_cmpeq_epi8(v2, final_m_v),
                    _mm_cmpeq_epi8(v3, final_m_v),
                );
                let step = passes(block, &Masks { esc, bracket, param, final_m, high });
                if step == 0 {
                    break;
                }
                advanced = advanced.wrapping_add(step);
                rest = rest.get(step..).unwrap_or_default();
            }
        }
        from.saturating_add(advanced)
    }

    #[cfg(target_arch = "aarch64")]
    #[inline]
    pub(in crate::terminal) fn skip(data: &[u8], from: usize) -> usize {
        use std::arch::aarch64::{
            vceqq_u8, vcgeq_u8, vcleq_u8, vdupq_n_u8, vld1q_u8, vmaxvq_u8, vorrq_u8, vsubq_u8,
        };
        let mut rest = data.get(from..).unwrap_or_default();
        let mut advanced = 0usize;
        // SAFETY: NEON is in the aarch64 baseline, and `first_chunk::<64>`
        // guarantees 64 readable bytes at `block.as_ptr()`.
        unsafe {
            let weights = vld1q_u8(NEON_WEIGHTS.as_ptr());
            let esc_v = vdupq_n_u8(0x1b);
            let bracket_v = vdupq_n_u8(b'[');
            let final_m_v = vdupq_n_u8(b'm');
            let zero_v = vdupq_n_u8(b'0');
            let eleven_v = vdupq_n_u8(11);
            let high_v = vdupq_n_u8(0x80);
            while let Some(block) = rest.first_chunk::<64>() {
                let p = block.as_ptr();
                let v0 = vld1q_u8(p);
                let v1 = vld1q_u8(p.add(16));
                let v2 = vld1q_u8(p.add(32));
                let v3 = vld1q_u8(p.add(48));
                let e0 = vceqq_u8(v0, esc_v);
                let e1 = vceqq_u8(v1, esc_v);
                let e2 = vceqq_u8(v2, esc_v);
                let e3 = vceqq_u8(v3, esc_v);
                let h0 = vcgeq_u8(v0, high_v);
                let h1 = vcgeq_u8(v1, high_v);
                let h2 = vcgeq_u8(v2, high_v);
                let h3 = vcgeq_u8(v3, high_v);
                let eh = vorrq_u8(
                    vorrq_u8(vorrq_u8(h0, e0), vorrq_u8(h1, e1)),
                    vorrq_u8(vorrq_u8(h2, e2), vorrq_u8(h3, e3)),
                );
                if vmaxvq_u8(eh) == 0 {
                    advanced = advanced.wrapping_add(64);
                    rest = rest.get(64..).unwrap_or_default();
                    continue;
                }
                let esc = mask4_neon(e0, e1, e2, e3, weights);
                let high = mask4_neon(h0, h1, h2, h3, weights);
                if esc == 0 {
                    advanced = advanced.wrapping_add(high.trailing_zeros() as usize);
                    break;
                }
                let bracket = mask4_neon(
                    vceqq_u8(v0, bracket_v),
                    vceqq_u8(v1, bracket_v),
                    vceqq_u8(v2, bracket_v),
                    vceqq_u8(v3, bracket_v),
                    weights,
                );
                let param = mask4_neon(
                    vcleq_u8(vsubq_u8(v0, zero_v), eleven_v),
                    vcleq_u8(vsubq_u8(v1, zero_v), eleven_v),
                    vcleq_u8(vsubq_u8(v2, zero_v), eleven_v),
                    vcleq_u8(vsubq_u8(v3, zero_v), eleven_v),
                    weights,
                );
                let final_m = mask4_neon(
                    vceqq_u8(v0, final_m_v),
                    vceqq_u8(v1, final_m_v),
                    vceqq_u8(v2, final_m_v),
                    vceqq_u8(v3, final_m_v),
                    weights,
                );
                let step = passes(block, &Masks { esc, bracket, param, final_m, high });
                if step == 0 {
                    break;
                }
                advanced = advanced.wrapping_add(step);
                rest = rest.get(step..).unwrap_or_default();
            }
        }
        from.saturating_add(advanced)
    }

    #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
    #[inline]
    pub(in crate::terminal) fn skip(data: &[u8], from: usize) -> usize {
        let mut at = from;
        while let Some(block) = data.get(at..).and_then(<[u8]>::first_chunk::<64>) {
            let step = passes(block, &masks(block));
            if step == 0 {
                break;
            }
            at = at.saturating_add(step);
        }
        at
    }

    /// How many leading bytes of `block` are neutral (see the module doc).
    #[inline(always)]
    pub(super) fn passes(block: &[u8; 64], m: &Masks) -> usize {
        let limit = if m.high == 0 { 64 } else { m.high.trailing_zeros() };
        let below = if limit == 64 { u64::MAX } else { 1u64.wrapping_shl(limit).wrapping_sub(1) };
        let starts = m.esc & (m.bracket >> 1);
        if all_inert(block, m, starts, below) {
            return limit as usize;
        }
        let escs = m.esc & below;
        if escs == 0 {
            return 0;
        }
        let last = 63u32.saturating_sub(escs.leading_zeros());
        if last != 0 && all_inert(block, m, starts, 1u64.wrapping_shl(last).wrapping_sub(1)) {
            last as usize
        } else {
            0
        }
    }

    /// True when every ESC under `mask` starts a complete inert CSI whose
    /// final is in the block.
    #[inline(always)]
    fn all_inert(block: &[u8; 64], m: &Masks, starts: u64, mask: u64) -> bool {
        let starts = starts & mask;
        if m.esc & mask != starts || starts >> 62 != 0 {
            return false;
        }
        let (sum, carried) = (starts << 2).overflowing_add(m.param);
        if carried {
            return false;
        }
        let mut others = sum & !m.param & !m.final_m;
        while others != 0 {
            let at = others.trailing_zeros() as usize;
            if !block.get(at).copied().is_some_and(is_inert_csi_final) {
                return false;
            }
            others &= others.wrapping_sub(1);
        }
        true
    }

    #[cfg(target_arch = "x86_64")]
    #[inline(always)]
    unsafe fn mask4_x86(
        v0: std::arch::x86_64::__m128i,
        v1: std::arch::x86_64::__m128i,
        v2: std::arch::x86_64::__m128i,
        v3: std::arch::x86_64::__m128i,
    ) -> u64 {
        use std::arch::x86_64::_mm_movemask_epi8;
        // SAFETY: SSE2 is in the x86_64 baseline; `_mm_movemask_epi8` returns a
        // 16-bit non-negative mask in `i32`.
        unsafe {
            let m0 = u64::from(_mm_movemask_epi8(v0).cast_unsigned());
            let m1 = u64::from(_mm_movemask_epi8(v1).cast_unsigned());
            let m2 = u64::from(_mm_movemask_epi8(v2).cast_unsigned());
            let m3 = u64::from(_mm_movemask_epi8(v3).cast_unsigned());
            m0 | (m1 << 16) | (m2 << 32) | (m3 << 48)
        }
    }

    #[cfg(target_arch = "aarch64")]
    const NEON_WEIGHTS: [u8; 16] = [1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128];

    #[cfg(target_arch = "aarch64")]
    #[inline(always)]
    unsafe fn mask4_neon(
        m0: std::arch::aarch64::uint8x16_t,
        m1: std::arch::aarch64::uint8x16_t,
        m2: std::arch::aarch64::uint8x16_t,
        m3: std::arch::aarch64::uint8x16_t,
        weights: std::arch::aarch64::uint8x16_t,
    ) -> u64 {
        use std::arch::aarch64::{vandq_u8, vgetq_lane_u64, vpaddq_u8, vreinterpretq_u64_u8};
        // SAFETY: NEON is in the aarch64 baseline.
        unsafe {
            let t0 = vandq_u8(m0, weights);
            let t1 = vandq_u8(m1, weights);
            let t2 = vandq_u8(m2, weights);
            let t3 = vandq_u8(m3, weights);
            let s = vpaddq_u8(vpaddq_u8(t0, t1), vpaddq_u8(t2, t3));
            vgetq_lane_u64::<0>(vreinterpretq_u64_u8(vpaddq_u8(s, s)))
        }
    }

    #[cfg(target_arch = "x86_64")]
    #[cfg(test)]
    #[inline(always)]
    pub(super) fn masks(block: &[u8; 64]) -> Masks {
        use std::arch::x86_64::{
            _mm_cmpeq_epi8, _mm_loadu_si128, _mm_min_epu8, _mm_set1_epi8, _mm_sub_epi8,
        };
        // SAFETY: SSE2 is in the x86_64 baseline, and the four loads read the
        // 64 bytes of `block`.
        unsafe {
            let p = block.as_ptr();
            let v0 = _mm_loadu_si128(p.cast());
            let v1 = _mm_loadu_si128(p.add(16).cast());
            let v2 = _mm_loadu_si128(p.add(32).cast());
            let v3 = _mm_loadu_si128(p.add(48).cast());
            let esc = _mm_set1_epi8(0x1b);
            let bracket = _mm_set1_epi8(b'[' as i8);
            let final_m = _mm_set1_epi8(b'm' as i8);
            let zero = _mm_set1_epi8(b'0' as i8);
            let eleven = _mm_set1_epi8(11);
            let d0 = _mm_sub_epi8(v0, zero);
            let d1 = _mm_sub_epi8(v1, zero);
            let d2 = _mm_sub_epi8(v2, zero);
            let d3 = _mm_sub_epi8(v3, zero);
            Masks {
                esc: mask4_x86(
                    _mm_cmpeq_epi8(v0, esc),
                    _mm_cmpeq_epi8(v1, esc),
                    _mm_cmpeq_epi8(v2, esc),
                    _mm_cmpeq_epi8(v3, esc),
                ),
                bracket: mask4_x86(
                    _mm_cmpeq_epi8(v0, bracket),
                    _mm_cmpeq_epi8(v1, bracket),
                    _mm_cmpeq_epi8(v2, bracket),
                    _mm_cmpeq_epi8(v3, bracket),
                ),
                // 0x30..=0x3b is `byte - '0' <= 11`, unsigned.
                param: mask4_x86(
                    _mm_cmpeq_epi8(_mm_min_epu8(d0, eleven), d0),
                    _mm_cmpeq_epi8(_mm_min_epu8(d1, eleven), d1),
                    _mm_cmpeq_epi8(_mm_min_epu8(d2, eleven), d2),
                    _mm_cmpeq_epi8(_mm_min_epu8(d3, eleven), d3),
                ),
                final_m: mask4_x86(
                    _mm_cmpeq_epi8(v0, final_m),
                    _mm_cmpeq_epi8(v1, final_m),
                    _mm_cmpeq_epi8(v2, final_m),
                    _mm_cmpeq_epi8(v3, final_m),
                ),
                high: mask4_x86(v0, v1, v2, v3),
            }
        }
    }

    #[cfg(target_arch = "aarch64")]
    #[cfg(test)]
    #[inline(always)]
    pub(super) fn masks(block: &[u8; 64]) -> Masks {
        use std::arch::aarch64::{vceqq_u8, vcgeq_u8, vcleq_u8, vdupq_n_u8, vld1q_u8, vsubq_u8};
        // SAFETY: NEON is in the aarch64 baseline, and the four loads read the
        // 64 bytes of `block`.
        unsafe {
            let weights = vld1q_u8(NEON_WEIGHTS.as_ptr());
            let p = block.as_ptr();
            let v0 = vld1q_u8(p);
            let v1 = vld1q_u8(p.add(16));
            let v2 = vld1q_u8(p.add(32));
            let v3 = vld1q_u8(p.add(48));
            let esc = vdupq_n_u8(0x1b);
            let bracket = vdupq_n_u8(b'[');
            let final_m = vdupq_n_u8(b'm');
            let zero = vdupq_n_u8(b'0');
            let eleven = vdupq_n_u8(11);
            let high = vdupq_n_u8(0x80);
            Masks {
                esc: mask4_neon(
                    vceqq_u8(v0, esc),
                    vceqq_u8(v1, esc),
                    vceqq_u8(v2, esc),
                    vceqq_u8(v3, esc),
                    weights,
                ),
                bracket: mask4_neon(
                    vceqq_u8(v0, bracket),
                    vceqq_u8(v1, bracket),
                    vceqq_u8(v2, bracket),
                    vceqq_u8(v3, bracket),
                    weights,
                ),
                param: mask4_neon(
                    vcleq_u8(vsubq_u8(v0, zero), eleven),
                    vcleq_u8(vsubq_u8(v1, zero), eleven),
                    vcleq_u8(vsubq_u8(v2, zero), eleven),
                    vcleq_u8(vsubq_u8(v3, zero), eleven),
                    weights,
                ),
                final_m: mask4_neon(
                    vceqq_u8(v0, final_m),
                    vceqq_u8(v1, final_m),
                    vceqq_u8(v2, final_m),
                    vceqq_u8(v3, final_m),
                    weights,
                ),
                high: mask4_neon(
                    vcgeq_u8(v0, high),
                    vcgeq_u8(v1, high),
                    vcgeq_u8(v2, high),
                    vcgeq_u8(v3, high),
                    weights,
                ),
            }
        }
    }

    #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
    #[inline(always)]
    pub(super) fn masks(block: &[u8; 64]) -> Masks {
        scalar_masks(block)
    }

    /// The masks one byte at a time: the reference the SIMD versions match.
    #[cfg(any(test, not(any(target_arch = "x86_64", target_arch = "aarch64"))))]
    pub(super) fn scalar_masks(block: &[u8; 64]) -> Masks {
        let mut m = Masks { esc: 0, bracket: 0, param: 0, final_m: 0, high: 0 };
        for (index, &byte) in block.iter().enumerate() {
            let bit = 1u64.wrapping_shl(u32::try_from(index).unwrap_or(0));
            if byte == 0x1b {
                m.esc |= bit;
            }
            if byte == b'[' {
                m.bracket |= bit;
            }
            if byte.wrapping_sub(b'0') < 12 {
                m.param |= bit;
            }
            if byte == b'm' {
                m.final_m |= bit;
            }
            if byte >= 0x80 {
                m.high |= bit;
            }
        }
        m
    }
}

#[cfg(test)]
#[path = "byte_scan_tests.rs"]
mod tests;
