use super::*;

fn at(pixels: &[u8], side: usize, scale: f64, x: f64, y: f64) -> [u8; 4] {
    let (px, py) = ((x * scale) as usize, (y * scale) as usize);
    let i = (py * side + px) * 4;
    [pixels[i], pixels[i + 1], pixels[i + 2], pixels[i + 3]]
}

/// https://github.com/manaflow-ai/cmux/issues/66185: a Cloud machine's agent cursor is the Mac's: the logo's kite on a
/// clear background, its tip on the event's point.
#[test]
fn the_kite_is_the_logo_with_no_background_at_one_and_two_pixels_a_point() {
    assert_eq!(point(KITE_APEX), TIP);
    for scale in [1.0, 2.0] {
        let (pixels, side, mask) = bitmap(scale);
        assert_eq!(side, (SIZE * scale) as usize);
        assert_eq!(pixels.len(), side * side * 4);
        assert_eq!(mask.len(), side * side);
        // No tile: the corners and the space outside the kite stay clear.
        for (x, y) in [(0.2, 0.2), (23.8, 0.2), (0.2, 23.8), (23.8, 23.8), (20.0, 4.0), (4.0, 20.0)]
        {
            assert_eq!(at(&pixels, side, scale, x, y)[3], 0, "({x}, {y}) at {scale}x is clear");
        }
        // Just inside the tip: the logo's sky blue, opaque (BGRA).
        let [b, g, r, a] = at(&pixels, side, scale, 3.6, 3.6);
        assert_eq!(a, 255, "opaque near the tip at {scale}x");
        assert!(b > 230 && g > 150 && r < 140, "sky blue near the tip: {r} {g} {b}");
        // The body: cmux blue to deep blue, opaque.
        let mid = point((100.0, 110.0));
        let [b, g, r, a] = at(&pixels, side, scale, mid.0, mid.1);
        assert_eq!(a, 255);
        assert!(b > 230 && (90..170).contains(&g) && r < 80, "blue body: {r} {g} {b}");
        // The mask is the kite's own pixels: on in the body, off in the clear corners.
        let cell = |x: f64, y: f64| ((y * scale) as usize) * side + (x * scale) as usize;
        assert!(mask[cell(mid.0, mid.1)]);
        assert!(!mask[cell(0.2, 23.8)]);
    }
}

#[test]
fn the_shadow_sits_under_the_kite_and_never_past_its_box() {
    let (pixels, side, mask) = bitmap(1.0);
    // Below the tail, outside the kite: the shadow's dark blue, partly clear.
    let tail = point((84.5, 190.0));
    let (x, y) = (tail.0 as usize, (tail.1 + 0.5) as usize);
    let mut shaded = 0;
    for row in y.saturating_sub(2)..(y + 2).min(side) {
        for col in x.saturating_sub(2)..(x + 2).min(side) {
            let i = row * side + col;
            let alpha = pixels[i * 4 + 3];
            if !mask[i] && alpha > 0 {
                assert!(alpha < 200, "the shadow is soft: {alpha}");
                shaded += 1;
            }
        }
    }
    assert!(shaded > 0, "some shadow shows below the tail");
    // Premultiplied: no channel above its alpha.
    for p in pixels.chunks_exact(4) {
        assert!(p[0] <= p[3] && p[1] <= p[3] && p[2] <= p[3], "premultiplied: {p:?}");
    }
}

#[test]
fn the_outline_is_closed_and_inside_the_box() {
    let line = outline();
    assert_eq!(line.len(), KITE.len() * 13);
    for (x, y) in line {
        assert!((0.0..SIZE).contains(&x) && (0.0..SIZE).contains(&y), "({x}, {y}) in the box");
    }
}
