use base64::Engine as _;

use super::*;

fn frame(w: u32, h: u32, scale: f64) -> RawFrame {
    RawFrame {
        width: w,
        height: h,
        rgba: vec![255; (w * h * 4) as usize],
        scale,
        origin: Point { x: 100.0, y: 50.0 },
    }
}

#[test]
fn downscales_and_maps_back_to_points() {
    let f = frame(2912, 1820, 2.0); // a 1456x910 pt display at 2x
    let e = process(f, &[], DEFAULT_MAX_EDGE, None, false).unwrap();
    assert_eq!((e.geometry.width, e.geometry.height), (1456, 910));
    assert!((e.geometry.points_per_pixel - 1.0).abs() < 1e-9);
    assert!((e.geometry.points_per_pixel_y - 1.0).abs() < 1e-9);
    assert_eq!(e.geometry.to_global(10.0, 20.0), Point { x: 110.0, y: 70.0 });
    assert!(e.png_base64.is_some());
}

#[test]
fn unchanged_frames_send_no_image() {
    let a = process(frame(40, 30, 1.0), &[], 100, None, false).unwrap();
    let b = process(frame(40, 30, 1.0), &[], 100, Some(a.digest), false).unwrap();
    assert!(b.unchanged && b.png_base64.is_none());
    let c = process(frame(40, 30, 1.0), &[], 100, Some(a.digest), true).unwrap();
    assert!(c.png_base64.is_some());
}

#[test]
fn redaction_paints_the_denied_window_out() {
    let mut f = frame(20, 20, 2.0); // 10x10 pt at (100, 50)
    let n = redact(&mut f, &[Rect { x: 100.0, y: 50.0, width: 5.0, height: 5.0 }]);
    assert_eq!(n, 1);
    assert_eq!(f.rgba[0], 24); // top-left pixel redacted
    let last = f.rgba.len() - 4;
    assert_eq!(f.rgba[last], 255); // bottom-right untouched
    // Outside the frame: nothing.
    assert_eq!(redact(&mut f, &[Rect { x: 0.0, y: 0.0, width: 10.0, height: 10.0 }]), 0);
}

#[test]
fn rejects_short_buffers() {
    let mut f = frame(4, 4, 1.0);
    f.rgba.truncate(10);
    assert!(process(f, &[], 100, None, false).is_err());
}

#[test]
fn native_size_pixels_are_borrowed_after_redaction() {
    let mut raw = frame(40, 30, 2.0);
    let rect = Rect { x: 101.0, y: 51.0, width: 2.0, height: 2.0 };
    assert_eq!(redact(&mut raw, &[rect]), 1);
    let (w, h, pixels) = downscale_pixels(&raw, 40);
    assert_eq!((w, h), (40, 30));
    assert!(matches!(&pixels, Cow::Borrowed(_)));
    assert_eq!(pixels.as_ptr(), raw.rgba.as_ptr());
    assert_eq!(&pixels[(2 * 40 + 2) * 4..(2 * 40 + 3) * 4], &[24, 24, 28, 255]);

    // The public owned-buffer API remains identical for recording callers.
    assert_eq!(downscale(&raw, 40), (w, h, raw.rgba.clone()));
    let (_, _, smaller) = downscale_pixels(&raw, 20);
    assert!(matches!(smaller, Cow::Owned(_)));
}

#[test]
fn native_size_encoded_png_preserves_pixels_and_geometry() {
    let raw = frame(40, 30, 2.0);
    let rects = [Rect { x: 99.5, y: 49.5, width: 3.0, height: 3.0 }];
    let mut expected = raw.clone();
    redact(&mut expected, &rects);
    let encoded = process(raw, &rects, 40, None, false).unwrap();
    assert_eq!(encoded.geometry.width, 40);
    assert_eq!(encoded.geometry.height, 30);
    assert_eq!(encoded.geometry.points_per_pixel, 0.5);
    assert_eq!(encoded.digest, fnv(&expected.rgba));
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(encoded.png_base64.unwrap())
        .unwrap();
    let decoder = png::Decoder::new(std::io::Cursor::new(bytes));
    let mut reader = decoder.read_info().unwrap();
    let mut decoded = vec![0; expected.rgba.len()];
    let info = reader.next_frame(&mut decoded).unwrap();
    assert_eq!((info.width, info.height), (40, 30));
    assert_eq!(&decoded[..info.buffer_size()], expected.rgba.as_slice());
}

#[test]
#[ignore = "release-mode stage timing; run explicitly with --ignored --nocapture"]
fn profile_frame_stages() {
    use std::hint::black_box;
    use std::time::Instant;

    // Synthetic desktop-like edges and gradients, no real screenshot data.
    for (width, height) in [(1456, 910), (2912, 1820), (3840, 2160)] {
        let mut source = frame(width, height, 2.0);
        for (i, pixel) in source.rgba.chunks_exact_mut(4).enumerate() {
            let x = i % width as usize;
            let y = i / width as usize;
            pixel.copy_from_slice(&[
                ((x / 8 + y / 4) % 256) as u8,
                ((x / 3 + y / 16) % 256) as u8,
                if (x / 12 + y / 20) % 2 == 0 { 32 } else { 224 },
                255,
            ]);
        }
        let rects = [Rect {
            x: 120.0,
            y: 70.0,
            width: f64::from(width) / 8.0,
            height: f64::from(height) / 8.0,
        }];
        let mut timings = [[0.0_f64; 7]; 7];
        for run in 0..7 {
            let mut raw = source.clone();
            let start = Instant::now();
            let cloned = black_box(raw.rgba.clone());
            timings[0][run] = start.elapsed().as_secs_f64() * 1000.0;
            drop(cloned);

            let start = Instant::now();
            black_box(redact(&mut raw, &rects));
            timings[1][run] = start.elapsed().as_secs_f64() * 1000.0;

            let start = Instant::now();
            let (w, h, pixels) = black_box(downscale_pixels(&raw, DEFAULT_MAX_EDGE));
            timings[2][run] = start.elapsed().as_secs_f64() * 1000.0;

            let start = Instant::now();
            let digest = black_box(fnv(&pixels));
            timings[3][run] = start.elapsed().as_secs_f64() * 1000.0;

            let start = Instant::now();
            let png = black_box(encode_png(w, h, &pixels).unwrap());
            timings[4][run] = start.elapsed().as_secs_f64() * 1000.0;

            let start = Instant::now();
            let b64 = black_box(base64::engine::general_purpose::STANDARD.encode(&png));
            timings[5][run] = start.elapsed().as_secs_f64() * 1000.0;
            drop(pixels);
            drop((png, b64, raw));

            let input = source.clone();
            let start = Instant::now();
            let unchanged = black_box(
                process(input, &rects, DEFAULT_MAX_EDGE, Some(digest), false).unwrap(),
            );
            timings[6][run] = start.elapsed().as_secs_f64() * 1000.0;
            assert!(unchanged.unchanged && unchanged.png_base64.is_none());
        }
        let names = ["clone", "redact", "resize", "hash", "png", "base64", "unchanged_pipeline"];
        for (name, samples) in names.into_iter().zip(&mut timings) {
            samples.sort_by(f64::total_cmp);
            eprintln!(
                "frame_stage {width}x{height} {name} median_ms={:.4} max_ms={:.4}",
                samples[3], samples[6]
            );
        }
    }
}

#[test]
fn redaction_precedes_resampling_digest_and_encoding() {
    let origin = Point { x: -40.0, y: 20.0 };
    let rects = [Rect { x: -39.0, y: 21.0, width: 4.0, height: 3.0 }];
    let fixture = |value: u8| {
        let mut f = frame(12, 8, 1.5);
        f.origin = origin;
        for y in 2..6 {
            for x in 2..7 {
                let i = (y * 12 + x) * 4;
                f.rgba[i..i + 3].fill(value);
            }
        }
        f
    };

    for max_edge in [5, 12, 100] {
        let a = process(fixture(17), &rects, max_edge, None, false).unwrap();
        let b = process(fixture(231), &rects, max_edge, None, false).unwrap();
        assert_eq!(a.redacted, 1);
        assert_eq!(a.geometry, b.geometry);
        assert_eq!(a.digest, b.digest);
        assert_eq!(a.png_base64, b.png_base64);
        let c = process(fixture(91), &rects, max_edge, Some(a.digest), false).unwrap();
        assert!(c.unchanged);
        assert!(c.png_base64.is_none());
    }
}

#[test]
fn observation_dedup_requires_identical_coordinate_mapping() {
    let original = frame(12, 8, 1.0);
    let first = process_observation(original.clone(), &[], 40, None, false).unwrap();
    let previous = Some((first.geometry, first.digest));
    let same = process_observation(original.clone(), &[], 40, previous, false).unwrap();
    assert!(same.unchanged && same.png_base64.is_none());

    let mut moved = original.clone();
    moved.origin = Point { x: -200.0, y: 55.0 };
    let mut scaled = original.clone();
    scaled.scale = 1.25;
    // Identical RGBA byte count and content, different image dimensions.
    let resized = frame(8, 12, 1.0);
    for raw in [moved, scaled, resized] {
        let changed = process_observation(raw, &[], 40, previous, false).unwrap();
        assert_eq!(changed.digest, first.digest);
        assert_ne!(changed.geometry, first.geometry);
        assert!(!changed.unchanged && changed.png_base64.is_some());
    }

    let forced = process_observation(original, &[], 40, previous, true).unwrap();
    assert!(forced.unchanged && forced.png_base64.is_some());
}

#[test]
fn metadata_observations_preserve_redacted_digest_and_mapping() {
    let raw = frame(40, 30, 2.0);
    let rects = [Rect { x: 101.0, y: 51.0, width: 2.0, height: 2.0 }];
    for max_edge in [20, 100] {
        let full = process_observation(raw.clone(), &rects, max_edge, None, true).unwrap();
        let before = png_encodes();
        let metadata =
            process_observation_metadata(raw.clone(), &rects, max_edge, None).unwrap();
        assert_eq!(metadata.geometry, full.geometry);
        assert_eq!(metadata.digest, full.digest);
        assert_eq!(metadata.redacted, full.redacted);
        assert!(!metadata.unchanged && metadata.png_base64.is_none());
        let same = process_observation_metadata(
            raw.clone(),
            &rects,
            max_edge,
            Some((metadata.geometry, metadata.digest)),
        )
        .unwrap();
        assert!(same.unchanged && same.png_base64.is_none());
        assert_eq!(png_encodes(), before);
    }
    assert!(process_observation_metadata(frame(0, 30, 1.0), &[], 100, None).is_err());
    let mut malformed = raw;
    malformed.rgba.clear();
    assert!(process_observation_metadata(malformed, &[], 100, None).is_err());
}

#[test]
fn rounded_resize_preserves_both_axes_at_negative_origins() {
    // 103x77 at 1.25x -> 37x28. The axes have different resize ratios.
    let mut raw = frame(103, 77, 1.25);
    raw.origin = Point { x: -150.0, y: -80.0 };
    let g = process(raw, &[], 37, None, false).unwrap().geometry;
    assert_eq!((g.width, g.height), (37, 28));
    let edge = g.to_global(37.0, 28.0);
    assert!((edge.x - (-150.0 + 103.0 / 1.25)).abs() < 1e-9);
    assert!((edge.y - (-80.0 + 77.0 / 1.25)).abs() < 1e-9);
    let r = Rect {
        x: -150.0,
        y: -80.0,
        width: 103.0 / 1.25,
        height: 77.0 / 1.25,
    };
    assert_eq!(g.to_pixels(&r), Rect { x: 0.0, y: 0.0, width: 37.0, height: 28.0 });
}

#[test]
fn seeded_resize_geometry_preserves_target_positions() {
    // Tiny synthetic captures keep this independent of an OS, display and model.
    let mut seed = 0x3c60_93b9_u32;
    let mut next = || {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        seed
    };
    for trial in 0..64 {
        let w = 25 + next() % 99;
        let h = 25 + next() % 99;
        let scale = [1.0, 1.25, 1.5, 2.0][(next() >> 16) as usize % 4];
        let max_edge = 17 + next() % 31;
        let origin = Point {
            x: (next() % 400) as f64 - 200.0,
            y: (next() % 400) as f64 - 200.0,
        };
        let mut raw = frame(w, h, scale);
        raw.origin = origin;
        let g = process(raw, &[], max_edge, None, false).unwrap().geometry;
        // Pick an integer screenshot position. The oracle derives each desktop
        // coordinate from the original extent and the independently rounded image.
        let px = next() % g.width;
        let py = next() % g.height;
        let expected = Point {
            x: origin.x + (px as f64 / g.width as f64) * (w as f64 / scale),
            y: origin.y + (py as f64 / g.height as f64) * (h as f64 / scale),
        };
        let actual = g.to_global(px as f64, py as f64);
        assert!(
            (actual.x - expected.x).abs() < 1e-9 && (actual.y - expected.y).abs() < 1e-9,
            "seeded trial {trial}: {w}x{h} at {scale}, {actual:?} != {expected:?}"
        );
        let r = Rect { x: expected.x, y: expected.y, width: 0.0, height: 0.0 };
        let mapped = g.to_pixels(&r);
        assert_eq!((mapped.x, mapped.y), (px as f64, py as f64), "seeded trial {trial}");
    }
}

#[test]
fn cached_columns_match_area_average_reference() {
    fn reference(raw: &RawFrame, max_edge: u32) -> (u32, u32, Vec<u8>) {
        let (w, h) = (raw.width, raw.height);
        let long = w.max(h);
        if long <= max_edge {
            return (w, h, raw.rgba.clone());
        }
        let k = max_edge as f64 / long as f64;
        let nw = ((w as f64 * k).round() as u32).max(1);
        let nh = ((h as f64 * k).round() as u32).max(1);
        let mut expected = Vec::new();
        for y in 0..nh {
            for x in 0..nw {
                let x0 = x * w / nw;
                let x1 = ((x + 1) * w).div_ceil(nw).min(w).max(x0 + 1);
                let y0 = y * h / nh;
                let y1 = ((y + 1) * h).div_ceil(nh).min(h).max(y0 + 1);
                let mut acc = [0u64; 4];
                let mut count = 0u64;
                for sy in y0..y1 {
                    for sx in x0..x1 {
                        let start = ((sy * w + sx) * 4) as usize;
                        if let Some(pixel) = raw.rgba.get(start..start + 4) {
                            for (sum, byte) in acc.iter_mut().zip(pixel) {
                                *sum += u64::from(*byte);
                            }
                            count += 1;
                        }
                    }
                }
                expected.extend(acc.map(|sum| (sum / count.max(1)) as u8));
            }
        }
        (nw, nh, expected)
    }

    for w in 1..=12 {
        for h in 1..=12 {
            let mut raw = frame(w, h, 1.0);
            for (i, byte) in raw.rgba.iter_mut().enumerate() {
                *byte = ((i * 37 + i / 17 * 11) % 256) as u8;
            }
            let full_len = raw.rgba.len();
            // Exercise both complete and truncated buffers, including partial pixels.
            for len in [full_len, full_len / 2 + 1, full_len / 2, 0] {
                raw.rgba.truncate(len);
                for max_edge in 0..=12 {
                    assert_eq!(
                        downscale(&raw, max_edge),
                        reference(&raw, max_edge),
                        "{w}x{h}, bytes {len}, max edge {max_edge}"
                    );
                }
            }
        }
    }
}
