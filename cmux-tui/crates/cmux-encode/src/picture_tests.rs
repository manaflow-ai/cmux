use super::*;

#[test]
fn a_two_core_machine_converts_on_one_thread() {
    let threads: Vec<usize> = [1, 2, 3, 4, 8, 16, 64].map(threads_for_cores).to_vec();
    assert_eq!(threads, [1, 1, 1, 2, 4, 4, 4]);
}

#[test]
fn every_thread_count_converts_the_same_picture() {
    let (w, h) = (640, 480);
    let src: Vec<u8> = (0..w * h * 4).map(|i| (i * 37 % 251) as u8).collect();
    let mut one = I420::new(w, h);
    bgrx_rect_to_i420(&src, &mut one, 0, 0, w, h, 1);
    for threads in [2, 3, 4] {
        let mut many = I420::new(w, h);
        bgrx_rect_to_i420(&src, &mut many, 0, 0, w, h, threads);
        assert_eq!(many, one, "{threads} threads");
    }
}

/// Exact original scalar i32 reference oracle for `bgrx_rect_to_i420`.
fn bgrx_rect_to_i420_oracle(src: &[u8], dst: &mut I420, x: usize, y: usize, w: usize, h: usize) {
    let (dw, cw) = (dst.width, dst.width / 2);
    for row_pair in 0..h / 2 {
        let s0_off = (row_pair * 2) * w * 4;
        let s1_off = (row_pair * 2 + 1) * w * 4;
        for col_pair in 0..w / 2 {
            let o0 = s0_off + col_pair * 8;
            let o1 = s1_off + col_pair * 8;
            let px = |off: usize| -> (i32, i32, i32) {
                let b = i32::from(src.get(off).copied().unwrap_or(0));
                let g = i32::from(src.get(off + 1).copied().unwrap_or(0));
                let r = i32::from(src.get(off + 2).copied().unwrap_or(0));
                (r, g, b)
            };
            let luma =
                |r: i32, g: i32, b: i32| (((47 * r + 157 * g + 16 * b + 128) >> 8) + 16) as u8;
            let (r00, g00, b00) = px(o0);
            let (r01, g01, b01) = px(o0 + 4);
            let (r10, g10, b10) = px(o1);
            let (r11, g11, b11) = px(o1 + 4);
            let yy0 = (y + row_pair * 2) * dw + x + col_pair * 2;
            let yy1 = (y + row_pair * 2 + 1) * dw + x + col_pair * 2;
            if let Some(s) = dst.y.get_mut(yy0..yy0 + 2) {
                s.copy_from_slice(&[luma(r00, g00, b00), luma(r01, g01, b01)]);
            }
            if let Some(s) = dst.y.get_mut(yy1..yy1 + 2) {
                s.copy_from_slice(&[luma(r10, g10, b10), luma(r11, g11, b11)]);
            }
            let r = (r00 + r01 + r10 + r11 + 2) >> 2;
            let g = (g00 + g01 + g10 + g11 + 2) >> 2;
            let bl = (b00 + b01 + b10 + b11 + 2) >> 2;
            let c_idx = (y / 2 + row_pair) * cw + (x / 2 + col_pair);
            if let Some(u) = dst.u.get_mut(c_idx) {
                *u = (((-26 * r - 86 * g + 112 * bl + 128) >> 8) + 128) as u8;
            }
            if let Some(v) = dst.v.get_mut(c_idx) {
                *v = (((112 * r - 102 * g - 10 * bl + 128) >> 8) + 128) as u8;
            }
        }
    }
}

#[test]
fn bgrx_rect_to_i420_bit_exact_swar_vs_oracle() {
    // Test every non-multiple-of-8 even width, sub-rect placement, and extreme pixel values.
    let cases: [(usize, usize, usize, usize, usize, usize); 9] = [
        (32, 16, 0, 0, 0, 0),
        (32, 16, 0, 0, 2, 2),
        (32, 16, 2, 2, 6, 4),
        (32, 16, 4, 4, 8, 6),
        (32, 16, 6, 2, 10, 8),
        (32, 16, 2, 4, 14, 10),
        (32, 16, 0, 0, 18, 12),
        (64, 32, 10, 6, 30, 22),
        (640, 480, 0, 0, 640, 480),
    ];
    for (dw, dh, x, y, w, h) in cases {
        let mut src = vec![0u8; w * h * 4];
        let mut seed = 0x9e37_79b9_7f4a_7c15u64 ^ ((w as u64) << 16) ^ (h as u64);
        for (i, b) in src.iter_mut().enumerate() {
            // Mix extreme 0/255 values on the first row with pseudo-random full-range values.
            *b = if i < 64 {
                if (i & 1) == 0 { 0 } else { 255 }
            } else {
                seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                (seed >> 33) as u8
            };
        }
        let mut got1 = I420::new(dw, dh);
        let mut got4 = I420::new(dw, dh);
        let mut want = I420::new(dw, dh);
        bgrx_rect_to_i420(&src, &mut got1, x, y, w, h, 1);
        bgrx_rect_to_i420(&src, &mut got4, x, y, w, h, 4);
        bgrx_rect_to_i420_oracle(&src, &mut want, x, y, w, h);
        assert_eq!(got1, want, "1t mismatch for {dw}x{dh} rect ({x},{y}) {w}x{h}");
        assert_eq!(got4, want, "4t mismatch for {dw}x{dh} rect ({x},{y}) {w}x{h}");
    }
}
