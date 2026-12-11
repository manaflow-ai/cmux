//! The automatic veil over a background picture in a light theme: how much of the theme background the window
//! lays over the picture (the wash) and how much more a card lays under its rows (the card lift), chosen per theme
//! and per picture so the picture shows as much as text stays readable.
//!
//! Leo, 2026-12-11: "find the best option for everything. maybe we can ave an tuomatic thing" (after the
//! light-tint grid of cmux#80176, where one fixed wash nearly erased Klimt's garden under pale themes; his first
//! ask was a softer tint, so the wallpaper shows).
//!
//! The picture is read once when it loads (or rotates in): [`read`] takes a small premultiplied RGBA copy and
//! keeps its 2nd-percentile and darkest colors (after a 3 by 3 box blur, so a stray dark pixel under a glyph does
//! not set the wash) and how busy it is. [`veil`] then solves, from the theme's own surface and inks:
//!
//! - the least wash at which primary text holds [`WINDOW_PRIMARY`] and secondary [`WINDOW_SECONDARY`] over the
//!   picture's 2nd-percentile color, both raised by up to [`BUSY_MARGIN`] on a busy picture, never more than the
//!   theme's fixed wash (`ThemeTokens.wallpaperTintOpacity`: the automatic veil only ever softens);
//! - then the least card lift at which secondary holds [`CARD_SECONDARY`] and tertiary [`CARD_TERTIARY`] on a card
//!   over the picture's darkest color under that wash.
//!
//! Dark themes keep their fixed tint: the app asks for a veil only in a light theme.

use serde::{Deserialize, Serialize};

use super::light::Rgb;

/// The lightest wash the solver tries.
pub const WASH_MIN: f64 = 0.30;
/// The heaviest wash it gives (a theme's fixed wash caps it lower).
pub const WASH_MAX: f64 = 0.90;
/// The least a card lifts over a picture.
pub const LIFT_MIN: f64 = 0.45;
/// The most a card lifts (some of the picture still reads through).
pub const LIFT_MAX: f64 = 0.95;
/// Primary text on the window over the picture (WCAG AA).
pub const WINDOW_PRIMARY: f64 = 4.5;
/// Secondary text on the window over the picture (WCAG for UI text and large text).
pub const WINDOW_SECONDARY: f64 = 3.0;
/// Secondary text on a card: 4.5:1 and a margin for the web card's 4.5% ink film.
pub const CARD_SECONDARY: f64 = 4.7;
/// Tertiary text on a card: 3:1 and the same margin.
pub const CARD_TERTIARY: f64 = 3.2;
/// How much more contrast window text asks for on the busiest picture (a calm one asks for none).
pub const BUSY_MARGIN: f64 = 0.2;
/// The longest side [`read`] accepts.
pub const MAX_SIDE: usize = 128;

/// What [`read`] keeps of a picture.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PictureStats {
    /// The 2nd-percentile color by luminance, after a 3 by 3 box blur: what window text is held against.
    pub reference: Rgb,
    /// The darkest color after the blur: what card text is held against.
    pub darkest: Rgb,
    /// 0 (flat) to 1 (as busy as a dense painting): the mean luminance step between neighbours.
    pub busyness: f64,
}

/// A light theme's surface and inks.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Inks {
    pub surface: Rgb,
    pub primary: Rgb,
    pub secondary: Rgb,
    pub tertiary: Rgb,
}

/// The veil [`veil`] chose.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Veil {
    /// The window's wash: the theme background's alpha over the picture.
    pub wash: f64,
    /// A card's lift: the theme background's alpha under its rows, over the window.
    pub card_lift: f64,
}

fn linear(c: f64) -> f64 {
    if c <= 0.04045 { c / 12.92 } else { ((c + 0.055) / 1.055).powf(2.4) }
}

/// WCAG relative luminance of an sRGB color.
pub fn luminance(c: Rgb) -> f64 {
    0.2126 * linear(c.red) + 0.7152 * linear(c.green) + 0.0722 * linear(c.blue)
}

/// WCAG contrast ratio.
pub fn contrast(a: Rgb, b: Rgb) -> f64 {
    let (x, y) = (luminance(a), luminance(b));
    (x.max(y) + 0.05) / (x.min(y) + 0.05)
}

fn over(top: Rgb, alpha: f64, bottom: Rgb) -> Rgb {
    let m = |t: f64, b: f64| alpha * t + (1.0 - alpha) * b;
    Rgb {
        red: m(top.red, bottom.red),
        green: m(top.green, bottom.green),
        blue: m(top.blue, bottom.blue),
    }
}

/// The stats of a small premultiplied RGBA8 picture, rows top first, `bytes_per_row` apart; None for an empty,
/// too large (over [`MAX_SIDE`] a side) or fully transparent picture, or a buffer shorter than its size.
pub fn read(
    pixels: &[u8],
    width: usize,
    height: usize,
    bytes_per_row: usize,
) -> Option<PictureStats> {
    if width == 0
        || height == 0
        || width > MAX_SIDE
        || height > MAX_SIDE
        || bytes_per_row < width * 4
    {
        return None;
    }
    if pixels.len() < bytes_per_row * (height - 1) + width * 4 {
        return None;
    }
    // Straight colors; a transparent pixel is none (it shows the theme background, not the picture).
    let mut colors: Vec<Option<[f64; 3]>> = Vec::with_capacity(width * height);
    for y in 0..height {
        for x in 0..width {
            let i = y * bytes_per_row + x * 4;
            let Some(&alpha) = pixels.get(i + 3) else { return None };
            let Some(rgb) = pixels.get(i..i + 3) else { return None };
            let a = f64::from(alpha);
            let color = if a > 0.0 {
                let mut components =
                    rgb.iter().map(|&component| (f64::from(component) / a).clamp(0.0, 1.0));
                let (Some(red), Some(green), Some(blue)) =
                    (components.next(), components.next(), components.next())
                else {
                    return None;
                };
                Some([red, green, blue])
            } else {
                None
            };
            colors.push(color);
        }
    }
    let mut blurred: Vec<Rgb> = Vec::with_capacity(width * height);
    for y in 0..height {
        for x in 0..width {
            let (mut sum, mut n) = ([0.0; 3], 0.0);
            for dy in y.saturating_sub(1)..=(y + 1).min(height - 1) {
                for dx in x.saturating_sub(1)..=(x + 1).min(width - 1) {
                    if let Some(Some(c)) = colors.get(dy * width + dx) {
                        for (total, component) in sum.iter_mut().zip(c) {
                            *total += component;
                        }
                        n += 1.0;
                    }
                }
            }
            if n > 0.0 && colors.get(y * width + x).is_some_and(Option::is_some) {
                let [red, green, blue] = sum;
                blurred.push(Rgb { red: red / n, green: green / n, blue: blue / n });
            }
        }
    }
    if blurred.is_empty() {
        return None;
    }
    let mut by_luminance: Vec<(f64, Rgb)> = blurred.iter().map(|&c| (luminance(c), c)).collect();
    by_luminance.sort_by(|a, b| a.0.total_cmp(&b.0));
    let Some((_, darkest)) = by_luminance.first().copied() else { return None };
    let reference_index = ((by_luminance.len() - 1) as f64 * 0.02) as usize;
    let Some((_, reference)) = by_luminance.get(reference_index).copied() else { return None };
    // Busyness: the mean step in perceptual lightness between a pixel and its right and lower neighbours.
    let lightness: Vec<Option<f64>> = colors
        .iter()
        .map(|c| c.map(|[red, green, blue]| luminance(Rgb { red, green, blue }).powf(1.0 / 2.2)))
        .collect();
    let (mut steps, mut count) = (0.0, 0.0);
    for y in 0..height {
        for x in 0..width {
            let Some(here) = lightness.get(y * width + x).copied().flatten() else { continue };
            for (nx, ny) in [(x + 1, y), (x, y + 1)] {
                if nx < width
                    && ny < height
                    && let Some(there) = lightness.get(ny * width + nx).copied().flatten()
                {
                    steps += (here - there).abs();
                    count += 1.0;
                }
            }
        }
    }
    let busyness = if count > 0.0 { (steps / count / 0.08).min(1.0) } else { 0.0 };
    Some(PictureStats { reference, darkest, busyness })
}

/// The least value in `low..=high` at which `holds` (monotone: once it holds it keeps holding), else `high`.
fn least(low: f64, high: f64, holds: impl Fn(f64) -> bool) -> f64 {
    if holds(low) {
        return low;
    }
    if !holds(high) {
        return high;
    }
    let (mut lo, mut hi) = (low, high);
    for _ in 0..24 {
        let mid = (lo + hi) / 2.0;
        if holds(mid) { hi = mid } else { lo = mid }
    }
    hi
}

/// The veil for a light theme over a picture with `stats`; `fixed_wash` is the theme's own wash
/// (`ThemeTokens.wallpaperTintOpacity`), the most the automatic wash gives.
pub fn veil(inks: &Inks, stats: &PictureStats, fixed_wash: f64) -> Veil {
    let margin = 1.0 + BUSY_MARGIN * stats.busyness.clamp(0.0, 1.0);
    let ceiling = fixed_wash.clamp(WASH_MIN, WASH_MAX);
    let wash = least(WASH_MIN, ceiling, |a| {
        let ground = over(inks.surface, a, stats.reference);
        contrast(inks.primary, ground) >= WINDOW_PRIMARY * margin
            && contrast(inks.secondary, ground) >= WINDOW_SECONDARY * margin
    });
    let window = over(inks.surface, wash, stats.darkest);
    let card_lift = least(LIFT_MIN, LIFT_MAX, |l| {
        let ground = over(inks.surface, l, window);
        contrast(inks.secondary, ground) >= CARD_SECONDARY
            && contrast(inks.tertiary, ground) >= CARD_TERTIARY
    });
    Veil { wash, card_lift }
}

#[cfg(test)]
#[path = "legibility_tests.rs"]
mod tests;
