use super::*;

/// A `n`x`n` RGB image of black and white: a 1 px checkerboard, or alternating rows.
pub(crate) fn pattern(n: u32, checker: bool) -> Vec<u8> {
    let mut out = Vec::with_capacity((n * n * 3) as usize);
    for y in 0..n {
        for x in 0..n {
            let on = if checker { (x + y) % 2 == 0 } else { y % 2 == 0 };
            out.extend([if on { 255 } else { 0 }; 3]);
        }
    }
    out
}

/// Verbatim reference implementation of the original `Downscaler` algorithm used as a bit-exact
/// oracle for testing and same-process before/after benchmarking.
mod reference {
    use std::sync::OnceLock;

    use super::decode;

    fn orig_to_linear_table() -> &'static [u16; 256] {
        static TABLE: OnceLock<[u16; 256]> = OnceLock::new();
        TABLE.get_or_init(|| {
            let mut table = [0u16; 256];
            for (code, linear) in table.iter_mut().enumerate() {
                *linear = (decode(code as f64 / 255.0) * 65535.0).round() as u16;
            }
            table
        })
    }

    fn orig_to_srgb_table() -> &'static [u8] {
        static TABLE: OnceLock<Box<[u8]>> = OnceLock::new();
        TABLE.get_or_init(|| {
            let mut table = vec![255u8; 65536].into_boxed_slice();
            let mut start = 0usize;
            for code in 0..255u8 {
                let end = (decode((f64::from(code) + 0.5) / 255.0) * 65535.0).ceil() as usize;
                let end = end.clamp(start, table.len());
                if let Some(run) = table.get_mut(start..end) {
                    run.fill(code);
                }
                start = end;
            }
            table
        })
    }

    fn orig_to_srgb(linear: u16) -> u8 {
        orig_to_srgb_table().get(usize::from(linear)).copied().unwrap_or(255)
    }

    #[derive(Clone, Copy)]
    struct Span {
        first: usize,
        w0: u64,
        w1: u64,
    }

    fn span(i: u64, input: u64, output: u64) -> Span {
        let (start, end) = (i * output, (i + 1) * output);
        let first = start / input;
        let boundary = (first + 1) * input;
        if end <= boundary {
            Span { first: first as usize, w0: output, w1: 0 }
        } else {
            Span { first: first as usize, w0: boundary - start, w1: end - boundary }
        }
    }

    pub struct RefDownscaler {
        in_w: u64,
        in_h: u64,
        out_h: u64,
        alpha: bool,
        columns: Vec<Span>,
        across: Vec<[u64; 4]>,
        current: Vec<[u64; 4]>,
        next: Vec<[u64; 4]>,
        row: u64,
        out_row: u64,
        out: Vec<u8>,
    }

    impl RefDownscaler {
        pub fn new(in_w: u32, in_h: u32, out_w: u32, out_h: u32, alpha: bool) -> Self {
            let (in_w, in_h) = (u64::from(in_w.max(1)), u64::from(in_h.max(1)));
            let out_w = u64::from(out_w).clamp(1, in_w);
            let out_h = u64::from(out_h).clamp(1, in_h);
            let columns = (0..in_w).map(|x| span(x, in_w, out_w)).collect();
            let channels = if alpha { 4 } else { 3 };
            Self {
                in_w,
                in_h,
                out_h,
                alpha,
                columns,
                across: vec![[0; 4]; out_w as usize],
                current: vec![[0; 4]; out_w as usize],
                next: vec![[0; 4]; out_w as usize],
                row: 0,
                out_row: 0,
                out: Vec::with_capacity((out_w * out_h) as usize * channels),
            }
        }

        pub fn push_row(&mut self, pixels: impl IntoIterator<Item = [u8; 4]>) {
            if self.row >= self.in_h {
                return;
            }
            let table = orig_to_linear_table();
            let lin = |code: u8| u64::from(table.get(usize::from(code)).copied().unwrap_or(0));
            let across = &mut self.across;
            for (column, [r, g, b, a]) in self.columns.iter().zip(pixels) {
                if a == 0 {
                    continue;
                }
                let a = u64::from(a);
                let px = [lin(r) * a, lin(g) * a, lin(b) * a, a];
                if let Some(sum) = across.get_mut(column.first) {
                    for (s, v) in sum.iter_mut().zip(px) {
                        *s += v * column.w0;
                    }
                }
                if column.w1 > 0
                    && let Some(sum) = across.get_mut(column.first + 1)
                {
                    for (s, v) in sum.iter_mut().zip(px) {
                        *s += v * column.w1;
                    }
                }
            }
            let rows = span(self.row, self.in_h, self.out_h);
            for ((sum, current), next) in
                across.iter_mut().zip(self.current.iter_mut()).zip(self.next.iter_mut())
            {
                for ((s, c), n) in sum.iter_mut().zip(current.iter_mut()).zip(next.iter_mut()) {
                    *c += *s * rows.w0;
                    *n += *s * rows.w1;
                }
                *sum = [0; 4];
            }
            self.row += 1;
            if self.row * self.out_h >= (self.out_row + 1) * self.in_h {
                self.emit();
            }
        }

        fn emit(&mut self) {
            if self.out_row >= self.out_h {
                return;
            }
            let total = self.in_w * self.in_h;
            for &[r, g, b, weight] in &self.current {
                for channel in [r, g, b] {
                    let linear = (channel + weight / 2).checked_div(weight).unwrap_or(0);
                    self.out.push(orig_to_srgb(linear.min(65535) as u16));
                }
                if self.alpha {
                    self.out.push((weight / total).min(255) as u8);
                }
            }
            std::mem::swap(&mut self.current, &mut self.next);
            self.next.iter_mut().for_each(|sum| *sum = [0; 4]);
            self.out_row += 1;
        }

        pub fn finish(mut self) -> Vec<u8> {
            while self.out_row < self.out_h {
                self.emit();
            }
            self.out
        }
    }

    pub fn downscale(
        pixels: &[u8],
        channels: usize,
        w: u32,
        h: u32,
        out_w: u32,
        out_h: u32,
    ) -> Vec<u8> {
        let alpha = channels == 4;
        let mut scaler = RefDownscaler::new(w, h, out_w, out_h, alpha);
        let stride = w as usize * channels;
        if stride == 0 {
            return scaler.finish();
        }
        for row in pixels.chunks_exact(stride).take(h as usize) {
            scaler.push_row(row.chunks_exact(channels).map(|px| match px {
                [r, g, b] => [*r, *g, *b, 255],
                [r, g, b, a] => [*r, *g, *b, *a],
                [g] => [*g, *g, *g, 255],
                [g, a] => [*g, *g, *g, *a],
                _ => [0, 0, 0, 0],
            }));
        }
        scaler.finish()
    }

    pub fn expected_to_linear(code: u8) -> u16 {
        (decode(f64::from(code) / 255.0) * 65535.0).round() as u16
    }
}

fn synth_pixels(w: u32, h: u32, channels: usize, alpha_mode: u8) -> Vec<u8> {
    let n = (w as usize) * (h as usize);
    let mut out = Vec::with_capacity(n * channels);
    let mut seed = 0x9e37_79b9_u32;
    let mut next_u8 = || -> u8 {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        seed as u8
    };
    for i in 0..n {
        match channels {
            1 => out.push(next_u8()),
            2 => {
                out.push(next_u8());
                let a = match alpha_mode {
                    0 => 255,
                    1 => next_u8(),
                    _ => {
                        if i % 7 == 0 {
                            0
                        } else if i % 3 == 0 {
                            128
                        } else {
                            255
                        }
                    }
                };
                out.push(a);
            }
            3 => {
                out.push(next_u8());
                out.push(next_u8());
                out.push(next_u8());
            }
            4 => {
                out.push(next_u8());
                out.push(next_u8());
                out.push(next_u8());
                let a = match alpha_mode {
                    0 => 255,
                    1 => next_u8(),
                    _ => {
                        if i % 7 == 0 {
                            0
                        } else if i % 3 == 0 {
                            128
                        } else {
                            255
                        }
                    }
                };
                out.push(a);
            }
            _ => unreachable!(),
        }
    }
    out
}

#[test]
fn const_to_linear_table_matches_exact_srgb_decode() {
    for code in 0..=255u8 {
        assert_eq!(
            to_linear(code),
            reference::expected_to_linear(code),
            "TO_LINEAR mismatch at code {code}"
        );
    }
}

#[test]
fn every_srgb_code_survives_the_round_trip() {
    for code in 0..=255u8 {
        assert_eq!(to_srgb(to_linear(code)), code, "code {code}");
    }
    assert_eq!((to_linear(0), to_linear(255)), (0, 65535));
    assert_eq!((to_srgb(0), to_srgb(65535)), (0, 255));
}

#[test]
fn fast_div_matches_exact_integer_division_across_boundary_cases() {
    let denoms = [
        1u64,
        2,
        3,
        4,
        5,
        7,
        8,
        9,
        15,
        16,
        17,
        255,
        256,
        334,
        334 * 3044,
        255 * 334 * 3044,
        120 * 120,
        255 * 120 * 120,
        2503 * 1709,
        (1u64 << 32) - 1,
        1u64 << 32,
        (1u64 << 45) + 12345,
        (1u64 << 46) - 1,
        1u64 << 46,
    ];
    for d in denoms {
        let fd = FastDiv::new(d);
        for q in [0u64, 1, 2, 127, 128, 255, 32767, 32768, 65534, 65535] {
            for rem in [0u64, 1, d / 2, d.saturating_sub(1)] {
                if let Some(num) = q.checked_mul(d).and_then(|v| v.checked_add(rem)) {
                    assert_eq!(fd.div(num), num / d, "FastDiv mismatch for num={num}, d={d}");
                    if d < FastDiv::MAX_FAST_DENOM && q <= 65535 {
                        let inv = 1.0 / (d as f64);
                        assert_eq!(
                            div_with_inv(num, d, inv),
                            num / d,
                            "div_with_inv mismatch for num={num}, d={d}"
                        );
                    }
                }
            }
        }
    }
}

/// The detector for the class: averaging sRGB code values gives 127 or 128 here, half
/// the light gives 188 ("What every coder should know about gamma").
#[test]
fn black_and_white_detail_averages_to_half_the_light_not_half_the_code() {
    for checker in [true, false] {
        for factor in [2u32, 4, 8] {
            let n = 96;
            let out = downscale(&pattern(n, checker), 3, n, n, n / factor, n / factor);
            assert_eq!(out.len(), ((n / factor) * (n / factor) * 3) as usize);
            for v in out {
                assert!((187..=188).contains(&v), "checker {checker} {factor}x gave {v}");
            }
        }
    }
}

#[test]
fn flat_colours_and_hard_edges_stay_exact() {
    // Every code, flat, comes back as itself.
    for code in 0..=255u8 {
        let px = [code, 255 - code, code / 2];
        let src: Vec<u8> = px.iter().copied().cycle().take(8 * 8 * 3).collect();
        let out = downscale(&src, 3, 8, 8, 3, 3);
        assert!(out.chunks_exact(3).all(|p| p == px), "{px:?} -> {out:?}");
    }
    // Left half red, right half blue: the edges keep their colour.
    let (w, h) = (40, 30);
    let src: Vec<u8> =
        (0..w * h).flat_map(|i| if i % w < w / 2 { [255, 0, 0] } else { [0, 0, 255] }).collect();
    let out = downscale(&src, 3, w, h, 15, 11);
    assert_eq!(out.get(..3), Some(&[255, 0, 0][..]));
    assert_eq!(out.get(out.len().saturating_sub(3)..), Some(&[0, 0, 255][..]));
}

#[test]
fn a_transparent_pixel_does_not_tint_the_opaque_one_it_is_averaged_with() {
    let out = downscale(&[255, 0, 0, 255, 0, 0, 255, 0], 4, 2, 1, 1, 1);
    assert_eq!(out, [255, 0, 0, 127]);
    // All transparent: transparent black.
    assert_eq!(downscale(&[9, 9, 9, 0, 9, 9, 9, 0], 4, 2, 1, 1, 1), [0, 0, 0, 0]);
}

#[test]
fn a_fractional_ratio_weighs_each_input_pixel_by_the_area_it_covers() {
    // Three columns, black, white, black, into two: each output pixel is two thirds
    // black and one third white, in light.
    let src = [0, 0, 0, 255, 255, 255, 0, 0, 0];
    let want = to_srgb(65535 / 3);
    assert_eq!(downscale(&src, 3, 3, 1, 2, 1), [want, want, want, want, want, want]);
}

#[test]
fn sizes_fit_the_edge_and_never_grow() {
    assert_eq!(fit(4000, 3000, 1568), (1568, 1176));
    assert_eq!(fit(640, 480, 1568), (640, 480));
    assert_eq!(fit(10_000, 1, 100), (100, 1));
    let scaler = Downscaler::new(10, 10, 20, 0, false);
    assert_eq!(scaler.output_size(), (10, 1));
}

#[test]
fn bit_exact_equivalence_across_dimensions_channels_and_alpha_modes() {
    let shapes = [
        (1u32, 1u32, 1u32, 1u32),
        (2, 2, 1, 1),
        (3, 3, 2, 2),
        (4, 4, 2, 2),
        (5, 7, 3, 2),
        (7, 5, 7, 5),     // 1:1 identity
        (8, 6, 8, 3),     // identity X, 2x Y
        (8, 6, 4, 6),     // 2x X, identity Y
        (12, 9, 4, 3),    // 3x integer
        (16, 16, 4, 4),   // 4x integer
        (17, 13, 5, 4),   // coprime
        (23, 19, 11, 7),  // coprime
        (37, 29, 13, 17), // fractional
        (64, 48, 25, 19),
        (100, 75, 33, 21),
        (120, 80, 49, 31),
        (10, 10, 20, 0), // clamped output dims
        (0, 0, 4, 4),    // zero input dims
    ];
    for &(w, h, ow, oh) in &shapes {
        for channels in [1usize, 2, 3, 4] {
            for alpha_mode in [0u8, 1, 2] {
                let src = synth_pixels(w, h, channels, alpha_mode);
                let got = downscale(&src, channels, w, h, ow, oh);
                let want = reference::downscale(&src, channels, w, h, ow, oh);
                assert_eq!(
                    got, want,
                    "downscale mismatch for {w}x{h}->{ow}x{oh} ch={channels} alpha_mode={alpha_mode}"
                );
            }
        }
    }
}

#[test]
fn bit_exact_streaming_mixed_opaque_transparent_short_and_extra_rows() {
    // Mixes opaque rows, translucent rows, all-transparent rows, short rows, extra pixels,
    // and missing trailing rows across Identity, Integer, and General XPlans.
    let cases = [
        (10u32, 10u32, 10u32, 10u32), // Identity
        (12, 10, 6, 5),               // Integer(2)
        (15, 12, 5, 4),               // Integer(3)
        (23, 19, 9, 7),               // General fractional
        (17, 13, 7, 5),               // General coprime
    ];
    for &(w, h, ow, oh) in &cases {
        for alpha in [false, true] {
            let mut fast = Downscaler::new(w, h, ow, oh, alpha);
            let mut oracle = reference::RefDownscaler::new(w, h, ow, oh, alpha);
            let mut seed = 0x1234_5678_u32 ^ w ^ (h << 8);
            let mut next_u8 = || -> u8 {
                seed ^= seed << 13;
                seed ^= seed >> 17;
                seed ^= seed << 5;
                seed as u8
            };
            // Push fewer rows on one pass, extra rows on another: test both h-2 and h+3.
            for row_idx in 0..h.saturating_sub(1) {
                let row_len = match row_idx % 5 {
                    0 => w as usize,       // exact opaque
                    1 => (w as usize) / 2, // short row
                    2 => (w as usize) + 4, // extra pixels (must be ignored)
                    3 => 0,                // empty row
                    _ => w as usize,       // mixed alpha
                };
                let row: Vec<[u8; 4]> = (0..row_len)
                    .map(|col| {
                        let a = match row_idx % 5 {
                            0 => 255,
                            2 if col % 4 == 0 => 0,
                            4 => {
                                if col % 3 == 0 {
                                    0
                                } else if col % 2 == 0 {
                                    next_u8()
                                } else {
                                    255
                                }
                            }
                            _ => 255,
                        };
                        [next_u8(), next_u8(), next_u8(), a]
                    })
                    .collect();
                fast.push_row(row.iter().copied());
                oracle.push_row(row.iter().copied());
            }
            assert_eq!(
                fast.finish(),
                oracle.finish(),
                "streaming mismatch (missing last row) for {w}x{h}->{ow}x{oh} alpha={alpha}"
            );

            // Also test extra rows past `in_h` and opaque -> non-opaque -> opaque transitions.
            let mut fast2 = Downscaler::new(w, h, ow, oh, alpha);
            let mut oracle2 = reference::RefDownscaler::new(w, h, ow, oh, alpha);
            for row_idx in 0..(h + 3) {
                let row: Vec<[u8; 4]> = (0..w)
                    .map(|col| {
                        let a = if row_idx % 3 == 1 && col == w / 2 {
                            120
                        } else if row_idx % 4 == 2 && col == 0 {
                            0
                        } else {
                            255
                        };
                        [next_u8(), next_u8(), next_u8(), a]
                    })
                    .collect();
                fast2.push_row(row.iter().copied());
                oracle2.push_row(row.iter().copied());
            }
            assert_eq!(
                fast2.finish(),
                oracle2.finish(),
                "streaming mismatch (extra rows + mixed alpha) for {w}x{h}->{ow}x{oh} alpha={alpha}"
            );
        }
    }
}

#[test]
fn bit_exact_short_byte_slices_on_typed_row_pushers() {
    let (w, h, ow, oh) = (17, 13, 7, 5);
    let mut fast = Downscaler::new(w, h, ow, oh, true);
    let mut oracle = reference::RefDownscaler::new(w, h, ow, oh, true);
    // Short RGB slice (only 5 pixels instead of 17)
    let short_rgb = vec![200u8; 5 * 3 + 1];
    fast.push_rgb_row(&short_rgb);
    oracle.push_row(short_rgb.as_chunks::<3>().0.iter().map(|&[r, g, b]| [r, g, b, 255]));
    // Short RGBA slice
    let short_rgba = vec![120u8; 6 * 4 + 2];
    fast.push_rgba_row(&short_rgba);
    oracle.push_row(short_rgba.as_chunks::<4>().0.iter().copied());
    // Short gray slice
    let short_gray = vec![180u8; 4];
    fast.push_gray_row(&short_gray);
    oracle.push_row(short_gray.iter().map(|&g| [g, g, g, 255]));
    // Short gray+alpha slice
    let short_ga = vec![90u8; 7 * 2 + 1];
    fast.push_gray_alpha_row(&short_ga);
    oracle.push_row(short_ga.as_chunks::<2>().0.iter().map(|&[g, a]| [g, g, g, a]));
    // Full opaque RGBA row after non-opaque rows
    let full_rgba: Vec<u8> = (0..w).flat_map(|i| [(i * 13) as u8, 100, 200, 255]).collect();
    for _ in 4..h {
        fast.push_rgba_row(&full_rgba);
        oracle.push_row(full_rgba.as_chunks::<4>().0.iter().copied());
    }
    assert_eq!(fast.finish(), oracle.finish());
}

#[test]
#[ignore = "benchmark; run in release with --ignored --nocapture"]
fn bench_downscale_workloads() {
    use std::hint::black_box;
    use std::time::Instant;

    fn time_7(mut f: impl FnMut() -> Vec<u8>) -> (f64, f64, f64, u64) {
        let warm = f();
        black_box(warm.len());
        let mut times_ms = Vec::with_capacity(7);
        let mut checksum = 0u64;
        for _ in 0..7 {
            let t0 = Instant::now();
            let out = f();
            let dt = t0.elapsed().as_secs_f64() * 1000.0;
            checksum ^=
                out.iter().fold(0u64, |acc, &b| acc.wrapping_mul(31).wrapping_add(u64::from(b)));
            black_box(out);
            times_ms.push(dt);
        }
        times_ms.sort_by(|a, b| a.total_cmp(b));
        let min = times_ms.first().copied().unwrap_or(0.0);
        let p50 = times_ms.get(3).copied().unwrap_or(0.0);
        let p95 = times_ms.get(6).copied().unwrap_or(0.0);
        (min, p50, p95, checksum)
    }

    fn run_bench(
        name: &str,
        in_pixels: u64,
        before_fn: impl FnMut() -> Vec<u8>,
        after_fn: impl FnMut() -> Vec<u8>,
    ) {
        let (b_min, b_p50, b_p95, b_ck) = time_7(before_fn);
        let (a_min, a_p50, a_p95, a_ck) = time_7(after_fn);
        assert_eq!(b_ck, a_ck, "checksum mismatch on {name}");
        let b_mp = (in_pixels as f64 / 1e6) / (b_p50 / 1000.0);
        let a_mp = (in_pixels as f64 / 1e6) / (a_p50 / 1000.0);
        println!(
            "BENCH {name:<36} BEFORE p50={b_p50:7.2}ms (min={b_min:6.2} p95={b_p95:6.2} {b_mp:6.1} MP/s) -> AFTER p50={a_p50:6.2}ms (min={a_min:5.2} p95={a_p95:5.2} {a_mp:6.1} MP/s) speedup={:5.2}x checksum={a_ck:#018x}",
            b_p50 / a_p50,
        );
    }

    // 1. 6K Retina RGB (5344x3044 -> 1568x893)
    let (w, h) = (5344, 3044);
    let (ow, oh) = fit(w, h, 1568);
    let rgb_6k = synth_pixels(w, h, 3, 0);
    run_bench(
        "6K RGB downscale (5344x3044->1568)",
        u64::from(w) * u64::from(h),
        || reference::downscale(black_box(&rgb_6k), 3, w, h, ow, oh),
        || downscale(black_box(&rgb_6k), 3, w, h, ow, oh),
    );

    // 2. 6K Retina RGB via Downscaler::push_row (acpmux streaming path)
    run_bench(
        "6K RGB push_row (acpmux path)",
        u64::from(w) * u64::from(h),
        || {
            let mut scaler = reference::RefDownscaler::new(w, h, ow, oh, false);
            let stride = w as usize * 3;
            for row in rgb_6k.chunks_exact(stride) {
                scaler.push_row(row.chunks_exact(3).map(|px| match px {
                    [r, g, b] => [*r, *g, *b, 255],
                    _ => [0; 4],
                }));
            }
            scaler.finish()
        },
        || {
            let mut scaler = Downscaler::new(w, h, ow, oh, false);
            let stride = w as usize * 3;
            for row in rgb_6k.chunks_exact(stride) {
                scaler.push_row(row.chunks_exact(3).map(|px| match px {
                    [r, g, b] => [*r, *g, *b, 255],
                    _ => [0; 4],
                }));
            }
            scaler.finish()
        },
    );

    // 3. 4K RGBA opaque (3840x2160 -> 1568x882)
    let (w4, h4) = (3840, 2160);
    let (ow4, oh4) = fit(w4, h4, 1568);
    let rgba_4k_opaque = synth_pixels(w4, h4, 4, 0);
    run_bench(
        "4K RGBA opaque (3840x2160->1568)",
        u64::from(w4) * u64::from(h4),
        || reference::downscale(black_box(&rgba_4k_opaque), 4, w4, h4, ow4, oh4),
        || downscale(black_box(&rgba_4k_opaque), 4, w4, h4, ow4, oh4),
    );

    // 4. 4K RGBA translucent (3840x2160 -> 1568x882)
    let rgba_4k_alpha = synth_pixels(w4, h4, 4, 1);
    run_bench(
        "4K RGBA alpha (3840x2160->1568)",
        u64::from(w4) * u64::from(h4),
        || reference::downscale(black_box(&rgba_4k_alpha), 4, w4, h4, ow4, oh4),
        || downscale(black_box(&rgba_4k_alpha), 4, w4, h4, ow4, oh4),
    );

    // 5. 2x Exact Retina (3840x2160 -> 1920x1080)
    let rgb_4k = synth_pixels(w4, h4, 3, 0);
    run_bench(
        "4K->1080p 2x exact RGB",
        u64::from(w4) * u64::from(h4),
        || reference::downscale(black_box(&rgb_4k), 3, w4, h4, 1920, 1080),
        || downscale(black_box(&rgb_4k), 3, w4, h4, 1920, 1080),
    );

    // 6. Thumbnail 1080p -> 320x180 RGBA opaque
    let rgba_1080 = synth_pixels(1920, 1080, 4, 0);
    run_bench(
        "1080p->320x180 RGBA opaque",
        1920 * 1080,
        || reference::downscale(black_box(&rgba_1080), 4, 1920, 1080, 320, 180),
        || downscale(black_box(&rgba_1080), 4, 1920, 1080, 320, 180),
    );

    // 7. Prime coprime fractional (2503x1709 -> 1009x683)
    let rgb_prime = synth_pixels(2503, 1709, 3, 0);
    run_bench(
        "Prime coprime RGB (2503->1009)",
        2503 * 1709,
        || reference::downscale(black_box(&rgb_prime), 3, 2503, 1709, 1009, 683),
        || downscale(black_box(&rgb_prime), 3, 2503, 1709, 1009, 683),
    );
}

#[test]
fn fast_downscale_identity_2x2_and_integer_box_bit_exact() {
    let cases = [
        (16u32, 12u32, 16u32, 12u32), // 1:1 identity
        (16, 12, 8, 6),               // 2x2 exact
        (24, 18, 8, 6),               // 3x3 exact
        (32, 24, 8, 6),               // 4x4 exact
        (36, 24, 6, 4),               // 6x6 exact
        (24, 16, 6, 8),               // 4x2 asymmetric integer
    ];
    for (w, h, ow, oh) in cases {
        for channels in [1usize, 2, 3, 4] {
            for alpha_mode in 0u8..=2 {
                let pixels = synth_pixels(w, h, channels, alpha_mode);
                let expected = reference::downscale(&pixels, channels, w, h, ow, oh);
                let actual = downscale(&pixels, channels, w, h, ow, oh);
                assert_eq!(
                    actual, expected,
                    "mismatch for {w}x{h}->{ow}x{oh} ch={channels} alpha_mode={alpha_mode}"
                );
            }
        }
    }
}
