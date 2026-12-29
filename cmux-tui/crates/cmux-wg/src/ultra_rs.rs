//! Systematic Reed-Solomon erasure coding over GF(2^8), for ultra mode's `rs`
//! parity (see [`crate::ultra`]).
//!
//! A group's members are shards: a member's 2-byte big-endian length, then
//! its ciphertext, padded with zeros to the longest member. Parity `j` is
//! `sum_i c(j, i) * shard_i`, with the Cauchy coefficients
//! `c(j, i) = 1 / (x_j + y_i)`, `x_j = 32 + j` and `y_i = i`. Every square
//! submatrix of a Cauchy matrix is invertible, so any `n` parities rebuild any
//! `n` lost members, whichever they are. The coefficients depend only on the
//! parity's and the member's positions, so a group closed early (fewer
//! members than K) needs nothing extra on the wire.
//!
//! The length part of each parity shard is 2 bytes and rides in the parity
//! header, so a parity datagram is no longer than its longest member.

/// Members in one group, at most (the `y` values are `0..MAX_MEMBERS`).
pub(crate) const MAX_MEMBERS: usize = 32;
/// Parities for one group, at most (the `x` values are `32..32 + 16`).
pub(crate) const MAX_PARITIES: usize = 16;

/// `a * b` in GF(2^8) with the polynomial x^8 + x^4 + x^3 + x^2 + 1 (0x11D).
const fn mul_slow(mut a: u8, mut b: u8) -> u8 {
    let mut product = 0u8;
    while b != 0 {
        if b & 1 != 0 {
            product ^= a;
        }
        let carry = a & 0x80;
        a <<= 1;
        if carry != 0 {
            a ^= 0x1D;
        }
        b >>= 1;
    }
    product
}

/// `1 / a` (`a^254`); 0 for 0, which no caller passes.
const fn inv_slow(a: u8) -> u8 {
    let mut result = 1u8;
    let mut base = a;
    let mut exponent = 254u8;
    while exponent != 0 {
        if exponent & 1 != 0 {
            result = mul_slow(result, base);
        }
        base = mul_slow(base, base);
        exponent >>= 1;
    }
    result
}

#[allow(
    clippy::indexing_slicing,
    reason = "compile-time const table fill bounded by while i < 256"
)]
const fn build_inv_table() -> [u8; 256] {
    let mut table = [0u8; 256];
    let mut i = 1usize;
    while i < 256 {
        table[i] = inv_slow(i.to_le_bytes()[0]);
        i = i.saturating_add(1);
    }
    table
}

#[allow(
    clippy::indexing_slicing,
    reason = "compile-time const table fill bounded by while c < 256 and n < 16"
)]
const fn build_nibble_tables(high: bool) -> [[u8; 16]; 256] {
    let mut tables = [[0u8; 16]; 256];
    let mut c = 0usize;
    while c < 256 {
        let mut n = 0usize;
        while n < 16 {
            let n_u8 = n.to_le_bytes()[0];
            let operand = if high { n_u8 << 4 } else { n_u8 };
            tables[c][n] = mul_slow(c.to_le_bytes()[0], operand);
            n = n.saturating_add(1);
        }
        c = c.saturating_add(1);
    }
    tables
}

/// Compile-time multiplicative inverse table (256 B).
static INV_TABLE: [u8; 256] = build_inv_table();
/// Split-nibble GF(2^8) multiplication tables (4 KiB each = 8 KiB total vs 64 KiB full table),
/// directly consumable by SSSE3/AVX2 `pshufb` and NEON `vqtbl1q_u8`.
static NIBBLE_LO: [[u8; 16]; 256] = build_nibble_tables(false);
static NIBBLE_HI: [[u8; 16]; 256] = build_nibble_tables(true);

fn inv(a: u8) -> u8 {
    INV_TABLE.get(usize::from(a)).copied().unwrap_or(0)
}

fn mul(a: u8, b: u8) -> u8 {
    let lo = NIBBLE_LO
        .get(usize::from(a))
        .and_then(|row| row.get(usize::from(b & 0x0F)))
        .copied()
        .unwrap_or(0);
    let hi = NIBBLE_HI
        .get(usize::from(a))
        .and_then(|row| row.get(usize::from(b >> 4)))
        .copied()
        .unwrap_or(0);
    lo ^ hi
}

/// `out ^= src`, word-wide over the shorter of the two slices.
pub(crate) fn xor_into(out: &mut [u8], src: &[u8]) {
    let len = out.len().min(src.len());
    let (Some(dst), Some(src)) = (out.get_mut(..len), src.get(..len)) else { return };
    let (dst_chunks, dst_rem) = dst.as_chunks_mut::<8>();
    let (src_chunks, src_rem) = src.as_chunks::<8>();
    for (d, s) in dst_chunks.iter_mut().zip(src_chunks) {
        let xored = u64::from_ne_bytes(*d) ^ u64::from_ne_bytes(*s);
        *d = xored.to_ne_bytes();
    }
    for (d, s) in dst_rem.iter_mut().zip(src_rem) {
        *d ^= *s;
    }
}

fn mul_add_scalar(dst: &mut [u8], lo: &[u8; 16], hi: &[u8; 16], src: &[u8]) {
    for (slot, &byte) in dst.iter_mut().zip(src) {
        let l = lo.get(usize::from(byte & 0x0F)).copied().unwrap_or(0);
        let h = hi.get(usize::from(byte >> 4)).copied().unwrap_or(0);
        *slot ^= l ^ h;
    }
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "ssse3")]
unsafe fn mul_add_ssse3(dst: &mut [u8], lo: &[u8; 16], hi: &[u8; 16], src: &[u8]) {
    use std::arch::x86_64::{
        _mm_and_si128, _mm_loadu_si128, _mm_set1_epi8, _mm_shuffle_epi8, _mm_srli_epi16,
        _mm_storeu_si128, _mm_xor_si128,
    };
    let mask = _mm_set1_epi8(0x0F);
    // SAFETY: `lo` and `hi` are 16-byte arrays.
    let lo_v = unsafe { _mm_loadu_si128(lo.as_ptr().cast()) };
    let hi_v = unsafe { _mm_loadu_si128(hi.as_ptr().cast()) };
    let (dst_chunks, dst_rem) = dst.as_chunks_mut::<16>();
    let (src_chunks, src_rem) = src.as_chunks::<16>();
    for (d, s) in dst_chunks.iter_mut().zip(src_chunks) {
        // SAFETY: `d` and `s` are valid 16-byte arrays from `as_chunks`.
        unsafe {
            let v = _mm_loadu_si128(s.as_ptr().cast());
            let v_lo = _mm_and_si128(v, mask);
            let v_hi = _mm_and_si128(_mm_srli_epi16(v, 4), mask);
            let prod = _mm_xor_si128(_mm_shuffle_epi8(lo_v, v_lo), _mm_shuffle_epi8(hi_v, v_hi));
            let acc = _mm_loadu_si128(d.as_ptr().cast());
            _mm_storeu_si128(d.as_mut_ptr().cast(), _mm_xor_si128(acc, prod));
        }
    }
    mul_add_scalar(dst_rem, lo, hi, src_rem);
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
unsafe fn mul_add_avx2(dst: &mut [u8], lo: &[u8; 16], hi: &[u8; 16], src: &[u8]) {
    use std::arch::x86_64::{
        _mm_loadu_si128, _mm256_and_si256, _mm256_broadcastsi128_si256, _mm256_loadu_si256,
        _mm256_set1_epi8, _mm256_shuffle_epi8, _mm256_srli_epi16, _mm256_storeu_si256,
        _mm256_xor_si256,
    };
    let mask = _mm256_set1_epi8(0x0F);
    // SAFETY: `lo` and `hi` are 16-byte arrays.
    let lo_v = unsafe { _mm256_broadcastsi128_si256(_mm_loadu_si128(lo.as_ptr().cast())) };
    let hi_v = unsafe { _mm256_broadcastsi128_si256(_mm_loadu_si128(hi.as_ptr().cast())) };
    let (dst_chunks, dst_rem) = dst.as_chunks_mut::<32>();
    let (src_chunks, src_rem) = src.as_chunks::<32>();
    for (d, s) in dst_chunks.iter_mut().zip(src_chunks) {
        // SAFETY: `d` and `s` are valid 32-byte arrays from `as_chunks`.
        unsafe {
            let v = _mm256_loadu_si256(s.as_ptr().cast());
            let v_lo = _mm256_and_si256(v, mask);
            let v_hi = _mm256_and_si256(_mm256_srli_epi16(v, 4), mask);
            let prod =
                _mm256_xor_si256(_mm256_shuffle_epi8(lo_v, v_lo), _mm256_shuffle_epi8(hi_v, v_hi));
            let acc = _mm256_loadu_si256(d.as_ptr().cast());
            _mm256_storeu_si256(d.as_mut_ptr().cast(), _mm256_xor_si256(acc, prod));
        }
    }
    // SAFETY: AVX2 implies SSSE3.
    unsafe { mul_add_ssse3(dst_rem, lo, hi, src_rem) };
}

#[cfg(target_arch = "aarch64")]
fn mul_add_neon(dst: &mut [u8], lo: &[u8; 16], hi: &[u8; 16], src: &[u8]) {
    use std::arch::aarch64::{
        vandq_u8, vdupq_n_u8, veorq_u8, vld1q_u8, vqtbl1q_u8, vshrq_n_u8, vst1q_u8,
    };
    // SAFETY: NEON is mandatory on aarch64; `lo`, `hi`, `d`, `s` are 16-byte arrays.
    unsafe {
        let mask = vdupq_n_u8(0x0F);
        let lo_v = vld1q_u8(lo.as_ptr());
        let hi_v = vld1q_u8(hi.as_ptr());
        let (dst_chunks, dst_rem) = dst.as_chunks_mut::<16>();
        let (src_chunks, src_rem) = src.as_chunks::<16>();
        for (d, s) in dst_chunks.iter_mut().zip(src_chunks) {
            let v = vld1q_u8(s.as_ptr());
            let v_lo = vandq_u8(v, mask);
            let v_hi = vshrq_n_u8(v, 4);
            let prod = veorq_u8(vqtbl1q_u8(lo_v, v_lo), vqtbl1q_u8(hi_v, v_hi));
            let acc = vld1q_u8(d.as_ptr());
            vst1q_u8(d.as_mut_ptr(), veorq_u8(acc, prod));
        }
        mul_add_scalar(dst_rem, lo, hi, src_rem);
    }
}

/// `out += c * src`, over the shorter of the two slices.
pub(crate) fn mul_add(out: &mut [u8], c: u8, src: &[u8]) {
    if c == 0 {
        return;
    }
    if c == 1 {
        xor_into(out, src);
        return;
    }
    let len = out.len().min(src.len());
    let (Some(dst), Some(src)) = (out.get_mut(..len), src.get(..len)) else { return };
    let (Some(lo), Some(hi)) = (NIBBLE_LO.get(usize::from(c)), NIBBLE_HI.get(usize::from(c)))
    else {
        return;
    };
    #[cfg(target_arch = "x86_64")]
    {
        if dst.len() >= 32 && std::arch::is_x86_feature_detected!("avx2") {
            // SAFETY: AVX2 support verified above.
            unsafe { mul_add_avx2(dst, lo, hi, src) };
            return;
        }
        if dst.len() >= 16 && std::arch::is_x86_feature_detected!("ssse3") {
            // SAFETY: SSSE3 support verified above.
            unsafe { mul_add_ssse3(dst, lo, hi, src) };
            return;
        }
    }
    #[cfg(target_arch = "aarch64")]
    {
        if dst.len() >= 16 {
            mul_add_neon(dst, lo, hi, src);
            return;
        }
    }
    mul_add_scalar(dst, lo, hi, src);
}

fn x(parity: usize) -> u8 {
    u8::try_from(MAX_MEMBERS.saturating_add(parity)).unwrap_or(u8::MAX)
}

fn y(member: usize) -> u8 {
    u8::try_from(member).unwrap_or(u8::MAX)
}

/// The coefficient of member `member` in parity `parity`.
fn coefficient(parity: usize, member: usize) -> u8 {
    inv(x(parity) ^ y(member))
}

fn length_bytes(ciphertext: &[u8]) -> [u8; 2] {
    u16::try_from(ciphertext.len()).unwrap_or(u16::MAX).to_be_bytes()
}

/// Encodes parity `parity` of `members` directly into zero-initialized `body_out`,
/// returning its 2-byte length code. `None` when the group or buffer is out of range.
pub(crate) fn encode_into(
    parity: usize,
    members: &[Vec<u8>],
    body_out: &mut [u8],
) -> Option<[u8; 2]> {
    if parity >= MAX_PARITIES || members.len() > MAX_MEMBERS {
        return None;
    }
    let mut code = [0u8; 2];
    for (member, ciphertext) in members.iter().enumerate() {
        let c = coefficient(parity, member);
        mul_add(&mut code, c, &length_bytes(ciphertext));
        mul_add(body_out, c, ciphertext);
    }
    Some(code)
}

/// Parity `parity` of `members`: its 2-byte length code and its body, as
/// long as the longest member. `None` when the group is out of range.
#[cfg(test)]
pub(crate) fn encode(parity: usize, members: &[Vec<u8>]) -> Option<([u8; 2], Vec<u8>)> {
    let longest = members.iter().map(Vec::len).max().unwrap_or(0);
    let mut body = vec![0u8; longest];
    let code = encode_into(parity, members, &mut body)?;
    Some((code, body))
}

/// One received parity of a group.
pub(crate) struct Shard<'a> {
    pub(crate) parity: usize,
    pub(crate) code: [u8; 2],
    pub(crate) body: &'a [u8],
}

/// The ciphertexts of the `missing` members (positions in the group), in
/// that order, from `received` members (position, ciphertext) and exactly
/// `missing.len()` parities of distinct positions. `None` when the inputs do
/// not fit together (a received member longer than the parity, a length
/// that does not fit): the parity was not for these members.
pub(crate) fn decode(
    parities: &[Shard<'_>],
    received: &[(usize, &[u8])],
    missing: &[usize],
) -> Option<Vec<Vec<u8>>> {
    let n = missing.len();
    if parities.len() != n || n == 0 || n > MAX_PARITIES {
        return None;
    }
    // Check bounds and distinctness via bitmasks (zero heap allocations).
    let mut seen_parities = 0u32;
    let mut xs = [0u8; MAX_PARITIES];
    for (slot, shard) in xs.iter_mut().zip(parities) {
        if shard.parity >= MAX_PARITIES {
            return None;
        }
        let bit = 1u32 << shard.parity;
        if seen_parities & bit != 0 {
            return None;
        }
        seen_parities |= bit;
        *slot = x(shard.parity);
    }
    let mut seen_members = 0u32;
    let mut ys = [0u8; MAX_PARITIES];
    for (slot, &member) in ys.iter_mut().zip(missing) {
        if member >= MAX_MEMBERS {
            return None;
        }
        let bit = 1u32 << member;
        if seen_members & bit != 0 {
            return None;
        }
        seen_members |= bit;
        *slot = y(member);
    }
    for &(member, _) in received {
        if member >= MAX_MEMBERS {
            return None;
        }
        let bit = 1u32 << member;
        if seen_members & bit != 0 {
            return None;
        }
        seen_members |= bit;
    }
    let longest = parities.iter().map(|shard| shard.body.len()).min()?;
    if received.iter().any(|(_, ciphertext)| ciphertext.len() > longest) {
        return None;
    }
    let stride = 2usize.saturating_add(longest);
    let total_residuals = n.checked_mul(stride)?;
    // What each parity holds of the missing members alone: flat buffer of `n * stride` bytes.
    let mut residuals = vec![0u8; total_residuals];
    for (shard, residual) in parities.iter().zip(residuals.chunks_exact_mut(stride)) {
        let (code_dst, body_dst) = residual.split_at_mut_checked(2)?;
        code_dst.copy_from_slice(&shard.code);
        body_dst.copy_from_slice(shard.body.get(..longest).unwrap_or_default());
        for (member, ciphertext) in received {
            let c = coefficient(shard.parity, *member);
            mul_add(code_dst, c, &length_bytes(ciphertext));
            mul_add(body_dst, c, ciphertext);
        }
    }
    let xs_slice = xs.get(..n)?;
    let ys_slice = ys.get(..n)?;
    let mut shard = vec![0u8; stride];
    let mut rebuilt = Vec::with_capacity(n);
    for (a, &y_a) in ys_slice.iter().enumerate() {
        shard.fill(0);
        for (b, (&x_b, residual)) in xs_slice.iter().zip(residuals.chunks_exact(stride)).enumerate()
        {
            mul_add(&mut shard, inverse_entry(xs_slice, ys_slice, a, b, x_b, y_a), residual);
        }
        let length = usize::from(u16::from_be_bytes([*shard.first()?, *shard.get(1)?]));
        rebuilt.push(shard.get(2..2usize.saturating_add(length))?.to_vec());
    }
    Some(rebuilt)
}

/// Entry (a, b) of the inverse of the Cauchy matrix `1 / (xs[r] + ys[c])`:
/// `(x_b + y_a) * A_b(y_a) * B_a(x_b)`, with `A_b` and `B_a` the Lagrange
/// polynomials of `xs` at `b` and of `ys` at `a`. Subtraction is addition in
/// GF(2^8).
fn inverse_entry(xs: &[u8], ys: &[u8], a: usize, b: usize, x_b: u8, y_a: u8) -> u8 {
    let others = |values: &[u8], skip: usize, at: u8| {
        values
            .iter()
            .enumerate()
            .filter(|(k, _)| *k != skip)
            .fold(1u8, |product, (_, value)| mul(product, at ^ value))
    };
    let a_b = mul(others(xs, b, y_a), inv(others(xs, b, x_b)));
    let b_a = mul(others(ys, a, x_b), inv(others(ys, a, y_a)));
    mul(x_b ^ y_a, mul(a_b, b_a))
}

#[cfg(test)]
#[path = "ultra_rs_tests.rs"]
mod tests;
