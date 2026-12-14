use super::fit;
use crate::desktop::{Point, RawFrame};

fn frame(width: u32, height: u32) -> RawFrame {
    RawFrame {
        width,
        height,
        rgba: vec![90; width as usize * height as usize * 4],
        scale: 2.0,
        origin: Point { x: 12.0, y: 24.0 },
    }
}

#[test]
fn recording_fit_reuses_already_sized_even_frame() {
    let raw = frame(1920, 1080);
    let allocation = raw.rgba.as_ptr();
    let fitted = fit(raw, 1920);
    assert_eq!((fitted.width, fitted.height), (1920, 1080));
    assert_eq!(fitted.rgba.as_ptr(), allocation);
    assert_eq!(fitted.rgba.len(), 1920 * 1080 * 4);
    assert!(fitted.rgba.iter().all(|&byte| byte == 90));
    assert_eq!(fitted.scale, 2.0);
    assert_eq!(fitted.origin.x, 12.0);
    assert_eq!(fitted.origin.y, 24.0);
}

#[test]
fn recording_fit_keeps_downscaling_and_even_dimension_correction() {
    let scaled = fit(frame(8, 4), 4);
    assert_eq!((scaled.width, scaled.height), (4, 2));
    assert_eq!(scaled.rgba, vec![90; 4 * 2 * 4]);
    assert_eq!(scaled.scale, 1.0);
    assert_eq!(scaled.origin.x, 12.0);
    assert_eq!(scaled.origin.y, 24.0);

    let odd = fit(frame(5, 3), 8);
    assert_eq!((odd.width, odd.height), (4, 2));
    assert_eq!(odd.rgba, vec![90; 4 * 2 * 4]);

    let narrow = fit(frame(1, 4), 4);
    assert_eq!((narrow.width, narrow.height), (2, 4));
    assert_eq!(narrow.rgba, vec![90; 2 * 4 * 4]);
}
