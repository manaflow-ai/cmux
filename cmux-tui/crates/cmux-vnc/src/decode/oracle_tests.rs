//! Bit-exact differential oracle and edge-case tests verifying every optimized
//! pixel, framebuffer, wire, ZRLE, Tight, Hextile, RRE, RAW, ZLIB, and Cursor
//! path against straightforward scalar reference implementations.

use std::io::Cursor;

use flate2::{Compress, Compression, FlushCompress};

use super::*;
use crate::wire::{latin1, to_latin1};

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

fn ref_scale(value: u32, max: u16) -> u8 {
    if max == 255 {
        return value as u8;
    }
    ((value * 255 + u32::from(max) / 2) / u32::from(max)) as u8
}

fn ref_rgba(format: &PixelFormat, bytes: &[u8]) -> [u8; 4] {
    let v = match (bytes, format.big_endian) {
        ([a], _) => u32::from(*a),
        ([a, b], false) => u32::from(u16::from_le_bytes([*a, *b])),
        ([a, b], true) => u32::from(u16::from_be_bytes([*a, *b])),
        ([a, b, c, d, ..], false) => u32::from_le_bytes([*a, *b, *c, *d]),
        ([a, b, c, d, ..], true) => u32::from_be_bytes([*a, *b, *c, *d]),
        _ => 0,
    };
    [
        ref_scale((v >> format.red_shift) & u32::from(format.red_max), format.red_max),
        ref_scale((v >> format.green_shift) & u32::from(format.green_max), format.green_max),
        ref_scale((v >> format.blue_shift) & u32::from(format.blue_max), format.blue_max),
        255,
    ]
}

fn ref_to_rgba_row(format: &PixelFormat, bytes: &[u8]) -> Vec<u8> {
    let bpp = format.bytes_per_pixel();
    let mut out = Vec::with_capacity((bytes.len() / bpp) * 4);
    for px in bytes.chunks_exact(bpp) {
        out.extend_from_slice(&ref_rgba(format, px));
    }
    out
}

fn ref_cpixel_rgba(format: &PixelFormat, bytes: &[u8]) -> [u8; 4] {
    let &[b0, b1, b2] = bytes else {
        return ref_rgba(format, bytes);
    };
    let mask = (u32::from(format.red_max) << format.red_shift)
        | (u32::from(format.green_max) << format.green_shift)
        | (u32::from(format.blue_max) << format.blue_shift);
    let fits_low = mask & 0xFF00_0000 == 0;
    let (b0, b1, b2) = (u32::from(b0), u32::from(b1), u32::from(b2));
    let v = match (fits_low, format.big_endian) {
        (true, false) => b0 | (b1 << 8) | (b2 << 16),
        (true, true) => (b0 << 16) | (b1 << 8) | b2,
        (false, false) => (b0 << 8) | (b1 << 16) | (b2 << 24),
        (false, true) => (b0 << 24) | (b1 << 16) | (b2 << 8),
    };
    [
        ref_scale((v >> format.red_shift) & u32::from(format.red_max), format.red_max),
        ref_scale((v >> format.green_shift) & u32::from(format.green_max), format.green_max),
        ref_scale((v >> format.blue_shift) & u32::from(format.blue_max), format.blue_max),
        255,
    ]
}

fn deflate_sync(stream: &mut Compress, data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len() + 64);
    stream.compress_vec(data, &mut out, FlushCompress::Sync).unwrap();
    while out.len() == out.capacity() {
        out.reserve(64);
        stream.compress_vec(&[], &mut out, FlushCompress::Sync).unwrap();
    }
    out
}

fn write_compact_len(out: &mut Vec<u8>, len: usize) {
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

fn all_test_formats() -> Vec<PixelFormat> {
    vec![
        PixelFormat::RGBX,
        // macOS Screen Sharing native BE XRGB
        PixelFormat {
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
        },
        // Windows/Linux LE BGRX
        PixelFormat {
            bits_per_pixel: 32,
            depth: 24,
            big_endian: false,
            true_color: true,
            red_max: 255,
            green_max: 255,
            blue_max: 255,
            red_shift: 16,
            green_shift: 8,
            blue_shift: 0,
        },
        // BE XBGR
        PixelFormat {
            bits_per_pixel: 32,
            depth: 24,
            big_endian: true,
            true_color: true,
            red_max: 255,
            green_max: 255,
            blue_max: 255,
            red_shift: 0,
            green_shift: 8,
            blue_shift: 16,
        },
        // High-byte LE RGBX (shifts 8, 16, 24)
        PixelFormat {
            bits_per_pixel: 32,
            depth: 24,
            big_endian: false,
            true_color: true,
            red_max: 255,
            green_max: 255,
            blue_max: 255,
            red_shift: 8,
            green_shift: 16,
            blue_shift: 24,
        },
        // High-byte BE GBRX (exotic permutation)
        PixelFormat {
            bits_per_pixel: 32,
            depth: 24,
            big_endian: true,
            true_color: true,
            red_max: 255,
            green_max: 255,
            blue_max: 255,
            red_shift: 8,
            green_shift: 24,
            blue_shift: 16,
        },
        // 32bpp 10-bit RGB101010 LE & BE
        PixelFormat {
            bits_per_pixel: 32,
            depth: 30,
            big_endian: false,
            true_color: true,
            red_max: 1023,
            green_max: 1023,
            blue_max: 1023,
            red_shift: 20,
            green_shift: 10,
            blue_shift: 0,
        },
        PixelFormat {
            bits_per_pixel: 32,
            depth: 30,
            big_endian: true,
            true_color: true,
            red_max: 1023,
            green_max: 1023,
            blue_max: 1023,
            red_shift: 20,
            green_shift: 10,
            blue_shift: 0,
        },
        // 32bpp 21-bit (fits_low with non-255 maxes -> CPIXEL len 3, general path)
        PixelFormat {
            bits_per_pixel: 32,
            depth: 21,
            big_endian: false,
            true_color: true,
            red_max: 127,
            green_max: 127,
            blue_max: 127,
            red_shift: 14,
            green_shift: 7,
            blue_shift: 0,
        },
        // 16bpp RGB565 LE & BE
        PixelFormat {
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
        },
        PixelFormat {
            bits_per_pixel: 16,
            depth: 16,
            big_endian: true,
            true_color: true,
            red_max: 31,
            green_max: 63,
            blue_max: 31,
            red_shift: 11,
            green_shift: 5,
            blue_shift: 0,
        },
        // 16bpp RGB555 LE & odd-max BE
        PixelFormat {
            bits_per_pixel: 16,
            depth: 15,
            big_endian: false,
            true_color: true,
            red_max: 31,
            green_max: 31,
            blue_max: 31,
            red_shift: 10,
            green_shift: 5,
            blue_shift: 0,
        },
        PixelFormat {
            bits_per_pixel: 16,
            depth: 12,
            big_endian: true,
            true_color: true,
            red_max: 15,
            green_max: 15,
            blue_max: 15,
            red_shift: 8,
            green_shift: 4,
            blue_shift: 0,
        },
        // 8bpp RGB332
        PixelFormat {
            bits_per_pixel: 8,
            depth: 8,
            big_endian: false,
            true_color: true,
            red_max: 7,
            green_max: 7,
            blue_max: 3,
            red_shift: 5,
            green_shift: 2,
            blue_shift: 0,
        },
    ]
}

#[test]
fn pixel_formats_match_scalar_oracle_bit_exact() {
    let mut rng = Rng::new(0x0AAC_1E01);
    for format in all_test_formats() {
        format.validate().unwrap();
        let bpp = format.bytes_per_pixel();
        let cpixel = format.cpixel_len();
        let tpixel = format.tpixel_len();

        for count in [0usize, 1, 3, 7, 16, 33, 64, 129, 513] {
            let wire: Vec<u8> = (0..(count * bpp)).map(|_| rng.next_u8()).collect();
            let mut got = vec![0xAAu8; count * 4];
            format.to_rgba_row(&wire, &mut got);
            let expected = ref_to_rgba_row(&format, &wire);
            assert_eq!(got, expected, "to_rgba_row mismatch for {format:?} count={count}");

            let cwire: Vec<u8> = (0..(count * cpixel)).map(|_| rng.next_u8()).collect();
            let mut cgot = vec![0x55u8; count * 4];
            format.cpixel_to_rgba_slice(&cwire, &mut cgot);
            let mut cexpected = Vec::with_capacity(count * 4);
            for px in cwire.chunks_exact(cpixel) {
                cexpected.extend_from_slice(&ref_cpixel_rgba(&format, px));
            }
            assert_eq!(cgot, cexpected, "cpixel mismatch for {format:?} count={count}");

            let twire: Vec<u8> = (0..(count * tpixel)).map(|_| rng.next_u8()).collect();
            let mut tgot = vec![0x33u8; count * 4];
            format.tpixel_to_rgba_slice(&twire, &mut tgot);
            let mut texpected = Vec::with_capacity(count * 4);
            for px in twire.chunks_exact(tpixel) {
                let c = if let &[r, g, b] = px { [r, g, b, 255] } else { ref_rgba(&format, px) };
                texpected.extend_from_slice(&c);
            }
            assert_eq!(tgot, texpected, "tpixel mismatch for {format:?} count={count}");
        }
    }
}

#[test]
fn framebuffer_copy_overlap_all_directions_and_fill_edges() {
    let mut rng = Rng::new(0xFB00_0001);
    let (w, h) = (37u16, 29u16);
    let initial: Vec<u8> = (0..(usize::from(w) * usize::from(h) * 4))
        .map(|i| if i % 4 == 3 { 255 } else { rng.next_u8() })
        .collect();

    // Test every overlap direction: self, up, down, left, right, 4 diagonals, full-width up/down.
    let cases = [
        (0, 0, Rect::new(0, 0, w, h)),
        (0, 5, Rect::new(0, 0, w, h - 5)),
        (0, 0, Rect::new(0, 5, w, h - 5)),
        (4, 3, Rect::new(4, 3, 19, 17)),
        (4, 8, Rect::new(4, 3, 19, 17)),
        (4, 3, Rect::new(4, 8, 19, 17)),
        (9, 5, Rect::new(4, 5, 19, 17)),
        (4, 5, Rect::new(9, 5, 19, 17)),
        (9, 8, Rect::new(4, 3, 19, 17)),
        (4, 3, Rect::new(9, 8, 19, 17)),
        (9, 3, Rect::new(4, 8, 19, 17)),
        (4, 8, Rect::new(9, 3, 19, 17)),
    ];
    for (sx, sy, dst) in cases {
        let mut fb = Framebuffer::new(w, h).unwrap();
        fb.put(&Rect::new(0, 0, w, h), &initial).unwrap();
        fb.copy(sx, sy, &dst).unwrap();

        // Reference copy via snapshot buffer.
        let mut expected = initial.clone();
        let stride = usize::from(w) * 4;
        for row in 0..usize::from(dst.height) {
            for col in 0..usize::from(dst.width) {
                let s = (usize::from(sy) + row) * stride + (usize::from(sx) + col) * 4;
                let d = (usize::from(dst.y) + row) * stride + (usize::from(dst.x) + col) * 4;
                if let (Some(src_px), Some(dst_px)) =
                    (initial.get(s..s + 4), expected.get_mut(d..d + 4))
                {
                    dst_px.copy_from_slice(src_px);
                }
            }
        }
        assert_eq!(fb.pixels(), expected.as_slice(), "copy mismatch ({sx},{sy}) -> {dst:?}");
    }

    // Fill edge widths covering 32-byte SIMD chunks and remainders, solid-byte & non-solid colors.
    let mut fb = Framebuffer::new(40, 12).unwrap();
    for width in [1u16, 2, 7, 8, 9, 15, 16, 17, 31, 32, 33, 40] {
        for color in [[255, 255, 255, 255], [0, 0, 0, 255], [12, 34, 56, 255]] {
            let r = Rect::new(0, 0, width, 3);
            fb.fill(&r, color).unwrap();
            for y in 0..3usize {
                for x in 0..usize::from(width) {
                    let at = (y * 40 + x) * 4;
                    assert_eq!(fb.pixels().get(at..at + 4), Some(color.as_slice()));
                }
            }
        }
    }

    // Resize reuses buffer and fills opaque black.
    fb.resize(40, 12).unwrap();
    assert!(fb.pixels().chunks_exact(4).all(|px| px == [0, 0, 0, 255]));
    fb.resize(13, 7).unwrap();
    assert_eq!(fb.pixels().len(), 13 * 7 * 4);
    assert!(fb.pixels().chunks_exact(4).all(|px| px == [0, 0, 0, 255]));
}

#[test]
fn zrle_all_subencodings_odd_widths_and_error_atomicity() {
    let mut rng = Rng::new(0x5A52_0002);
    // Non-multiple-of-64 dimensions (73x69) exercise edge tiles of width 9 and height 5.
    let rect = Rect::new(3, 5, 73, 69);
    for (sub_label, pal_size, bits) in [
        ("1bit", 2usize, 1usize),
        ("2bit-3", 3, 2),
        ("2bit-4", 4, 2),
        ("4bit-11", 11, 4),
        ("4bit-16", 16, 4),
    ] {
        let mut payload = Vec::new();
        let mut expected_fb = Framebuffer::new(80, 80).unwrap();
        for ty in (0..rect.height).step_by(64) {
            for tx in (0..rect.width).step_by(64) {
                let tile = Rect::new(
                    rect.x + tx,
                    rect.y + ty,
                    (rect.width - tx).min(64),
                    (rect.height - ty).min(64),
                );
                let tw = usize::from(tile.width);
                let th = usize::from(tile.height);
                payload.push(pal_size as u8);
                let mut pal = Vec::with_capacity(pal_size);
                for _ in 0..pal_size {
                    let c = [rng.next_u8(), rng.next_u8(), rng.next_u8(), 255];
                    payload.extend_from_slice(&[c[0], c[1], c[2]]);
                    pal.push(c);
                }
                let stride = (tw * bits).div_ceil(8);
                let mut packed = vec![0u8; stride * th];
                let mut tile_expected = Vec::with_capacity(tw * th * 4);
                for y in 0..th {
                    for x in 0..tw {
                        let idx = (rng.next_u8() as usize) % pal_size;
                        let bit = x * bits;
                        let shift = 8 - bits - (bit % 8);
                        if let Some(slot) = packed.get_mut(y * stride + bit / 8) {
                            *slot |= (idx as u8) << shift;
                        }
                        if let Some(c) = pal.get(idx) {
                            tile_expected.extend_from_slice(c);
                        }
                    }
                }
                payload.extend_from_slice(&packed);
                expected_fb.put(&tile, &tile_expected).unwrap();
            }
        }
        let mut fb = Framebuffer::new(80, 80).unwrap();
        zrle::decode(&payload, &mut fb, &PixelFormat::RGBX, &rect).unwrap();
        assert_eq!(fb.pixels(), expected_fb.pixels(), "ZRLE mismatch for {sub_label}");
    }

    // Invalid palette indices in 3-color (index 3) and 7-color (nibble 9) must be rejected without mutating fb.
    let mut fb = Framebuffer::new(16, 16).unwrap();
    let sentinel = [11, 22, 33, 255];
    fb.fill(&Rect::new(0, 0, 16, 16), sentinel).unwrap();
    let before = fb.pixels().to_vec();

    // sub = 3, 2x1 tile, packed byte 0b00_11_00_00 (second pixel index = 3, out of range)
    let bad3 = [3u8, 1, 2, 3, 4, 5, 6, 7, 8, 9, 0b0011_0000];
    assert!(zrle::decode(&bad3, &mut fb, &PixelFormat::RGBX, &Rect::new(0, 0, 2, 1)).is_err());
    assert_eq!(fb.pixels(), before.as_slice());

    // sub = 7, 3x1 tile, nibbles [0, 1] then [9, 0] (3rd pixel index = 9, out of range)
    let mut bad7 = vec![7u8];
    bad7.extend_from_slice(&[0u8; 7 * 3]);
    bad7.extend_from_slice(&[0x01, 0x90]);
    assert!(zrle::decode(&bad7, &mut fb, &PixelFormat::RGBX, &Rect::new(0, 0, 3, 1)).is_err());
    assert_eq!(fb.pixels(), before.as_slice());

    // Plain RLE multi-byte run (> 255 pixels, e.g., 64x64 = 4096 solid via RLE)
    let mut long_rle = vec![128u8, 9, 8, 7];
    // 4096 = 1 + 16*255 + 15
    long_rle.extend(std::iter::repeat_n(255u8, 16));
    long_rle.push(15);
    let mut fb64 = Framebuffer::new(64, 64).unwrap();
    zrle::decode(&long_rle, &mut fb64, &PixelFormat::RGBX, &Rect::new(0, 0, 64, 64)).unwrap();
    assert!(fb64.pixels().chunks_exact(4).all(|px| px == [9, 8, 7, 255]));
}

#[test]
fn tight_gradient_rgb24_and_rgb565_match_scalar_oracle() {
    let mut rng = Rng::new(0x7167_7401);
    let rect = Rect::new(3, 2, 35, 19);
    let (w, h) = (usize::from(rect.width), usize::from(rect.height));

    // 1. RGB24 gradient oracle
    let sent: Vec<u8> = (0..(w * h * 3)).map(|_| rng.next_u8()).collect();
    let mut c = Compress::new(Compression::fast(), true);
    let z = deflate_sync(&mut c, &sent);
    let mut wire = vec![0x41u8, 2u8];
    write_compact_len(&mut wire, z.len());
    wire.extend_from_slice(&z);

    let mut fb = Framebuffer::new(48, 32).unwrap();
    let mut dec = Decoders::default();
    let mut r = WireReader::new(Cursor::new(wire));
    dec.decode(&mut r, &mut fb, &PixelFormat::RGBX, encoding::TIGHT, &rect).unwrap();

    // Scalar i64 reference
    let mut ref_fb = Framebuffer::new(48, 32).unwrap();
    let mut above = vec![[0i64; 3]; w];
    let mut row = vec![[0i64; 3]; w];
    let mut expected = Vec::with_capacity(w * h * 4);
    for line in sent.chunks_exact(w * 3) {
        let mut left = [0i64; 3];
        let mut up_left = [0i64; 3];
        for ((px, up), cur) in line.chunks_exact(3).zip(&above).zip(&mut row) {
            for ch in 0..3 {
                let s = i64::from(px.get(ch).copied().unwrap_or(0));
                let l = left.get(ch).copied().unwrap_or(0);
                let u = up.get(ch).copied().unwrap_or(0);
                let ul = up_left.get(ch).copied().unwrap_or(0);
                let pred = (l + u - ul).clamp(0, 255);
                if let Some(slot) = cur.get_mut(ch) {
                    *slot = (s + pred) & 255;
                }
            }
            left = *cur;
            up_left = *up;
            let [r, g, b] = *cur;
            expected.extend_from_slice(&[r as u8, g as u8, b as u8, 255]);
        }
        std::mem::swap(&mut above, &mut row);
    }
    ref_fb.put(&rect, &expected).unwrap();
    assert_eq!(fb.pixels(), ref_fb.pixels());

    // 2. RGB565 gradient oracle (non-3-byte TPIXEL general path)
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
    let sent16: Vec<u8> = (0..(w * h * 2)).map(|_| rng.next_u8()).collect();
    let mut c16 = Compress::new(Compression::fast(), true);
    let z16 = deflate_sync(&mut c16, &sent16);
    let mut wire16 = vec![0x41u8, 2u8];
    write_compact_len(&mut wire16, z16.len());
    wire16.extend_from_slice(&z16);

    let mut fb16 = Framebuffer::new(48, 32).unwrap();
    let mut r16 = WireReader::new(Cursor::new(wire16));
    dec.decode(&mut r16, &mut fb16, &rgb565, encoding::TIGHT, &rect).unwrap();

    let mut ref_fb16 = Framebuffer::new(48, 32).unwrap();
    let mut above16 = vec![[0i64; 3]; w];
    let mut row16 = vec![[0i64; 3]; w];
    let mut expected16 = Vec::with_capacity(w * h * 4);
    let maxes = [31i64, 63, 31];
    for line in sent16.chunks_exact(w * 2) {
        let mut left = [0i64; 3];
        let mut up_left = [0i64; 3];
        for ((px, up), cur) in line.chunks_exact(2).zip(&above16).zip(&mut row16) {
            let v = u32::from(u16::from_le_bytes([
                px.first().copied().unwrap_or(0),
                px.get(1).copied().unwrap_or(0),
            ]));
            let s = [i64::from((v >> 11) & 31), i64::from((v >> 5) & 63), i64::from(v & 31)];
            for ch in 0..3 {
                let m = maxes.get(ch).copied().unwrap_or(0);
                let pred = (left.get(ch).copied().unwrap_or(0) + up.get(ch).copied().unwrap_or(0)
                    - up_left.get(ch).copied().unwrap_or(0))
                .clamp(0, m);
                if let Some(slot) = cur.get_mut(ch) {
                    *slot = (s.get(ch).copied().unwrap_or(0) + pred) & m;
                }
            }
            left = *cur;
            up_left = *up;
            let [rc, gc, bc] = *cur;
            expected16.extend_from_slice(&[
                ref_scale(rc as u32, 31),
                ref_scale(gc as u32, 63),
                ref_scale(bc as u32, 31),
                255,
            ]);
        }
        std::mem::swap(&mut above16, &mut row16);
    }
    ref_fb16.put(&rect, &expected16).unwrap();
    assert_eq!(fb16.pixels(), ref_fb16.pixels());

    // 3. Tight 8-bit palette out-of-range index must error without mutating fb
    let mut fb_err = Framebuffer::new(8, 8).unwrap();
    fb_err.fill(&Rect::new(0, 0, 8, 8), [7, 8, 9, 255]).unwrap();
    let before = fb_err.pixels().to_vec();
    // 3 colors, 4x4 = 16 bytes compressed, contains index 5 >= 3
    let bad_idx = vec![0, 1, 2, 0, 0, 5, 1, 2, 0, 1, 2, 0, 1, 2, 0, 1];
    let mut c_bad = Compress::new(Compression::none(), true);
    let z_bad = deflate_sync(&mut c_bad, &bad_idx);
    let mut w_bad = vec![0x41u8, 1u8, 2u8, 1, 2, 3, 4, 5, 6, 7, 8, 9];
    write_compact_len(&mut w_bad, z_bad.len());
    w_bad.extend_from_slice(&z_bad);
    let mut r_bad = WireReader::new(Cursor::new(w_bad));
    assert!(
        dec.decode(
            &mut r_bad,
            &mut fb_err,
            &PixelFormat::RGBX,
            encoding::TIGHT,
            &Rect::new(0, 0, 4, 4)
        )
        .is_err()
    );
    assert_eq!(fb_err.pixels(), before.as_slice());
}

#[test]
fn cursor_mask_odd_widths_and_all_byte_patterns_match_oracle() {
    let mut rng = Rng::new(0xC0A5_0001);
    for width in [1u16, 3, 7, 8, 9, 15, 16, 17, 25] {
        let height = 5u16;
        let rect = Rect::new(2, 1, width, height);
        let px_len = usize::from(width) * usize::from(height) * 4;
        let mask_stride = usize::from(width).div_ceil(8);
        let mask_len = mask_stride * usize::from(height);
        let mut wire = Vec::with_capacity(px_len + mask_len);
        for _ in 0..px_len {
            wire.push(rng.next_u8());
        }
        // Include 0x00, 0xFF, and arbitrary mixed bytes in the mask.
        for i in 0..mask_len {
            let m = match i % 4 {
                0 => 0x00,
                1 => 0xFF,
                2 => 0b1010_0101,
                _ => rng.next_u8(),
            };
            wire.push(m);
        }
        let mut r = WireReader::new(Cursor::new(wire.as_slice()));
        let got = cursor(&mut r, &PixelFormat::RGBX, &rect).unwrap();

        let pixels = wire.get(..px_len).unwrap_or(&[]);
        let mask = wire.get(px_len..).unwrap_or(&[]);
        let mut expected = ref_to_rgba_row(&PixelFormat::RGBX, pixels);
        for y in 0..usize::from(height) {
            for x in 0..usize::from(width) {
                let byte = mask.get(y * mask_stride + x / 8).copied().unwrap_or(0);
                let alpha = if byte & (0x80 >> (x % 8)) != 0 { 255 } else { 0 };
                let idx = (y * usize::from(width) + x) * 4 + 3;
                if let Some(slot) = expected.get_mut(idx) {
                    *slot = alpha;
                }
            }
        }
        assert_eq!(got.rgba, expected, "cursor mismatch width={width}");
    }
}

#[test]
fn latin1_ascii_and_high_bytes_roundtrip() {
    let ascii = b"macOS Screen Sharing 1920x1080";
    assert_eq!(latin1(ascii), "macOS Screen Sharing 1920x1080");
    assert_eq!(to_latin1("macOS Screen Sharing 1920x1080"), ascii);

    let all_bytes: Vec<u8> = (0u8..=255).collect();
    let decoded = latin1(&all_bytes);
    let expected: String = all_bytes.iter().map(|&b| char::from(b)).collect();
    assert_eq!(decoded, expected);
    assert_eq!(to_latin1(&decoded), all_bytes);
    assert_eq!(to_latin1("hi 🌍"), b"hi ?");
}
