//! Release microbenchmark harness for `cmux-follow-cam` hot paths.
//!
//! Run on the CI fleet with:
//! `CARGO_BUILD_JOBS=4 CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 cargo test -p cmux-follow-cam --lib --release bench_follow_cam -- --ignored --nocapture`

use std::hint::black_box;
use std::time::Instant;

use crate::damage::{DamageConfig, FrameDiff, thumbnail};
use crate::video::crop_plane;
use crate::{Rect, Signal};

const RUNS: usize = 7;

fn fnv1a(mut h: u64, bytes: &[u8]) -> u64 {
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0000_0100_0000_01B3);
    }
    h
}

fn fnv1a_signals(mut h: u64, signals: &[Signal]) -> u64 {
    h = fnv1a(h, &(signals.len() as u64).to_le_bytes());
    for s in signals {
        match *s {
            Signal::Damage { x, y, w, h: sh } => {
                h = fnv1a(h, &[1]);
                h = fnv1a(h, &x.to_bits().to_le_bytes());
                h = fnv1a(h, &y.to_bits().to_le_bytes());
                h = fnv1a(h, &w.to_bits().to_le_bytes());
                h = fnv1a(h, &sh.to_bits().to_le_bytes());
            }
            Signal::Cut => {
                h = fnv1a(h, &[2]);
            }
            _ => {
                h = fnv1a(h, &[3]);
            }
        }
    }
    h
}

fn make_luma(w: usize, h: usize, seed: u64) -> Vec<u8> {
    let mut s = seed ^ 0x9E37_79B9_7F4A_7C15;
    let mut out = vec![0u8; w * h];
    for (y, row) in out.chunks_exact_mut(w).enumerate() {
        for (x, px) in row.iter_mut().enumerate() {
            s = s.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
            let grad = ((x * 255 / w.max(1)) ^ (y * 255 / h.max(1))) as u8;
            *px = grad.wrapping_add((s >> 56) as u8 & 0x1F);
        }
    }
    out
}

fn bench_case<F: FnMut()>(name: &str, iters: usize, chk: u64, mut f: F) {
    // Warmup
    f();
    let mut times_us = Vec::with_capacity(RUNS);
    for _ in 0..RUNS {
        let t0 = Instant::now();
        for _ in 0..iters {
            f();
        }
        let elapsed_us = t0.elapsed().as_secs_f64() * 1e6;
        times_us.push(elapsed_us / iters as f64);
    }
    times_us.sort_by(|a, b| a.total_cmp(b));
    let median = times_us.get(RUNS / 2).copied().unwrap_or(0.0);
    let min = times_us.first().copied().unwrap_or(0.0);
    let mean = times_us.iter().sum::<f64>() / RUNS as f64;
    println!(
        "BENCH {name:<36} median={median:9.2} us  min={min:9.2} us  mean={mean:9.2} us  chk={chk:016x}"
    );
}

#[test]
#[ignore = "release microbenchmark; run with --release -- --ignored --nocapture"]
fn bench_follow_cam() {
    // 1. thumbnail benchmarks
    for (name, w, h, out_w, iters) in [
        ("thumbnail_1080p_to_320", 1920usize, 1080usize, 320usize, 50usize),
        ("thumbnail_1440p_to_320", 2560, 1440, 320, 30),
        ("thumbnail_4k_to_320", 3840, 2160, 320, 15),
        ("thumbnail_1440x900_to_320", 1440, 900, 320, 50),
    ] {
        let luma = make_luma(w, h, 0x1111);
        let (t0, th0) = thumbnail(&luma, w, h, out_w);
        let chk = fnv1a(fnv1a(0xcbf2_9ce4_8422_2325, &(th0 as u64).to_le_bytes()), &t0);
        bench_case(name, iters, chk, || {
            let res = thumbnail(black_box(&luma), w, h, out_w);
            black_box(res);
        });
    }

    // 2. FrameDiff::push benchmarks
    {
        let (w, h) = (320usize, 180usize);
        let scale = (8.0, 8.0);
        let base = make_luma(w, h, 0x2222);

        // Static identical frames
        let mut diff_static = FrameDiff::new(DamageConfig::default(), w, h);
        diff_static.push(&base, scale);
        let chk_static = fnv1a_signals(0xcbf2_9ce4_8422_2325, &diff_static.push(&base, scale));
        bench_case("frame_diff_static_320x180", 1000, chk_static, || {
            let sigs = diff_static.push(black_box(&base), scale);
            black_box(sigs);
        });

        // Realistic video noise (+/- 7) + localized typing box alternating
        let mut noisy_a = base.clone();
        let mut noisy_b = base.clone();
        for (i, (a, b)) in noisy_a.iter_mut().zip(noisy_b.iter_mut()).enumerate() {
            let jitter = ((i.wrapping_mul(37) ^ (i >> 3)) & 15) as i16 - 7;
            *a = (i16::from(*a) + jitter).clamp(0, 255) as u8;
            *b = (i16::from(*b) - jitter).clamp(0, 255) as u8;
        }
        for y in 90..102 {
            for x in 200..228 {
                if let Some(p) = noisy_b.get_mut(y * w + x) {
                    *p = p.wrapping_add(110);
                }
            }
        }
        let mut diff_noise = FrameDiff::new(DamageConfig::default(), w, h);
        diff_noise.push(&noisy_a, scale);
        let s1 = diff_noise.push(&noisy_b, scale);
        let s2 = diff_noise.push(&noisy_a, scale);
        let chk_noise = fnv1a_signals(fnv1a_signals(0xcbf2_9ce4_8422_2325, &s1), &s2);
        let mut flip = false;
        bench_case("frame_diff_noise_typing_320x180", 400, chk_noise, || {
            flip = !flip;
            let frame = if flip { &noisy_b } else { &noisy_a };
            let sigs = diff_noise.push(black_box(frame), scale);
            black_box(sigs);
        });

        // High motion (~35% blocks changing)
        let mut motion_b = base.clone();
        for y in 20..120 {
            for x in 40..240 {
                if let Some(p) = motion_b.get_mut(y * w + x) {
                    *p = p.wrapping_add(90);
                }
            }
        }
        let mut diff_motion = FrameDiff::new(DamageConfig::default(), w, h);
        diff_motion.push(&base, scale);
        let m1 = diff_motion.push(&motion_b, scale);
        let m2 = diff_motion.push(&base, scale);
        let chk_motion = fnv1a_signals(fnv1a_signals(0xcbf2_9ce4_8422_2325, &m1), &m2);
        let mut flip2 = false;
        bench_case("frame_diff_high_motion_320x180", 400, chk_motion, || {
            flip2 = !flip2;
            let frame = if flip2 { &motion_b } else { &base };
            let sigs = diff_motion.push(black_box(frame), scale);
            black_box(sigs);
        });

        // Non-default block=12
        let cfg12 = DamageConfig { block: 12, ..DamageConfig::default() };
        let mut diff_b12 = FrameDiff::new(cfg12, w, h);
        diff_b12.push(&noisy_a, scale);
        let b1 = diff_b12.push(&noisy_b, scale);
        let b2 = diff_b12.push(&noisy_a, scale);
        let chk_b12 = fnv1a_signals(fnv1a_signals(0xcbf2_9ce4_8422_2325, &b1), &b2);
        let mut flip3 = false;
        bench_case("frame_diff_block12_noise_320x180", 400, chk_b12, || {
            flip3 = !flip3;
            let frame = if flip3 { &noisy_b } else { &noisy_a };
            let sigs = diff_b12.push(black_box(frame), scale);
            black_box(sigs);
        });
    }

    // 3. crop_plane benchmarks
    {
        let src_1080 = make_luma(1920, 1080, 0x3333);
        let src_1440 = make_luma(2560, 1440, 0x4444);
        let src_4k = make_luma(3840, 2160, 0x5555);
        let mut out_tall = vec![0u8; 1080 * 1920];
        let mut out_sq = vec![0u8; 1080 * 1080];

        let r_pan = Rect::new(656.37, 0.0, 607.5, 1080.0);
        crop_plane(&src_1080, 1920, 1080, r_pan, &mut out_tall, 1080, 1920);
        let chk_pan = fnv1a(0xcbf2_9ce4_8422_2325, &out_tall);
        bench_case("crop_plane_1080p_to_1080x1920", 10, chk_pan, || {
            crop_plane(
                black_box(&src_1080),
                1920,
                1080,
                black_box(r_pan),
                black_box(&mut out_tall),
                1080,
                1920,
            );
        });

        let r_zoom2 = Rect::new(1112.25, 315.75, 405.0, 720.0);
        crop_plane(&src_1440, 2560, 1440, r_zoom2, &mut out_tall, 1080, 1920);
        let chk_zoom2 = fnv1a(0xcbf2_9ce4_8422_2325, &out_tall);
        bench_case("crop_plane_1440p_zoom2_1080x1920", 10, chk_zoom2, || {
            crop_plane(
                black_box(&src_1440),
                2560,
                1440,
                black_box(r_zoom2),
                black_box(&mut out_tall),
                1080,
                1920,
            );
        });

        let r_4k = Rect::new(1312.5, 0.0, 1215.0, 2160.0);
        crop_plane(&src_4k, 3840, 2160, r_4k, &mut out_tall, 1080, 1920);
        let chk_4k = fnv1a(0xcbf2_9ce4_8422_2325, &out_tall);
        bench_case("crop_plane_4k_down_1080x1920", 10, chk_4k, || {
            crop_plane(
                black_box(&src_4k),
                3840,
                2160,
                black_box(r_4k),
                black_box(&mut out_tall),
                1080,
                1920,
            );
        });

        let r_1to1 = Rect::new(740.0, 180.0, 1080.0, 1080.0);
        crop_plane(&src_1440, 2560, 1440, r_1to1, &mut out_sq, 1080, 1080);
        let chk_1to1 = fnv1a(0xcbf2_9ce4_8422_2325, &out_sq);
        bench_case("crop_plane_1440p_1to1_1080x1080", 30, chk_1to1, || {
            crop_plane(
                black_box(&src_1440),
                2560,
                1440,
                black_box(r_1to1),
                black_box(&mut out_sq),
                1080,
                1080,
            );
        });
    }
}
