use super::*;
use crate::capture::Rect;

fn view(src: Rect, out: (u32, u32)) -> View {
    View { src, out }
}

#[test]
fn an_unscaled_view_keeps_the_position_and_the_pixels() {
    let v = view(Rect { x: 0, y: 0, w: 1920, h: 1080 }, (1920, 1080)); // struct-literal-ok: value type
    assert_eq!(to_stream(&v, 100, 50), (100, 50));
    let img = to_image(2, 1, 1, 0, &[0xff10_2030, 0x8040_4040], &v).unwrap();
    assert_eq!((img.width, img.height, img.hot_x, img.hot_y), (2, 1, 1, 0));
    assert_eq!(img.rgba, [0x10, 0x20, 0x30, 0xff, 0x40, 0x40, 0x40, 0x80]);
}

#[test]
fn a_halved_view_halves_the_position_and_the_shape() {
    let v = view(Rect { x: 1920, y: 0, w: 1920, h: 1080 }, (960, 540)); // struct-literal-ok: value type
    assert_eq!(to_stream(&v, 1920 + 200, 100), (100, 50));
    assert_eq!(to_stream(&v, 0, 0).0, -960, "off the view: outside the frame");
    let img = to_image(4, 4, 2, 2, &[0xffff_ffff; 16], &v).unwrap();
    assert_eq!((img.width, img.height, img.hot_x, img.hot_y), (2, 2, 1, 1));
}

#[test]
fn a_short_image_is_refused() {
    let v = view(Rect { x: 0, y: 0, w: 10, h: 10 }, (10, 10)); // struct-literal-ok: value type
    assert!(to_image(2, 2, 0, 0, &[0; 3], &v).is_none());
    assert!(to_image(0, 2, 0, 0, &[], &v).is_none());
}
