#[doc(hidden)]
pub mod w34_bench_ops {
    use super::*;
    use std::hint::black_box;
    use std::time::Instant;

    pub fn rs_encode(members: &[Vec<u8>], k: u8, m: u8) -> Vec<Vec<u8>> {
        let group = Group {
            index: [1, 2, 3, 4],
            first: 100,
            ciphertexts: members.to_vec(),
            priority: None,
        };
        rs_parity_datagrams(&group, k, m, None, usize::MAX)
    }

    pub fn xor_encode(members: &[Vec<u8>], k: u8, m: u8) -> Vec<Vec<u8>> {
        let group = Group {
            index: [1, 2, 3, 4],
            first: 100,
            ciphertexts: members.to_vec(),
            priority: None,
        };
        parity_datagrams(&group, k, m)
    }

    pub fn xor_rebuild_whole(members: &[Vec<u8>], iters: usize) -> (f64, u64) {
        let parities = xor_encode(members, 8, 2);
        let mut kept = Kept::default();
        for (i, c) in members.iter().enumerate() {
            kept.keep([1, 2, 3, 4], 100 + i as u64, c);
        }
        let parity = parse_parity(&parities[0]).expect("parity");
        let start = Instant::now();
        let mut ck = 0u64;
        for _ in 0..iters {
            let res = kept.rebuild(&parity);
            if matches!(res, Rebuild::Whole) {
                ck = ck.wrapping_add(1);
            }
            black_box(res);
        }
        (start.elapsed().as_secs_f64() * 1e3, ck)
    }

    pub fn xor_rebuild_1lost(members: &[Vec<u8>], iters: usize) -> (f64, u64) {
        let parities = xor_encode(members, 8, 2);
        let mut kept = Kept::default();
        for (i, c) in members.iter().enumerate() {
            if i != 2 {
                kept.keep([1, 2, 3, 4], 100 + i as u64, c);
            }
        }
        let parity = parse_parity(&parities[0]).expect("parity");
        let start = Instant::now();
        let mut ck = 0u64;
        for _ in 0..iters {
            let res = kept.rebuild(&parity);
            if let Rebuild::Done(d) = &res {
                ck = ck
                    .wrapping_add(d.len() as u64)
                    .wrapping_add(u64::from(*d.last().unwrap_or(&0)));
            }
            black_box(res);
        }
        (start.elapsed().as_secs_f64() * 1e3, ck)
    }

    pub fn kept_keep_steady(members: &[Vec<u8>], iters: usize) -> (f64, u64) {
        let mut kept = Kept::default();
        for i in 0..300u64 {
            kept.keep([1, 2, 3, 4], i, &members[(i as usize) % members.len()]);
        }
        let start = Instant::now();
        for i in 0..iters {
            kept.keep([1, 2, 3, 4], 300 + i as u64, &members[i % members.len()]);
        }
        let elapsed = start.elapsed().as_secs_f64() * 1e3;
        let ck = kept.kept.len() as u64;
        (elapsed, ck)
    }
}
