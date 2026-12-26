use std::hint::black_box;
use std::io::Cursor;
use std::time::Instant;

use flate2::{Compress, Compression, FlushCompress};

use super::*;

struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed)
    }

    fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    fn next_u8(&mut self) -> u8 {
        (self.next_u64() >> 56) as u8
    }
}

fn fnv1a(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    h
}

fn bench_runs<S, W, C>(
    name: &str,
    warmup: usize,
    runs: usize,
    mut setup: S,
    mut work: W,
    mut check: C,
) where
    S: FnMut(),
    W: FnMut(),
    C: FnMut() -> u64,
{
    for _ in 0..warmup {
        setup();
        work();
        black_box(check());
    }
    let mut times_us = Vec::with_capacity(runs);
    let mut checksum = 0u64;
    for _ in 0..runs {
        setup();
        let t0 = Instant::now();
        work();
        times_us.push(t0.elapsed().as_micros() as u64);
        checksum = black_box(check());
    }
    let mut sorted = times_us.clone();
    sorted.sort_unstable();
    let median = sorted.get(sorted.len() / 2).copied().unwrap_or(0);
    let min = sorted.first().copied().unwrap_or(0);
    println!(
        "BENCH {name:<28} median={median:>8}us  min={min:>8}us  checksum={checksum:016x}  runs={times_us:?}"
    );
}

fn deflate_level(stream: &mut Compress, data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len() + 1024);
    stream.compress_vec(data, &mut out, FlushCompress::Sync).unwrap();
    while out.len() == out.capacity() {
        out.reserve(1024);
        stream.compress_vec(&[], &mut out, FlushCompress::Sync).unwrap();
    }
    out
}

fn write_tight_len(out: &mut Vec<u8>, len: usize) {
    if len < 0x80 {
        out.push(len as u8);
    } else if len < 0x4000 {
        out.push(((len & 0x7F) | 0x80) as u8);
        out.push((len >> 7) as u8);
    } else {
        out.push(((len & 0x7F) | 0x80) as u8);
        out.push((((len >> 7) & 0x7F) | 0x80) as u8);
        out.push((len >> 14) as u8);
    }
}

fn build_zrle_mixed(width: u16, height: u16) -> Vec<u8> {
    let mut rng = Rng::new(0x5A52_4C45_0001);
    let mut out = Vec::with_capacity(usize::from(width) * usize::from(height) * 3);
    let mut tile_idx = 0usize;
    for ty in (0..height).step_by(64) {
        for tx in (0..width).step_by(64) {
            let tw = usize::from((width - tx).min(64));
            let th = usize::from((height - ty).min(64));
            let pixels = tw * th;
            match tile_idx % 7 {
                0 => {
                    out.push(0);
                    for _ in 0..(pixels * 3) {
                        out.push(rng.next_u8());
                    }
                }
                1 => {
                    out.push(1);
                    out.extend_from_slice(&[rng.next_u8(), rng.next_u8(), rng.next_u8()]);
                }
                2 => {
                    out.push(2);
                    for _ in 0..6 {
                        out.push(rng.next_u8());
                    }
                    let stride = tw.div_ceil(8);
                    for _ in 0..(stride * th) {
                        out.push(rng.next_u8());
                    }
                }
                3 => {
                    out.push(4);
                    for _ in 0..12 {
                        out.push(rng.next_u8());
                    }
                    let stride = (tw * 2).div_ceil(8);
                    for _ in 0..(stride * th) {
                        out.push(rng.next_u8());
                    }
                }
                4 => {
                    out.push(16);
                    for _ in 0..48 {
                        out.push(rng.next_u8());
                    }
                    let stride = (tw * 4).div_ceil(8);
                    for _ in 0..(stride * th) {
                        out.push(rng.next_u8());
                    }
                }
                5 => {
                    out.push(128);
                    let mut rem = pixels;
                    while rem > 0 {
                        let run = ((rng.next_u8() as usize % 40) + 1).min(rem);
                        out.extend_from_slice(&[rng.next_u8(), rng.next_u8(), rng.next_u8()]);
                        out.push((run - 1) as u8);
                        rem -= run;
                    }
                }
                _ => {
                    let pal_size = 32usize;
                    out.push((128 + pal_size) as u8);
                    for _ in 0..(pal_size * 3) {
                        out.push(rng.next_u8());
                    }
                    let mut rem = pixels;
                    while rem > 0 {
                        let color_idx = rng.next_u8() % (pal_size as u8);
                        if rem == 1 || rng.next_u8() & 1 == 0 {
                            out.push(color_idx);
                            rem -= 1;
                        } else {
                            let run = ((rng.next_u8() as usize % 24) + 1).min(rem);
                            out.push(color_idx | 0x80);
                            out.push((run - 1) as u8);
                            rem -= run;
                        }
                    }
                }
            }
            tile_idx += 1;
        }
    }
    out
}

fn build_hextile_mixed(width: u16, height: u16) -> Vec<u8> {
    let mut rng = Rng::new(0x4845_5854_0001);
    let mut out = Vec::with_capacity(usize::from(width) * usize::from(height));
    let mut tile_idx = 0usize;
    for ty in (0..height).step_by(16) {
        for tx in (0..width).step_by(16) {
            let tw = (width - tx).min(16);
            let th = (height - ty).min(16);
            match tile_idx % 4 {
                0 => {
                    out.push(1);
                    for _ in 0..(usize::from(tw) * usize::from(th) * 4) {
                        out.push(rng.next_u8());
                    }
                }
                1 => {
                    out.push(2);
                    for _ in 0..4 {
                        out.push(rng.next_u8());
                    }
                }
                2 => {
                    out.push(2 | 4 | 8);
                    for _ in 0..8 {
                        out.push(rng.next_u8());
                    }
                    let count = 8u8;
                    out.push(count);
                    for s in 0..count {
                        let x = (s * 2) % (tw as u8);
                        let y = (s * 2) % (th as u8);
                        let w = (tw as u8 - x).min(4) - 1;
                        let h = (th as u8 - y).min(4) - 1;
                        out.push((x << 4) | y);
                        out.push((w << 4) | h);
                    }
                }
                _ => {
                    out.push(2 | 8 | 16);
                    for _ in 0..4 {
                        out.push(rng.next_u8());
                    }
                    let count = 8u8;
                    out.push(count);
                    for s in 0..count {
                        for _ in 0..4 {
                            out.push(rng.next_u8());
                        }
                        let x = (s * 2) % (tw as u8);
                        let y = (s * 2) % (th as u8);
                        let w = (tw as u8 - x).min(4) - 1;
                        let h = (th as u8 - y).min(4) - 1;
                        out.push((x << 4) | y);
                        out.push((w << 4) | h);
                    }
                }
            }
            tile_idx += 1;
        }
    }
    out
}

fn build_rre(width: u16, height: u16, subrects: u32) -> Vec<u8> {
    let mut rng = Rng::new(0x5252_4500_0001);
    let mut out = Vec::with_capacity(8 + (subrects as usize) * 12);
    out.extend_from_slice(&subrects.to_be_bytes());
    out.extend_from_slice(&[10, 20, 30, 0]);
    for _ in 0..subrects {
        out.extend_from_slice(&[rng.next_u8(), rng.next_u8(), rng.next_u8(), 0]);
        let x = (rng.next_u64() as u16) % (width - 32);
        let y = (rng.next_u64() as u16) % (height - 32);
        let w = ((rng.next_u64() as u16) % 31) + 1;
        let h = ((rng.next_u64() as u16) % 31) + 1;
        out.extend_from_slice(&x.to_be_bytes());
        out.extend_from_slice(&y.to_be_bytes());
        out.extend_from_slice(&w.to_be_bytes());
        out.extend_from_slice(&h.to_be_bytes());
    }
    out
}

#[test]
#[ignore = "benchmark harness; run with cargo test -p cmux-vnc --release -- bench_vnc_hot_paths --ignored --nocapture"]
fn bench_vnc_hot_paths() {
    let runs = 7;
    let warmup = 2;

    let pixels_1080p = 1920usize * 1080;
    let mut rng = Rng::new(0x1080_0001);
    let src_32: Vec<u8> = (0..(pixels_1080p * 4)).map(|_| rng.next_u8()).collect();
    let src_16: Vec<u8> = (0..(pixels_1080p * 2)).map(|_| rng.next_u8()).collect();
    let mut dst_rgba = vec![0u8; pixels_1080p * 4];

    // 1. PixelFormat::to_rgba_row (RGBX, macOS BE XRGB, RGB565)
    let dst_cell = std::cell::RefCell::new(dst_rgba);
    bench_runs(
        "pixel_rgbx_1080p_x10",
        warmup,
        runs,
        || {},
        || {
            let mut dst = dst_cell.borrow_mut();
            for _ in 0..10 {
                PixelFormat::RGBX.to_rgba_row(black_box(&src_32), black_box(&mut dst));
            }
        },
        || fnv1a(&dst_cell.borrow()),
    );

    let macos_be = PixelFormat {
        bits_per_pixel: 32,
        depth: 24,
        big_endian: true,
        true_color: true,
        red_max: 255,
        green_max: 255,
        blue_max: 255,
        red_shift: 16,
        green_shift: 8,
        blue_shift: 0,
    };
    bench_runs(
        "pixel_macos_be_1080p_x10",
        warmup,
        runs,
        || {},
        || {
            let mut dst = dst_cell.borrow_mut();
            for _ in 0..10 {
                macos_be.to_rgba_row(black_box(&src_32), black_box(&mut dst));
            }
        },
        || fnv1a(&dst_cell.borrow()),
    );

    let rgb565 = PixelFormat {
        bits_per_pixel: 16,
        depth: 16,
        big_endian: false,
        true_color: true,
        red_max: 31,
        green_max: 63,
        blue_max: 31,
        red_shift: 11,
        green_shift: 5,
        blue_shift: 0,
    };
    bench_runs(
        "pixel_rgb565_1080p_x10",
        warmup,
        runs,
        || {},
        || {
            let mut dst = dst_cell.borrow_mut();
            for _ in 0..10 {
                rgb565.to_rgba_row(black_box(&src_16), black_box(&mut dst));
            }
        },
        || fnv1a(&dst_cell.borrow()),
    );
    dst_rgba = dst_cell.into_inner();

    // 2. Framebuffer::fill & Framebuffer::copy
    let fb_cell = std::cell::RefCell::new(Framebuffer::new(1920, 1080).unwrap());
    let full_1080p = Rect::new(0, 0, 1920, 1080);
    let sub_rect_1 = Rect::new(100, 80, 1024, 768);
    bench_runs(
        "fb_fill_1080p_x10",
        warmup,
        runs,
        || {},
        || {
            let mut fb = fb_cell.borrow_mut();
            for i in 0..10u8 {
                fb.fill(&full_1080p, [i.wrapping_mul(17), 40, 200, 255]).unwrap();
                fb.fill(&sub_rect_1, [20, i.wrapping_mul(29), 90, 255]).unwrap();
            }
        },
        || fnv1a(fb_cell.borrow().pixels()),
    );

    PixelFormat::RGBX.to_rgba_row(&src_32, &mut dst_rgba);
    let scroll_up_dst = Rect::new(0, 0, 1920, 1020);
    let scroll_dn_dst = Rect::new(0, 60, 1920, 1020);
    let sub_scroll_dst = Rect::new(120, 80, 1280, 700);
    bench_runs(
        "fb_copy_scroll_1080p_x10",
        warmup,
        runs,
        || {
            fb_cell.borrow_mut().put(&full_1080p, &dst_rgba).unwrap();
        },
        || {
            let mut fb = fb_cell.borrow_mut();
            for _ in 0..10 {
                fb.copy(0, 60, &scroll_up_dst).unwrap();
                fb.copy(0, 0, &scroll_dn_dst).unwrap();
                fb.copy(140, 100, &sub_scroll_dst).unwrap();
            }
        },
        || fnv1a(fb_cell.borrow().pixels()),
    );

    // 3. ZRLE mixed 1080p
    let zrle_payload = build_zrle_mixed(1920, 1080);
    bench_runs(
        "zrle_mixed_1080p_x10",
        warmup,
        runs,
        || {},
        || {
            let mut fb = fb_cell.borrow_mut();
            for _ in 0..10 {
                zrle::decode(black_box(&zrle_payload), &mut fb, &PixelFormat::RGBX, &full_1080p)
                    .unwrap();
            }
        },
        || fnv1a(fb_cell.borrow().pixels()),
    );

    // 4. Tight FILTER_GRADIENT, FILTER_PALETTE (1-bit & 8-bit), FILTER_COPY on 1280x720
    let fb720_cell = std::cell::RefCell::new(Framebuffer::new(1280, 720).unwrap());
    let rect_720 = Rect::new(0, 0, 1280, 720);
    let pixels_720 = 1280usize * 720;

    let grad_raw: Vec<u8> = (0..(pixels_720 * 3)).map(|_| rng.next_u8() & 0x0F).collect();
    let mut c_grad = Compress::new(Compression::none(), true);
    let grad_z = deflate_level(&mut c_grad, &grad_raw);
    let mut tight_grad_wire = vec![0x41u8, 2u8];
    write_tight_len(&mut tight_grad_wire, grad_z.len());
    tight_grad_wire.extend_from_slice(&grad_z);

    let dec_cell = std::cell::RefCell::new(Decoders::default());
    bench_runs(
        "tight_gradient_720p_x5",
        warmup,
        runs,
        || {},
        || {
            let mut fb720 = fb720_cell.borrow_mut();
            let mut decoders = dec_cell.borrow_mut();
            for _ in 0..5 {
                let mut r = WireReader::new(Cursor::new(black_box(tight_grad_wire.as_slice())));
                decoders
                    .decode(&mut r, &mut fb720, &PixelFormat::RGBX, encoding::TIGHT, &rect_720)
                    .unwrap();
            }
        },
        || fnv1a(fb720_cell.borrow().pixels()),
    );

    let pal1_stride = 1280usize.div_ceil(8);
    let pal1_raw: Vec<u8> = (0..(pal1_stride * 720)).map(|_| rng.next_u8()).collect();
    let mut c_p1 = Compress::new(Compression::none(), true);
    let pal1_z = deflate_level(&mut c_p1, &pal1_raw);
    let mut tight_p1_wire = vec![0x41u8, 1u8, 1u8, 10, 20, 30, 220, 230, 240];
    write_tight_len(&mut tight_p1_wire, pal1_z.len());
    tight_p1_wire.extend_from_slice(&pal1_z);

    bench_runs(
        "tight_pal1_720p_x10",
        warmup,
        runs,
        || {},
        || {
            let mut fb720 = fb720_cell.borrow_mut();
            let mut decoders = dec_cell.borrow_mut();
            for _ in 0..10 {
                let mut r = WireReader::new(Cursor::new(black_box(tight_p1_wire.as_slice())));
                decoders
                    .decode(&mut r, &mut fb720, &PixelFormat::RGBX, encoding::TIGHT, &rect_720)
                    .unwrap();
            }
        },
        || fnv1a(fb720_cell.borrow().pixels()),
    );

    let pal8_raw: Vec<u8> = (0..pixels_720).map(|_| rng.next_u8() % 64).collect();
    let mut c_p8 = Compress::new(Compression::none(), true);
    let pal8_z = deflate_level(&mut c_p8, &pal8_raw);
    let mut tight_p8_wire = vec![0x41u8, 1u8, 63u8];
    for _ in 0..(64 * 3) {
        tight_p8_wire.push(rng.next_u8());
    }
    write_tight_len(&mut tight_p8_wire, pal8_z.len());
    tight_p8_wire.extend_from_slice(&pal8_z);

    bench_runs(
        "tight_pal8_720p_x10",
        warmup,
        runs,
        || {},
        || {
            let mut fb720 = fb720_cell.borrow_mut();
            let mut decoders = dec_cell.borrow_mut();
            for _ in 0..10 {
                let mut r = WireReader::new(Cursor::new(black_box(tight_p8_wire.as_slice())));
                decoders
                    .decode(&mut r, &mut fb720, &PixelFormat::RGBX, encoding::TIGHT, &rect_720)
                    .unwrap();
            }
        },
        || fnv1a(fb720_cell.borrow().pixels()),
    );

    let copy_raw: Vec<u8> = (0..(pixels_720 * 3)).map(|_| rng.next_u8()).collect();
    let mut c_copy = Compress::new(Compression::none(), true);
    let copy_z = deflate_level(&mut c_copy, &copy_raw);
    let mut tight_copy_wire = vec![0x01u8];
    write_tight_len(&mut tight_copy_wire, copy_z.len());
    tight_copy_wire.extend_from_slice(&copy_z);

    bench_runs(
        "tight_copy_720p_x10",
        warmup,
        runs,
        || {},
        || {
            let mut fb720 = fb720_cell.borrow_mut();
            let mut decoders = dec_cell.borrow_mut();
            for _ in 0..10 {
                let mut r = WireReader::new(Cursor::new(black_box(tight_copy_wire.as_slice())));
                decoders
                    .decode(&mut r, &mut fb720, &PixelFormat::RGBX, encoding::TIGHT, &rect_720)
                    .unwrap();
            }
        },
        || fnv1a(fb720_cell.borrow().pixels()),
    );

    // 5. Hextile mixed 720p
    let hextile_wire = build_hextile_mixed(1280, 720);
    bench_runs(
        "hextile_mixed_720p_x10",
        warmup,
        runs,
        || {},
        || {
            let mut fb720 = fb720_cell.borrow_mut();
            let mut decoders = dec_cell.borrow_mut();
            for _ in 0..10 {
                let mut r = WireReader::new(Cursor::new(black_box(hextile_wire.as_slice())));
                decoders
                    .decode(&mut r, &mut fb720, &PixelFormat::RGBX, encoding::HEXTILE, &rect_720)
                    .unwrap();
            }
        },
        || fnv1a(fb720_cell.borrow().pixels()),
    );

    // 6. RRE 4000 subrects 720p
    let rre_wire = build_rre(1280, 720, 4000);
    bench_runs(
        "rre_4000_720p_x15",
        warmup,
        runs,
        || {},
        || {
            let mut fb720 = fb720_cell.borrow_mut();
            let mut decoders = dec_cell.borrow_mut();
            for _ in 0..15 {
                let mut r = WireReader::new(Cursor::new(black_box(rre_wire.as_slice())));
                decoders
                    .decode(&mut r, &mut fb720, &PixelFormat::RGBX, encoding::RRE, &rect_720)
                    .unwrap();
            }
        },
        || fnv1a(fb720_cell.borrow().pixels()),
    );

    // 7. RAW 1080p RGBX
    bench_runs(
        "raw_rgbx_1080p_x10",
        warmup,
        runs,
        || {},
        || {
            let mut fb = fb_cell.borrow_mut();
            let mut decoders = dec_cell.borrow_mut();
            for _ in 0..10 {
                let mut r = WireReader::new(Cursor::new(black_box(src_32.as_slice())));
                decoders
                    .decode(&mut r, &mut fb, &PixelFormat::RGBX, encoding::RAW, &full_1080p)
                    .unwrap();
            }
        },
        || fnv1a(fb_cell.borrow().pixels()),
    );

    // 8. ZLIB 720p RGBX (stored zlib)
    let zlib_raw: Vec<u8> = (0..(pixels_720 * 4)).map(|_| rng.next_u8()).collect();
    let mut c_zlib = Compress::new(Compression::none(), true);
    let mut zlib_frames = Vec::new();
    for _ in 0..10 {
        let z = deflate_level(&mut c_zlib, &zlib_raw);
        let mut w = (z.len() as u32).to_be_bytes().to_vec();
        w.extend_from_slice(&z);
        zlib_frames.push(w);
    }
    bench_runs(
        "zlib_rgbx_720p_x10",
        warmup,
        runs,
        || {},
        || {
            let mut fb720 = fb720_cell.borrow_mut();
            let mut d = Decoders::default();
            for frame in &zlib_frames {
                let mut r = WireReader::new(Cursor::new(black_box(frame.as_slice())));
                d.decode(&mut r, &mut fb720, &PixelFormat::RGBX, encoding::ZLIB, &rect_720)
                    .unwrap();
            }
        },
        || fnv1a(fb720_cell.borrow().pixels()),
    );

    // 9. Cursor 256x256
    let cur_rect = Rect::new(16, 16, 256, 256);
    let mut cur_wire = Vec::with_capacity(256 * 256 * 4 + 256 * 32);
    for _ in 0..(256 * 256 * 4 + 256 * 32) {
        cur_wire.push(rng.next_u8());
    }
    let last_cur = std::cell::RefCell::new(Vec::<u8>::new());
    bench_runs(
        "cursor_256x256_x50",
        warmup,
        runs,
        || {},
        || {
            let mut out = last_cur.borrow_mut();
            for _ in 0..50 {
                let mut r = WireReader::new(Cursor::new(black_box(cur_wire.as_slice())));
                let c = cursor(&mut r, &PixelFormat::RGBX, &cur_rect).unwrap();
                *out = c.rgba;
            }
        },
        || fnv1a(&last_cur.borrow()),
    );
}
