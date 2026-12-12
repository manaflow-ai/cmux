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
    let e = process(f, &[], DEFAULT_MAX_EDGE, None, false, false).unwrap();
    assert_eq!((e.geometry.width, e.geometry.height), (1456, 910));
    assert!((e.geometry.points_per_pixel - 1.0).abs() < 1e-9);
    assert_eq!(e.geometry.to_global(10.0, 20.0), Point { x: 110.0, y: 70.0 });
    assert_eq!(e.image.unwrap().mime, MIME_JPEG);
}

#[test]
fn unchanged_frames_send_no_image() {
    let a = process(frame(40, 30, 1.0), &[], 100, None, false, false).unwrap();
    let b = process(frame(40, 30, 1.0), &[], 100, Some(a.digest), false, false).unwrap();
    assert!(b.unchanged && b.image.is_none());
    let c = process(frame(40, 30, 1.0), &[], 100, Some(a.digest), true, false).unwrap();
    assert!(c.image.is_some());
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
    assert!(process(f, &[], 100, None, false, false).is_err());
}

#[test]
fn screens_go_out_as_jpeg_and_lossless_or_tiny_flat_frames_as_png() {
    let f = frame(800, 600, 1.0);
    let jpeg = process(f, &[], DEFAULT_MAX_EDGE, None, false, false).unwrap().image.unwrap();
    assert_eq!(jpeg.mime, MIME_JPEG);
    let bytes = base64::engine::general_purpose::STANDARD.decode(&jpeg.base64).unwrap();
    assert_eq!(&bytes[..2], &[0xff, 0xd8]);
    let png = process(frame(800, 600, 1.0), &[], DEFAULT_MAX_EDGE, None, false, true);
    assert_eq!(png.unwrap().image.unwrap().mime, MIME_PNG);
    // A flat 40x30 frame is a few dozen bytes as PNG, smaller than any JPEG.
    let tiny = process(frame(40, 30, 1.0), &[], 100, None, false, false).unwrap();
    assert_eq!(tiny.image.unwrap().mime, MIME_PNG);
}
