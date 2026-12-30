use std::collections::HashMap;

use super::SeqMap;

#[test]
fn seq_map_matches_hashmap_under_random_and_colliding_ops() {
    let mut map = SeqMap::<u64>::new();
    let mut oracle = HashMap::<u16, u64>::new();
    let mut rng = 0x9e37_79b9_7f4a_7c15u64;
    let mut next = || -> u64 {
        rng ^= rng << 13;
        rng ^= rng >> 7;
        rng ^= rng << 17;
        rng
    };

    // 1. Adversarial colliding keys spaced by 64 (same initial bucket modulo 64).
    for i in 0..200u16 {
        let k = i.wrapping_mul(64);
        assert_eq!(map.insert(k, u64::from(i)), oracle.insert(k, u64::from(i)));
    }
    for i in (0..200u16).step_by(2) {
        let k = i.wrapping_mul(64);
        assert_eq!(map.remove(k), oracle.remove(&k));
    }
    for i in 0..200u16 {
        let k = i.wrapping_mul(64);
        assert_eq!(map.get(k).copied(), oracle.get(&k).copied());
    }

    // 2. 40,000 randomized insert / overwrite / get_mut / remove / clear operations.
    for step in 0..40_000u64 {
        if step % 5_000 == 4_999 {
            map.clear();
            oracle.clear();
            assert_eq!(map.get(0), None);
            continue;
        }
        let op = next() % 10;
        let k = (next() & 0x0fff) as u16;
        match op {
            0..=4 => {
                let v = next();
                assert_eq!(map.insert(k, v), oracle.insert(k, v));
            }
            5..=6 => {
                let delta = next();
                if let Some(m) = map.get_mut(k) {
                    *m = m.wrapping_add(delta);
                }
                if let Some(o) = oracle.get_mut(&k) {
                    *o = o.wrapping_add(delta);
                }
                assert_eq!(map.get(k).copied(), oracle.get(&k).copied());
            }
            7..=8 => {
                assert_eq!(map.remove(k), oracle.remove(&k));
            }
            _ => {
                assert_eq!(map.get(k).copied(), oracle.get(&k).copied());
            }
        }
    }
    for k in 0..=4095u16 {
        assert_eq!(map.get(k).copied(), oracle.get(&k).copied());
    }

    // 3. Full 65,536-entry saturation & removal (exercises MAX_CAP direct-index path).
    map.clear();
    for k in 0..=u16::MAX {
        assert_eq!(map.insert(k, u64::from(k) * 3), None);
    }
    for k in (0..=u16::MAX).step_by(7) {
        assert_eq!(map.remove(k), Some(u64::from(k) * 3));
        assert_eq!(map.get(k), None);
    }
    for k in 0..=u16::MAX {
        let want = if k % 7 == 0 { None } else { Some(u64::from(k) * 3) };
        assert_eq!(map.get(k).copied(), want);
    }
}
