//! Systematic Reed-Solomon erasure code over GF(2^8) with a Cauchy parity
//! matrix. Any `k` of the `k + m` shards of a frame rebuild its `k` data
//! shards, because every square submatrix of `[I; C]` with a Cauchy `C` is
//! invertible.
//!
//! Performance architecture:
//! - Split-nibble GF(2^8) lookup tables (`lo[c][x] = c * x`, `hi[c][x] = c * (x << 4)`)
//!   let SIMD shuffle instructions (`vqtbl1q_u8` on aarch64 NEON, `_mm256_shuffle_epi8` /
//!   `_mm_shuffle_epi8` on x86_64 AVX2/SSSE3) multiply-accumulate 16-32 bytes per step with
//!   zero branches and register-resident 16-byte tables (8 KiB total ROM, L1-resident).
//! - Systematic Cauchy submatrix reduction in [`reconstruct`] inverts only the `r x r`
//!   missing-data submatrix (`O(r^3)` instead of `O(k^3)`), computes decode coefficients with
//!   SIMD on stack buffers, and borrows present shards directly so zero input shards are cloned.
//! - [`decodable_blocks`] counts shard presence purely arithmetically with zero allocations.

/// Most shards (data plus parity) in one block.
pub const MAX_SHARDS: usize = 255;

/// Inline stack matrix threshold for `r x r` Gauss-Jordan inversion (`16 x 16 = 256` bytes).
const STACK_MATRIX_MAX_R: usize = 16;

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
    let mut i = 0;
    while i < 255 {
        exp[i] = x as u8;
        log[x as usize] = i as u8;
        x <<= 1;
        if x & 0x100 != 0 {
            x ^= 0x11d;
        }
        i += 1;
    }
    let mut j = 255;
    while j < 512 {
        exp[j] = exp[j - 255];
        j += 1;
    }
    Tables { exp, log }
}

static T: Tables = tables();

/// Split-nibble multiplication tables for every multiplier `c in 0..256`:
/// `lo[c][x] = c * x` and `hi[c][x] = c * (x << 4)` for `x in 0..16`.
/// By linearity over GF(2), `c * b = lo[c][b & 0x0f] ^ hi[c][b >> 4]`.
#[repr(align(16))]
struct NibbleTables {
    lo: [[u8; 16]; 256],
    hi: [[u8; 16]; 256],
}

#[allow(
    clippy::indexing_slicing,
    reason = "u8 indices into 256-entry log table and sum of two < 255 logs into 512-entry exp table are always in bounds"
)]
const fn mul_const(t: &Tables, a: u8, b: u8) -> u8 {
    if a == 0 || b == 0 {
        return 0;
    }
    t.exp[t.log[a as usize] as usize + t.log[b as usize] as usize]
}

#[allow(
    clippy::indexing_slicing,
    reason = "compile-time initialization over fixed [[u8; 16]; 256] arrays with loop bounds c < 256 and x < 16"
)]
const fn nibble_tables() -> NibbleTables {
    let t = tables();
    let mut lo = [[0u8; 16]; 256];
    let mut hi = [[0u8; 16]; 256];
    let mut c = 0;
    while c < 256 {
        let mut x = 0;
        while x < 16 {
            lo[c][x] = mul_const(&t, c as u8, x as u8);
            hi[c][x] = mul_const(&t, c as u8, (x << 4) as u8);
            x += 1;
        }
        c += 1;
    }
    NibbleTables { lo, hi }
}

static NIBBLE: NibbleTables = nibble_tables();

#[inline(always)]
#[allow(
    clippy::indexing_slicing,
    reason = "u8 indices into 256-entry log table and sum of two < 255 logs into 512-entry exp table are always in bounds"
)]
fn mul(a: u8, b: u8) -> u8 {
    if a == 0 || b == 0 {
        return 0;
    }
    T.exp[T.log[a as usize] as usize + T.log[b as usize] as usize]
}

#[inline(always)]
#[allow(
    clippy::indexing_slicing,
    reason = "u8 index into 256-entry log table and 255 - log <= 255 into 512-entry exp table are always in bounds"
)]
fn inv(a: u8) -> u8 {
    debug_assert!(a != 0);
    T.exp[255 - T.log[a as usize] as usize]
}

/// Cauchy coefficient of parity row `i` (of `m`) for data column `j`.
#[inline(always)]
fn cauchy(i: usize, j: usize, m: usize) -> u8 {
    // x_i = i, y_j = m + j; all distinct while m + k <= 256, so x_i ^ y_j != 0.
    inv((i as u8) ^ ((m + j) as u8))
}

/// Computes `dst[i] ^= src[i]` across equally long slices.
#[inline]
#[allow(
    clippy::indexing_slicing,
    reason = "caller guarantees dst.len() == src.len() and loop condition bounds at < len"
)]
fn xor_slice(dst: &mut [u8], src: &[u8]) {
    debug_assert_eq!(dst.len(), src.len());
    let len = dst.len();
    let mut at = 0;
    #[cfg(target_arch = "aarch64")]
    {
        use std::arch::aarch64::{veorq_u8, vld1q_u8, vst1q_u8};
        // SAFETY: NEON is guaranteed on aarch64; loop bounds keep all 16-byte accesses in bounds.
        unsafe {
            while at + 32 <= len {
                let d0 = vld1q_u8(dst.as_ptr().add(at));
                let s0 = vld1q_u8(src.as_ptr().add(at));
                let d1 = vld1q_u8(dst.as_ptr().add(at + 16));
                let s1 = vld1q_u8(src.as_ptr().add(at + 16));
                vst1q_u8(dst.as_mut_ptr().add(at), veorq_u8(d0, s0));
                vst1q_u8(dst.as_mut_ptr().add(at + 16), veorq_u8(d1, s1));
                at += 32;
            }
            while at + 16 <= len {
                let d = vld1q_u8(dst.as_ptr().add(at));
                let s = vld1q_u8(src.as_ptr().add(at));
                vst1q_u8(dst.as_mut_ptr().add(at), veorq_u8(d, s));
                at += 16;
            }
        }
    }
    while let (Some(dc), Some(sc)) = (
        dst.get_mut(at..at + 8).and_then(|s| <&mut [u8; 8]>::try_from(s).ok()),
        src.get(at..at + 8).and_then(|s| <&[u8; 8]>::try_from(s).ok()),
    ) {
        *dc = (u64::from_ne_bytes(*dc) ^ u64::from_ne_bytes(*sc)).to_ne_bytes();
        at += 8;
    }
    while at < len {
        dst[at] ^= src[at];
        at += 1;
    }
}

#[cfg(target_arch = "aarch64")]
#[inline]
#[allow(
    clippy::indexing_slicing,
    reason = "caller guarantees dst.len() == src.len(), at < len, and 4-bit nibble indices are < 16"
)]
fn gf_mul_add_neon(dst: &mut [u8], src: &[u8], lo_tbl: &[u8; 16], hi_tbl: &[u8; 16]) {
    use std::arch::aarch64::{
        vandq_u8, vdupq_n_u8, veorq_u8, vld1q_u8, vqtbl1q_u8, vshrq_n_u8, vst1q_u8,
    };
    let len = dst.len();
    let mut at = 0;
    // SAFETY: NEON is in the aarch64 baseline; `lo_tbl` and `hi_tbl` are 16 bytes each,
    // and loop bounds keep every 16-byte load/store strictly within `src` and `dst`.
    unsafe {
        let lo = vld1q_u8(lo_tbl.as_ptr());
        let hi = vld1q_u8(hi_tbl.as_ptr());
        let low_mask = vdupq_n_u8(0x0f);
        while at + 32 <= len {
            let v0 = vld1q_u8(src.as_ptr().add(at));
            let v1 = vld1q_u8(src.as_ptr().add(at + 16));
            let d0 = vld1q_u8(dst.as_ptr().add(at));
            let d1 = vld1q_u8(dst.as_ptr().add(at + 16));
            let p0 = veorq_u8(
                vqtbl1q_u8(lo, vandq_u8(v0, low_mask)),
                vqtbl1q_u8(hi, vshrq_n_u8::<4>(v0)),
            );
            let p1 = veorq_u8(
                vqtbl1q_u8(lo, vandq_u8(v1, low_mask)),
                vqtbl1q_u8(hi, vshrq_n_u8::<4>(v1)),
            );
            vst1q_u8(dst.as_mut_ptr().add(at), veorq_u8(d0, p0));
            vst1q_u8(dst.as_mut_ptr().add(at + 16), veorq_u8(d1, p1));
            at += 32;
        }
        while at + 16 <= len {
            let v = vld1q_u8(src.as_ptr().add(at));
            let d = vld1q_u8(dst.as_ptr().add(at));
            let p =
                veorq_u8(vqtbl1q_u8(lo, vandq_u8(v, low_mask)), vqtbl1q_u8(hi, vshrq_n_u8::<4>(v)));
            vst1q_u8(dst.as_mut_ptr().add(at), veorq_u8(d, p));
            at += 16;
        }
    }
    while at < len {
        let b = src[at];
        dst[at] ^= lo_tbl[(b & 0x0f) as usize] ^ hi_tbl[(b >> 4) as usize];
        at += 1;
    }
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
#[allow(
    clippy::indexing_slicing,
    reason = "caller guarantees dst.len() == src.len() and at <= len before tail delegation"
)]
unsafe fn gf_mul_add_avx2(dst: &mut [u8], src: &[u8], lo_tbl: &[u8; 16], hi_tbl: &[u8; 16]) {
    use std::arch::x86_64::{
        __m128i, __m256i, _mm_loadu_si128, _mm256_and_si256, _mm256_broadcastsi128_si256,
        _mm256_loadu_si256, _mm256_set1_epi8, _mm256_shuffle_epi8, _mm256_srli_epi16,
        _mm256_storeu_si256, _mm256_xor_si256,
    };
    let len = dst.len();
    let mut at = 0;
    // SAFETY: Caller verified AVX2; `lo_tbl`/`hi_tbl` are 16 bytes and loop bounds keep
    // all 32-byte unaligned loads/stores inside `src` and `dst`.
    unsafe {
        let lo = _mm256_broadcastsi128_si256(_mm_loadu_si128(lo_tbl.as_ptr().cast::<__m128i>()));
        let hi = _mm256_broadcastsi128_si256(_mm_loadu_si128(hi_tbl.as_ptr().cast::<__m128i>()));
        let low_mask = _mm256_set1_epi8(0x0f);
        while at + 32 <= len {
            let v = _mm256_loadu_si256(src.as_ptr().add(at).cast::<__m256i>());
            let d = _mm256_loadu_si256(dst.as_ptr().add(at).cast::<__m256i>());
            let l = _mm256_and_si256(v, low_mask);
            let h = _mm256_and_si256(_mm256_srli_epi16(v, 4), low_mask);
            let p = _mm256_xor_si256(_mm256_shuffle_epi8(lo, l), _mm256_shuffle_epi8(hi, h));
            _mm256_storeu_si256(dst.as_mut_ptr().add(at).cast::<__m256i>(), _mm256_xor_si256(d, p));
            at += 32;
        }
    }
    if at < len {
        // SAFETY: AVX2 implies SSSE3.
        unsafe { gf_mul_add_ssse3(&mut dst[at..], &src[at..], lo_tbl, hi_tbl) };
    }
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "ssse3")]
#[allow(
    clippy::indexing_slicing,
    reason = "caller guarantees dst.len() == src.len(), at < len, and 4-bit nibble indices are < 16"
)]
unsafe fn gf_mul_add_ssse3(dst: &mut [u8], src: &[u8], lo_tbl: &[u8; 16], hi_tbl: &[u8; 16]) {
    use std::arch::x86_64::{
        __m128i, _mm_and_si128, _mm_loadu_si128, _mm_set1_epi8, _mm_shuffle_epi8, _mm_srli_epi16,
        _mm_storeu_si128, _mm_xor_si128,
    };
    let len = dst.len();
    let mut at = 0;
    // SAFETY: Caller verified SSSE3; `lo_tbl`/`hi_tbl` are 16 bytes and loop bounds keep
    // all 16-byte unaligned loads/stores inside `src` and `dst`.
    unsafe {
        let lo = _mm_loadu_si128(lo_tbl.as_ptr().cast::<__m128i>());
        let hi = _mm_loadu_si128(hi_tbl.as_ptr().cast::<__m128i>());
        let low_mask = _mm_set1_epi8(0x0f);
        while at + 16 <= len {
            let v = _mm_loadu_si128(src.as_ptr().add(at).cast::<__m128i>());
            let d = _mm_loadu_si128(dst.as_ptr().add(at).cast::<__m128i>());
            let l = _mm_and_si128(v, low_mask);
            let h = _mm_and_si128(_mm_srli_epi16(v, 4), low_mask);
            let p = _mm_xor_si128(_mm_shuffle_epi8(lo, l), _mm_shuffle_epi8(hi, h));
            _mm_storeu_si128(dst.as_mut_ptr().add(at).cast::<__m128i>(), _mm_xor_si128(d, p));
            at += 16;
        }
    }
    while at < len {
        let b = src[at];
        dst[at] ^= lo_tbl[(b & 0x0f) as usize] ^ hi_tbl[(b >> 4) as usize];
        at += 1;
    }
}

/// Computes `dst[i] ^= mul(coeff, src[i])` for all `i in 0..dst.len()`.
#[inline]
#[allow(
    clippy::indexing_slicing,
    reason = "u8 coeff indexes 256-entry NIBBLE tables and 4-bit nibbles index 16-entry rows"
)]
fn gf_mul_add(dst: &mut [u8], src: &[u8], coeff: u8) {
    debug_assert_eq!(dst.len(), src.len());
    if coeff == 0 || dst.is_empty() {
        return;
    }
    if coeff == 1 {
        xor_slice(dst, src);
        return;
    }
    let lo_tbl = &NIBBLE.lo[coeff as usize];
    let hi_tbl = &NIBBLE.hi[coeff as usize];
    #[cfg(target_arch = "aarch64")]
    {
        gf_mul_add_neon(dst, src, lo_tbl, hi_tbl);
    }
    #[cfg(target_arch = "x86_64")]
    {
        if std::is_x86_feature_detected!("avx2") {
            // SAFETY: AVX2 was checked at runtime above.
            unsafe { gf_mul_add_avx2(dst, src, lo_tbl, hi_tbl) };
            return;
        }
        if std::is_x86_feature_detected!("ssse3") {
            // SAFETY: SSSE3 was checked at runtime above.
            unsafe { gf_mul_add_ssse3(dst, src, lo_tbl, hi_tbl) };
            return;
        }
        for (o, &b) in dst.iter_mut().zip(src.iter()) {
            *o ^= lo_tbl[(b & 0x0f) as usize] ^ hi_tbl[(b >> 4) as usize];
        }
    }
    #[cfg(not(any(target_arch = "aarch64", target_arch = "x86_64")))]
    {
        for (o, &b) in dst.iter_mut().zip(src.iter()) {
            *o ^= lo_tbl[(b & 0x0f) as usize] ^ hi_tbl[(b >> 4) as usize];
        }
    }
}

/// Computes `dst[i] = mul(coeff, dst[i])` in place.
#[inline]
#[allow(
    clippy::indexing_slicing,
    reason = "u8 coeff indexes 256-entry NIBBLE tables, 4-bit nibbles index 16-entry rows, and at < len"
)]
fn gf_scale_in_place(dst: &mut [u8], coeff: u8) {
    if coeff == 1 || dst.is_empty() {
        return;
    }
    if coeff == 0 {
        dst.fill(0);
        return;
    }
    let lo_tbl = &NIBBLE.lo[coeff as usize];
    let hi_tbl = &NIBBLE.hi[coeff as usize];
    #[cfg(target_arch = "aarch64")]
    {
        use std::arch::aarch64::{
            vandq_u8, vdupq_n_u8, veorq_u8, vld1q_u8, vqtbl1q_u8, vshrq_n_u8, vst1q_u8,
        };
        let len = dst.len();
        let mut at = 0;
        // SAFETY: NEON is in the aarch64 baseline; loop bounds keep 16-byte accesses in bounds.
        unsafe {
            let lo = vld1q_u8(lo_tbl.as_ptr());
            let hi = vld1q_u8(hi_tbl.as_ptr());
            let low_mask = vdupq_n_u8(0x0f);
            while at + 16 <= len {
                let v = vld1q_u8(dst.as_ptr().add(at));
                let p = veorq_u8(
                    vqtbl1q_u8(lo, vandq_u8(v, low_mask)),
                    vqtbl1q_u8(hi, vshrq_n_u8::<4>(v)),
                );
                vst1q_u8(dst.as_mut_ptr().add(at), p);
                at += 16;
            }
        }
        while at < len {
            let b = dst[at];
            dst[at] = lo_tbl[(b & 0x0f) as usize] ^ hi_tbl[(b >> 4) as usize];
            at += 1;
        }
    }
    #[cfg(not(target_arch = "aarch64"))]
    {
        for b in dst.iter_mut() {
            let v = *b;
            *b = lo_tbl[(v & 0x0f) as usize] ^ hi_tbl[(v >> 4) as usize];
        }
    }
}

/// Why a block cannot be encoded or rebuilt.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FecError {
    /// More than [`MAX_SHARDS`] shards, or no data shard.
    BlockSize,
    /// Shards of one block have different lengths.
    ShardLength,
    /// Fewer than `k` shards are present.
    TooFewShards,
}

/// Computes `m` parity shards for equally long data shards.
#[allow(
    clippy::indexing_slicing,
    reason = "k == 0 returns BlockSize above, so data[0] is guaranteed in bounds"
)]
pub fn encode(data: &[&[u8]], m: usize) -> Result<Vec<Vec<u8>>, FecError> {
    let k = data.len();
    if k == 0 || k + m > MAX_SHARDS {
        return Err(FecError::BlockSize);
    }
    let len = data[0].len();
    if data.iter().any(|d| d.len() != len) {
        return Err(FecError::ShardLength);
    }
    let mut parity = vec![vec![0u8; len]; m];
    if m == 0 || len == 0 {
        return Ok(parity);
    }
    // When `m` parity shards fit comfortably in L1D, iterate data shards on the outer loop so
    // each input shard is read from L2/RAM once across all `m` parity outputs.
    if m <= 16 {
        for (j, shard) in data.iter().enumerate() {
            for (i, out) in parity.iter_mut().enumerate() {
                gf_mul_add(out, shard, cauchy(i, j, m));
            }
        }
    } else {
        for (i, out) in parity.iter_mut().enumerate() {
            for (j, shard) in data.iter().enumerate() {
                gf_mul_add(out, shard, cauchy(i, j, m));
            }
        }
    }
    Ok(parity)
}

/// Rebuilds missing data shards in place. `shards` holds `k` data shards
/// followed by `m` parity shards; `None` marks a lost shard. On success every
/// data shard is `Some`.
#[allow(
    clippy::indexing_slicing,
    reason = "bounds k <= n <= MAX_SHARDS, r <= k, and used_parity_len == r are validated before every index"
)]
pub fn reconstruct(shards: &mut [Option<Vec<u8>>], k: usize) -> Result<(), FecError> {
    let n = shards.len();
    if k == 0 || k > n {
        return Err(FecError::BlockSize);
    }
    // Complete data needs no decoding, whatever the block size (frames without parity
    // may exceed one block).
    if shards[..k].iter().all(Option::is_some) {
        return Ok(());
    }
    if n > MAX_SHARDS {
        return Err(FecError::BlockSize);
    }
    let m = n - k;

    // Partition data shards into present and missing, and pick the first `r` present parity
    // shards — all on the stack (`n <= 255`, so every index fits in `u8`, 0 heap allocs).
    let mut missing = [0u8; MAX_SHARDS];
    let mut r = 0usize;
    let mut present_data = [0u8; MAX_SHARDS];
    let mut present_data_len = 0usize;
    for (j, shard) in shards[..k].iter().enumerate() {
        if shard.is_some() {
            present_data[present_data_len] = j as u8;
            present_data_len += 1;
        } else {
            missing[r] = j as u8;
            r += 1;
        }
    }
    let mut used_parity = [0u8; MAX_SHARDS];
    let mut used_parity_len = 0usize;
    for (offset, shard) in shards[k..n].iter().enumerate() {
        if shard.is_some() {
            used_parity[used_parity_len] = offset as u8;
            used_parity_len += 1;
            if used_parity_len == r {
                break;
            }
        }
    }
    if used_parity_len < r {
        return Err(FecError::TooFewShards);
    }

    // Match the exact shard length validation over the `k` selected shards.
    let first_idx = if present_data_len > 0 {
        usize::from(present_data[0])
    } else {
        k + usize::from(used_parity[0])
    };
    let len = shards[first_idx].as_ref().map_or(0, Vec::len);
    for &d in &present_data[..present_data_len] {
        if shards[usize::from(d)].as_ref().map_or(0, Vec::len) != len {
            return Err(FecError::ShardLength);
        }
    }
    for &p in &used_parity[..r] {
        if shards[k + usize::from(p)].as_ref().map_or(0, Vec::len) != len {
            return Err(FecError::ShardLength);
        }
    }

    // Fast path for single-shard loss (`r == 1`): O(1) inversion, 0 extra buffers,
    // 1 output allocation total, zero cloning of present shards.
    if r == 1 {
        let m0 = usize::from(missing[0]);
        let p0 = usize::from(used_parity[0]);
        let scale = inv(cauchy(p0, m0, m));
        let mut out = vec![0u8; len];
        if len > 0 {
            if let Some(parity_shard) = shards[k + p0].as_deref() {
                gf_mul_add(&mut out, parity_shard, scale);
            }
            for &d in &present_data[..present_data_len] {
                let d_idx = usize::from(d);
                if let Some(data_shard) = shards[d_idx].as_deref() {
                    gf_mul_add(&mut out, data_shard, mul(scale, cauchy(p0, d_idx, m)));
                }
            }
        }
        shards[m0] = Some(out);
        return Ok(());
    }

    // General systematic Cauchy submatrix reduction (`r > 1`):
    // Only invert the `r x r` submatrix `M[i][q] = cauchy(used_parity[i], missing[q], m)`.
    let mut stack_mat = [0u8; STACK_MATRIX_MAX_R * STACK_MATRIX_MAX_R];
    let mut stack_inv = [0u8; STACK_MATRIX_MAX_R * STACK_MATRIX_MAX_R];
    let mut heap_mat;
    let mut heap_inv;
    let (mat, mat_inv): (&mut [u8], &mut [u8]) = if r <= STACK_MATRIX_MAX_R {
        let sz = r * r;
        (&mut stack_mat[..sz], &mut stack_inv[..sz])
    } else {
        let sz = r * r;
        heap_mat = vec![0u8; sz];
        heap_inv = vec![0u8; sz];
        (&mut heap_mat, &mut heap_inv)
    };
    for (i, &p) in used_parity.iter().enumerate().take(r) {
        let p_row = usize::from(p);
        let row_base = i * r;
        for (q, &m_idx) in missing.iter().enumerate().take(r) {
            mat[row_base + q] = cauchy(p_row, usize::from(m_idx), m);
        }
    }
    if !invert_flat(mat, mat_inv, r) {
        return Err(FecError::TooFewShards);
    }

    // Allocate ONLY the `r` missing output shards; borrow present shards directly (0 clones!).
    let mut rebuilt: Vec<Vec<u8>> = (0..r).map(|_| vec![0u8; len]).collect();
    if len > 0 {
        // Precompute each parity row's Cauchy coefficients over `present_data` once.
        let mut stack_c_present = [0u8; STACK_MATRIX_MAX_R * MAX_SHARDS];
        let mut heap_c_present;
        let c_present: &mut [u8] = if r <= STACK_MATRIX_MAX_R {
            &mut stack_c_present[..r * present_data_len]
        } else {
            heap_c_present = vec![0u8; r * present_data_len];
            &mut heap_c_present
        };
        if present_data_len > 0 {
            for i in 0..r {
                let p_row = usize::from(used_parity[i]);
                let row_slice = &mut c_present[i * present_data_len..(i + 1) * present_data_len];
                for (col, &d) in present_data[..present_data_len].iter().enumerate() {
                    row_slice[col] = cauchy(p_row, usize::from(d), m);
                }
            }
        }

        // For each missing output `q`, compute its `present_data` decode row via SIMD
        // `coeffs_q = sum_i M_inv[q][i] * C_present[i]` on a 255-byte stack buffer, then
        // accumulate directly into `rebuilt[q]` (which stays L1-resident!).
        let mut data_coeffs = [0u8; MAX_SHARDS];
        for (q, out) in rebuilt.iter_mut().enumerate() {
            let inv_row = &mat_inv[q * r..(q + 1) * r];
            if present_data_len > 0 {
                let coeffs = &mut data_coeffs[..present_data_len];
                coeffs.fill(0);
                for (i, &w) in inv_row.iter().enumerate() {
                    if w != 0 {
                        let c_row = &c_present[i * present_data_len..(i + 1) * present_data_len];
                        gf_mul_add(coeffs, c_row, w);
                    }
                }
                for (&d, &coeff) in present_data[..present_data_len].iter().zip(coeffs.iter()) {
                    if coeff != 0
                        && let Some(data_shard) = shards[usize::from(d)].as_deref()
                    {
                        gf_mul_add(out, data_shard, coeff);
                    }
                }
            }
            for (&p, &coeff) in used_parity[..r].iter().zip(inv_row.iter()) {
                if coeff != 0
                    && let Some(parity_shard) = shards[k + usize::from(p)].as_deref()
                {
                    gf_mul_add(out, parity_shard, coeff);
                }
            }
        }
    }

    for (q, out) in rebuilt.into_iter().enumerate() {
        shards[usize::from(missing[q])] = Some(out);
    }
    Ok(())
}

/// Computes `m = parity_out.len()` interleaved parity shards directly into
/// caller-owned zeroed output buffers, avoiding intermediate parity `Vec` allocations.
pub(crate) fn encode_blocks_into(
    data: &[&[u8]],
    parity_out: &mut [&mut [u8]],
    blocks: usize,
) -> Result<(), FecError> {
    let k = data.len();
    let m = parity_out.len();
    let blocks = blocks.max(1);
    if k == 0 || blocks > k {
        return Err(FecError::BlockSize);
    }
    let Some(&first) = data.first() else {
        return Err(FecError::BlockSize);
    };
    let len = first.len();
    if data.iter().any(|d| d.len() != len) || parity_out.iter().any(|p| p.len() != len) {
        return Err(FecError::ShardLength);
    }
    if m == 0 {
        return Ok(());
    }
    for block in 0..blocks {
        let block_k = if block < k { (k - 1 - block) / blocks + 1 } else { 0 };
        let block_m = if block < m { (m - 1 - block) / blocks + 1 } else { 0 };
        if block_k == 0 || block_k + block_m > MAX_SHARDS {
            return Err(FecError::BlockSize);
        }
        if block_m == 0 || len == 0 {
            continue;
        }
        if block_m <= 16 {
            for (j, d_idx) in (block..k).step_by(blocks).enumerate() {
                let Some(&shard) = data.get(d_idx) else { continue };
                for (i, p_idx) in (block..m).step_by(blocks).enumerate() {
                    if let Some(out) = parity_out.get_mut(p_idx) {
                        gf_mul_add(out, shard, cauchy(i, j, block_m));
                    }
                }
            }
        } else {
            for (i, p_idx) in (block..m).step_by(blocks).enumerate() {
                let Some(out) = parity_out.get_mut(p_idx) else { continue };
                for (j, d_idx) in (block..k).step_by(blocks).enumerate() {
                    if let Some(&shard) = data.get(d_idx) {
                        gf_mul_add(out, shard, cauchy(i, j, block_m));
                    }
                }
            }
        }
    }
    Ok(())
}

/// Computes `m` parity shards for equally long data shards split into `blocks`
/// interleaved blocks; parity shard `p` covers block `p % blocks`. One block is
/// [`encode`]. Every block needs at most [`MAX_SHARDS`] shards.
pub fn encode_blocks(data: &[&[u8]], m: usize, blocks: usize) -> Result<Vec<Vec<u8>>, FecError> {
    let (k, blocks) = (data.len(), blocks.max(1));
    if blocks == 1 {
        return encode(data, m);
    }
    if k == 0 || blocks > k {
        return Err(FecError::BlockSize);
    }
    let mut parity = vec![Vec::new(); m];
    let mut refs: Vec<&[u8]> = Vec::with_capacity((k / blocks) + 1);
    for block in 0..blocks {
        refs.clear();
        for i in (block..k).step_by(blocks) {
            if let Some(&shard) = data.get(i) {
                refs.push(shard);
            }
        }
        let block_m = if block < m { (m - 1 - block) / blocks + 1 } else { 0 };
        let encoded = encode(&refs, block_m)?;
        for (shard, p) in encoded.into_iter().zip((block..m).step_by(blocks)) {
            if let Some(slot) = parity.get_mut(p) {
                *slot = shard;
            }
        }
    }
    Ok(parity)
}

/// True when every block of the frame has at least as many shards present as
/// it has data shards, so [`reconstruct_blocks`] rebuilds all data.
pub fn decodable_blocks(shards: &[Option<Vec<u8>>], k: usize, blocks: usize) -> bool {
    let (m, blocks) = (shards.len().saturating_sub(k), blocks.max(1));
    (0..blocks).all(|block| {
        let needed = if block < k { (k - 1 - block) / blocks + 1 } else { 0 };
        let data_present = (block..k)
            .step_by(blocks)
            .filter(|&i| shards.get(i).is_some_and(Option::is_some))
            .count();
        if data_present >= needed {
            return true;
        }
        let parity_present = (block..m)
            .step_by(blocks)
            .filter(|&p| shards.get(k + p).is_some_and(Option::is_some))
            .count();
        data_present + parity_present >= needed
    })
}

/// [`reconstruct`] for a frame in `blocks` interleaved blocks: each block is
/// rebuilt from its own parity.
pub fn reconstruct_blocks(
    shards: &mut [Option<Vec<u8>>],
    k: usize,
    blocks: usize,
) -> Result<(), FecError> {
    let blocks = blocks.max(1);
    if blocks == 1 {
        return reconstruct(shards, k);
    }
    if k == 0 || k > shards.len() || blocks > k {
        return Err(FecError::BlockSize);
    }
    let m = shards.len().saturating_sub(k);
    let mut order: Vec<usize> = Vec::new();
    let mut sub: Vec<Option<Vec<u8>>> = Vec::new();
    for block in 0..blocks {
        if (block..k).step_by(blocks).all(|i| shards.get(i).is_some_and(Option::is_some)) {
            continue;
        }
        let block_k = if block < k { (k - 1 - block) / blocks + 1 } else { 0 };
        order.clear();
        order.extend((block..k).step_by(blocks));
        order.extend((block..m).step_by(blocks).map(|p| k + p));
        sub.clear();
        sub.extend(order.iter().map(|&i| shards.get_mut(i).and_then(Option::take)));
        let result = reconstruct(&mut sub, block_k);
        for (&i, shard) in order.iter().zip(sub.drain(..)) {
            if let Some(slot) = shards.get_mut(i) {
                *slot = shard;
            }
        }
        result?;
    }
    Ok(())
}

/// Gauss-Jordan inversion of a flat `r x r` matrix over GF(2^8) into `out` (also flat `r x r`).
#[allow(
    clippy::indexing_slicing,
    reason = "caller allocates matrix and out with exact length r * r; all row/col indices are < r"
)]
fn invert_flat(matrix: &mut [u8], out: &mut [u8], r: usize) -> bool {
    out.fill(0);
    for i in 0..r {
        out[i * r + i] = 1;
    }
    for col in 0..r {
        let Some(pivot) = (col..r).find(|&row| matrix[row * r + col] != 0) else {
            return false;
        };
        if pivot != col {
            let (a, b) = (col * r, pivot * r);
            for j in 0..r {
                matrix.swap(a + j, b + j);
                out.swap(a + j, b + j);
            }
        }
        let scale = inv(matrix[col * r + col]);
        if scale != 1 {
            gf_scale_in_place(&mut matrix[col * r + col..(col + 1) * r], scale);
            gf_scale_in_place(&mut out[col * r..(col + 1) * r], scale);
        }
        for row in 0..r {
            if row == col {
                continue;
            }
            let f = matrix[row * r + col];
            if f == 0 {
                continue;
            }
            // Split slices so pivot row and target row are disjoint borrows.
            if row < col {
                let (head, tail) = matrix.split_at_mut(col * r);
                gf_mul_add(&mut head[row * r + col..(row + 1) * r], &tail[col..r], f);
                let (o_head, o_tail) = out.split_at_mut(col * r);
                gf_mul_add(&mut o_head[row * r..(row + 1) * r], &o_tail[..r], f);
            } else {
                let (head, tail) = matrix.split_at_mut(row * r);
                gf_mul_add(&mut tail[col..r], &head[col * r + col..(col + 1) * r], f);
                let (o_head, o_tail) = out.split_at_mut(row * r);
                gf_mul_add(&mut o_tail[..r], &o_head[col * r..(col + 1) * r], f);
            }
        }
    }
    true
}
