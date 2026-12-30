//! Bit-exact SIMD kernels for 2-row BGRX -> I420 (BT.709 video range) band conversion.
//!
//! Matches the exact fixed-point integer formulas in [`super::picture`]:
//! - `Y = ((47*R + 157*G + 16*B + 128) >> 8) + 16`
//! - `r = (r00 + r01 + r10 + r11 + 2) >> 2` (and same for `g`, `b`)
//! - `U = ((32896 + 112*b - 26*r - 86*g) >> 8)`
//! - `V = ((32896 + 112*r - 102*g - 10*b) >> 8)`

#[cfg(target_arch = "x86_64")]
#[inline]
pub(super) fn has_avx2() -> bool {
    std::arch::is_x86_feature_detected!("avx2")
}

/// Converts 8 pixels x 2 rows per step using AVX2.
/// Returns the number of pixels processed per row (a multiple of 8); caller handles the `< 8` tail.
#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
pub(super) unsafe fn convert_band_avx2(
    s0: &[u8],
    s1: &[u8],
    y0: &mut [u8],
    y1: &mut [u8],
    u: &mut [u8],
    v: &mut [u8],
) -> usize {
    use std::arch::x86_64::*;

    let n_chunks =
        (s0.len().min(s1.len()) / 32).min(y0.len().min(y1.len()) / 8).min(u.len().min(v.len()) / 4);
    if n_chunks == 0 {
        return 0;
    }

    // Extract 4 bytes per 128-bit lane as u16 into low 64 bits (row 0) or high 64 bits (row 1).
    let shuf_b_lo = _mm256_setr_epi8(
        0, -1, 4, -1, 8, -1, 12, -1, -1, -1, -1, -1, -1, -1, -1, -1, //
        0, -1, 4, -1, 8, -1, 12, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    );
    let shuf_b_hi = _mm256_setr_epi8(
        -1, -1, -1, -1, -1, -1, -1, -1, 0, -1, 4, -1, 8, -1, 12, -1, //
        -1, -1, -1, -1, -1, -1, -1, -1, 0, -1, 4, -1, 8, -1, 12, -1,
    );
    let shuf_g_lo = _mm256_setr_epi8(
        1, -1, 5, -1, 9, -1, 13, -1, -1, -1, -1, -1, -1, -1, -1, -1, //
        1, -1, 5, -1, 9, -1, 13, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    );
    let shuf_g_hi = _mm256_setr_epi8(
        -1, -1, -1, -1, -1, -1, -1, -1, 1, -1, 5, -1, 9, -1, 13, -1, //
        -1, -1, -1, -1, -1, -1, -1, -1, 1, -1, 5, -1, 9, -1, 13, -1,
    );
    let shuf_r_lo = _mm256_setr_epi8(
        2, -1, 6, -1, 10, -1, 14, -1, -1, -1, -1, -1, -1, -1, -1, -1, //
        2, -1, 6, -1, 10, -1, 14, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    );
    let shuf_r_hi = _mm256_setr_epi8(
        -1, -1, -1, -1, -1, -1, -1, -1, 2, -1, 6, -1, 10, -1, 14, -1, //
        -1, -1, -1, -1, -1, -1, -1, -1, 2, -1, 6, -1, 10, -1, 14, -1,
    );

    let v_zero = _mm256_setzero_si256();
    let v_47 = _mm256_set1_epi16(47);
    let v_157 = _mm256_set1_epi16(157);
    let v_128 = _mm256_set1_epi16(128);
    let v_16 = _mm256_set1_epi16(16);
    let v_ones_16 = _mm256_set1_epi16(1);
    let v_2_32 = _mm256_set1_epi32(2);
    let v_bias = _mm256_set1_epi32(32896);
    let v_112 = _mm256_set1_epi32(112);
    let v_26 = _mm256_set1_epi32(26);
    let v_86 = _mm256_set1_epi32(86);
    let v_102 = _mm256_set1_epi32(102);
    let v_10 = _mm256_set1_epi32(10);

    // Gathers dwords [0, 4, 1, 5] into the low 128-bit lane -> [y0_0..7, y1_0..7] or 4 chroma dwords.
    let perm_y = _mm256_setr_epi32(0, 4, 1, 5, 2, 3, 6, 7);
    let perm_c = _mm256_setr_epi32(0, 1, 4, 5, 2, 3, 6, 7);

    let s0_chunks = s0.as_chunks::<32>().0;
    let s1_chunks = s1.as_chunks::<32>().0;
    let y0_chunks = y0.as_chunks_mut::<8>().0;
    let y1_chunks = y1.as_chunks_mut::<8>().0;
    let u_chunks = u.as_chunks_mut::<4>().0;
    let v_chunks = v.as_chunks_mut::<4>().0;

    for (((((s0c, s1c), y0c), y1c), uc), vc) in s0_chunks
        .iter()
        .zip(s1_chunks)
        .zip(y0_chunks)
        .zip(y1_chunks)
        .zip(u_chunks)
        .zip(v_chunks)
        .take(n_chunks)
    {
        // SAFETY: `s0c` and `s1c` are `&[u8; 32]`.
        let p0 = unsafe { _mm256_loadu_si256(s0c.as_ptr().cast::<__m256i>()) };
        let p1 = unsafe { _mm256_loadu_si256(s1c.as_ptr().cast::<__m256i>()) };

        // 16 x u16 lanes: low128 = [r0_0..3, r1_0..3], high128 = [r0_4..7, r1_4..7].
        let b16 =
            _mm256_or_si256(_mm256_shuffle_epi8(p0, shuf_b_lo), _mm256_shuffle_epi8(p1, shuf_b_hi));
        let g16 =
            _mm256_or_si256(_mm256_shuffle_epi8(p0, shuf_g_lo), _mm256_shuffle_epi8(p1, shuf_g_hi));
        let r16 =
            _mm256_or_si256(_mm256_shuffle_epi8(p0, shuf_r_lo), _mm256_shuffle_epi8(p1, shuf_r_hi));

        // Exact luma: max 47*255 + 157*255 + 16*255 + 128 = 56,228 <= u16::MAX (zero overflow).
        let y_sum = _mm256_add_epi16(
            _mm256_add_epi16(_mm256_mullo_epi16(r16, v_47), _mm256_mullo_epi16(g16, v_157)),
            _mm256_add_epi16(_mm256_slli_epi16::<4>(b16), v_128),
        );
        let y16 = _mm256_add_epi16(_mm256_srli_epi16::<8>(y_sum), v_16);
        let y_packed = _mm256_permutevar8x32_epi32(_mm256_packus_epi16(y16, v_zero), perm_y);
        let y_lo128 = _mm256_castsi256_si128(y_packed);
        *y0c = _mm_cvtsi128_si64(y_lo128).to_le_bytes();
        *y1c = _mm_extract_epi64::<1>(y_lo128).to_le_bytes();

        // 2x2 averages: horizontal pair sum via madd_epi16(x, 1), then vertical sum across 64-bit halves.
        let r_h = _mm256_madd_epi16(r16, v_ones_16);
        let r_avg = _mm256_srli_epi32::<2>(_mm256_add_epi32(
            _mm256_add_epi32(r_h, _mm256_srli_si256::<8>(r_h)),
            v_2_32,
        ));
        let g_h = _mm256_madd_epi16(g16, v_ones_16);
        let g_avg = _mm256_srli_epi32::<2>(_mm256_add_epi32(
            _mm256_add_epi32(g_h, _mm256_srli_si256::<8>(g_h)),
            v_2_32,
        ));
        let b_h = _mm256_madd_epi16(b16, v_ones_16);
        let b_avg = _mm256_srli_epi32::<2>(_mm256_add_epi32(
            _mm256_add_epi32(b_h, _mm256_srli_si256::<8>(b_h)),
            v_2_32,
        ));

        let u32_v = _mm256_srli_epi32::<8>(_mm256_sub_epi32(
            _mm256_sub_epi32(
                _mm256_add_epi32(v_bias, _mm256_mullo_epi32(b_avg, v_112)),
                _mm256_mullo_epi32(r_avg, v_26),
            ),
            _mm256_mullo_epi32(g_avg, v_86),
        ));
        let v32_v = _mm256_srli_epi32::<8>(_mm256_sub_epi32(
            _mm256_sub_epi32(
                _mm256_add_epi32(v_bias, _mm256_mullo_epi32(r_avg, v_112)),
                _mm256_mullo_epi32(g_avg, v_102),
            ),
            _mm256_mullo_epi32(b_avg, v_10),
        ));

        let u_lo = _mm256_castsi256_si128(_mm256_permutevar8x32_epi32(u32_v, perm_c));
        let v_lo = _mm256_castsi256_si128(_mm256_permutevar8x32_epi32(v32_v, perm_c));
        let uv16 = _mm_packus_epi32(u_lo, v_lo);
        let uv8 = _mm_packus_epi16(uv16, uv16);
        *uc = _mm_cvtsi128_si32(uv8).to_le_bytes();
        *vc = _mm_extract_epi32::<1>(uv8).to_le_bytes();
    }

    n_chunks.saturating_mul(8)
}

/// Converts 8 pixels x 2 rows per step using AArch64 NEON `vld4_u8` hardware de-interleave.
#[cfg(target_arch = "aarch64")]
pub(super) fn convert_band_neon(
    s0: &[u8],
    s1: &[u8],
    y0: &mut [u8],
    y1: &mut [u8],
    u: &mut [u8],
    v: &mut [u8],
) -> usize {
    use std::arch::aarch64::*;

    let n_chunks =
        (s0.len().min(s1.len()) / 32).min(y0.len().min(y1.len()) / 8).min(u.len().min(v.len()) / 4);
    if n_chunks == 0 {
        return 0;
    }

    let s0_chunks = s0.as_chunks::<32>().0;
    let s1_chunks = s1.as_chunks::<32>().0;
    let y0_chunks = y0.as_chunks_mut::<8>().0;
    let y1_chunks = y1.as_chunks_mut::<8>().0;
    let u_chunks = u.as_chunks_mut::<4>().0;
    let v_chunks = v.as_chunks_mut::<4>().0;

    // SAFETY: NEON is mandatory on aarch64; all chunk references have exact static sizes.
    unsafe {
        let c47 = vdup_n_u8(47);
        let c157 = vdup_n_u8(157);
        let c16 = vdup_n_u8(16);
        let v_128 = vdupq_n_u16(128);
        let v_16 = vdup_n_u8(16);

        let v_bias = vdup_n_u16(32896);
        let v_112 = vdup_n_u16(112);
        let v_26 = vdup_n_u16(26);
        let v_86 = vdup_n_u16(86);
        let v_102 = vdup_n_u16(102);
        let v_10 = vdup_n_u16(10);

        for (((((s0c, s1c), y0c), y1c), uc), vc) in s0_chunks
            .iter()
            .zip(s1_chunks)
            .zip(y0_chunks)
            .zip(y1_chunks)
            .zip(u_chunks)
            .zip(v_chunks)
            .take(n_chunks)
        {
            let p0 = vld4_u8(s0c.as_ptr());
            let p1 = vld4_u8(s1c.as_ptr());

            let y0_acc = vmlal_u8(vmlal_u8(vmlal_u8(v_128, p0.2, c47), p0.1, c157), p0.0, c16);
            let y1_acc = vmlal_u8(vmlal_u8(vmlal_u8(v_128, p1.2, c47), p1.1, c157), p1.0, c16);
            vst1_u8(y0c.as_mut_ptr(), vadd_u8(vshrn_n_u16::<8>(y0_acc), v_16));
            vst1_u8(y1c.as_mut_ptr(), vadd_u8(vshrn_n_u16::<8>(y1_acc), v_16));

            let b_sum = vadd_u16(vpaddl_u8(p0.0), vpaddl_u8(p1.0));
            let g_sum = vadd_u16(vpaddl_u8(p0.1), vpaddl_u8(p1.1));
            let r_sum = vadd_u16(vpaddl_u8(p0.2), vpaddl_u8(p1.2));
            let b_avg = vrshr_n_u16::<2>(b_sum);
            let g_avg = vrshr_n_u16::<2>(g_sum);
            let r_avg = vrshr_n_u16::<2>(r_sum);

            let u16_v = vsub_u16(
                vsub_u16(vadd_u16(v_bias, vmul_u16(b_avg, v_112)), vmul_u16(r_avg, v_26)),
                vmul_u16(g_avg, v_86),
            );
            let v16_v = vsub_u16(
                vsub_u16(vadd_u16(v_bias, vmul_u16(r_avg, v_112)), vmul_u16(g_avg, v_102)),
                vmul_u16(b_avg, v_10),
            );
            let u8_v = vshrn_n_u16::<8>(vcombine_u16(u16_v, v16_v));
            let mut tmp = [0u8; 8];
            vst1_u8(tmp.as_mut_ptr(), u8_v);
            let [u0, u1, u2, u3, v0, v1, v2, v3] = tmp;
            *uc = [u0, u1, u2, u3];
            *vc = [v0, v1, v2, v3];
        }
    }

    n_chunks.saturating_mul(8)
}
