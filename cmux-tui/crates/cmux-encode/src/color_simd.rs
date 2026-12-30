//! Bit-exact SIMD kernels for planar I420 -> BGRX conversion.
//!
//! Computes the identical 16.16 fixed-point `i32` equations as the scalar path in [`super::color`]
//! (`c = y * KY + (32768 - Y0 * KY)`, `b/g/r = clamp((c + chroma) >> 16, 0, 255)`) with zero
//! rounding drift on any `(Y, Cb, Cr)` input.

#[cfg(target_arch = "x86_64")]
#[inline]
pub(super) fn has_avx2() -> bool {
    std::arch::is_x86_feature_detected!("avx2")
}

/// Converts a pair of luma rows sharing one chroma row using AVX2 (8 pixels/row = 16 pixels/step).
/// Returns the number of pixels processed (a multiple of 8); caller handles the `< 8` tail.
#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
pub(super) unsafe fn convert_row_pair_avx2<
    const KY: i32,
    const Y0: i32,
    const RV: i32,
    const GU: i32,
    const GV: i32,
    const BU: i32,
>(
    y0: &[u8],
    y1: &[u8],
    ur: &[u8],
    vr: &[u8],
    o0: &mut [u8],
    o1: &mut [u8],
) -> usize {
    use std::arch::x86_64::*;

    let n_chunks = (y0.len().min(y1.len()) / 8)
        .min(ur.len().min(vr.len()) / 4)
        .min(o0.len().min(o1.len()) / 32);
    if n_chunks == 0 {
        return 0;
    }

    let v_zero = _mm256_setzero_si256();
    let v_128 = _mm256_set1_epi32(128);
    let v_ky = _mm256_set1_epi32(KY);
    let v_yoff = _mm256_set1_epi32(32768i32.wrapping_sub(Y0.wrapping_mul(KY)));
    let v_bu = _mm256_set1_epi32(BU);
    let v_gu = _mm256_set1_epi32(GU);
    let v_gv = _mm256_set1_epi32(GV);
    let v_rv = _mm256_set1_epi32(RV);
    let shuf_bgrx = _mm256_setr_epi8(
        0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15, //
        0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15,
    );

    let y0_chunks = y0.as_chunks::<8>().0;
    let y1_chunks = y1.as_chunks::<8>().0;
    let u_chunks = ur.as_chunks::<4>().0;
    let v_chunks = vr.as_chunks::<4>().0;
    let o0_chunks = o0.as_chunks_mut::<32>().0;
    let o1_chunks = o1.as_chunks_mut::<32>().0;

    for (((((y0c, y1c), uc), vc), d0), d1) in y0_chunks
        .iter()
        .zip(y1_chunks)
        .zip(u_chunks)
        .zip(v_chunks)
        .zip(o0_chunks)
        .zip(o1_chunks)
        .take(n_chunks)
    {
        let u_raw = _mm_cvtsi32_si128(i32::from_le_bytes(*uc));
        let u_dup = _mm_unpacklo_epi8(u_raw, u_raw);
        let d = _mm256_sub_epi32(_mm256_cvtepu8_epi32(u_dup), v_128);

        let v_raw = _mm_cvtsi32_si128(i32::from_le_bytes(*vc));
        let v_dup = _mm_unpacklo_epi8(v_raw, v_raw);
        let e = _mm256_sub_epi32(_mm256_cvtepu8_epi32(v_dup), v_128);

        let bc = _mm256_mullo_epi32(d, v_bu);
        let gc = _mm256_sub_epi32(
            v_zero,
            _mm256_add_epi32(_mm256_mullo_epi32(d, v_gu), _mm256_mullo_epi32(e, v_gv)),
        );
        let rc = _mm256_mullo_epi32(e, v_rv);

        // Row 0: 8 pixels -> 32 BGRX bytes
        let y0v = _mm256_cvtepu8_epi32(_mm_cvtsi64_si128(i64::from_le_bytes(*y0c)));
        let c0 = _mm256_add_epi32(_mm256_mullo_epi32(y0v, v_ky), v_yoff);
        let b0 = _mm256_srai_epi32::<16>(_mm256_add_epi32(c0, bc));
        let g0 = _mm256_srai_epi32::<16>(_mm256_add_epi32(c0, gc));
        let r0 = _mm256_srai_epi32::<16>(_mm256_add_epi32(c0, rc));
        let bg0 = _mm256_packus_epi32(b0, g0);
        let rx0 = _mm256_packus_epi32(r0, v_zero);
        let out0 = _mm256_shuffle_epi8(_mm256_packus_epi16(bg0, rx0), shuf_bgrx);
        // SAFETY: `d0` is a `&mut [u8; 32]`.
        unsafe { _mm256_storeu_si256(d0.as_mut_ptr().cast::<__m256i>(), out0) };

        // Row 1: 8 pixels -> 32 BGRX bytes
        let y1v = _mm256_cvtepu8_epi32(_mm_cvtsi64_si128(i64::from_le_bytes(*y1c)));
        let c1 = _mm256_add_epi32(_mm256_mullo_epi32(y1v, v_ky), v_yoff);
        let b1 = _mm256_srai_epi32::<16>(_mm256_add_epi32(c1, bc));
        let g1 = _mm256_srai_epi32::<16>(_mm256_add_epi32(c1, gc));
        let r1 = _mm256_srai_epi32::<16>(_mm256_add_epi32(c1, rc));
        let bg1 = _mm256_packus_epi32(b1, g1);
        let rx1 = _mm256_packus_epi32(r1, v_zero);
        let out1 = _mm256_shuffle_epi8(_mm256_packus_epi16(bg1, rx1), shuf_bgrx);
        // SAFETY: `d1` is a `&mut [u8; 32]`.
        unsafe { _mm256_storeu_si256(d1.as_mut_ptr().cast::<__m256i>(), out1) };
    }

    n_chunks.saturating_mul(8)
}

/// Converts a pair of luma rows sharing one chroma row using AArch64 NEON (8 pixels/row = 16 pixels/step).
/// Returns the number of pixels processed (a multiple of 8).
#[cfg(target_arch = "aarch64")]
pub(super) fn convert_row_pair_neon<
    const KY: i32,
    const Y0: i32,
    const RV: i32,
    const GU: i32,
    const GV: i32,
    const BU: i32,
>(
    y0: &[u8],
    y1: &[u8],
    ur: &[u8],
    vr: &[u8],
    o0: &mut [u8],
    o1: &mut [u8],
) -> usize {
    use std::arch::aarch64::*;

    let n_chunks = (y0.len().min(y1.len()) / 8)
        .min(ur.len().min(vr.len()) / 4)
        .min(o0.len().min(o1.len()) / 32);
    if n_chunks == 0 {
        return 0;
    }

    let y0_chunks = y0.as_chunks::<8>().0;
    let y1_chunks = y1.as_chunks::<8>().0;
    let u_chunks = ur.as_chunks::<4>().0;
    let v_chunks = vr.as_chunks::<4>().0;
    let o0_chunks = o0.as_chunks_mut::<32>().0;
    let o1_chunks = o1.as_chunks_mut::<32>().0;

    // SAFETY: NEON is mandatory on aarch64; all chunk references have exact static sizes.
    unsafe {
        let v_zero = vdup_n_u8(0);
        let v_128 = vdupq_n_s32(128);
        let v_ky = vdupq_n_s32(KY);
        let v_yoff = vdupq_n_s32(32768i32.wrapping_sub(Y0.wrapping_mul(KY)));
        let v_bu = vdupq_n_s32(BU);
        let v_gu = vdupq_n_s32(GU);
        let v_gv = vdupq_n_s32(GV);
        let v_rv = vdupq_n_s32(RV);

        for (((((y0c, y1c), uc), vc), d0), d1) in y0_chunks
            .iter()
            .zip(y1_chunks)
            .zip(u_chunks)
            .zip(v_chunks)
            .zip(o0_chunks)
            .zip(o1_chunks)
            .take(n_chunks)
        {
            let [u0, u1, u2, u3] = *uc;
            let [v0, v1, v2, v3] = *vc;
            let d_lo = vsubq_s32(
                vld1q_s32([i32::from(u0), i32::from(u0), i32::from(u1), i32::from(u1)].as_ptr()),
                v_128,
            );
            let d_hi = vsubq_s32(
                vld1q_s32([i32::from(u2), i32::from(u2), i32::from(u3), i32::from(u3)].as_ptr()),
                v_128,
            );
            let e_lo = vsubq_s32(
                vld1q_s32([i32::from(v0), i32::from(v0), i32::from(v1), i32::from(v1)].as_ptr()),
                v_128,
            );
            let e_hi = vsubq_s32(
                vld1q_s32([i32::from(v2), i32::from(v2), i32::from(v3), i32::from(v3)].as_ptr()),
                v_128,
            );

            let bc_lo = vmulq_s32(d_lo, v_bu);
            let bc_hi = vmulq_s32(d_hi, v_bu);
            let gc_lo = vnegq_s32(vaddq_s32(vmulq_s32(d_lo, v_gu), vmulq_s32(e_lo, v_gv)));
            let gc_hi = vnegq_s32(vaddq_s32(vmulq_s32(d_hi, v_gu), vmulq_s32(e_hi, v_gv)));
            let rc_lo = vmulq_s32(e_lo, v_rv);
            let rc_hi = vmulq_s32(e_hi, v_rv);

            for (yc, dst) in [(y0c, d0), (y1c, d1)] {
                let y8 = vld1_u8(yc.as_ptr());
                let y16 = vmovl_u8(y8);
                let y_lo = vreinterpretq_s32_u32(vmovl_u16(vget_low_u16(y16)));
                let y_hi = vreinterpretq_s32_u32(vmovl_u16(vget_high_u16(y16)));
                let c_lo = vmlaq_s32(v_yoff, y_lo, v_ky);
                let c_hi = vmlaq_s32(v_yoff, y_hi, v_ky);

                let b_lo = vqmovun_s32(vshrq_n_s32::<16>(vaddq_s32(c_lo, bc_lo)));
                let b_hi = vqmovun_s32(vshrq_n_s32::<16>(vaddq_s32(c_hi, bc_hi)));
                let b = vqmovn_u16(vcombine_u16(b_lo, b_hi));

                let g_lo = vqmovun_s32(vshrq_n_s32::<16>(vaddq_s32(c_lo, gc_lo)));
                let g_hi = vqmovun_s32(vshrq_n_s32::<16>(vaddq_s32(c_hi, gc_hi)));
                let g = vqmovn_u16(vcombine_u16(g_lo, g_hi));

                let r_lo = vqmovun_s32(vshrq_n_s32::<16>(vaddq_s32(c_lo, rc_lo)));
                let r_hi = vqmovun_s32(vshrq_n_s32::<16>(vaddq_s32(c_hi, rc_hi)));
                let r = vqmovn_u16(vcombine_u16(r_lo, r_hi));

                vst4_u8(dst.as_mut_ptr(), uint8x8x4_t(b, g, r, v_zero));
            }
        }
    }

    n_chunks.saturating_mul(8)
}
