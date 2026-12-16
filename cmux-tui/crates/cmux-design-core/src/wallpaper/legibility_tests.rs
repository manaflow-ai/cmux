use super::*;

fn rgb(hex: u32) -> Rgb {
    let c = |s: u32| f64::from((hex >> s) & 0xff) / 255.0;
    Rgb { red: c(16), green: c(8), blue: c(0) }
}

/// Claude Light's surface and inks (ThemeTokens.derive of #FAF9F5 / #141413).
fn claude_light() -> Inks {
    Inks {
        surface: rgb(0xFAF9F5),
        primary: rgb(0x141413),
        secondary: rgb(0x646462),
        tertiary: rgb(0x80807D),
    }
}

/// Solarized Light: low contrast, so it needs more veil.
fn solarized_light() -> Inks {
    Inks {
        surface: rgb(0xFDF6E3),
        primary: rgb(0x586E75),
        secondary: rgb(0x6B7F85),
        tertiary: rgb(0x839496),
    }
}

fn picture(width: usize, height: usize, at: impl Fn(usize, usize) -> [u8; 3]) -> Vec<u8> {
    let mut out = Vec::with_capacity(width * height * 4);
    for y in 0..height {
        for x in 0..width {
            out.extend(at(x, y));
            out.push(255);
        }
    }
    out
}

fn stats(width: usize, height: usize, at: impl Fn(usize, usize) -> [u8; 3]) -> PictureStats {
    read(&picture(width, height, at), width, height, width * 4).expect("stats")
}

#[test]
fn a_bright_calm_picture_takes_a_light_wash() {
    let s = stats(64, 40, |_, _| [240, 200, 40]);
    assert!(s.busyness < 0.01);
    let v = veil(&claude_light(), &s, 0.76);
    assert!(v.wash <= WASH_MIN + 1e-9, "wash {}", v.wash);
}

#[test]
fn a_dark_busy_picture_takes_the_fixed_wash_at_most() {
    let s = stats(64, 40, |x, y| if (x + y) % 2 == 0 { [10, 10, 30] } else { [200, 180, 120] });
    assert!(s.busyness > 0.9);
    let v = veil(&claude_light(), &s, 0.76);
    assert!(v.wash <= 0.76 + 1e-9);
}

#[test]
fn the_automatic_wash_never_exceeds_the_fixed_one() {
    for gray in [0u8, 40, 90, 160, 230] {
        let s = stats(32, 32, |_, _| [gray, gray, gray]);
        for fixed in [0.64, 0.7, 0.76] {
            assert!(veil(&solarized_light(), &s, fixed).wash <= fixed + 1e-9);
        }
    }
}

/// Wherever the wash is under its ceiling, window text meets its floor over the reference color, and card text
/// meets its floor over the darkest color, for a pale and a low-contrast theme.
#[test]
fn text_holds_its_contrast_whatever_the_picture() {
    for inks in [claude_light(), solarized_light()] {
        for gray in [0u8, 30, 70, 120, 180, 240] {
            for hue in [[1.0, 0.2, 0.2], [0.2, 1.0, 0.2], [0.2, 0.3, 1.0], [1.0, 1.0, 1.0]] {
                let c = [0, 1, 2].map(|k| (f64::from(gray) * hue[k]) as u8);
                let s = stats(16, 16, |_, _| c);
                let v = veil(&inks, &s, 0.76);
                let window = over(inks.surface, v.wash, s.reference);
                if v.wash < 0.76 - 1e-6 {
                    assert!(contrast(inks.primary, window) >= WINDOW_PRIMARY - 1e-6);
                    assert!(contrast(inks.secondary, window) >= WINDOW_SECONDARY - 1e-6);
                }
                let card = over(inks.surface, v.card_lift, over(inks.surface, v.wash, s.darkest));
                if v.card_lift < LIFT_MAX - 1e-6 {
                    assert!(
                        contrast(inks.secondary, card) >= CARD_SECONDARY - 1e-6,
                        "{gray} {hue:?}"
                    );
                    assert!(contrast(inks.tertiary, card) >= CARD_TERTIARY - 1e-6);
                }
            }
        }
    }
}

#[test]
fn a_lone_dark_pixel_does_not_set_the_wash() {
    let calm = stats(64, 40, |_, _| [230, 230, 220]);
    let speck = stats(64, 40, |x, y| if (x, y) == (10, 10) { [0, 0, 0] } else { [230, 230, 220] });
    let (a, b) = (veil(&claude_light(), &calm, 0.76), veil(&claude_light(), &speck, 0.76));
    assert!((a.wash - b.wash).abs() < 1e-9);
}

#[test]
fn transparent_and_oversized_pictures_are_none() {
    assert!(read(&[0; 64], 4, 4, 16).is_none());
    assert!(read(&picture(200, 10, |_, _| [1, 2, 3]), 200, 10, 800).is_none());
    assert!(read(&[255; 8], 4, 4, 16).is_none());
}
