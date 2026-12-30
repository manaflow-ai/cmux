//! Systematic Reed-Solomon erasure code over GF(2^8) with a Cauchy parity
//! matrix. Any `k` of the `k + m` shards of a frame rebuild its `k` data
//! shards, because every square submatrix of `[I; C]` with a Cauchy `C` is
//! invertible.
//!
//! Performance architecture:
//! - Hardware GF(2^8) affine instructions (`vgf2p8affineqb` on x86_64 AVX-512+GFNI /
//!   AVX2+GFNI, 4 parity rows fused per source load) and split-nibble SIMD shuffles
//!   (`vpshufb` on AVX2/SSSE3, `vqtbl1q_u8` on aarch64 NEON) live in [`crate::fec_simd`],
//!   with runtime SIMD feature dispatch hoisted once per encode/decode call.
//! - Small P-frames (`k <= 32`, `m <= 8`) assemble slice references on the stack with zero
//!   heap allocations; large keyframes use dense borrowed slice tables for optimal prefetch
//!   locality across 4-row fused parity strips.
//! - Systematic Cauchy submatrix reduction in [`reconstruct`] inverts only the `r x r`
//!   missing-data submatrix (`O(r^3)` instead of `O(k^3)`), computes decode coefficients with
//!   SIMD on stack buffers, and borrows present shards directly so zero input shards are cloned.
//! - [`decodable_blocks`] counts shard presence purely arithmetically with zero allocations.

#[cfg(target_arch = "aarch64")]
use crate::fec_simd::gf_mul_add_2_neon;
#[cfg(target_arch = "x86_64")]
use crate::fec_simd::{
    CpuTier, detect_cpu_tier, encode_refs_avx2, encode_refs_avx2_gfni, encode_refs_avx512_gfni,
    gf_mul_add_tier,
};
use crate::fec_simd::{cauchy, gf_mul_add, gf_scale_in_place, inv, mul};

/// Most shards (data plus parity) in one block.
pub const MAX_SHARDS: usize = 255;

/// Inline stack matrix threshold for `r x r` Gauss-Jordan inversion (`16 x 16 = 256` bytes).
const STACK_MATRIX_MAX_R: usize = 16;

/// Small-frame stack threshold for zero-allocation slice ref assembly (covers typical P-frames).
const STACK_DATA_REFS: usize = 32;
const STACK_PARITY_REFS: usize = 8;

#[inline]
fn block_shard_count(total: usize, block: usize, blocks: usize) -> usize {
    if block < total {
        total.wrapping_sub(1).wrapping_sub(block).checked_div(blocks).unwrap_or(0).wrapping_add(1)
    } else {
        0
    }
}

/// Encodes one contiguous parity block (`data` -> `parity_out`) using the best runtime SIMD tier.
fn encode_block_refs(data: &[&[u8]], parity_out: &mut [&mut [u8]]) {
    let m = parity_out.len();
    #[cfg(target_arch = "x86_64")]
    {
        let simd = detect_cpu_tier();
        match simd {
            CpuTier::Avx512Gfni => {
                // SAFETY: `simd` was detected above, and all slices share equal length.
                unsafe { encode_refs_avx512_gfni(data, parity_out) };
            }
            CpuTier::Avx2Gfni => {
                // SAFETY: `simd` was detected above, and all slices share equal length.
                unsafe { encode_refs_avx2_gfni(data, parity_out) };
            }
            CpuTier::Avx2 => {
                // SAFETY: `simd` was detected above, and all slices share equal length.
                unsafe { encode_refs_avx2(data, parity_out) };
            }
            CpuTier::Ssse3 | CpuTier::Scalar => {
                for (i, out) in parity_out.iter_mut().enumerate() {
                    for (j, &shard) in data.iter().enumerate() {
                        gf_mul_add_tier(out, shard, cauchy(i, j, m), simd);
                    }
                }
            }
        }
    }
    #[cfg(target_arch = "aarch64")]
    {
        let mut row = 0usize;
        while let Some(pair) = parity_out.get_mut(row..row.wrapping_add(2)) {
            let [o0, o1] = pair else { break };
            for (j, &shard) in data.iter().enumerate() {
                gf_mul_add_2_neon(
                    o0,
                    o1,
                    shard,
                    cauchy(row, j, m),
                    cauchy(row.wrapping_add(1), j, m),
                );
            }
            row = row.wrapping_add(2);
        }
        if let Some(out) = parity_out.get_mut(row) {
            for (j, &shard) in data.iter().enumerate() {
                gf_mul_add(out, shard, cauchy(row, j, m));
            }
        }
    }
    #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
    {
        for (i, out) in parity_out.iter_mut().enumerate() {
            for (j, &shard) in data.iter().enumerate() {
                gf_mul_add(out, shard, cauchy(i, j, m));
            }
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
    if k == 0 || k.saturating_add(m) > MAX_SHARDS {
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
    let mut parity_refs: Vec<&mut [u8]> = parity.iter_mut().map(Vec::as_mut_slice).collect();
    encode_block_refs(data, &mut parity_refs);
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
    let m = n.wrapping_sub(k);

    // Partition data shards into present and missing, and pick the first `r` present parity
    // shards — all on the stack (`n <= 255`, so every index fits in `u8`, 0 heap allocs).
    let mut missing = [0u8; MAX_SHARDS];
    let mut r = 0usize;
    let mut present_data = [0u8; MAX_SHARDS];
    let mut present_data_len = 0usize;
    for (j, shard) in shards[..k].iter().enumerate() {
        if shard.is_some() {
            present_data[present_data_len] = j.to_le_bytes()[0];
            present_data_len = present_data_len.wrapping_add(1);
        } else {
            missing[r] = j.to_le_bytes()[0];
            r = r.wrapping_add(1);
        }
    }
    let mut used_parity = [0u8; MAX_SHARDS];
    let mut used_parity_len = 0usize;
    for (offset, shard) in shards[k..n].iter().enumerate() {
        if shard.is_some() {
            used_parity[used_parity_len] = offset.to_le_bytes()[0];
            used_parity_len = used_parity_len.wrapping_add(1);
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
        k.wrapping_add(usize::from(used_parity[0]))
    };
    let len = shards[first_idx].as_ref().map_or(0, Vec::len);
    for &d in &present_data[..present_data_len] {
        if shards[usize::from(d)].as_ref().map_or(0, Vec::len) != len {
            return Err(FecError::ShardLength);
        }
    }
    for &p in &used_parity[..r] {
        if shards[k.wrapping_add(usize::from(p))].as_ref().map_or(0, Vec::len) != len {
            return Err(FecError::ShardLength);
        }
    }

    #[cfg(target_arch = "x86_64")]
    let simd = detect_cpu_tier();
    let mul_add = |dst: &mut [u8], src: &[u8], coeff: u8| {
        #[cfg(target_arch = "x86_64")]
        gf_mul_add_tier(dst, src, coeff, simd);
        #[cfg(not(target_arch = "x86_64"))]
        gf_mul_add(dst, src, coeff);
    };

    // Fast path for single-shard loss (`r == 1`): O(1) inversion, 0 extra buffers,
    // 1 output allocation total, zero cloning of present shards.
    if r == 1 {
        let m0 = usize::from(missing[0]);
        let p0 = usize::from(used_parity[0]);
        let scale = inv(cauchy(p0, m0, m));
        let mut out = vec![0u8; len];
        if len > 0 {
            if let Some(parity_shard) = shards[k.wrapping_add(p0)].as_deref() {
                mul_add(&mut out, parity_shard, scale);
            }
            for &d in &present_data[..present_data_len] {
                let d_idx = usize::from(d);
                if let Some(data_shard) = shards[d_idx].as_deref() {
                    mul_add(&mut out, data_shard, mul(scale, cauchy(p0, d_idx, m)));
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
    let sz = r.wrapping_mul(r);
    let (mat, mat_inv): (&mut [u8], &mut [u8]) = if r <= STACK_MATRIX_MAX_R {
        (&mut stack_mat[..sz], &mut stack_inv[..sz])
    } else {
        heap_mat = vec![0u8; sz];
        heap_inv = vec![0u8; sz];
        (&mut heap_mat, &mut heap_inv)
    };
    for (i, &p) in used_parity.iter().enumerate().take(r) {
        let p_row = usize::from(p);
        let row_base = i.wrapping_mul(r);
        for (q, &m_idx) in missing.iter().enumerate().take(r) {
            mat[row_base.wrapping_add(q)] = cauchy(p_row, usize::from(m_idx), m);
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
        let cp_len = r.wrapping_mul(present_data_len);
        let c_present: &mut [u8] = if r <= STACK_MATRIX_MAX_R {
            &mut stack_c_present[..cp_len]
        } else {
            heap_c_present = vec![0u8; cp_len];
            &mut heap_c_present
        };
        if present_data_len > 0 {
            for (i, &up) in used_parity.iter().enumerate().take(r) {
                let p_row = usize::from(up);
                let start = i.wrapping_mul(present_data_len);
                let row_slice = &mut c_present[start..start.wrapping_add(present_data_len)];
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
            let inv_start = q.wrapping_mul(r);
            let inv_row = &mat_inv[inv_start..inv_start.wrapping_add(r)];
            if present_data_len > 0 {
                let coeffs = &mut data_coeffs[..present_data_len];
                coeffs.fill(0);
                for (i, &w) in inv_row.iter().enumerate() {
                    if w != 0 {
                        let c_start = i.wrapping_mul(present_data_len);
                        let c_row = &c_present[c_start..c_start.wrapping_add(present_data_len)];
                        mul_add(coeffs, c_row, w);
                    }
                }
                for (&d, &coeff) in present_data[..present_data_len].iter().zip(coeffs.iter()) {
                    if coeff != 0
                        && let Some(data_shard) = shards[usize::from(d)].as_deref()
                    {
                        mul_add(out, data_shard, coeff);
                    }
                }
            }
            for (&p, &coeff) in used_parity[..r].iter().zip(inv_row.iter()) {
                if coeff != 0
                    && let Some(parity_shard) = shards[k.wrapping_add(usize::from(p))].as_deref()
                {
                    mul_add(out, parity_shard, coeff);
                }
            }
        }
    }

    for (q, out) in rebuilt.into_iter().enumerate() {
        shards[usize::from(missing[q])] = Some(out);
    }
    Ok(())
}

/// Computes `m = parity_dgs.len()` interleaved parity shards directly into
/// caller-owned zeroed datagram buffers at `header_len..`.
pub(crate) fn encode_blocks_into_datagrams(
    data_dgs: &[Vec<u8>],
    parity_dgs: &mut [Vec<u8>],
    header_len: usize,
    blocks: usize,
) -> Result<(), FecError> {
    let k = data_dgs.len();
    let m = parity_dgs.len();
    let blocks = blocks.max(1);
    if k == 0 || blocks > k {
        return Err(FecError::BlockSize);
    }
    let Some(first) = data_dgs.first().and_then(|d| d.get(header_len..)) else {
        return Err(FecError::ShardLength);
    };
    let len = first.len();
    let dg_len = header_len.saturating_add(len);
    if data_dgs.iter().any(|d| d.len() != dg_len) || parity_dgs.iter().any(|p| p.len() != dg_len) {
        return Err(FecError::ShardLength);
    }
    if m == 0 {
        return Ok(());
    }

    if blocks == 1 {
        if k.saturating_add(m) > MAX_SHARDS {
            return Err(FecError::BlockSize);
        }
        if len == 0 {
            return Ok(());
        }
        // Small P-frame stack path: zero heap allocations for slice ref arrays.
        if k <= STACK_DATA_REFS && m <= STACK_PARITY_REFS {
            let mut stack_d: [&[u8]; STACK_DATA_REFS] = [&[]; STACK_DATA_REFS];
            let mut d_len = 0usize;
            for dg in data_dgs {
                if let Some(s) = dg.get(header_len..)
                    && let Some(slot) = stack_d.get_mut(d_len)
                {
                    *slot = s;
                    d_len = d_len.wrapping_add(1);
                }
            }
            let mut stack_p: [&mut [u8]; STACK_PARITY_REFS] = Default::default();
            let mut p_len = 0usize;
            for dg in parity_dgs.iter_mut() {
                if let Some(s) = dg.get_mut(header_len..)
                    && let Some(slot) = stack_p.get_mut(p_len)
                {
                    *slot = s;
                    p_len = p_len.wrapping_add(1);
                }
            }
            if let (Some(d_slice), Some(p_slice)) = (stack_d.get(..d_len), stack_p.get_mut(..p_len))
            {
                encode_block_refs(d_slice, p_slice);
            }
            return Ok(());
        }
        let mut d_refs: Vec<&[u8]> = Vec::with_capacity(k);
        for dg in data_dgs {
            if let Some(s) = dg.get(header_len..) {
                d_refs.push(s);
            }
        }
        let mut p_refs: Vec<&mut [u8]> = Vec::with_capacity(m);
        for dg in parity_dgs.iter_mut() {
            if let Some(s) = dg.get_mut(header_len..) {
                p_refs.push(s);
            }
        }
        encode_block_refs(&d_refs, &mut p_refs);
        return Ok(());
    }

    #[cfg(target_arch = "x86_64")]
    let simd = detect_cpu_tier();
    for block in 0..blocks {
        let block_k = block_shard_count(k, block, blocks);
        let block_m = block_shard_count(m, block, blocks);
        if block_k == 0 || block_k.saturating_add(block_m) > MAX_SHARDS {
            return Err(FecError::BlockSize);
        }
        if block_m == 0 || len == 0 {
            continue;
        }
        for (i, p_idx) in (block..m).step_by(blocks).enumerate() {
            let Some(out) = parity_dgs.get_mut(p_idx).and_then(|p| p.get_mut(header_len..)) else {
                continue;
            };
            for (j, d_idx) in (block..k).step_by(blocks).enumerate() {
                if let Some(shard) = data_dgs.get(d_idx).and_then(|d| d.get(header_len..)) {
                    #[cfg(target_arch = "x86_64")]
                    gf_mul_add_tier(out, shard, cauchy(i, j, block_m), simd);
                    #[cfg(not(target_arch = "x86_64"))]
                    gf_mul_add(out, shard, cauchy(i, j, block_m));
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
    let mut refs: Vec<&[u8]> =
        Vec::with_capacity(k.checked_div(blocks).unwrap_or(0).saturating_add(1));
    for block in 0..blocks {
        refs.clear();
        for i in (block..k).step_by(blocks) {
            if let Some(&shard) = data.get(i) {
                refs.push(shard);
            }
        }
        let block_m = block_shard_count(m, block, blocks);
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
        let needed = block_shard_count(k, block, blocks);
        let data_present = (block..k)
            .step_by(blocks)
            .filter(|&i| shards.get(i).is_some_and(Option::is_some))
            .count();
        if data_present >= needed {
            return true;
        }
        let parity_present = (block..m)
            .step_by(blocks)
            .filter(|&p| shards.get(k.saturating_add(p)).is_some_and(Option::is_some))
            .count();
        data_present.saturating_add(parity_present) >= needed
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
        let block_k = block_shard_count(k, block, blocks);
        order.clear();
        order.extend((block..k).step_by(blocks));
        order.extend((block..m).step_by(blocks).map(|p| k.saturating_add(p)));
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
        out[i.wrapping_mul(r).wrapping_add(i)] = 1;
    }
    for col in 0..r {
        let Some(pivot) = (col..r).find(|&row| matrix[row.wrapping_mul(r).wrapping_add(col)] != 0)
        else {
            return false;
        };
        if pivot != col {
            let (a, b) = (col.wrapping_mul(r), pivot.wrapping_mul(r));
            for j in 0..r {
                matrix.swap(a.wrapping_add(j), b.wrapping_add(j));
                out.swap(a.wrapping_add(j), b.wrapping_add(j));
            }
        }
        let col_row = col.wrapping_mul(r);
        let col_end = col_row.wrapping_add(r);
        let scale = inv(matrix[col_row.wrapping_add(col)]);
        if scale != 1 {
            gf_scale_in_place(&mut matrix[col_row.wrapping_add(col)..col_end], scale);
            gf_scale_in_place(&mut out[col_row..col_end], scale);
        }
        for row in 0..r {
            if row == col {
                continue;
            }
            let row_base = row.wrapping_mul(r);
            let row_end = row_base.wrapping_add(r);
            let f = matrix[row_base.wrapping_add(col)];
            if f == 0 {
                continue;
            }
            // Split slices so pivot row and target row are disjoint borrows.
            if row < col {
                let (head, tail) = matrix.split_at_mut(col_row);
                gf_mul_add(&mut head[row_base.wrapping_add(col)..row_end], &tail[col..r], f);
                let (o_head, o_tail) = out.split_at_mut(col_row);
                gf_mul_add(&mut o_head[row_base..row_end], &o_tail[..r], f);
            } else {
                let (head, tail) = matrix.split_at_mut(row_base);
                gf_mul_add(&mut tail[col..r], &head[col_row.wrapping_add(col)..col_end], f);
                let (o_head, o_tail) = out.split_at_mut(row_base);
                gf_mul_add(&mut o_tail[..r], &o_head[col_row..col_end], f);
            }
        }
    }
    true
}
