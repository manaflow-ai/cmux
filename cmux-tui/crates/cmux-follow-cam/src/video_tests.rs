//! Differential oracle and edge-case tests for `video::crop_plane` and `round_u8`.

use super::*;

fn taps_oracle(start: f64, len: f64, out: usize, src: usize) -> Vec<(usize, usize, f32)> {
    let last = src.saturating_sub(1) as f64;
    (0..out)
        .map(|i| {
            let s = (start + (i as f64 + 0.5) * len / out as f64 - 0.5).clamp(0.0, last);
            let a = s.floor() as usize;
            let b = (a + 1).min(src.saturating_sub(1));
            (a, b, (s - a as f64) as f32)
        })
        .collect()
}

fn crop_plane_oracle(
    src: &[u8],
    sw: usize,
    sh: usize,
    rect: Rect,
    out: &mut [u8],
    ow: usize,
    oh: usize,
) {
    if sw == 0 || sh == 0 || ow == 0 || oh == 0 || src.len() < sw * sh || out.len() < ow * oh {
        return;
    }
    let xs = taps_oracle(rect.x, rect.w, ow, sw);
    let ys = taps_oracle(rect.y, rect.h, oh, sh);
    let rows: Vec<&[u8]> = src.chunks_exact(sw).take(sh).collect();
    let px = |row: &[u8], i: usize| f32::from(row.get(i).copied().unwrap_or(0));
    for (&(ya, yb, fy), row) in ys.iter().zip(out.chunks_exact_mut(ow)) {
        let (Some(&ra), Some(&rb)) = (rows.get(ya), rows.get(yb)) else {
            continue;
        };
        for (o, &(xa, xb, fx)) in row.iter_mut().zip(&xs) {
            let top = px(ra, xa) + (px(ra, xb) - px(ra, xa)) * fx;
            let bottom = px(rb, xa) + (px(rb, xb) - px(rb, xa)) * fx;
            *o = (top + (bottom - top) * fy).round().clamp(0.0, 255.0) as u8;
        }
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
fn round_u8_matches_std_round_clamp_at_all_half_integer_boundaries() {
    for n in 0u32..=255 {
        for base in [n as f32, n as f32 + 0.5] {
            if base > 255.0 {
                continue;
            }
            let bits = base.to_bits();
            for delta in -64i32..=64i32 {
                let candidate_bits = bits.wrapping_add_signed(delta);
                let v = f32::from_bits(candidate_bits);
                if !(0.0..=255.0).contains(&v) {
                    continue;
                }
                let expected = v.round().clamp(0.0, 255.0) as u8;
                let got = round_u8(v);
                assert_eq!(got, expected, "v={v:?} bits={candidate_bits:#010x}");
            }
        }
    }
    for v in [0.0f32, -0.0, f32::MIN_POSITIVE, 0.499_999_97, 0.5, 254.5, 255.0] {
        assert_eq!(round_u8(v), v.round().clamp(0.0, 255.0) as u8, "v={v:?}");
    }
}

#[test]
fn crop_plane_bit_exact_against_oracle() {
    let cases: &[(usize, usize, Rect, usize, usize)] = &[
        // Fractional pan upscale (16:9 -> 9:16 portrait)
        (160, 90, Rect::new(43.37, 0.0, 50.625, 90.0), 90, 160),
        // Zoom-2x upscale
        (160, 90, Rect::new(61.25, 19.75, 33.75, 60.0), 90, 160),
        // Downscale
        (192, 108, Rect::new(17.5, 4.25, 121.5, 99.0), 64, 80),
        // 1:1 exact integer crop (fast copy path)
        (128, 96, Rect::new(20.0, 15.0, 64.0, 48.0), 64, 48),
        // 1:1 full identity
        (65, 41, Rect::new(0.0, 0.0, 65.0, 41.0), 65, 41),
        // 1:1 horizontal only, vertical scaled
        (100, 80, Rect::new(10.0, 5.3, 40.0, 55.2), 40, 90),
        // 1:1 vertical only, horizontal scaled
        (100, 80, Rect::new(10.7, 12.0, 55.2, 40.0), 90, 40),
        // Odd widths/heights and prime sizes (tests 4-wide tail)
        (73, 53, Rect::new(3.1, 2.7, 51.3, 39.9), 67, 49),
        // Out-of-bounds negative origin & overflowing extent (clamped edges)
        (64, 48, Rect::new(-10.5, -5.25, 80.0, 60.0), 50, 40),
        // Tiny 1x1 and single-row/single-col planes
        (1, 1, Rect::new(0.0, 0.0, 1.0, 1.0), 5, 7),
        (16, 1, Rect::new(2.3, 0.0, 10.5, 1.0), 13, 3),
        (1, 16, Rect::new(0.0, 1.7, 1.0, 12.2), 3, 13),
        // Degenerate zero-size rect
        (32, 24, Rect::new(5.5, 7.5, 0.0, 0.0), 11, 9),
        // Reversed negative-width rect
        (40, 30, Rect::new(30.0, 20.0, -15.0, -10.0), 17, 13),
    ];
    for (idx, &(sw, sh, rect, ow, oh)) in cases.iter().enumerate() {
        let src = prng_bytes(sw * sh, 0x5555 + idx as u64 * 31);
        let mut got = vec![0xAAu8; ow * oh];
        let mut exp = vec![0xAAu8; ow * oh];
        crop_plane(&src, sw, sh, rect, &mut got, ow, oh);
        crop_plane_oracle(&src, sw, sh, rect, &mut exp, ow, oh);
        assert_eq!(got, exp, "case #{idx}: {sw}x{sh} -> {ow}x{oh} rect={rect:?}");
    }
    // Degenerate guards must leave `out` untouched and not panic
    let mut untouched = [7u8; 4];
    crop_plane(&[1, 2], 4, 4, Rect::new(0.0, 0.0, 4.0, 4.0), &mut untouched, 2, 2);
    assert_eq!(untouched, [7u8; 4]);
    crop_plane(&[1, 2, 3, 4], 2, 2, Rect::new(0.0, 0.0, 2.0, 2.0), &mut untouched, 0, 2);
    assert_eq!(untouched, [7u8; 4]);
}
