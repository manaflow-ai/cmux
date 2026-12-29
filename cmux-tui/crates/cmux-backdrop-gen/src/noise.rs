//! Seeded randomness: a SplitMix64 stream for placing things, and hashed value noise for fields.
//! Integer hashing only, so a seed draws the same picture on every machine.

/// A SplitMix64 stream: small, fast and fully determined by its seed.
#[derive(Clone, Debug)]
pub struct Rng(u64);

impl Rng {
    pub fn new(seed: u64) -> Self {
        Rng(seed ^ 0x5DEE_CE66_D1CE_4E5B)
    }

    pub fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    /// Uniform in 0..1.
    pub fn unit(&mut self) -> f32 {
        (self.next_u64() >> 40) as f32 / (1u64 << 24) as f32
    }

    /// Uniform in lo..hi.
    pub fn range(&mut self, lo: f32, hi: f32) -> f32 {
        lo + (hi - lo) * self.unit()
    }

    /// A phase, 0..2π.
    pub fn angle(&mut self) -> f32 {
        self.range(0.0, std::f32::consts::TAU)
    }

    /// One of `items`, or None when it is empty.
    pub fn pick<'a, T>(&mut self, items: &'a [T]) -> Option<&'a T> {
        let index = (self.unit() * items.len() as f32) as usize;
        items.get(index.min(items.len().saturating_sub(1)))
    }
}

#[inline(always)]
pub(crate) fn hash2_x(x: i32) -> u64 {
    (x as u32 as u64).wrapping_mul(0x9E37_79B1)
}

#[inline(always)]
pub(crate) fn hash2_y(y: i32) -> u64 {
    (y as u32 as u64).wrapping_mul(0x85EB_CA77).rotate_left(17)
}

#[inline(always)]
pub(crate) fn hash2_seed(seed: u64) -> u64 {
    seed.wrapping_mul(0xC2B2_AE3D_27D4_EB4F)
}

#[inline(always)]
pub(crate) fn hash2_mixed(x_mix: u64, y_mix: u64, seed_mix: u64) -> f32 {
    let mut h = x_mix ^ y_mix ^ seed_mix;
    h ^= h >> 33;
    h = h.wrapping_mul(0xFF51_AFD7_ED55_8CCD);
    h ^= h >> 33;
    h = h.wrapping_mul(0xC4CE_B9FE_1A85_EC53);
    h ^= h >> 33;
    (h >> 40) as f32 * (1.0 / (1u64 << 24) as f32)
}

/// A hash of a lattice point to 0..1.
#[inline]
pub fn hash2(x: i32, y: i32, seed: u64) -> f32 {
    hash2_mixed(hash2_x(x), hash2_y(y), hash2_seed(seed))
}

#[inline(always)]
fn value_seeded(x: f32, y: f32, seed_mix: u64) -> f32 {
    let (fx, fy) = (x.floor(), y.floor());
    let (ix, iy) = (fx as i32, fy as i32);
    let (tx, ty) = (x - fx, y - fy);
    let (ux, uy) = (
        tx * tx * tx * (tx * (tx * 6.0 - 15.0) + 10.0),
        ty * ty * ty * (ty * (ty * 6.0 - 15.0) + 10.0),
    );
    let x0 = hash2_x(ix);
    let x1 = hash2_x(ix.wrapping_add(1));
    let y0 = hash2_y(iy) ^ seed_mix;
    let y1 = hash2_y(iy.wrapping_add(1)) ^ seed_mix;
    let a = hash2_mixed(x0, y0, 0);
    let b = hash2_mixed(x1, y0, 0);
    let c = hash2_mixed(x0, y1, 0);
    let d = hash2_mixed(x1, y1, 0);
    let top = a + (b - a) * ux;
    let bottom = c + (d - c) * ux;
    top + (bottom - top) * uy
}

/// Smooth value noise in 0..1.
#[inline]
pub fn value(x: f32, y: f32, seed: u64) -> f32 {
    value_seeded(x, y, hash2_seed(seed))
}

/// Fractal value noise in 0..1: `octaves` layers, each twice the frequency and half the weight.
#[inline]
pub fn fbm(x: f32, y: f32, seed: u64, octaves: u32) -> f32 {
    let (mut sum, mut weight, mut total) = (0.0, 0.5, 0.0);
    let (mut px, mut py) = (x, y);
    for octave in 0..octaves {
        sum += weight
            * value_seeded(
                px,
                py,
                hash2_seed(seed.wrapping_add(u64::from(octave).wrapping_mul(0x632B_E59B))),
            );
        total += weight;
        // A rotation between octaves hides the lattice's grid.
        let (rx, ry) = (1.6 * px - 1.2 * py, 1.2 * px + 1.6 * py);
        px = rx + 3.1;
        py = ry - 1.7;
        weight *= 0.5;
    }
    if total > 0.0 { sum / total } else { 0.0 }
}

/// Precomputed 6-octave seed mixes for fast cloud FBM with exact lower-bound early exit.
#[derive(Clone, Copy)]
pub(crate) struct Fbm6Seeds([u64; 6]);

impl Fbm6Seeds {
    pub(crate) fn new(seed: u64) -> Self {
        Self([
            hash2_seed(seed),
            hash2_seed(seed.wrapping_add(0x632B_E59B)),
            hash2_seed(seed.wrapping_add(2u64.wrapping_mul(0x632B_E59B))),
            hash2_seed(seed.wrapping_add(3u64.wrapping_mul(0x632B_E59B))),
            hash2_seed(seed.wrapping_add(4u64.wrapping_mul(0x632B_E59B))),
            hash2_seed(seed.wrapping_add(5u64.wrapping_mul(0x632B_E59B))),
        ])
    }

    /// Evaluates 6-octave FBM, returning `0.0` early when it is mathematically impossible for
    /// the normalized result to exceed `min_threshold` (since every octave is in `[0.0, 1.0]`).
    #[inline]
    pub(crate) fn eval_gt(&self, x: f32, y: f32, min_threshold: f32) -> f32 {
        const TOTAL: f32 = 0.984375;
        let min_sum = min_threshold * TOTAL;
        let mut px = x;
        let mut py = y;
        let [s0, s1, s2, s3, s4, s5] = self.0;
        let mut sum = 0.5 * value_seeded(px, py, s0);
        let (rx, ry) = (1.6 * px - 1.2 * py, 1.2 * px + 1.6 * py);
        px = rx + 3.1;
        py = ry - 1.7;
        sum += 0.25 * value_seeded(px, py, s1);
        if sum + 0.234375 <= min_sum {
            return 0.0;
        }
        let (rx, ry) = (1.6 * px - 1.2 * py, 1.2 * px + 1.6 * py);
        px = rx + 3.1;
        py = ry - 1.7;
        sum += 0.125 * value_seeded(px, py, s2);
        if sum + 0.109375 <= min_sum {
            return 0.0;
        }
        let (rx, ry) = (1.6 * px - 1.2 * py, 1.2 * px + 1.6 * py);
        px = rx + 3.1;
        py = ry - 1.7;
        sum += 0.0625 * value_seeded(px, py, s3);
        if sum + 0.046875 <= min_sum {
            return 0.0;
        }
        let (rx, ry) = (1.6 * px - 1.2 * py, 1.2 * px + 1.6 * py);
        px = rx + 3.1;
        py = ry - 1.7;
        sum += 0.03125 * value_seeded(px, py, s4);
        if sum + 0.015625 <= min_sum {
            return 0.0;
        }
        let (rx, ry) = (1.6 * px - 1.2 * py, 1.2 * px + 1.6 * py);
        px = rx + 3.1;
        py = ry - 1.7;
        sum += 0.015625 * value_seeded(px, py, s5);
        sum / TOTAL
    }

    #[inline]
    pub(crate) fn eval(&self, x: f32, y: f32) -> f32 {
        const TOTAL: f32 = 0.984375;
        let mut px = x;
        let mut py = y;
        let [s0, s1, s2, s3, s4, s5] = self.0;
        let mut sum = 0.5 * value_seeded(px, py, s0);
        for &(weight, sm) in
            &[(0.25f32, s1), (0.125f32, s2), (0.0625f32, s3), (0.03125f32, s4), (0.015625f32, s5)]
        {
            let (rx, ry) = (1.6 * px - 1.2 * py, 1.2 * px + 1.6 * py);
            px = rx + 3.1;
            py = ry - 1.7;
            sum += weight * value_seeded(px, py, sm);
        }
        sum / TOTAL
    }
}

#[inline]
pub(crate) fn fbm3_seeded(x: f32, y: f32, s0: u64, s1: u64, s2: u64) -> f32 {
    let mut px = x;
    let mut py = y;
    let mut sum = 0.5 * value_seeded(px, py, s0);
    let (rx, ry) = (1.6 * px - 1.2 * py, 1.2 * px + 1.6 * py);
    px = rx + 3.1;
    py = ry - 1.7;
    sum += 0.25 * value_seeded(px, py, s1);
    let (rx, ry) = (1.6 * px - 1.2 * py, 1.2 * px + 1.6 * py);
    px = rx + 3.1;
    py = ry - 1.7;
    sum += 0.125 * value_seeded(px, py, s2);
    sum / 0.875
}

#[inline]
pub(crate) fn fbm4_seeded(x: f32, y: f32, s0: u64, s1: u64, s2: u64, s3: u64) -> f32 {
    let mut px = x;
    let mut py = y;
    let mut sum = 0.5 * value_seeded(px, py, s0);
    let (rx, ry) = (1.6 * px - 1.2 * py, 1.2 * px + 1.6 * py);
    px = rx + 3.1;
    py = ry - 1.7;
    sum += 0.25 * value_seeded(px, py, s1);
    let (rx, ry) = (1.6 * px - 1.2 * py, 1.2 * px + 1.6 * py);
    px = rx + 3.1;
    py = ry - 1.7;
    sum += 0.125 * value_seeded(px, py, s2);
    let (rx, ry) = (1.6 * px - 1.2 * py, 1.2 * px + 1.6 * py);
    px = rx + 3.1;
    py = ry - 1.7;
    sum += 0.0625 * value_seeded(px, py, s3);
    sum / 0.9375
}
