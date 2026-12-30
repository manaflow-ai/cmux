//! GF(2^8) arithmetic tables and SIMD kernels for [`crate::fec`].
//!
//! Runtime x86_64 dispatch hierarchy:
//! 1. **AVX-512F/BW/VL + GFNI** (`vgf2p8affineqb`, 64 bytes/instr, 4 parity rows fused):
//!    replaces 6 nibble-shuffle ops per 32 B with 1 hardware GF(2^8) affine op per 64 B.
//! 2. **AVX2 + GFNI** (`vgf2p8affineqb`, 32 bytes/instr, 4 parity rows fused).
//! 3. **AVX2** (`vpshufb`, 32 bytes/instr, 2 parity rows fused, single `vzeroupper`).
//! 4. **SSSE3** (`pshufb`, 16 bytes/instr).
//! 5. **aarch64 NEON** (`vqtbl1q_u8`, 16 bytes/instr, 2 parity rows fused) / scalar fallback.

/// Split-nibble multiplication tables for every multiplier `c in 0..256`:
/// `lo[c][x] = c * x` and `hi[c][x] = c * (x << 4)` for `x in 0..16`.
/// By linearity over GF(2), `c * b = lo[c][b & 0x0f] ^ hi[c][b >> 4]`.
#[repr(align(16))]
pub(crate) struct NibbleTables {
    pub(crate) lo: [[u8; 16]; 256],
    pub(crate) hi: [[u8; 16]; 256],
}

struct Tables {
    exp: [u8; 512],
    log: [u8; 256],
}

#[allow(
    clippy::indexing_slicing,
    reason = "compile-time GF(2^8) table initialization over fixed [u8; 512]/[u8; 256] arrays with loop bounds i < 255 and j < 512"
)]
const fn tables() -> Tables {
    let mut exp = [0u8; 512];
    let mut log = [0u8; 256];
    let mut x: u16 = 1;
    let mut i = 0usize;
    while i < 255 {
        exp[i] = x.to_le_bytes()[0];
        log[x as usize] = i.to_le_bytes()[0];
        x <<= 1;
        if x & 0x100 != 0 {
            x ^= 0x11d;
        }
        i = i.wrapping_add(1);
    }
    let mut j = 255usize;
    while j < 512 {
        exp[j] = exp[j.wrapping_sub(255)];
        j = j.wrapping_add(1);
    }
    Tables { exp, log }
}

static T: Tables = tables();

#[allow(
    clippy::indexing_slicing,
    reason = "u8 indices into 256-entry log table and sum of two < 255 logs into 512-entry exp table are always in bounds"
)]
const fn mul_const(t: &Tables, a: u8, b: u8) -> u8 {
    if a == 0 || b == 0 {
        return 0;
    }
    t.exp[(t.log[a as usize] as usize).wrapping_add(t.log[b as usize] as usize)]
}

#[allow(
    clippy::indexing_slicing,
    reason = "compile-time initialization over fixed [[u8; 16]; 256] and [u64; 256] tables with proven bounds"
)]
const fn build_tables() -> (NibbleTables, [u64; 256]) {
    let t = tables();
    let mut lo = [[0u8; 16]; 256];
    let mut hi = [[0u8; 16]; 256];
    let mut mats = [0u64; 256];
    let mut c = 0usize;
    while c < 256 {
        let cb = c.to_le_bytes()[0];
        let mut x = 0usize;
        while x < 16 {
            let xb = x.to_le_bytes()[0];
            lo[c][x] = mul_const(&t, cb, xb);
            hi[c][x] = mul_const(&t, cb, xb << 4);
            x = x.wrapping_add(1);
        }
        let mut prods = [0u8; 8];
        let mut j = 0usize;
        while j < 8 {
            prods[j] = mul_const(&t, cb, 1u8 << j);
            j = j.wrapping_add(1);
        }
        let mut mat = 0u64;
        let mut i = 0usize;
        while i < 8 {
            let mut row = 0u8;
            let mut k = 0usize;
            while k < 8 {
                if (prods[k] >> i) & 1 != 0 {
                    row |= 1u8 << k;
                }
                k = k.wrapping_add(1);
            }
            let byte_pos = 7usize.wrapping_sub(i);
            mat |= (row as u64) << byte_pos.wrapping_mul(8);
            i = i.wrapping_add(1);
        }
        mats[c] = mat;
        c = c.wrapping_add(1);
    }
    (NibbleTables { lo, hi }, mats)
}

const BUILT: (NibbleTables, [u64; 256]) = build_tables();
pub(crate) static NIBBLE: NibbleTables = BUILT.0;
#[cfg(target_arch = "x86_64")]
static GFNI_MAT: [u64; 256] = BUILT.1;
static ZERO_16: [u8; 16] = [0u8; 16];

#[inline(always)]
fn nibble_rows(c: u8) -> (&'static [u8; 16], &'static [u8; 16]) {
    let idx = usize::from(c);
    (NIBBLE.lo.get(idx).unwrap_or(&ZERO_16), NIBBLE.hi.get(idx).unwrap_or(&ZERO_16))
}

#[cfg(target_arch = "x86_64")]
#[inline(always)]
fn gfni_mat(c: u8) -> i64 {
    let raw = GFNI_MAT.get(usize::from(c)).copied().unwrap_or(0);
    i64::from_ne_bytes(raw.to_ne_bytes())
}

#[inline(always)]
fn nibble_mul(lo: &[u8; 16], hi: &[u8; 16], b: u8) -> u8 {
    let l = lo.get(usize::from(b & 0x0f)).copied().unwrap_or(0);
    let h = hi.get(usize::from(b >> 4)).copied().unwrap_or(0);
    l ^ h
}

#[inline(always)]
fn scalar_mul_add_tail(dst: &mut [u8], src: &[u8], lo: &[u8; 16], hi: &[u8; 16]) {
    for (o, &b) in dst.iter_mut().zip(src.iter()) {
        *o ^= nibble_mul(lo, hi, b);
    }
}

#[inline(always)]
#[allow(
    clippy::indexing_slicing,
    reason = "u8 indices into 256-entry log table and sum of two < 255 logs into 512-entry exp table are always in bounds"
)]
pub(crate) fn mul(a: u8, b: u8) -> u8 {
    if a == 0 || b == 0 {
        return 0;
    }
    T.exp[(T.log[a as usize] as usize).wrapping_add(T.log[b as usize] as usize)]
}

#[inline(always)]
#[allow(
    clippy::indexing_slicing,
    reason = "u8 index into 256-entry log table and 255 - log <= 255 into 512-entry exp table are always in bounds"
)]
pub(crate) fn inv(a: u8) -> u8 {
    debug_assert!(a != 0);
    T.exp[255usize.wrapping_sub(T.log[a as usize] as usize)]
}

/// Cauchy coefficient of parity row `i` (of `m`) for data column `j`.
#[inline(always)]
pub(crate) fn cauchy(i: usize, j: usize, m: usize) -> u8 {
    // x_i = i, y_j = m + j; all distinct while m + k <= 256, so x_i ^ y_j != 0.
    inv(i.to_le_bytes()[0] ^ m.wrapping_add(j).to_le_bytes()[0])
}

#[cfg(target_arch = "x86_64")]
#[derive(Clone, Copy)]
pub(crate) enum CpuTier {
    Avx512Gfni,
    Avx2Gfni,
    Avx2,
    Ssse3,
    Scalar,
}

#[cfg(target_arch = "x86_64")]
#[inline]
pub(crate) fn detect_cpu_tier() -> CpuTier {
    if std::is_x86_feature_detected!("avx512f")
        && std::is_x86_feature_detected!("avx512bw")
        && std::is_x86_feature_detected!("avx512vl")
        && std::is_x86_feature_detected!("gfni")
    {
        CpuTier::Avx512Gfni
    } else if std::is_x86_feature_detected!("avx2") && std::is_x86_feature_detected!("gfni") {
        CpuTier::Avx2Gfni
    } else if std::is_x86_feature_detected!("avx2") {
        CpuTier::Avx2
    } else if std::is_x86_feature_detected!("ssse3") {
        CpuTier::Ssse3
    } else {
        CpuTier::Scalar
    }
}

/// Computes `dst[i] ^= src[i]` across equally long slices (scalar/NEON).
#[inline]
pub(crate) fn xor_slice_scalar(dst: &mut [u8], src: &[u8]) {
    debug_assert_eq!(dst.len(), src.len());
    let len = dst.len();
    let mut at = 0usize;
    #[cfg(target_arch = "aarch64")]
    {
        use std::arch::aarch64::{veorq_u8, vld1q_u8, vst1q_u8};
        // SAFETY: NEON is guaranteed on aarch64; loop bounds keep all 16-byte accesses in bounds.
        unsafe {
            while at.wrapping_add(32) <= len {
                let d0 = vld1q_u8(dst.as_ptr().add(at));
                let s0 = vld1q_u8(src.as_ptr().add(at));
                let d1 = vld1q_u8(dst.as_ptr().add(at.wrapping_add(16)));
                let s1 = vld1q_u8(src.as_ptr().add(at.wrapping_add(16)));
                vst1q_u8(dst.as_mut_ptr().add(at), veorq_u8(d0, s0));
                vst1q_u8(dst.as_mut_ptr().add(at.wrapping_add(16)), veorq_u8(d1, s1));
                at = at.wrapping_add(32);
            }
            while at.wrapping_add(16) <= len {
                let d = vld1q_u8(dst.as_ptr().add(at));
                let s = vld1q_u8(src.as_ptr().add(at));
                vst1q_u8(dst.as_mut_ptr().add(at), veorq_u8(d, s));
                at = at.wrapping_add(16);
            }
        }
    }
    while let (Some(dc), Some(sc)) = (
        dst.get_mut(at..at.wrapping_add(8)).and_then(|s| <&mut [u8; 8]>::try_from(s).ok()),
        src.get(at..at.wrapping_add(8)).and_then(|s| <&[u8; 8]>::try_from(s).ok()),
    ) {
        *dc = (u64::from_ne_bytes(*dc) ^ u64::from_ne_bytes(*sc)).to_ne_bytes();
        at = at.wrapping_add(8);
    }
    if at < len
        && let (Some(dt), Some(st)) = (dst.get_mut(at..), src.get(at..))
    {
        for (o, &b) in dt.iter_mut().zip(st.iter()) {
            *o ^= b;
        }
    }
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
pub(crate) unsafe fn xor_slice_avx2(dst: &mut [u8], src: &[u8]) {
    use std::arch::x86_64::{__m256i, _mm256_loadu_si256, _mm256_storeu_si256, _mm256_xor_si256};
    let len = dst.len();
    let mut at = 0usize;
    // SAFETY: Caller verified AVX2; loop bounds keep all 32-byte loads/stores within `dst`/`src`.
    unsafe {
        while at.wrapping_add(64) <= len {
            let d0 = _mm256_loadu_si256(dst.as_ptr().add(at).cast::<__m256i>());
            let s0 = _mm256_loadu_si256(src.as_ptr().add(at).cast::<__m256i>());
            let d1 = _mm256_loadu_si256(dst.as_ptr().add(at.wrapping_add(32)).cast::<__m256i>());
            let s1 = _mm256_loadu_si256(src.as_ptr().add(at.wrapping_add(32)).cast::<__m256i>());
            _mm256_storeu_si256(
                dst.as_mut_ptr().add(at).cast::<__m256i>(),
                _mm256_xor_si256(d0, s0),
            );
            _mm256_storeu_si256(
                dst.as_mut_ptr().add(at.wrapping_add(32)).cast::<__m256i>(),
                _mm256_xor_si256(d1, s1),
            );
            at = at.wrapping_add(64);
        }
        while at.wrapping_add(32) <= len {
            let d = _mm256_loadu_si256(dst.as_ptr().add(at).cast::<__m256i>());
            let s = _mm256_loadu_si256(src.as_ptr().add(at).cast::<__m256i>());
            _mm256_storeu_si256(dst.as_mut_ptr().add(at).cast::<__m256i>(), _mm256_xor_si256(d, s));
            at = at.wrapping_add(32);
        }
    }
    if at < len
        && let (Some(dt), Some(st)) = (dst.get_mut(at..), src.get(at..))
    {
        xor_slice_scalar(dt, st);
    }
}

#[cfg(target_arch = "aarch64")]
#[inline]
fn gf_mul_add_neon(dst: &mut [u8], src: &[u8], lo_tbl: &[u8; 16], hi_tbl: &[u8; 16]) {
    use std::arch::aarch64::{
        vandq_u8, vdupq_n_u8, veorq_u8, vld1q_u8, vqtbl1q_u8, vshrq_n_u8, vst1q_u8,
    };
    let len = dst.len();
    let mut at = 0usize;
    // SAFETY: NEON is in the aarch64 baseline; `lo_tbl` and `hi_tbl` are 16 bytes each.
    unsafe {
        let lo = vld1q_u8(lo_tbl.as_ptr());
        let hi = vld1q_u8(hi_tbl.as_ptr());
        let low_mask = vdupq_n_u8(0x0f);
        while at.wrapping_add(32) <= len {
            let v0 = vld1q_u8(src.as_ptr().add(at));
            let v1 = vld1q_u8(src.as_ptr().add(at.wrapping_add(16)));
            let d0 = vld1q_u8(dst.as_ptr().add(at));
            let d1 = vld1q_u8(dst.as_ptr().add(at.wrapping_add(16)));
            let p0 = veorq_u8(
                vqtbl1q_u8(lo, vandq_u8(v0, low_mask)),
                vqtbl1q_u8(hi, vshrq_n_u8::<4>(v0)),
            );
            let p1 = veorq_u8(
                vqtbl1q_u8(lo, vandq_u8(v1, low_mask)),
                vqtbl1q_u8(hi, vshrq_n_u8::<4>(v1)),
            );
            vst1q_u8(dst.as_mut_ptr().add(at), veorq_u8(d0, p0));
            vst1q_u8(dst.as_mut_ptr().add(at.wrapping_add(16)), veorq_u8(d1, p1));
            at = at.wrapping_add(32);
        }
        while at.wrapping_add(16) <= len {
            let v = vld1q_u8(src.as_ptr().add(at));
            let d = vld1q_u8(dst.as_ptr().add(at));
            let p =
                veorq_u8(vqtbl1q_u8(lo, vandq_u8(v, low_mask)), vqtbl1q_u8(hi, vshrq_n_u8::<4>(v)));
            vst1q_u8(dst.as_mut_ptr().add(at), veorq_u8(d, p));
            at = at.wrapping_add(16);
        }
    }
    if at < len
        && let (Some(dt), Some(st)) = (dst.get_mut(at..), src.get(at..))
    {
        scalar_mul_add_tail(dt, st, lo_tbl, hi_tbl);
    }
}

#[cfg(target_arch = "aarch64")]
#[inline]
pub(crate) fn gf_mul_add_2_neon(d0: &mut [u8], d1: &mut [u8], src: &[u8], c0: u8, c1: u8) {
    use std::arch::aarch64::{
        vandq_u8, vdupq_n_u8, veorq_u8, vld1q_u8, vqtbl1q_u8, vshrq_n_u8, vst1q_u8,
    };
    let len = src.len();
    let (lo0, hi0) = nibble_rows(c0);
    let (lo1, hi1) = nibble_rows(c1);
    let mut at = 0usize;
    // SAFETY: NEON is baseline on aarch64; both dst slices have length `len == src.len()`.
    unsafe {
        let t_lo0 = vld1q_u8(lo0.as_ptr());
        let t_hi0 = vld1q_u8(hi0.as_ptr());
        let t_lo1 = vld1q_u8(lo1.as_ptr());
        let t_hi1 = vld1q_u8(hi1.as_ptr());
        let low_mask = vdupq_n_u8(0x0f);
        while at.wrapping_add(16) <= len {
            let v = vld1q_u8(src.as_ptr().add(at));
            let l = vandq_u8(v, low_mask);
            let h = vshrq_n_u8::<4>(v);
            let p0 = veorq_u8(vqtbl1q_u8(t_lo0, l), vqtbl1q_u8(t_hi0, h));
            let p1 = veorq_u8(vqtbl1q_u8(t_lo1, l), vqtbl1q_u8(t_hi1, h));
            vst1q_u8(d0.as_mut_ptr().add(at), veorq_u8(vld1q_u8(d0.as_ptr().add(at)), p0));
            vst1q_u8(d1.as_mut_ptr().add(at), veorq_u8(vld1q_u8(d1.as_ptr().add(at)), p1));
            at = at.wrapping_add(16);
        }
    }
    if at < len
        && let (Some(t0), Some(t1), Some(st)) = (d0.get_mut(at..), d1.get_mut(at..), src.get(at..))
    {
        scalar_mul_add_tail(t0, st, lo0, hi0);
        scalar_mul_add_tail(t1, st, lo1, hi1);
    }
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
unsafe fn gf_mul_add_avx2(dst: &mut [u8], src: &[u8], lo_tbl: &[u8; 16], hi_tbl: &[u8; 16]) {
    use std::arch::x86_64::{
        __m128i, __m256i, _mm_loadu_si128, _mm256_and_si256, _mm256_broadcastsi128_si256,
        _mm256_loadu_si256, _mm256_set1_epi8, _mm256_shuffle_epi8, _mm256_srli_epi16,
        _mm256_storeu_si256, _mm256_xor_si256,
    };
    let len = dst.len();
    let mut at = 0usize;
    // SAFETY: Caller verified AVX2; loop bounds keep all 32-byte accesses inside `src` and `dst`.
    unsafe {
        let lo = _mm256_broadcastsi128_si256(_mm_loadu_si128(lo_tbl.as_ptr().cast::<__m128i>()));
        let hi = _mm256_broadcastsi128_si256(_mm_loadu_si128(hi_tbl.as_ptr().cast::<__m128i>()));
        let low_mask = _mm256_set1_epi8(0x0f);
        while at.wrapping_add(64) <= len {
            let v0 = _mm256_loadu_si256(src.as_ptr().add(at).cast::<__m256i>());
            let v1 = _mm256_loadu_si256(src.as_ptr().add(at.wrapping_add(32)).cast::<__m256i>());
            let d0 = _mm256_loadu_si256(dst.as_ptr().add(at).cast::<__m256i>());
            let d1 = _mm256_loadu_si256(dst.as_ptr().add(at.wrapping_add(32)).cast::<__m256i>());
            let l0 = _mm256_and_si256(v0, low_mask);
            let h0 = _mm256_and_si256(_mm256_srli_epi16(v0, 4), low_mask);
            let l1 = _mm256_and_si256(v1, low_mask);
            let h1 = _mm256_and_si256(_mm256_srli_epi16(v1, 4), low_mask);
            let p0 = _mm256_xor_si256(_mm256_shuffle_epi8(lo, l0), _mm256_shuffle_epi8(hi, h0));
            let p1 = _mm256_xor_si256(_mm256_shuffle_epi8(lo, l1), _mm256_shuffle_epi8(hi, h1));
            _mm256_storeu_si256(
                dst.as_mut_ptr().add(at).cast::<__m256i>(),
                _mm256_xor_si256(d0, p0),
            );
            _mm256_storeu_si256(
                dst.as_mut_ptr().add(at.wrapping_add(32)).cast::<__m256i>(),
                _mm256_xor_si256(d1, p1),
            );
            at = at.wrapping_add(64);
        }
        while at.wrapping_add(32) <= len {
            let v = _mm256_loadu_si256(src.as_ptr().add(at).cast::<__m256i>());
            let d = _mm256_loadu_si256(dst.as_ptr().add(at).cast::<__m256i>());
            let l = _mm256_and_si256(v, low_mask);
            let h = _mm256_and_si256(_mm256_srli_epi16(v, 4), low_mask);
            let p = _mm256_xor_si256(_mm256_shuffle_epi8(lo, l), _mm256_shuffle_epi8(hi, h));
            _mm256_storeu_si256(dst.as_mut_ptr().add(at).cast::<__m256i>(), _mm256_xor_si256(d, p));
            at = at.wrapping_add(32);
        }
    }
    if at < len
        && let (Some(dt), Some(st)) = (dst.get_mut(at..), src.get(at..))
    {
        // SAFETY: AVX2 implies SSSE3.
        unsafe { gf_mul_add_ssse3(dt, st, lo_tbl, hi_tbl) };
    }
}

/// Whole-block AVX-512 + GFNI encoder on borrowed slice refs (`&[&[u8]]` -> `&mut [&mut [u8]]`),
/// 4 parity rows fused per 64-byte load (`vgf2p8affineqb`).
#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx512f,avx512bw,avx512vl,gfni")]
pub(crate) unsafe fn encode_refs_avx512_gfni(data: &[&[u8]], parity_out: &mut [&mut [u8]]) {
    use std::arch::x86_64::{
        __m256i, __m512i, _mm256_gf2p8affine_epi64_epi8, _mm256_loadu_si256, _mm256_set1_epi64x,
        _mm256_storeu_si256, _mm256_xor_si256, _mm512_gf2p8affine_epi64_epi8, _mm512_loadu_si512,
        _mm512_set1_epi64, _mm512_storeu_si512, _mm512_xor_si512,
    };
    let m = parity_out.len();
    let Some(&first) = data.first() else { return };
    let len = first.len();
    let mut row = 0usize;
    while let Some(chunk) = parity_out.get_mut(row..row.wrapping_add(4)) {
        let [o0, o1, o2, o3] = chunk else { break };
        for (j, &src) in data.iter().enumerate() {
            let c0 = cauchy(row, j, m);
            let c1 = cauchy(row.wrapping_add(1), j, m);
            let c2 = cauchy(row.wrapping_add(2), j, m);
            let c3 = cauchy(row.wrapping_add(3), j, m);
            let (g0, g1, g2, g3) = (gfni_mat(c0), gfni_mat(c1), gfni_mat(c2), gfni_mat(c3));
            let m0 = _mm512_set1_epi64(g0);
            let m1 = _mm512_set1_epi64(g1);
            let m2 = _mm512_set1_epi64(g2);
            let m3 = _mm512_set1_epi64(g3);
            let mut at = 0usize;
            // SAFETY: Caller verified AVX-512F/BW/VL + GFNI; all slices share `len`.
            unsafe {
                while at.wrapping_add(64) <= len {
                    let v = _mm512_loadu_si512(src.as_ptr().add(at).cast::<__m512i>());
                    let d0 = _mm512_loadu_si512(o0.as_ptr().add(at).cast::<__m512i>());
                    let d1 = _mm512_loadu_si512(o1.as_ptr().add(at).cast::<__m512i>());
                    let d2 = _mm512_loadu_si512(o2.as_ptr().add(at).cast::<__m512i>());
                    let d3 = _mm512_loadu_si512(o3.as_ptr().add(at).cast::<__m512i>());
                    _mm512_storeu_si512(
                        o0.as_mut_ptr().add(at).cast::<__m512i>(),
                        _mm512_xor_si512(d0, _mm512_gf2p8affine_epi64_epi8::<0>(v, m0)),
                    );
                    _mm512_storeu_si512(
                        o1.as_mut_ptr().add(at).cast::<__m512i>(),
                        _mm512_xor_si512(d1, _mm512_gf2p8affine_epi64_epi8::<0>(v, m1)),
                    );
                    _mm512_storeu_si512(
                        o2.as_mut_ptr().add(at).cast::<__m512i>(),
                        _mm512_xor_si512(d2, _mm512_gf2p8affine_epi64_epi8::<0>(v, m2)),
                    );
                    _mm512_storeu_si512(
                        o3.as_mut_ptr().add(at).cast::<__m512i>(),
                        _mm512_xor_si512(d3, _mm512_gf2p8affine_epi64_epi8::<0>(v, m3)),
                    );
                    at = at.wrapping_add(64);
                }
                if at.wrapping_add(32) <= len {
                    let v = _mm256_loadu_si256(src.as_ptr().add(at).cast::<__m256i>());
                    for (out, g) in [(&mut *o0, g0), (&mut *o1, g1), (&mut *o2, g2), (&mut *o3, g3)]
                    {
                        let d = _mm256_loadu_si256(out.as_ptr().add(at).cast::<__m256i>());
                        let p = _mm256_gf2p8affine_epi64_epi8::<0>(v, _mm256_set1_epi64x(g));
                        _mm256_storeu_si256(
                            out.as_mut_ptr().add(at).cast::<__m256i>(),
                            _mm256_xor_si256(d, p),
                        );
                    }
                    at = at.wrapping_add(32);
                }
            }
            if at < len
                && let (Some(t0), Some(t1), Some(t2), Some(t3), Some(st)) = (
                    o0.get_mut(at..),
                    o1.get_mut(at..),
                    o2.get_mut(at..),
                    o3.get_mut(at..),
                    src.get(at..),
                )
            {
                let (lo0, hi0) = nibble_rows(c0);
                let (lo1, hi1) = nibble_rows(c1);
                let (lo2, hi2) = nibble_rows(c2);
                let (lo3, hi3) = nibble_rows(c3);
                scalar_mul_add_tail(t0, st, lo0, hi0);
                scalar_mul_add_tail(t1, st, lo1, hi1);
                scalar_mul_add_tail(t2, st, lo2, hi2);
                scalar_mul_add_tail(t3, st, lo3, hi3);
            }
        }
        row = row.wrapping_add(4);
    }
    if let Some(pair) = parity_out.get_mut(row..row.wrapping_add(2))
        && let [o0, o1] = pair
    {
        for (j, &src) in data.iter().enumerate() {
            let (c0, c1) = (cauchy(row, j, m), cauchy(row.wrapping_add(1), j, m));
            let (m0, m1) = (_mm512_set1_epi64(gfni_mat(c0)), _mm512_set1_epi64(gfni_mat(c1)));
            let mut at = 0usize;
            // SAFETY: Caller verified AVX-512F/BW/VL + GFNI; all slices share `len`.
            unsafe {
                while at.wrapping_add(64) <= len {
                    let v = _mm512_loadu_si512(src.as_ptr().add(at).cast::<__m512i>());
                    let d0 = _mm512_loadu_si512(o0.as_ptr().add(at).cast::<__m512i>());
                    let d1 = _mm512_loadu_si512(o1.as_ptr().add(at).cast::<__m512i>());
                    _mm512_storeu_si512(
                        o0.as_mut_ptr().add(at).cast::<__m512i>(),
                        _mm512_xor_si512(d0, _mm512_gf2p8affine_epi64_epi8::<0>(v, m0)),
                    );
                    _mm512_storeu_si512(
                        o1.as_mut_ptr().add(at).cast::<__m512i>(),
                        _mm512_xor_si512(d1, _mm512_gf2p8affine_epi64_epi8::<0>(v, m1)),
                    );
                    at = at.wrapping_add(64);
                }
            }
            if at < len
                && let (Some(t0), Some(t1), Some(st)) =
                    (o0.get_mut(at..), o1.get_mut(at..), src.get(at..))
            {
                let ((lo0, hi0), (lo1, hi1)) = (nibble_rows(c0), nibble_rows(c1));
                scalar_mul_add_tail(t0, st, lo0, hi0);
                scalar_mul_add_tail(t1, st, lo1, hi1);
            }
        }
        row = row.wrapping_add(2);
    }
    if let Some(out) = parity_out.get_mut(row) {
        for (j, &src) in data.iter().enumerate() {
            // SAFETY: Caller verified AVX-512F/BW/VL + GFNI; slices share `len`.
            unsafe { gf_mul_add_avx512_gfni(out, src, cauchy(row, j, m)) };
        }
    }
}

/// Whole-block AVX2 + GFNI encoder on borrowed slice refs (4 parity rows fused per 32-byte load).
#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2,gfni")]
pub(crate) unsafe fn encode_refs_avx2_gfni(data: &[&[u8]], parity_out: &mut [&mut [u8]]) {
    use std::arch::x86_64::{
        __m256i, _mm256_gf2p8affine_epi64_epi8, _mm256_loadu_si256, _mm256_set1_epi64x,
        _mm256_storeu_si256, _mm256_xor_si256,
    };
    let m = parity_out.len();
    let Some(&first) = data.first() else { return };
    let len = first.len();
    let mut row = 0usize;
    while let Some(chunk) = parity_out.get_mut(row..row.wrapping_add(4)) {
        let [o0, o1, o2, o3] = chunk else { break };
        for (j, &src) in data.iter().enumerate() {
            let c0 = cauchy(row, j, m);
            let c1 = cauchy(row.wrapping_add(1), j, m);
            let c2 = cauchy(row.wrapping_add(2), j, m);
            let c3 = cauchy(row.wrapping_add(3), j, m);
            let m0 = _mm256_set1_epi64x(gfni_mat(c0));
            let m1 = _mm256_set1_epi64x(gfni_mat(c1));
            let m2 = _mm256_set1_epi64x(gfni_mat(c2));
            let m3 = _mm256_set1_epi64x(gfni_mat(c3));
            let mut at = 0usize;
            // SAFETY: Caller verified AVX2 + GFNI; all slices share `len`.
            unsafe {
                while at.wrapping_add(32) <= len {
                    let v = _mm256_loadu_si256(src.as_ptr().add(at).cast::<__m256i>());
                    let d0 = _mm256_loadu_si256(o0.as_ptr().add(at).cast::<__m256i>());
                    let d1 = _mm256_loadu_si256(o1.as_ptr().add(at).cast::<__m256i>());
                    let d2 = _mm256_loadu_si256(o2.as_ptr().add(at).cast::<__m256i>());
                    let d3 = _mm256_loadu_si256(o3.as_ptr().add(at).cast::<__m256i>());
                    _mm256_storeu_si256(
                        o0.as_mut_ptr().add(at).cast::<__m256i>(),
                        _mm256_xor_si256(d0, _mm256_gf2p8affine_epi64_epi8::<0>(v, m0)),
                    );
                    _mm256_storeu_si256(
                        o1.as_mut_ptr().add(at).cast::<__m256i>(),
                        _mm256_xor_si256(d1, _mm256_gf2p8affine_epi64_epi8::<0>(v, m1)),
                    );
                    _mm256_storeu_si256(
                        o2.as_mut_ptr().add(at).cast::<__m256i>(),
                        _mm256_xor_si256(d2, _mm256_gf2p8affine_epi64_epi8::<0>(v, m2)),
                    );
                    _mm256_storeu_si256(
                        o3.as_mut_ptr().add(at).cast::<__m256i>(),
                        _mm256_xor_si256(d3, _mm256_gf2p8affine_epi64_epi8::<0>(v, m3)),
                    );
                    at = at.wrapping_add(32);
                }
            }
            if at < len
                && let (Some(t0), Some(t1), Some(t2), Some(t3), Some(st)) = (
                    o0.get_mut(at..),
                    o1.get_mut(at..),
                    o2.get_mut(at..),
                    o3.get_mut(at..),
                    src.get(at..),
                )
            {
                let (lo0, hi0) = nibble_rows(c0);
                let (lo1, hi1) = nibble_rows(c1);
                let (lo2, hi2) = nibble_rows(c2);
                let (lo3, hi3) = nibble_rows(c3);
                scalar_mul_add_tail(t0, st, lo0, hi0);
                scalar_mul_add_tail(t1, st, lo1, hi1);
                scalar_mul_add_tail(t2, st, lo2, hi2);
                scalar_mul_add_tail(t3, st, lo3, hi3);
            }
        }
        row = row.wrapping_add(4);
    }
    for (offset, out) in parity_out.iter_mut().skip(row).enumerate() {
        let i = row.wrapping_add(offset);
        for (j, &src) in data.iter().enumerate() {
            // SAFETY: Caller verified AVX2 + GFNI; slices share `len`.
            unsafe { gf_mul_add_avx2_gfni(out, src, cauchy(i, j, m)) };
        }
    }
}

/// Whole-block AVX2 encoder on borrowed slice refs (2 parity rows fused, zero spills).
#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
pub(crate) unsafe fn encode_refs_avx2(data: &[&[u8]], parity_out: &mut [&mut [u8]]) {
    use std::arch::x86_64::{
        __m128i, __m256i, _mm_loadu_si128, _mm256_and_si256, _mm256_broadcastsi128_si256,
        _mm256_loadu_si256, _mm256_set1_epi8, _mm256_shuffle_epi8, _mm256_srli_epi16,
        _mm256_storeu_si256, _mm256_xor_si256,
    };
    let m = parity_out.len();
    let Some(&first) = data.first() else { return };
    let len = first.len();
    let low_mask = _mm256_set1_epi8(0x0f);
    let mut row = 0usize;
    while let Some(pair) = parity_out.get_mut(row..row.wrapping_add(2)) {
        let [o0, o1] = pair else { break };
        for (j, &src) in data.iter().enumerate() {
            let (lo0, hi0) = nibble_rows(cauchy(row, j, m));
            let (lo1, hi1) = nibble_rows(cauchy(row.wrapping_add(1), j, m));
            let mut at = 0usize;
            // SAFETY: Caller verified AVX2; all slices share `len`.
            unsafe {
                let t_lo0 =
                    _mm256_broadcastsi128_si256(_mm_loadu_si128(lo0.as_ptr().cast::<__m128i>()));
                let t_hi0 =
                    _mm256_broadcastsi128_si256(_mm_loadu_si128(hi0.as_ptr().cast::<__m128i>()));
                let t_lo1 =
                    _mm256_broadcastsi128_si256(_mm_loadu_si128(lo1.as_ptr().cast::<__m128i>()));
                let t_hi1 =
                    _mm256_broadcastsi128_si256(_mm_loadu_si128(hi1.as_ptr().cast::<__m128i>()));
                while at.wrapping_add(32) <= len {
                    let v = _mm256_loadu_si256(src.as_ptr().add(at).cast::<__m256i>());
                    let l = _mm256_and_si256(v, low_mask);
                    let h = _mm256_and_si256(_mm256_srli_epi16(v, 4), low_mask);
                    let p0 = _mm256_xor_si256(
                        _mm256_shuffle_epi8(t_lo0, l),
                        _mm256_shuffle_epi8(t_hi0, h),
                    );
                    let d0 = _mm256_loadu_si256(o0.as_ptr().add(at).cast::<__m256i>());
                    _mm256_storeu_si256(
                        o0.as_mut_ptr().add(at).cast::<__m256i>(),
                        _mm256_xor_si256(d0, p0),
                    );
                    let p1 = _mm256_xor_si256(
                        _mm256_shuffle_epi8(t_lo1, l),
                        _mm256_shuffle_epi8(t_hi1, h),
                    );
                    let d1 = _mm256_loadu_si256(o1.as_ptr().add(at).cast::<__m256i>());
                    _mm256_storeu_si256(
                        o1.as_mut_ptr().add(at).cast::<__m256i>(),
                        _mm256_xor_si256(d1, p1),
                    );
                    at = at.wrapping_add(32);
                }
            }
            if at < len
                && let (Some(t0), Some(t1), Some(st)) =
                    (o0.get_mut(at..), o1.get_mut(at..), src.get(at..))
            {
                scalar_mul_add_tail(t0, st, lo0, hi0);
                scalar_mul_add_tail(t1, st, lo1, hi1);
            }
        }
        row = row.wrapping_add(2);
    }
    if let Some(out) = parity_out.get_mut(row) {
        for (j, &src) in data.iter().enumerate() {
            let (lo, hi) = nibble_rows(cauchy(row, j, m));
            // SAFETY: Caller verified AVX2; slices share `len`.
            unsafe { gf_mul_add_avx2(out, src, lo, hi) };
        }
    }
}

/// Single-shard GFNI+AVX-512 multiply-accumulate (`reconstruct` / multi-block hot path).
#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx512f,avx512bw,avx512vl,gfni")]
unsafe fn gf_mul_add_avx512_gfni(dst: &mut [u8], src: &[u8], coeff: u8) {
    use std::arch::x86_64::{
        __m256i, __m512i, _mm256_gf2p8affine_epi64_epi8, _mm256_loadu_si256, _mm256_set1_epi64x,
        _mm256_storeu_si256, _mm256_xor_si256, _mm512_gf2p8affine_epi64_epi8, _mm512_loadu_si512,
        _mm512_set1_epi64, _mm512_storeu_si512, _mm512_xor_si512,
    };
    let len = dst.len();
    let mat = gfni_mat(coeff);
    let mut at = 0usize;
    // SAFETY: Caller verified AVX-512F/BW/VL + GFNI; `dst` and `src` share `len`.
    unsafe {
        let m512 = _mm512_set1_epi64(mat);
        while at.wrapping_add(64) <= len {
            let v = _mm512_loadu_si512(src.as_ptr().add(at).cast::<__m512i>());
            let d = _mm512_loadu_si512(dst.as_ptr().add(at).cast::<__m512i>());
            _mm512_storeu_si512(
                dst.as_mut_ptr().add(at).cast::<__m512i>(),
                _mm512_xor_si512(d, _mm512_gf2p8affine_epi64_epi8::<0>(v, m512)),
            );
            at = at.wrapping_add(64);
        }
        if at.wrapping_add(32) <= len {
            let m256 = _mm256_set1_epi64x(mat);
            let v = _mm256_loadu_si256(src.as_ptr().add(at).cast::<__m256i>());
            let d = _mm256_loadu_si256(dst.as_ptr().add(at).cast::<__m256i>());
            _mm256_storeu_si256(
                dst.as_mut_ptr().add(at).cast::<__m256i>(),
                _mm256_xor_si256(d, _mm256_gf2p8affine_epi64_epi8::<0>(v, m256)),
            );
            at = at.wrapping_add(32);
        }
    }
    if at < len
        && let (Some(dt), Some(st)) = (dst.get_mut(at..), src.get(at..))
    {
        let (lo, hi) = nibble_rows(coeff);
        scalar_mul_add_tail(dt, st, lo, hi);
    }
}

/// Single-shard GFNI+AVX2 multiply-accumulate.
#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2,gfni")]
unsafe fn gf_mul_add_avx2_gfni(dst: &mut [u8], src: &[u8], coeff: u8) {
    use std::arch::x86_64::{
        __m256i, _mm256_gf2p8affine_epi64_epi8, _mm256_loadu_si256, _mm256_set1_epi64x,
        _mm256_storeu_si256, _mm256_xor_si256,
    };
    let len = dst.len();
    let mat = gfni_mat(coeff);
    let mut at = 0usize;
    // SAFETY: Caller verified AVX2 + GFNI; `dst` and `src` share `len`.
    unsafe {
        let m256 = _mm256_set1_epi64x(mat);
        while at.wrapping_add(64) <= len {
            let v0 = _mm256_loadu_si256(src.as_ptr().add(at).cast::<__m256i>());
            let v1 = _mm256_loadu_si256(src.as_ptr().add(at.wrapping_add(32)).cast::<__m256i>());
            let d0 = _mm256_loadu_si256(dst.as_ptr().add(at).cast::<__m256i>());
            let d1 = _mm256_loadu_si256(dst.as_ptr().add(at.wrapping_add(32)).cast::<__m256i>());
            _mm256_storeu_si256(
                dst.as_mut_ptr().add(at).cast::<__m256i>(),
                _mm256_xor_si256(d0, _mm256_gf2p8affine_epi64_epi8::<0>(v0, m256)),
            );
            _mm256_storeu_si256(
                dst.as_mut_ptr().add(at.wrapping_add(32)).cast::<__m256i>(),
                _mm256_xor_si256(d1, _mm256_gf2p8affine_epi64_epi8::<0>(v1, m256)),
            );
            at = at.wrapping_add(64);
        }
        while at.wrapping_add(32) <= len {
            let v = _mm256_loadu_si256(src.as_ptr().add(at).cast::<__m256i>());
            let d = _mm256_loadu_si256(dst.as_ptr().add(at).cast::<__m256i>());
            _mm256_storeu_si256(
                dst.as_mut_ptr().add(at).cast::<__m256i>(),
                _mm256_xor_si256(d, _mm256_gf2p8affine_epi64_epi8::<0>(v, m256)),
            );
            at = at.wrapping_add(32);
        }
    }
    if at < len
        && let (Some(dt), Some(st)) = (dst.get_mut(at..), src.get(at..))
    {
        let (lo, hi) = nibble_rows(coeff);
        scalar_mul_add_tail(dt, st, lo, hi);
    }
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "ssse3")]
unsafe fn gf_mul_add_ssse3(dst: &mut [u8], src: &[u8], lo_tbl: &[u8; 16], hi_tbl: &[u8; 16]) {
    use std::arch::x86_64::{
        __m128i, _mm_and_si128, _mm_loadu_si128, _mm_set1_epi8, _mm_shuffle_epi8, _mm_srli_epi16,
        _mm_storeu_si128, _mm_xor_si128,
    };
    let len = dst.len();
    let mut at = 0usize;
    // SAFETY: Caller verified SSSE3; loop bounds keep all 16-byte accesses inside `src` and `dst`.
    unsafe {
        let lo = _mm_loadu_si128(lo_tbl.as_ptr().cast::<__m128i>());
        let hi = _mm_loadu_si128(hi_tbl.as_ptr().cast::<__m128i>());
        let low_mask = _mm_set1_epi8(0x0f);
        while at.wrapping_add(16) <= len {
            let v = _mm_loadu_si128(src.as_ptr().add(at).cast::<__m128i>());
            let d = _mm_loadu_si128(dst.as_ptr().add(at).cast::<__m128i>());
            let l = _mm_and_si128(v, low_mask);
            let h = _mm_and_si128(_mm_srli_epi16(v, 4), low_mask);
            let p = _mm_xor_si128(_mm_shuffle_epi8(lo, l), _mm_shuffle_epi8(hi, h));
            _mm_storeu_si128(dst.as_mut_ptr().add(at).cast::<__m128i>(), _mm_xor_si128(d, p));
            at = at.wrapping_add(16);
        }
    }
    if at < len
        && let (Some(dt), Some(st)) = (dst.get_mut(at..), src.get(at..))
    {
        scalar_mul_add_tail(dt, st, lo_tbl, hi_tbl);
    }
}

/// Computes `dst[i] ^= mul(coeff, src[i])` with pre-detected SIMD mode on x86_64.
#[cfg(target_arch = "x86_64")]
#[inline]
pub(crate) fn gf_mul_add_tier(dst: &mut [u8], src: &[u8], coeff: u8, simd: CpuTier) {
    debug_assert_eq!(dst.len(), src.len());
    if coeff == 0 || dst.is_empty() {
        return;
    }
    if coeff == 1 {
        match simd {
            CpuTier::Avx512Gfni | CpuTier::Avx2Gfni | CpuTier::Avx2 => {
                // SAFETY: `simd` was detected by `detect_cpu_tier`.
                unsafe { xor_slice_avx2(dst, src) };
            }
            CpuTier::Ssse3 | CpuTier::Scalar => xor_slice_scalar(dst, src),
        }
        return;
    }
    let (lo_tbl, hi_tbl) = nibble_rows(coeff);
    match simd {
        CpuTier::Avx512Gfni => {
            // SAFETY: `simd` was detected by `detect_cpu_tier`.
            unsafe { gf_mul_add_avx512_gfni(dst, src, coeff) };
        }
        CpuTier::Avx2Gfni => {
            // SAFETY: `simd` was detected by `detect_cpu_tier`.
            unsafe { gf_mul_add_avx2_gfni(dst, src, coeff) };
        }
        CpuTier::Avx2 => {
            // SAFETY: `simd` was detected by `detect_cpu_tier`.
            unsafe { gf_mul_add_avx2(dst, src, lo_tbl, hi_tbl) };
        }
        CpuTier::Ssse3 => {
            // SAFETY: `simd` was detected by `detect_cpu_tier`.
            unsafe { gf_mul_add_ssse3(dst, src, lo_tbl, hi_tbl) };
        }
        CpuTier::Scalar => scalar_mul_add_tail(dst, src, lo_tbl, hi_tbl),
    }
}

/// Computes `dst[i] ^= mul(coeff, src[i])` for all `i in 0..dst.len()`.
#[inline]
pub(crate) fn gf_mul_add(dst: &mut [u8], src: &[u8], coeff: u8) {
    #[cfg(target_arch = "x86_64")]
    {
        gf_mul_add_tier(dst, src, coeff, detect_cpu_tier());
    }
    #[cfg(not(target_arch = "x86_64"))]
    {
        debug_assert_eq!(dst.len(), src.len());
        if coeff == 0 || dst.is_empty() {
            return;
        }
        if coeff == 1 {
            xor_slice_scalar(dst, src);
            return;
        }
        let (lo_tbl, hi_tbl) = nibble_rows(coeff);
        #[cfg(target_arch = "aarch64")]
        {
            gf_mul_add_neon(dst, src, lo_tbl, hi_tbl);
        }
        #[cfg(not(target_arch = "aarch64"))]
        {
            scalar_mul_add_tail(dst, src, lo_tbl, hi_tbl);
        }
    }
}

/// Computes `dst[i] = mul(coeff, dst[i])` in place.
#[inline]
pub(crate) fn gf_scale_in_place(dst: &mut [u8], coeff: u8) {
    if coeff == 1 || dst.is_empty() {
        return;
    }
    if coeff == 0 {
        dst.fill(0);
        return;
    }
    let (lo_tbl, hi_tbl) = nibble_rows(coeff);
    #[cfg(target_arch = "aarch64")]
    {
        use std::arch::aarch64::{
            vandq_u8, vdupq_n_u8, veorq_u8, vld1q_u8, vqtbl1q_u8, vshrq_n_u8, vst1q_u8,
        };
        let len = dst.len();
        let mut at = 0usize;
        // SAFETY: NEON is in the aarch64 baseline; loop bounds keep 16-byte accesses in bounds.
        unsafe {
            let lo = vld1q_u8(lo_tbl.as_ptr());
            let hi = vld1q_u8(hi_tbl.as_ptr());
            let low_mask = vdupq_n_u8(0x0f);
            while at.wrapping_add(16) <= len {
                let v = vld1q_u8(dst.as_ptr().add(at));
                let p = veorq_u8(
                    vqtbl1q_u8(lo, vandq_u8(v, low_mask)),
                    vqtbl1q_u8(hi, vshrq_n_u8::<4>(v)),
                );
                vst1q_u8(dst.as_mut_ptr().add(at), p);
                at = at.wrapping_add(16);
            }
        }
        if at < len
            && let Some(tail) = dst.get_mut(at..)
        {
            for b in tail {
                *b = nibble_mul(lo_tbl, hi_tbl, *b);
            }
        }
    }
    #[cfg(not(target_arch = "aarch64"))]
    {
        for b in dst.iter_mut() {
            *b = nibble_mul(lo_tbl, hi_tbl, *b);
        }
    }
}

#[cfg(all(test, target_arch = "x86_64"))]
mod tests {
    use super::{CpuTier, GFNI_MAT, detect_cpu_tier, gf_mul_add_tier, mul};

    #[test]
    fn gfni_matrices_match_gf256_mul_exhaustively() {
        let simd = detect_cpu_tier();
        let input: Vec<u8> = (0u8..=255).collect();
        for c in 0u8..=255 {
            let mat = GFNI_MAT[usize::from(c)];
            for &x in &input {
                let mut got = 0u8;
                for i in 0u8..8 {
                    let row = ((mat >> (usize::from(7 - i) * 8)) & 0xff) as u8;
                    if (row & x).count_ones() & 1 != 0 {
                        got |= 1u8 << i;
                    }
                }
                assert_eq!(got, mul(c, x), "GFNI matrix mismatch for c={c}, x={x}");
            }
            let mut out = vec![0u8; 256];
            gf_mul_add_tier(&mut out, &input, c, simd);
            for (x, &got) in out.iter().enumerate() {
                assert_eq!(got, mul(c, x as u8), "SIMD kernel mismatch for c={c}, x={x}");
            }
            if matches!(simd, CpuTier::Avx512Gfni) {
                let mut out2 = vec![0u8; 256];
                gf_mul_add_tier(&mut out2, &input, c, CpuTier::Avx2Gfni);
                assert_eq!(out2, out);
            }
        }
    }
}
