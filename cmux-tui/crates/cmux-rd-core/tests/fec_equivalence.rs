//! Differential property-based equivalence tests for `cmux_rd_core::fec`.
//!
//! Compares the SIMD split-nibble / systematic-Cauchy-submatrix implementation
//! bit-for-bit against an independent textbook scalar reference oracle across
//! randomized `(k, m, blocks, len, drop_patterns)` and all error paths.

use cmux_rd_core::fec::{self, FecError, MAX_SHARDS};
use proptest::prelude::*;

/// Textbook scalar GF(2^8) reference implementation (polynomial 0x11d) matching
/// the original pre-optimization algorithm.
mod ref_oracle {
    use cmux_rd_core::fec::{FecError, MAX_SHARDS};

    fn mul_poly(mut a: u8, mut b: u8) -> u8 {
        let mut out = 0u8;
        for _ in 0..8 {
            if b & 1 != 0 {
                out ^= a;
            }
            let hi = a & 0x80;
            a <<= 1;
            if hi != 0 {
                a ^= 0x1d;
            }
            b >>= 1;
        }
        out
    }

    fn pow(mut base: u8, mut exp: u16) -> u8 {
        let mut out = 1u8;
        while exp > 0 {
            if exp & 1 != 0 {
                out = mul_poly(out, base);
            }
            base = mul_poly(base, base);
            exp >>= 1;
        }
        out
    }

    fn inv(a: u8) -> u8 {
        debug_assert!(a != 0);
        pow(a, 254)
    }

    fn cauchy(i: usize, j: usize, m: usize) -> u8 {
        inv((i as u8) ^ ((m + j) as u8))
    }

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
        for (i, out) in parity.iter_mut().enumerate() {
            for (j, shard) in data.iter().enumerate() {
                let c = cauchy(i, j, m);
                for (o, &b) in out.iter_mut().zip(shard.iter()) {
                    *o ^= mul_poly(c, b);
                }
            }
        }
        Ok(parity)
    }

    fn invert(matrix: &mut [Vec<u8>], k: usize) -> Option<Vec<Vec<u8>>> {
        let mut out: Vec<Vec<u8>> =
            (0..k).map(|i| (0..k).map(|j| u8::from(i == j)).collect()).collect();
        for col in 0..k {
            let pivot = (col..k).find(|&r| matrix[r][col] != 0)?;
            matrix.swap(col, pivot);
            out.swap(col, pivot);
            let scale = inv(matrix[col][col]);
            for j in 0..k {
                matrix[col][j] = mul_poly(matrix[col][j], scale);
                out[col][j] = mul_poly(out[col][j], scale);
            }
            for r in 0..k {
                if r == col || matrix[r][col] == 0 {
                    continue;
                }
                let f = matrix[r][col];
                for j in 0..k {
                    matrix[r][j] ^= mul_poly(f, matrix[col][j]);
                    out[r][j] ^= mul_poly(f, out[col][j]);
                }
            }
        }
        Some(out)
    }

    pub fn reconstruct(shards: &mut [Option<Vec<u8>>], k: usize) -> Result<(), FecError> {
        let n = shards.len();
        if k == 0 || k > n {
            return Err(FecError::BlockSize);
        }
        if shards[..k].iter().all(Option::is_some) {
            return Ok(());
        }
        if n > MAX_SHARDS {
            return Err(FecError::BlockSize);
        }
        let m = n - k;
        let present: Vec<usize> = (0..n).filter(|&i| shards[i].is_some()).take(k).collect();
        if present.len() < k {
            return Err(FecError::TooFewShards);
        }
        let len = shards[present[0]].as_ref().map_or(0, Vec::len);
        if present.iter().any(|&i| shards[i].as_ref().map_or(0, Vec::len) != len) {
            return Err(FecError::ShardLength);
        }
        let mut matrix: Vec<Vec<u8>> = present
            .iter()
            .map(|&row| {
                (0..k)
                    .map(|j| if row < k { u8::from(row == j) } else { cauchy(row - k, j, m) })
                    .collect()
            })
            .collect();
        let decode = invert(&mut matrix, k).ok_or(FecError::TooFewShards)?;
        let inputs: Vec<Vec<u8>> =
            present.iter().map(|&i| shards[i].clone().unwrap_or_default()).collect();
        for j in 0..k {
            if shards[j].is_some() {
                continue;
            }
            let mut out = vec![0u8; len];
            for (r, input) in inputs.iter().enumerate() {
                let c = decode[j][r];
                if c == 0 {
                    continue;
                }
                for (o, &b) in out.iter_mut().zip(input.iter()) {
                    *o ^= mul_poly(c, b);
                }
            }
            shards[j] = Some(out);
        }
        Ok(())
    }

    pub fn decodable_blocks(shards: &[Option<Vec<u8>>], k: usize, blocks: usize) -> bool {
        let (m, blocks) = (shards.len().saturating_sub(k), blocks.max(1));
        (0..blocks).all(|block| {
            let d: Vec<usize> = (block..k).step_by(blocks).collect();
            let p: Vec<usize> = (block..m).step_by(blocks).map(|p| k + p).collect();
            let present =
                d.iter().chain(&p).filter(|&&i| shards.get(i).is_some_and(Option::is_some)).count();
            present >= d.len()
        })
    }
}

fn synth_shards(k: usize, len: usize, seed: u64) -> Vec<Vec<u8>> {
    (0..k)
        .map(|i| {
            (0..len)
                .map(|j| {
                    let x = seed
                        .wrapping_mul(6364136223846793005)
                        .wrapping_add((i as u64).wrapping_mul(2654435761))
                        .wrapping_add((j as u64).wrapping_mul(2246822519));
                    ((x >> 24) ^ x) as u8
                })
                .collect()
        })
        .collect()
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(128))]

    #[test]
    fn encode_and_reconstruct_match_scalar_oracle_bit_for_bit(
        k in 1usize..=32,
        m in 0usize..=24,
        len in prop_oneof![
            Just(0usize),
            1usize..=67,
            Just(128usize),
            Just(257usize),
        ],
        seed in any::<u64>(),
        drop_bits in any::<u64>(),
    ) {
        let data = synth_shards(k, len, seed);
        let refs: Vec<&[u8]> = data.iter().map(Vec::as_slice).collect();

        let fast_parity = fec::encode(&refs, m);
        let ref_parity = ref_oracle::encode(&refs, m);
        prop_assert_eq!(&fast_parity, &ref_parity);

        let parity = fast_parity.expect("valid block");
        let mut fast_shards: Vec<Option<Vec<u8>>> =
            data.iter().cloned().chain(parity.iter().cloned()).map(Some).collect();
        for (i, shard) in fast_shards.iter_mut().enumerate() {
            if (drop_bits >> (i % 64)) & 1 == 1 {
                *shard = None;
            }
        }
        let mut ref_shards = fast_shards.clone();

        let fast_res = fec::reconstruct(&mut fast_shards, k);
        let ref_res = ref_oracle::reconstruct(&mut ref_shards, k);
        prop_assert_eq!(fast_res, ref_res);
        prop_assert_eq!(fast_shards, ref_shards);
    }

    #[test]
    fn interleaved_blocks_match_oracle(
        k in 1usize..=48,
        m in 0usize..=24,
        blocks in 1usize..=8,
        len in 0usize..=49,
        seed in any::<u64>(),
        drop_bits in any::<u64>(),
    ) {
        let blocks = blocks.min(k);
        let data = synth_shards(k, len, seed);
        let refs: Vec<&[u8]> = data.iter().map(Vec::as_slice).collect();
        let parity = fec::encode_blocks(&refs, m, blocks).expect("encode_blocks");

        let mut shards: Vec<Option<Vec<u8>>> =
            data.iter().cloned().chain(parity).map(Some).collect();
        for (i, shard) in shards.iter_mut().enumerate() {
            if (drop_bits >> (i % 64)) & 1 == 1 {
                *shard = None;
            }
        }
        let fast_dec = fec::decodable_blocks(&shards, k, blocks);
        let ref_dec = ref_oracle::decodable_blocks(&shards, k, blocks);
        prop_assert_eq!(fast_dec, ref_dec);

        if fast_dec {
            fec::reconstruct_blocks(&mut shards, k, blocks).expect("reconstruct_blocks");
            for (i, d) in data.iter().enumerate() {
                prop_assert_eq!(shards[i].as_ref(), Some(d));
            }
        }
    }
}

#[test]
fn large_heap_matrix_and_boundary_lengths_match_oracle() {
    // Exercises r > STACK_MATRIX_MAX_R (16), m > 16, and every SIMD alignment/tail edge.
    for &(k, m, r, len) in &[
        (32, 20, 17, 65),
        (64, 24, 20, 131),
        (128, 120, 120, 33),
        (200, 20, 1, 1200),
        (200, 20, 20, 1200),
        (230, 25, 18, 17),
    ] {
        let data = synth_shards(k, len, (k as u64) << 16 ^ (r as u64));
        let refs: Vec<&[u8]> = data.iter().map(Vec::as_slice).collect();
        let fast_parity = fec::encode(&refs, m).expect("fast encode");
        let ref_parity = ref_oracle::encode(&refs, m).expect("ref encode");
        assert_eq!(fast_parity, ref_parity, "encode mismatch for k={k} m={m} len={len}");

        let mut fast_shards: Vec<Option<Vec<u8>>> =
            data.iter().cloned().chain(fast_parity).map(Some).collect();
        // Drop `r` spread-out data shards so both present_data and missing are non-trivial.
        for q in 0..r {
            let idx = (q * k) / r;
            fast_shards[idx] = None;
        }
        let mut ref_shards = fast_shards.clone();
        fec::reconstruct(&mut fast_shards, k).expect("fast reconstruct");
        ref_oracle::reconstruct(&mut ref_shards, k).expect("ref reconstruct");
        assert_eq!(fast_shards, ref_shards, "reconstruct mismatch for k={k} m={m} r={r} len={len}");
    }
}

#[test]
fn error_precedence_matches_oracle() {
    assert_eq!(fec::encode(&[], 1), Err(FecError::BlockSize));
    let too_many: Vec<&[u8]> = vec![&[1u8; 4]; MAX_SHARDS + 1];
    assert_eq!(fec::encode(&too_many, 0), Err(FecError::BlockSize));
    assert_eq!(fec::encode(&[&[1u8; 4], &[2u8; 5]], 1), Err(FecError::ShardLength));

    // Complete data shards over MAX_SHARDS succeed without parity.
    let mut big: Vec<Option<Vec<u8>>> = (0..MAX_SHARDS + 5).map(|_| Some(vec![7u8; 4])).collect();
    assert_eq!(fec::reconstruct(&mut big, MAX_SHARDS + 5), Ok(()));

    // Incomplete over MAX_SHARDS returns BlockSize.
    big[0] = None;
    assert_eq!(fec::reconstruct(&mut big, MAX_SHARDS + 1), Err(FecError::BlockSize));

    // TooFewShards takes precedence over ShardLength.
    let mut mixed = vec![None, Some(vec![1u8; 4]), Some(vec![2u8; 5])];
    let mut ref_mixed = mixed.clone();
    assert_eq!(fec::reconstruct(&mut mixed, 3), ref_oracle::reconstruct(&mut ref_mixed, 3));

    // ShardLength when enough shards exist but lengths differ.
    let mut bad_len = vec![None, Some(vec![1u8; 4]), Some(vec![2u8; 5])];
    let mut ref_bad_len = bad_len.clone();
    assert_eq!(fec::reconstruct(&mut bad_len, 2), ref_oracle::reconstruct(&mut ref_bad_len, 2));
}
