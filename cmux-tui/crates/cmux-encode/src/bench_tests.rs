//! Release microbenchmarks for `cmux-encode` hot paths.
//!
//! Run with:
//! `CARGO_BUILD_JOBS=4 CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 cargo test --release -p cmux-encode --lib bench_tests -- --ignored --nocapture`

use std::hint::black_box;
use std::time::Instant;

use crate::color::{MATRIX_BT709, Matrix, SCREEN, Vui, Yuv, i420_to_bgrx, parse_sps, sps_vui};
use crate::h264_profile::sps_verdict;
use crate::{Codec, I420, annexb_nals, bgrx_rect_to_i420};

const RUNS: usize = 7;

fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

fn fill_pattern(buf: &mut [u8], mut seed: u64) {
    for b in buf.iter_mut() {
        seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        *b = (seed >> 33) as u8;
    }
}

fn measure(name: &str, iters: usize, checksum: u64, mut f: impl FnMut()) {
    // Warmup
    for _ in 0..2 {
        f();
    }
    let mut times_ns = [0u128; RUNS];
    for slot in &mut times_ns {
        let t0 = Instant::now();
        for _ in 0..iters {
            f();
        }
        *slot = t0.elapsed().as_nanos();
    }
    times_ns.sort_unstable();
    let min_ns = times_ns[0] as f64 / iters as f64;
    let med_ns = times_ns[RUNS / 2] as f64 / iters as f64;
    let max_ns = times_ns[RUNS - 1] as f64 / iters as f64;
    println!(
        "BENCH {name:<36} median={med_ns:10.1} ns  min={min_ns:10.1} ns  max={max_ns:10.1} ns  checksum={checksum:016x}"
    );
}

#[derive(Default)]
struct BitWriter(Vec<bool>);
impl BitWriter {
    fn put(&mut self, v: u32, n: u32) {
        for i in (0..n).rev() {
            self.0.push((v >> i) & 1 == 1);
        }
    }
    fn ue(&mut self, v: u32) {
        let bits = 32 - (v + 1).leading_zeros();
        self.put(0, bits - 1);
        self.put(v + 1, bits);
    }
    fn nal(&self) -> Vec<u8> {
        let mut bits = self.0.clone();
        bits.push(true);
        while !bits.len().is_multiple_of(8) {
            bits.push(false);
        }
        let mut out = vec![0x67];
        out.extend(bits.chunks(8).map(|c| c.iter().fold(0u8, |a, &b| (a << 1) | u8::from(b))));
        out
    }
}

fn make_sps_nal(vui: Vui) -> Vec<u8> {
    let mut w = BitWriter::default();
    w.put(66, 8);
    w.put(0xc0, 8);
    w.put(31, 8);
    w.ue(0);
    w.ue(0);
    w.ue(2);
    w.ue(1);
    w.put(0, 1);
    w.ue(119);
    w.ue(67);
    w.put(1, 1);
    w.put(1, 1);
    w.put(0, 1);
    w.put(1, 1); // vui_parameters_present_flag
    w.put(0, 1);
    w.put(0, 1);
    w.put(1, 1);
    w.put(5, 3);
    w.put(u32::from(vui.full_range), 1);
    w.put(1, 1);
    w.put(vui.primaries.into(), 8);
    w.put(vui.transfer.into(), 8);
    w.put(vui.matrix.into(), 8);
    w.put(0, 6);
    w.nal()
}

fn make_h264_payload(len: usize, seed: u64) -> Vec<u8> {
    let mut raw = vec![0u8; len];
    fill_pattern(&mut raw, seed);
    // Avoid accidental start codes inside payload (as real H.264 emulation prevention does).
    let mut out = Vec::with_capacity(len + len / 256);
    let mut zeros = 0u32;
    for b in raw {
        if zeros >= 2 && b <= 3 {
            out.push(3);
            zeros = 0;
        }
        out.push(b);
        zeros = if b == 0 { zeros + 1 } else { 0 };
    }
    out
}

#[test]
#[ignore = "benchmark; run in release with --ignored --nocapture"]
fn run_all_benchmarks() {
    let (w, h) = (1920usize, 1080usize);

    // 1. i420_to_bgrx (1080p BT.709 video range, padded strides & packed strides)
    let (sy, su, sv) = (w + 64, w / 2 + 32, w / 2 + 32);
    let mut y_plane = vec![0u8; sy * h];
    let mut u_plane = vec![0u8; su * (h / 2)];
    let mut v_plane = vec![0u8; sv * (h / 2)];
    fill_pattern(&mut y_plane, 0x1111_2222_3333_4444);
    fill_pattern(&mut u_plane, 0x5555_6666_7777_8888);
    fill_pattern(&mut v_plane, 0x9999_aaaa_bbbb_cccc);
    let mut bgrx_out = vec![0u8; w * h * 4];

    i420_to_bgrx(&y_plane, &u_plane, &v_plane, (sy, su, sv), w, h, Yuv::SCREEN, &mut bgrx_out);
    let csum_i420_bt709 = fnv1a64(&bgrx_out);
    measure("i420_to_bgrx_1080p_bt709_vid", 20, csum_i420_bt709, || {
        i420_to_bgrx(
            black_box(&y_plane),
            black_box(&u_plane),
            black_box(&v_plane),
            black_box((sy, su, sv)),
            w,
            h,
            Yuv::SCREEN,
            black_box(&mut bgrx_out),
        );
    });

    let yuv_bt601_full = Yuv { matrix: Matrix::Bt601, full_range: true };
    i420_to_bgrx(&y_plane, &u_plane, &v_plane, (sy, su, sv), w, h, yuv_bt601_full, &mut bgrx_out);
    let csum_i420_bt601 = fnv1a64(&bgrx_out);
    measure("i420_to_bgrx_1080p_bt601_full", 20, csum_i420_bt601, || {
        i420_to_bgrx(
            black_box(&y_plane),
            black_box(&u_plane),
            black_box(&v_plane),
            black_box((sy, su, sv)),
            w,
            h,
            yuv_bt601_full,
            black_box(&mut bgrx_out),
        );
    });

    // 2. bgrx_rect_to_i420 (1080p 1-thread, 1080p 4-thread, and 256x256 dirty rect)
    let mut bgrx_src = vec![0u8; w * h * 4];
    fill_pattern(&mut bgrx_src, 0xdead_beef_cafe_babe);
    let mut pic = I420::new(w, h);

    bgrx_rect_to_i420(&bgrx_src, &mut pic, 0, 0, w, h, 1);
    let csum_bgrx_1080p =
        fnv1a64(&pic.y) ^ fnv1a64(&pic.u).rotate_left(17) ^ fnv1a64(&pic.v).rotate_left(31);
    measure("bgrx_to_i420_1080p_1t", 20, csum_bgrx_1080p, || {
        bgrx_rect_to_i420(black_box(&bgrx_src), black_box(&mut pic), 0, 0, w, h, 1);
    });

    let mut pic4 = I420::new(w, h);
    bgrx_rect_to_i420(&bgrx_src, &mut pic4, 0, 0, w, h, 4);
    let csum_bgrx_1080p_4t =
        fnv1a64(&pic4.y) ^ fnv1a64(&pic4.u).rotate_left(17) ^ fnv1a64(&pic4.v).rotate_left(31);
    assert_eq!(csum_bgrx_1080p, csum_bgrx_1080p_4t);
    measure("bgrx_to_i420_1080p_4t", 20, csum_bgrx_1080p_4t, || {
        bgrx_rect_to_i420(black_box(&bgrx_src), black_box(&mut pic4), 0, 0, w, h, 4);
    });

    let (rw, rh) = (256usize, 256usize);
    let mut rect_src = vec![0u8; rw * rh * 4];
    fill_pattern(&mut rect_src, 0x1234_5678_9abc_def0);
    let mut pic_rect = I420::new(w, h);
    bgrx_rect_to_i420(&rect_src, &mut pic_rect, 128, 128, rw, rh, 1);
    let csum_rect = fnv1a64(&pic_rect.y)
        ^ fnv1a64(&pic_rect.u).rotate_left(17)
        ^ fnv1a64(&pic_rect.v).rotate_left(31);
    measure("bgrx_to_i420_256x256_rect", 200, csum_rect, || {
        bgrx_rect_to_i420(black_box(&rect_src), black_box(&mut pic_rect), 128, 128, rw, rh, 1);
    });

    // 3. Annex-B / H.264 NAL scanning, is_keyframe, sps_vui, parse_sps, sps_verdict
    let sps_nal = make_sps_nal(Vui { matrix: MATRIX_BT709, ..SCREEN });
    let idr_payload = make_h264_payload(256 * 1024, 0xaaaa_1111);
    let p_payload = make_h264_payload(64 * 1024, 0xbbbb_2222);

    let mut keyframe_au = Vec::with_capacity(sps_nal.len() + idr_payload.len() + 32);
    keyframe_au.extend_from_slice(&[0, 0, 0, 1]);
    keyframe_au.extend_from_slice(&sps_nal);
    keyframe_au.extend_from_slice(&[0, 0, 0, 1, 0x68, 0xce, 0x3c, 0x80]);
    keyframe_au.extend_from_slice(&[0, 0, 0, 1, 0x65]);
    keyframe_au.extend_from_slice(&idr_payload);

    let mut pframe_au = Vec::with_capacity(p_payload.len() + 16);
    pframe_au.extend_from_slice(&[0, 0, 0, 1, 0x41]);
    pframe_au.extend_from_slice(&p_payload);

    let mut csum_nals = 0u64;
    for nal in annexb_nals(&keyframe_au) {
        csum_nals = csum_nals.wrapping_mul(31).wrapping_add(nal.len() as u64);
        csum_nals ^= u64::from(nal.first().copied().unwrap_or(0));
    }
    measure("annexb_nals_256k_keyframe", 2000, csum_nals, || {
        let mut acc = 0usize;
        for nal in annexb_nals(black_box(&keyframe_au)) {
            acc = acc.wrapping_add(nal.len());
        }
        black_box(acc);
    });

    let csum_idr = u64::from(Codec::H264.is_keyframe(&keyframe_au));
    assert_eq!(csum_idr, 1);
    measure("h264_is_keyframe_256k_idr", 2000, csum_idr, || {
        black_box(Codec::H264.is_keyframe(black_box(&keyframe_au)));
    });

    let csum_p = u64::from(Codec::H264.is_keyframe(&pframe_au));
    assert_eq!(csum_p, 0);
    measure("h264_is_keyframe_64k_pframe", 2000, csum_p, || {
        black_box(Codec::H264.is_keyframe(black_box(&pframe_au)));
    });

    let vui_kf = sps_vui(&keyframe_au);
    assert_eq!(vui_kf, Some(SCREEN));
    measure("sps_vui_256k_keyframe", 2000, 1, || {
        black_box(sps_vui(black_box(&keyframe_au)));
    });

    let vui_pf = sps_vui(&pframe_au);
    assert_eq!(vui_pf, None);
    measure("sps_vui_64k_pframe", 2000, 0, || {
        black_box(sps_vui(black_box(&pframe_au)));
    });

    let verdict_kf = sps_verdict(&keyframe_au);
    assert_eq!(verdict_kf, Some(Ok(())));
    measure("sps_verdict_256k_keyframe", 2000, 1, || {
        black_box(sps_verdict(black_box(&keyframe_au)));
    });

    let parsed = parse_sps(&sps_nal);
    assert_eq!(parsed, Some(SCREEN));
    measure("parse_sps_only", 50_000, 1, || {
        black_box(parse_sps(black_box(&sps_nal)));
    });
}
