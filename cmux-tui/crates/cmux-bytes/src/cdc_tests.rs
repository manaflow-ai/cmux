use super::*;

fn noise(n: usize, seed: u64) -> Vec<u8> {
    let mut x = seed;
    (0..n)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x as u8
        })
        .collect()
}

#[test]
fn an_insert_keeps_later_chunks() {
    let c = Chunker::new(8192);
    let a = noise(1 << 20, 7);
    let mut b = a.clone();
    b.splice(1000..1000, [1, 2, 3, 4, 5]);
    let ha: std::collections::HashSet<_> =
        c.chunks(&a).iter().map(|(o, l)| a[*o..o + l].to_vec()).collect();
    let shared = c.chunks(&b).iter().filter(|(o, l)| ha.contains(&b[*o..o + l])).count();
    assert!(shared + 2 >= c.chunks(&b).len(), "{shared} of {}", c.chunks(&b).len());
}

#[test]
fn sizes_are_bounded_and_cover() {
    let c = Chunker::new(16384);
    let a = noise(3 << 20, 3);
    let chunks = c.chunks(&a);
    assert_eq!(chunks.iter().map(|(_, l)| l).sum::<usize>(), a.len());
    assert!(chunks[..chunks.len() - 1].iter().all(|(_, l)| *l >= 4096 && *l <= 65536));
    let avg = a.len() / chunks.len();
    assert!((8192..=32768).contains(&avg), "avg {avg}");
}

#[test]
fn matches_naive_byte_by_byte_gear() {
    fn naive_cut(c: &Chunker, data: &[u8]) -> usize {
        let n = data.len();
        if n <= c.min {
            return n;
        }
        let end = n.min(c.max);
        let normal = end.min(c.avg);
        let mut hash = 0u64;
        let mut i = c.min;
        for &b in &data[c.min..normal] {
            hash = (hash << 1).wrapping_add(gear(b));
            i += 1;
            if hash & c.mask_small == 0 {
                return i;
            }
        }
        for &b in &data[normal..end] {
            hash = (hash << 1).wrapping_add(gear(b));
            i += 1;
            if hash & c.mask_large == 0 {
                return i;
            }
        }
        end
    }

    let data = noise(256 * 1024 + 13, 0x9e37_79b9);
    for avg in [1024, 4096, 8192, 16384, 32768] {
        let c = Chunker::new(avg);
        let mut at = 0usize;
        while at < data.len() {
            let slice = &data[at..];
            let got = c.cut(slice);
            let want = naive_cut(&c, slice);
            assert_eq!(got, want, "mismatch at avg={avg} offset={at}");
            at += got;
        }
    }
}
