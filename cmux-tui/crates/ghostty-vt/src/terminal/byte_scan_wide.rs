//! 64/16 bytes a step with the target's baseline SIMD (SSE2 on x86_64, NEON on
//! aarch64): every comparison is exact, so a match returns the exact index
//! directly without a byte-by-byte search after a hit.

#[cfg(target_arch = "x86_64")]
#[inline(always)]
pub(super) fn find<const ESC: bool>(data: &[u8], from: usize) -> usize {
    use std::arch::x86_64::{
        _mm_cmpeq_epi8, _mm_loadu_si128, _mm_movemask_epi8, _mm_or_si128, _mm_set1_epi8,
    };
    let Some(tail) = data.get(from..) else {
        return data.len();
    };
    let mut offset = 0usize;
    // SAFETY: SSE2 is in the x86_64 baseline, and `chunks_exact(64)` /
    // `chunks_exact(16)` guarantee readable 64 / 16-byte slices.
    unsafe {
        let esc = _mm_set1_epi8(0x1b);
        let chunks64 = tail.chunks_exact(64);
        let rem64 = chunks64.remainder();
        for chunk in chunks64 {
            let p = chunk.as_ptr();
            let v0 = _mm_loadu_si128(p.cast());
            let v1 = _mm_loadu_si128(p.add(16).cast());
            let v2 = _mm_loadu_si128(p.add(32).cast());
            let v3 = _mm_loadu_si128(p.add(48).cast());
            let h0 = if ESC { _mm_or_si128(v0, _mm_cmpeq_epi8(v0, esc)) } else { v0 };
            let h1 = if ESC { _mm_or_si128(v1, _mm_cmpeq_epi8(v1, esc)) } else { v1 };
            let h2 = if ESC { _mm_or_si128(v2, _mm_cmpeq_epi8(v2, esc)) } else { v2 };
            let h3 = if ESC { _mm_or_si128(v3, _mm_cmpeq_epi8(v3, esc)) } else { v3 };
            let any = _mm_or_si128(_mm_or_si128(h0, h1), _mm_or_si128(h2, h3));
            if _mm_movemask_epi8(any) != 0 {
                let m0 = _mm_movemask_epi8(h0).cast_unsigned();
                if m0 != 0 {
                    return from.wrapping_add(offset).wrapping_add(m0.trailing_zeros() as usize);
                }
                let m1 = _mm_movemask_epi8(h1).cast_unsigned();
                if m1 != 0 {
                    return from
                        .wrapping_add(offset)
                        .wrapping_add(16)
                        .wrapping_add(m1.trailing_zeros() as usize);
                }
                let m2 = _mm_movemask_epi8(h2).cast_unsigned();
                if m2 != 0 {
                    return from
                        .wrapping_add(offset)
                        .wrapping_add(32)
                        .wrapping_add(m2.trailing_zeros() as usize);
                }
                let m3 = _mm_movemask_epi8(h3).cast_unsigned();
                return from
                    .wrapping_add(offset)
                    .wrapping_add(48)
                    .wrapping_add(m3.trailing_zeros() as usize);
            }
            offset = offset.wrapping_add(64);
        }
        for chunk in rem64.chunks_exact(16) {
            let block = _mm_loadu_si128(chunk.as_ptr().cast());
            let hits = if ESC { _mm_or_si128(block, _mm_cmpeq_epi8(block, esc)) } else { block };
            let mask = _mm_movemask_epi8(hits).cast_unsigned();
            if mask != 0 {
                return from.wrapping_add(offset).wrapping_add(mask.trailing_zeros() as usize);
            }
            offset = offset.wrapping_add(16);
        }
    }
    from.wrapping_add(offset)
}

#[cfg(target_arch = "x86_64")]
#[inline(always)]
pub(super) fn find_line_end_or_esc<const HIGH_BYTE: bool>(data: &[u8], from: usize) -> usize {
    use std::arch::x86_64::{
        _mm_cmpeq_epi8, _mm_loadu_si128, _mm_min_epu8, _mm_movemask_epi8, _mm_or_si128,
        _mm_set1_epi8, _mm_sub_epi8,
    };
    let Some(tail) = data.get(from..) else {
        return data.len();
    };
    let mut offset = 0usize;
    // SAFETY: SSE2 is in the x86_64 baseline, and `chunks_exact(16)`
    // guarantees 16 readable bytes at `chunk.as_ptr()`.
    unsafe {
        let esc = _mm_set1_epi8(0x1b);
        let lf = _mm_set1_epi8(0x0a);
        let two = _mm_set1_epi8(2);
        for chunk in tail.chunks_exact(16) {
            let v = _mm_loadu_si128(chunk.as_ptr().cast());
            // 0x0a..=0x0c (LF, VT, FF) is `(byte - 0x0a) <= 2` unsigned.
            let d = _mm_sub_epi8(v, lf);
            let line_end = _mm_cmpeq_epi8(_mm_min_epu8(d, two), d);
            let mut hits = _mm_or_si128(_mm_cmpeq_epi8(v, esc), line_end);
            if HIGH_BYTE {
                hits = _mm_or_si128(hits, v);
            }
            let mask = _mm_movemask_epi8(hits).cast_unsigned();
            if mask != 0 {
                return from.wrapping_add(offset).wrapping_add(mask.trailing_zeros() as usize);
            }
            offset = offset.wrapping_add(16);
        }
    }
    from.wrapping_add(offset)
}

#[cfg(target_arch = "x86_64")]
#[inline(always)]
pub(super) fn find_non_printable(data: &[u8], from: usize) -> usize {
    use std::arch::x86_64::{
        _mm_cmpeq_epi8, _mm_loadu_si128, _mm_max_epu8, _mm_min_epu8, _mm_movemask_epi8,
        _mm_set1_epi8, _mm_sub_epi8,
    };
    let Some(tail) = data.get(from..) else {
        return data.len();
    };
    let mut offset = 0usize;
    // SAFETY: SSE2 is in the x86_64 baseline, and `chunks_exact(64)` /
    // `chunks_exact(16)` guarantee readable 64 / 16-byte slices.
    unsafe {
        let space = _mm_set1_epi8(0x20);
        let span = _mm_set1_epi8(0x5e);
        let chunks64 = tail.chunks_exact(64);
        let rem64 = chunks64.remainder();
        for chunk in chunks64 {
            let p = chunk.as_ptr();
            let d0 = _mm_sub_epi8(_mm_loadu_si128(p.cast()), space);
            let d1 = _mm_sub_epi8(_mm_loadu_si128(p.add(16).cast()), space);
            let d2 = _mm_sub_epi8(_mm_loadu_si128(p.add(32).cast()), space);
            let d3 = _mm_sub_epi8(_mm_loadu_si128(p.add(48).cast()), space);
            // Any byte outside 0x20..=0x7e has unsigned `d > 0x5e`, so
            // `max_epu8` across all 4 lanes preserves it in a single check.
            let max_all = _mm_max_epu8(_mm_max_epu8(d0, d1), _mm_max_epu8(d2, d3));
            let ok_all = _mm_cmpeq_epi8(_mm_min_epu8(max_all, span), max_all);
            if _mm_movemask_epi8(ok_all) != 0xffff {
                let m0 = _mm_movemask_epi8(_mm_cmpeq_epi8(_mm_min_epu8(d0, span), d0))
                    .cast_unsigned()
                    ^ 0xffff;
                if m0 != 0 {
                    return from.wrapping_add(offset).wrapping_add(m0.trailing_zeros() as usize);
                }
                let m1 = _mm_movemask_epi8(_mm_cmpeq_epi8(_mm_min_epu8(d1, span), d1))
                    .cast_unsigned()
                    ^ 0xffff;
                if m1 != 0 {
                    return from
                        .wrapping_add(offset)
                        .wrapping_add(16)
                        .wrapping_add(m1.trailing_zeros() as usize);
                }
                let m2 = _mm_movemask_epi8(_mm_cmpeq_epi8(_mm_min_epu8(d2, span), d2))
                    .cast_unsigned()
                    ^ 0xffff;
                if m2 != 0 {
                    return from
                        .wrapping_add(offset)
                        .wrapping_add(32)
                        .wrapping_add(m2.trailing_zeros() as usize);
                }
                let m3 = _mm_movemask_epi8(_mm_cmpeq_epi8(_mm_min_epu8(d3, span), d3))
                    .cast_unsigned()
                    ^ 0xffff;
                return from
                    .wrapping_add(offset)
                    .wrapping_add(48)
                    .wrapping_add(m3.trailing_zeros() as usize);
            }
            offset = offset.wrapping_add(64);
        }
        for chunk in rem64.chunks_exact(16) {
            let d = _mm_sub_epi8(_mm_loadu_si128(chunk.as_ptr().cast()), space);
            let ok = _mm_cmpeq_epi8(_mm_min_epu8(d, span), d);
            let mask = _mm_movemask_epi8(ok).cast_unsigned() ^ 0xffff;
            if mask != 0 {
                return from.wrapping_add(offset).wrapping_add(mask.trailing_zeros() as usize);
            }
            offset = offset.wrapping_add(16);
        }
    }
    from.wrapping_add(offset)
}

#[cfg(target_arch = "aarch64")]
#[inline(always)]
pub(super) fn find<const ESC: bool>(data: &[u8], from: usize) -> usize {
    use std::arch::aarch64::{
        vceqq_u8, vcgeq_u8, vdupq_n_u8, vget_lane_u64, vld1q_u8, vmaxvq_u8, vorrq_u8,
        vreinterpret_u64_u8, vreinterpretq_u16_u8, vshrn_n_u16,
    };
    let Some(tail) = data.get(from..) else {
        return data.len();
    };
    let mut offset = 0usize;
    // SAFETY: NEON is in the aarch64 baseline, and `chunks_exact(64)` /
    // `chunks_exact(16)` guarantee readable slices.
    unsafe {
        let esc = vdupq_n_u8(0x1b);
        let high = vdupq_n_u8(0x80);
        let chunks64 = tail.chunks_exact(64);
        let rem64 = chunks64.remainder();
        for chunk in chunks64 {
            let p = chunk.as_ptr();
            let v0 = vld1q_u8(p);
            let v1 = vld1q_u8(p.add(16));
            let v2 = vld1q_u8(p.add(32));
            let v3 = vld1q_u8(p.add(48));
            let h0 = if ESC {
                vorrq_u8(vcgeq_u8(v0, high), vceqq_u8(v0, esc))
            } else {
                vcgeq_u8(v0, high)
            };
            let h1 = if ESC {
                vorrq_u8(vcgeq_u8(v1, high), vceqq_u8(v1, esc))
            } else {
                vcgeq_u8(v1, high)
            };
            let h2 = if ESC {
                vorrq_u8(vcgeq_u8(v2, high), vceqq_u8(v2, esc))
            } else {
                vcgeq_u8(v2, high)
            };
            let h3 = if ESC {
                vorrq_u8(vcgeq_u8(v3, high), vceqq_u8(v3, esc))
            } else {
                vcgeq_u8(v3, high)
            };
            let any = vorrq_u8(vorrq_u8(h0, h1), vorrq_u8(h2, h3));
            if vmaxvq_u8(any) != 0 {
                for (lane, h) in [h0, h1, h2, h3].into_iter().enumerate() {
                    let mask = vget_lane_u64::<0>(vreinterpret_u64_u8(vshrn_n_u16::<4>(
                        vreinterpretq_u16_u8(h),
                    )));
                    if mask != 0 {
                        return from
                            .wrapping_add(offset)
                            .wrapping_add(lane.wrapping_mul(16))
                            .wrapping_add((mask.trailing_zeros() >> 2) as usize);
                    }
                }
            }
            offset = offset.wrapping_add(64);
        }
        for chunk in rem64.chunks_exact(16) {
            let block = vld1q_u8(chunk.as_ptr());
            let high_bytes = vcgeq_u8(block, high);
            let hits = if ESC { vorrq_u8(high_bytes, vceqq_u8(block, esc)) } else { high_bytes };
            let mask = vget_lane_u64::<0>(vreinterpret_u64_u8(vshrn_n_u16::<4>(
                vreinterpretq_u16_u8(hits),
            )));
            if mask != 0 {
                return from
                    .wrapping_add(offset)
                    .wrapping_add((mask.trailing_zeros() >> 2) as usize);
            }
            offset = offset.wrapping_add(16);
        }
    }
    from.wrapping_add(offset)
}

#[cfg(target_arch = "aarch64")]
#[inline(always)]
pub(super) fn find_line_end_or_esc<const HIGH_BYTE: bool>(data: &[u8], from: usize) -> usize {
    use std::arch::aarch64::{
        vceqq_u8, vcgeq_u8, vcleq_u8, vdupq_n_u8, vget_lane_u64, vld1q_u8, vorrq_u8,
        vreinterpret_u64_u8, vreinterpretq_u16_u8, vshrn_n_u16, vsubq_u8,
    };
    let Some(tail) = data.get(from..) else {
        return data.len();
    };
    let mut offset = 0usize;
    // SAFETY: NEON is in the aarch64 baseline, and `chunks_exact(16)`
    // guarantees 16 readable bytes at `chunk.as_ptr()`.
    unsafe {
        let esc = vdupq_n_u8(0x1b);
        let lf = vdupq_n_u8(0x0a);
        let two = vdupq_n_u8(2);
        let high = vdupq_n_u8(0x80);
        for chunk in tail.chunks_exact(16) {
            let v = vld1q_u8(chunk.as_ptr());
            let line_end = vcleq_u8(vsubq_u8(v, lf), two);
            let mut hits = vorrq_u8(vceqq_u8(v, esc), line_end);
            if HIGH_BYTE {
                hits = vorrq_u8(hits, vcgeq_u8(v, high));
            }
            let mask = vget_lane_u64::<0>(vreinterpret_u64_u8(vshrn_n_u16::<4>(
                vreinterpretq_u16_u8(hits),
            )));
            if mask != 0 {
                return from
                    .wrapping_add(offset)
                    .wrapping_add((mask.trailing_zeros() >> 2) as usize);
            }
            offset = offset.wrapping_add(16);
        }
    }
    from.wrapping_add(offset)
}

#[cfg(target_arch = "aarch64")]
#[inline(always)]
pub(super) fn find_non_printable(data: &[u8], from: usize) -> usize {
    use std::arch::aarch64::{
        vcleq_u8, vdupq_n_u8, vget_lane_u64, vld1q_u8, vmaxq_u8, vmaxvq_u8, vmvnq_u8,
        vreinterpret_u64_u8, vreinterpretq_u16_u8, vshrn_n_u16, vsubq_u8,
    };
    let Some(tail) = data.get(from..) else {
        return data.len();
    };
    let mut offset = 0usize;
    // SAFETY: NEON is in the aarch64 baseline, and `chunks_exact(64)` /
    // `chunks_exact(16)` guarantee readable slices.
    unsafe {
        let space = vdupq_n_u8(0x20);
        let span = vdupq_n_u8(0x5e);
        let chunks64 = tail.chunks_exact(64);
        let rem64 = chunks64.remainder();
        for chunk in chunks64 {
            let p = chunk.as_ptr();
            let d0 = vsubq_u8(vld1q_u8(p), space);
            let d1 = vsubq_u8(vld1q_u8(p.add(16)), space);
            let d2 = vsubq_u8(vld1q_u8(p.add(32)), space);
            let d3 = vsubq_u8(vld1q_u8(p.add(48)), space);
            let max_all = vmaxq_u8(vmaxq_u8(d0, d1), vmaxq_u8(d2, d3));
            if vmaxvq_u8(max_all) <= 0x5e {
                offset = offset.wrapping_add(64);
                continue;
            }
            for (lane, d) in [d0, d1, d2, d3].into_iter().enumerate() {
                let bad = vmvnq_u8(vcleq_u8(d, span));
                let mask = vget_lane_u64::<0>(vreinterpret_u64_u8(vshrn_n_u16::<4>(
                    vreinterpretq_u16_u8(bad),
                )));
                if mask != 0 {
                    return from
                        .wrapping_add(offset)
                        .wrapping_add(lane.wrapping_mul(16))
                        .wrapping_add((mask.trailing_zeros() >> 2) as usize);
                }
            }
            offset = offset.wrapping_add(64);
        }
        for chunk in rem64.chunks_exact(16) {
            let bad = vmvnq_u8(vcleq_u8(vsubq_u8(vld1q_u8(chunk.as_ptr()), space), span));
            let mask = vget_lane_u64::<0>(vreinterpret_u64_u8(vshrn_n_u16::<4>(
                vreinterpretq_u16_u8(bad),
            )));
            if mask != 0 {
                return from
                    .wrapping_add(offset)
                    .wrapping_add((mask.trailing_zeros() >> 2) as usize);
            }
            offset = offset.wrapping_add(16);
        }
    }
    from.wrapping_add(offset)
}

#[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
#[inline(always)]
pub(super) fn find<const ESC: bool>(_data: &[u8], from: usize) -> usize {
    from
}

#[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
#[inline(always)]
pub(super) fn find_line_end_or_esc<const HIGH_BYTE: bool>(_data: &[u8], from: usize) -> usize {
    from
}

#[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
#[inline(always)]
pub(super) fn find_non_printable(_data: &[u8], from: usize) -> usize {
    from
}
