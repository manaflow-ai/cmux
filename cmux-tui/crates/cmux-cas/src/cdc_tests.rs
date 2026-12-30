use super::*;

fn noise(n: usize, seed: u64) -> Vec<u8> {
    let mut s = seed;
    (0..n)
        .map(|_| {
            s ^= s << 13;
            s ^= s >> 7;
            s ^= s << 17;
            s as u8
        })
        .collect()
}

#[test]
fn sizes_stay_in_bounds_and_cover_the_input() {
    let data = noise(8 << 20, 7);
    let cs = chunks(&data);
    assert_eq!(cs.iter().map(|c| c.1).sum::<usize>(), data.len());
    for (i, (_, len)) in cs.iter().enumerate() {
        assert!(*len <= MAX);
        assert!(*len >= MIN || i == cs.len() - 1);
    }
    let mean = data.len() / cs.len();
    assert!((AVG / 2..AVG * 2).contains(&mean), "mean chunk {mean}");
}

#[test]
fn an_insert_moves_only_nearby_boundaries() {
    let a = noise(4 << 20, 9);
    let mut b = a.clone();
    b.splice(1 << 20..1 << 20, noise(1000, 3));
    let ids = |d: &[u8]| -> std::collections::HashSet<[u8; 32]> {
        chunks(d).iter().map(|&(o, l)| *blake3::hash(&d[o..o + l]).as_bytes()).collect()
    };
    let (ia, ib) = (ids(&a), ids(&b));
    let new = ib.difference(&ia).count();
    assert!(new <= 3, "{new} new chunks of {}", ib.len());
}

#[test]
fn matches_naive_byte_by_byte_gear() {
    fn naive_cut(data: &[u8]) -> usize {
        let n = data.len();
        if n <= MIN {
            return n;
        }
        let end = n.min(MAX);
        let normal = end.min(AVG);
        let mut hash = 0u64;
        for (offset, &byte) in data[MIN..normal].iter().enumerate() {
            hash = (hash << 1).wrapping_add(gear_entry(byte));
            if hash & MASK_S == 0 {
                return MIN + offset + 1;
            }
        }
        for (offset, &byte) in data[normal..end].iter().enumerate() {
            hash = (hash << 1).wrapping_add(gear_entry(byte));
            if hash & MASK_L == 0 {
                return normal + offset + 1;
            }
        }
        end
    }

    let mut state = 0x1234_5678_9abc_def0u64;
    let mut data = Vec::with_capacity(512 * 1024 + 17);
    for _ in 0..(512 * 1024 + 17) {
        state = state.wrapping_mul(6364136223846793005).wrapping_add(1);
        data.push((state >> 56) as u8);
    }
    let mut at = 0usize;
    while at < data.len() {
        let slice = &data[at..];
        let got = cut(slice);
        let want = naive_cut(slice);
        assert_eq!(got, want, "cut mismatch at offset {at}");
        at += got;
    }
}
