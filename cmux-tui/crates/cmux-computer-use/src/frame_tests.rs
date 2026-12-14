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
