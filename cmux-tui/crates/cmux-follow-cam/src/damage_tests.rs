//! Differential oracle and edge-case tests for `damage` (`thumbnail` and `FrameDiff`).

use super::*;

fn thumbnail_oracle(luma: &[u8], w: usize, h: usize, out_w: usize) -> (Vec<u8>, usize) {
    if w == 0 || h == 0 || luma.len() < w * h {
        return (Vec::new(), 0);
    }
    let (out_w, out_h) = thumbnail_size(w, h, out_w);
    let span = |i: usize, n: usize, out: usize| {
        let a = i * n / out;
        let b = ((i + 1) * n / out).max(a + 1).min(n);
        (a, b)
    };
    let columns: Vec<(usize, usize)> = (0..out_w).map(|i| span(i, w, out_w)).collect();
    let mut out = Vec::with_capacity(out_w * out_h);
    for oy in 0..out_h {
        let (ya, yb) = span(oy, h, out_h);
        for &(xa, xb) in &columns {
            let mut sum = 0u64;
            for y in ya..yb {
                let row = luma.get(y * w + xa..y * w + xb).unwrap_or_default();
                sum += row.iter().map(|&v| u64::from(v)).sum::<u64>();
            }
            let n = ((yb - ya) * (xb - xa)) as u64;
            out.push(((sum + n / 2) / n) as u8);
        }
    }
    (out, out_h)
}

struct FrameDiffOracle {
    config: DamageConfig,
    w: usize,
    h: usize,
    prev: Option<Vec<u8>>,
}

impl FrameDiffOracle {
    fn new(config: DamageConfig, w: usize, h: usize) -> Self {
        let config = DamageConfig { block: config.block.max(1), ..config };
        Self { config, w, h, prev: None }
    }

    fn push(&mut self, gray: &[u8], scale: (f64, f64)) -> Vec<Signal> {
        if self.w == 0 || self.h == 0 || gray.len() != self.w * self.h {
            self.prev = None;
            return Vec::new();
        }
        let Some(prev) = self.prev.as_mut() else {
            self.prev = Some(gray.to_vec());
            return Vec::new();
        };
        let block = self.config.block;
        let (bw, bh) = (self.w.div_ceil(block), self.h.div_ceil(block));
        let mut counts = vec![0usize; bw * bh];
        let rows = gray.chunks_exact(self.w).zip(prev.chunks_exact(self.w));
        for (y, (row, prev_row)) in rows.enumerate() {
            let brow = (y / block) * bw;
            for (x, (&now, &before)) in row.iter().zip(prev_row).enumerate() {
                if now.abs_diff(before) > self.config.pixel_threshold
                    && let Some(count) = counts.get_mut(brow + x / block)
                {
                    *count += 1;
                }
            }
        }
        prev.copy_from_slice(gray);
        let mut changed: Vec<bool> =
            counts.iter().map(|&n| n >= self.config.block_pixels.max(1)).collect();
        let total = changed.iter().filter(|&&c| c).count();
        if total == 0 {
            return Vec::new();
        }
        if total as f64 > self.config.cut_share * (bw * bh) as f64 {
            return vec![Signal::Cut];
        }
        let mut signals = Vec::new();
        let mut stack = Vec::new();
        for start in 0..changed.len() {
            if !changed.get_mut(start).is_some_and(std::mem::take) {
                continue;
            }
            stack.push(start);
            let (mut x0, mut y0, mut x1, mut y1) = (usize::MAX, usize::MAX, 0, 0);
            while let Some(i) = stack.pop() {
                let (bx, by) = (i % bw, i / bw);
                (x0, y0, x1, y1) = (x0.min(bx), y0.min(by), x1.max(bx), y1.max(by));
                for ny in by.saturating_sub(1)..=(by + 1).min(bh - 1) {
                    for nx in bx.saturating_sub(1)..=(bx + 1).min(bw - 1) {
                        let n = ny * bw + nx;
                        if changed.get_mut(n).is_some_and(std::mem::take) {
                            stack.push(n);
                        }
                    }
                }
            }
            let (px0, py0) = (x0 * block, y0 * block);
            let (px1, py1) = (((x1 + 1) * block).min(self.w), ((y1 + 1) * block).min(self.h));
            signals.push(Signal::Damage {
                x: px0 as f64 * scale.0,
                y: py0 as f64 * scale.1,
                w: (px1 - px0) as f64 * scale.0,
                h: (py1 - py0) as f64 * scale.1,
            });
        }
        signals
    }
}

fn prng_bytes(len: usize, mut seed: u64) -> Vec<u8> {
    let mut out = vec![0u8; len];
    for b in &mut out {
        seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        *b = (seed >> 56) as u8;
    }
    out
}

#[test]
fn reciprocal_div40_is_exact_for_all_divisors_up_to_65535() {
    for n in 1u32..=65_535 {
        let half = n >> 1;
        let recip = div_recip_40(n);
        for k in [0u32, 1, 2, 127, 128, 254, 255] {
            let base = k * n;
            for offset in [0u32, half.saturating_sub(1), half, n - 1] {
                let sum = base.saturating_add(offset).min(255 * n);
                let expected = ((u64::from(sum) + u64::from(n / 2)) / u64::from(n)) as u8;
                let got = rounded_div_40(sum, half, recip);
                assert_eq!(got, expected, "n={n} sum={sum}");
            }
        }
    }
}

#[test]
fn swar_count_changed_matches_scalar_exhaustively() {
    for thresh in [0u8, 1, 24, 126, 127, 128, 129, 254, 255] {
        let k_splat = swar_thresh_bias(thresh);
        // All 65,536 single-byte (a, b) pairs packed 8 at a time across lanes.
        for a in 0u8..=255 {
            let a_word = u64::from_ne_bytes([a; 8]);
            for b_base in (0u16..256).step_by(8) {
                let bs = [
                    b_base as u8,
                    (b_base + 1) as u8,
                    (b_base + 2) as u8,
                    (b_base + 3) as u8,
                    (b_base + 4) as u8,
                    (b_base + 5) as u8,
                    (b_base + 6) as u8,
                    (b_base + 7) as u8,
                ];
                let b_word = u64::from_ne_bytes(bs);
                let expected: u32 = bs.iter().map(|&b| u32::from(a.abs_diff(b) > thresh)).sum();
                let got = count_changed_u64(a_word, b_word, k_splat);
                assert_eq!(got, expected, "a={a} bs={bs:?} thresh={thresh}");
            }
        }
        // Randomized mixed-lane stress test for cross-lane borrow/carry isolation.
        let mut s = 0xDEAD_BEEF_CAFE_BABEu64 ^ u64::from(thresh);
        for _ in 0..4096 {
            s = s.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
            let aw = s;
            s = s.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
            let bw = s;
            let expected: u32 = aw
                .to_ne_bytes()
                .iter()
                .zip(bw.to_ne_bytes())
                .map(|(&a, b)| u32::from(a.abs_diff(b) > thresh))
                .sum();
            assert_eq!(count_changed_u64(aw, bw, k_splat), expected);
        }
    }
}

#[test]
fn thumbnail_bit_exact_against_oracle() {
    let cases = [
        // Exact multiples of 16 (q = 4, 6, 8, 10, 12, 16) and general uniform (q = 7)
        (64, 36, 16),
        (96, 54, 16),
        (128, 72, 16),
        (160, 90, 16),
        (192, 108, 16),
        (256, 144, 16),
        (112, 63, 16),
        // Uniform q=4,6,8,12,16 with odd/non-multiple out_w tails
        (68, 36, 17),
        (102, 54, 17),
        (114, 54, 19),
        (136, 72, 17),
        (204, 108, 17),
        (272, 144, 17),
        // Non-multiples and odd dimensions
        (144, 90, 32),
        (137, 77, 32),
        (193, 109, 32),
        (33, 22, 13),
        (17, 13, 5),
        (7, 5, 3),
        (1, 1, 1),
        (1, 50, 1),
        (50, 1, 7),
        // Identity & upscaling clamp (out_w >= w)
        (40, 25, 40),
        (40, 25, 80),
        // out_w == 0 clamps to 1
        (17, 13, 0),
    ];
    for (idx, &(w, h, out_w)) in cases.iter().enumerate() {
        for pattern in 0..3 {
            let luma = match pattern {
                0 => prng_bytes(w * h, 0x100 + idx as u64 * 17),
                1 => vec![255u8; w * h],
                _ => (0..w * h)
                    .map(|i| if (i + i / w.max(1)).is_multiple_of(2) { 0 } else { 255 })
                    .collect(),
            };
            let got = thumbnail(&luma, w, h, out_w);
            let exp = thumbnail_oracle(&luma, w, h, out_w);
            assert_eq!(got, exp, "case w={w} h={h} out_w={out_w} pattern={pattern}");
        }
    }
    // Degenerate inputs
    assert_eq!(thumbnail(&[], 0, 10, 5), (Vec::new(), 0));
    assert_eq!(thumbnail(&[], 10, 0, 5), (Vec::new(), 0));
    assert_eq!(thumbnail(&[1, 2, 3], 4, 4, 2), (Vec::new(), 0));
}

#[test]
fn frame_diff_bit_exact_against_oracle() {
    let configs = [
        DamageConfig::default(),
        DamageConfig { block: 1, pixel_threshold: 0, block_pixels: 1, cut_share: 0.5 },
        DamageConfig { block: 3, pixel_threshold: 10, block_pixels: 2, cut_share: 0.4 },
        DamageConfig { block: 7, pixel_threshold: 127, block_pixels: 3, cut_share: 0.6 },
        DamageConfig { block: 8, pixel_threshold: 128, block_pixels: 2, cut_share: 0.5 },
        DamageConfig { block: 8, pixel_threshold: 255, block_pixels: 1, cut_share: 0.5 },
        DamageConfig { block: 12, pixel_threshold: 24, block_pixels: 4, cut_share: 0.5 },
        DamageConfig { block: 16, pixel_threshold: 20, block_pixels: 2, cut_share: 0.3 },
    ];
    let dims = [(64usize, 40usize), (67, 43), (15, 11), (8, 8), (1, 1)];
    for &cfg in &configs {
        for &(w, h) in &dims {
            let mut fast = FrameDiff::new(cfg, w, h);
            let mut oracle = FrameDiffOracle::new(cfg, w, h);
            let scale = (3.5, 2.25);
            let f0 = prng_bytes(w * h, 0xAAAA);
            assert_eq!(fast.push(&f0, scale), oracle.push(&f0, scale));
            // Identical frame
            assert_eq!(fast.push(&f0, scale), oracle.push(&f0, scale));
            // Localized noisy + damaged frames
            let mut f1 = f0.clone();
            for (i, b) in f1.iter_mut().enumerate() {
                if i.is_multiple_of(5) {
                    *b = b.wrapping_add(15);
                }
            }
            for y in 0..h.min(10) {
                for x in 0..w.min(12) {
                    if let Some(p) = f1.get_mut(y * w + x) {
                        *p = p.wrapping_add(140);
                    }
                }
            }
            assert_eq!(fast.push(&f1, scale), oracle.push(&f1, scale), "cfg={cfg:?} {w}x{h}");
            // Diagonal disconnected / touching blocks
            let mut f2 = f1.clone();
            for (i, b) in f2.iter_mut().enumerate() {
                if (i / w.max(1) + i % w.max(1)).is_multiple_of(7) {
                    *b = b.wrapping_add(180);
                }
            }
            assert_eq!(fast.push(&f2, scale), oracle.push(&f2, scale), "cfg={cfg:?} {w}x{h}");
            // Wrong-size frame resets comparison, then resumes cleanly
            assert_eq!(fast.push(&[0u8; 3], scale), oracle.push(&[0u8; 3], scale));
            assert_eq!(fast.push(&f0, scale), oracle.push(&f0, scale));
            assert_eq!(fast.push(&f1, scale), oracle.push(&f1, scale));
        }
    }
}
