//! A terminal scheme and chrome accent from a background image: sample on a
//! grid, split into swatches by median cut (deterministic, no random seeds),
//! pick the page ground and accent from the swatches, and hold text and ANSI
//! colors to the spec's contrast floors.

use crate::spec::spec;
use crate::tokens::readable_lum;
use crate::{Appearance, Rgb, Scheme, ThemeTokens};

/// Decoded pixels: `width * height` pixels of `channels` bytes each (3 RGB
/// or 4 RGBA, 8-bit sRGB), row by row.
#[derive(Clone, Copy, Debug)]
pub struct Pixels<'a> {
    pub width: u32,
    pub height: u32,
    pub channels: u8,
    pub data: &'a [u8],
}

/// What an image gives.
#[derive(Clone, Debug, PartialEq)]
pub struct ImagePalette {
    /// The terminal scheme (its `accent` is the chrome accent).
    pub scheme: Scheme,
    /// Dark or light, from the image's average lightness unless asked.
    pub appearance: Appearance,
    /// The chrome accent, at least `minimumMarkContrast` on the background.
    pub accent: Rgb,
    /// The window's glass tint, as `ThemeTokens::derive` makes it from the scheme.
    pub glass_tint: Rgb,
    /// The image's colors, most of the image first, with their share (0...1).
    pub swatches: Vec<(Rgb, f64)>,
}

/// Most pixels sampled (a grid over the image); more adds time, not colors.
pub const MAX_SAMPLES: usize = 64 * 64;
/// Colors the median cut splits the image into.
pub const SWATCHES: usize = 8;

/// Why an image gives no palette.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ImageError(pub String);

impl std::fmt::Display for ImageError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for ImageError {}

/// Reads a binary PPM (`P6`, maxval 255) into RGB pixels: (width, height, data).
pub fn decode_ppm(bytes: &[u8]) -> Result<(u32, u32, Vec<u8>), ImageError> {
    let bad = |what: &str| ImageError(format!("not a binary PPM (P6): {what}"));
    let mut fields = [0u32; 3];
    let mut field_count = 0usize;
    let mut at = 2usize;
    if bytes.get(..2) != Some(b"P6") {
        return Err(bad("no P6 header"));
    }
    while field_count < 3 {
        // Whitespace and `#` comments between the header fields.
        loop {
            match bytes.get(at) {
                Some(b) if b.is_ascii_whitespace() => at = at.saturating_add(1),
                Some(b'#') => {
                    while bytes.get(at).is_some_and(|b| *b != b'\n') {
                        at = at.saturating_add(1);
                    }
                }
                _ => break,
            }
        }
        let start = at;
        while bytes.get(at).is_some_and(u8::is_ascii_digit) {
            at = at.saturating_add(1);
        }
        let digits = bytes.get(start..at).ok_or_else(|| bad("truncated header"))?;
        let value = std::str::from_utf8(digits)
            .ok()
            .and_then(|s| s.parse::<u32>().ok())
            .ok_or_else(|| bad("bad header number"))?;
        if let Some(slot) = fields.get_mut(field_count) {
            *slot = value;
        }
        field_count = field_count.saturating_add(1);
    }
    let [width, height, maxval] = fields;
    if maxval != 255 {
        return Err(bad("only maxval 255 is read"));
    }
    // One whitespace byte ends the header.
    at = at.saturating_add(1);
    let len = usize::try_from(width)
        .ok()
        .and_then(|w| w.checked_mul(usize::try_from(height).ok()?))
        .and_then(|n| n.checked_mul(3))
        .ok_or_else(|| bad("too large"))?;
    let data = bytes.get(at..at.saturating_add(len)).ok_or_else(|| bad("truncated pixels"))?;
    Ok((width, height, data.to_vec()))
}

/// The colors of up to [`MAX_SAMPLES`] pixels on an even grid (fully
/// transparent pixels skipped).
fn samples(pixels: &Pixels<'_>) -> Result<Vec<[u8; 3]>, ImageError> {
    let channels = usize::from(pixels.channels);
    if channels != 3 && channels != 4 {
        return Err(ImageError(format!("{channels} channels; 3 (RGB) or 4 (RGBA) are read")));
    }
    let width = usize::try_from(pixels.width).map_err(|_| ImageError("too wide".into()))?;
    let height = usize::try_from(pixels.height).map_err(|_| ImageError("too tall".into()))?;
    let count = width.checked_mul(height).ok_or_else(|| ImageError("too large".into()))?;
    if count == 0 {
        return Err(ImageError("the image has no pixels".into()));
    }
    let needed = count.checked_mul(channels).ok_or_else(|| ImageError("too large".into()))?;
    if pixels.data.len() < needed {
        return Err(ImageError(format!(
            "{} bytes for {width}x{height} pixels of {channels} channels ({needed} needed)",
            pixels.data.len()
        )));
    }
    // An n x n grid, n = sqrt(MAX_SAMPLES), clamped to the image.
    const SIDE: usize = 64;
    let (cols, rows) = (width.min(SIDE), height.min(SIDE));
    let mut x_offsets = [0usize; SIDE];
    let denom_x = cols.saturating_mul(2);
    for (col, slot) in x_offsets.iter_mut().take(cols).enumerate() {
        let x = col
            .saturating_mul(2)
            .saturating_add(1)
            .saturating_mul(width)
            .checked_div(denom_x)
            .unwrap_or(0);
        *slot = x.saturating_mul(channels);
    }
    let xs = x_offsets.get(..cols).unwrap_or_default();
    let row_stride = width.saturating_mul(channels);
    let denom_y = rows.saturating_mul(2);
    let mut out = Vec::with_capacity(cols.saturating_mul(rows));
    if channels == 3 {
        for row in 0..rows {
            let y = row
                .saturating_mul(2)
                .saturating_add(1)
                .saturating_mul(height)
                .checked_div(denom_y)
                .unwrap_or(0);
            let row_base = y.saturating_mul(row_stride);
            let Some(row_bytes) = pixels.data.get(row_base..row_base.saturating_add(row_stride))
            else {
                continue;
            };
            for &x_off in xs {
                if let Some(&[r, g, b]) = row_bytes.get(x_off..x_off.saturating_add(3)) {
                    out.push([r, g, b]);
                }
            }
        }
    } else {
        for row in 0..rows {
            let y = row
                .saturating_mul(2)
                .saturating_add(1)
                .saturating_mul(height)
                .checked_div(denom_y)
                .unwrap_or(0);
            let row_base = y.saturating_mul(row_stride);
            let Some(row_bytes) = pixels.data.get(row_base..row_base.saturating_add(row_stride))
            else {
                continue;
            };
            for &x_off in xs {
                if let Some(&[r, g, b, a]) = row_bytes.get(x_off..x_off.saturating_add(4))
                    && a != 0
                {
                    out.push([r, g, b]);
                }
            }
        }
    }
    if out.is_empty() {
        return Err(ImageError("every pixel is transparent".into()));
    }
    Ok(out)
}

#[inline]
fn channel_of(px: [u8; 3], channel: usize) -> u8 {
    match channel {
        0 => px[0],
        1 => px[1],
        _ => px[2],
    }
}

/// Median cut: splits the samples into up to `k` boxes, the box with the
/// widest channel range (weighted by its size) first, at that channel's
/// median. Returns each box's mean color and share, largest share first.
#[derive(Clone, Copy)]
struct CutBox {
    start: usize,
    end: usize,
    range: u8,
    channel: usize,
    score: f64,
}

impl CutBox {
    fn from_slice(colors: &[[u8; 3]], start: usize, end: usize) -> Self {
        let slice = colors.get(start..end).unwrap_or_default();
        if slice.len() <= 1 {
            return Self { start, end, range: 0, channel: 0, score: 0.0 };
        }
        let (mut lo0, mut lo1, mut lo2) = (255u8, 255u8, 255u8);
        let (mut hi0, mut hi1, mut hi2) = (0u8, 0u8, 0u8);
        for &[r, g, b] in slice {
            lo0 = lo0.min(r);
            hi0 = hi0.max(r);
            lo1 = lo1.min(g);
            hi1 = hi1.max(g);
            lo2 = lo2.min(b);
            hi2 = hi2.max(b);
        }
        let r0 = hi0.saturating_sub(lo0);
        let r1 = hi1.saturating_sub(lo1);
        let r2 = hi2.saturating_sub(lo2);
        let (range, channel) = if r0 >= r1 && r0 >= r2 {
            (r0, 0)
        } else if r1 >= r2 {
            (r1, 1)
        } else {
            (r2, 2)
        };
        let score = f64::from(range) * (slice.len() as f64).sqrt();
        Self { start, end, range, channel, score }
    }
}

fn median_cut(mut colors: Vec<[u8; 3]>, k: usize) -> Vec<(Rgb, f64)> {
    let total = colors.len();
    let mut boxes: Vec<CutBox> = Vec::with_capacity(k);
    boxes.push(CutBox::from_slice(&colors, 0, total));
    while boxes.len() < k {
        let pick = boxes
            .iter()
            .enumerate()
            .filter(|(_, b)| b.end.saturating_sub(b.start) > 1 && b.range > 0)
            .max_by(|(ia, a), (ib, b)| a.score.total_cmp(&b.score).then(ib.cmp(ia)))
            .map(|(i, _)| i);
        let Some(index) = pick else { break };
        let taken = boxes.swap_remove(index);
        let channel = taken.channel;
        let Some(slice) = colors.get_mut(taken.start..taken.end) else { break };

        // O(N) 256-bin histogram + in-place partition at the channel-value boundary
        // nearest the median (identical multiset partition to full sort).
        let mut counts = [0u32; 256];
        for &px in slice.iter() {
            let v = usize::from(channel_of(px, channel));
            if let Some(slot) = counts.get_mut(v) {
                *slot = slot.saturating_add(1);
            }
        }
        let half = slice.len() / 2;
        let mut acc = 0usize;
        let mut below: Option<(usize, u8)> = None;
        let mut above: Option<(usize, u8)> = None;
        for (v, &c) in counts.iter().enumerate() {
            if c == 0 {
                continue;
            }
            if acc > 0 {
                let val = u8::try_from(v).unwrap_or(255);
                if acc <= half {
                    below = Some((acc, val));
                } else {
                    above = Some((acc, val));
                    break;
                }
            }
            acc = acc.saturating_add(c as usize);
        }
        let (at, split_val) =
            match (below, above) {
                (Some((b, bv)), Some((a, av))) => {
                    if half.saturating_sub(b) <= a.saturating_sub(half) { (b, bv) } else { (a, av) }
                }
                (Some(x), None) | (None, Some(x)) => x,
                (None, None) => break,
            };
        let mut lo = 0usize;
        let mut hi = slice.len();
        while lo < hi {
            if slice.get(lo).is_some_and(|&px| channel_of(px, channel) < split_val) {
                lo = lo.saturating_add(1);
            } else {
                hi = hi.saturating_sub(1);
                slice.swap(lo, hi);
            }
        }
        let mid = taken.start.saturating_add(at);
        boxes.push(CutBox::from_slice(&colors, taken.start, mid));
        boxes.push(CutBox::from_slice(&colors, mid, taken.end));
    }
    let mut keyed: Vec<(u32, Rgb, f64)> = boxes
        .iter()
        .filter(|b| b.end > b.start)
        .map(|b| {
            let slice = colors.get(b.start..b.end).unwrap_or_default();
            let n = slice.len() as f64;
            let (mut sr, mut sg, mut sb) = (0u64, 0u64, 0u64);
            for &[r, g, b] in slice {
                sr = sr.saturating_add(u64::from(r));
                sg = sg.saturating_add(u64::from(g));
                sb = sb.saturating_add(u64::from(b));
            }
            let color =
                Rgb::new(sr as f64 / n / 255.0, sg as f64 / n / 255.0, sb as f64 / n / 255.0, 1.0);
            let hex = color.to_hex();
            (hex, Rgb::hex(hex), n / total as f64)
        })
        .collect();
    // Boxes that average to the same 8-bit color are one swatch.
    keyed.sort_unstable_by_key(|&(hex, _, _)| hex);
    keyed.dedup_by(|later, kept| {
        let same = later.0 == kept.0;
        if same {
            kept.2 += later.2;
        }
        same
    });
    keyed.sort_unstable_by(|a, b| b.2.total_cmp(&a.2).then(a.0.cmp(&b.0)));
    keyed.into_iter().map(|(_, rgb, share)| (rgb, share)).collect()
}

/// Hue (0...360), saturation and lightness (0...1).
pub(crate) fn hsl(c: Rgb) -> (f64, f64, f64) {
    let max = c.r.max(c.g).max(c.b);
    let min = c.r.min(c.g).min(c.b);
    let l = (max + min) / 2.0;
    let d = max - min;
    if d <= f64::EPSILON {
        return (0.0, 0.0, l);
    }
    let s = d / (1.0 - (2.0 * l - 1.0).abs());
    let h = if (max - c.r).abs() <= f64::EPSILON {
        60.0 * ((c.g - c.b) / d).rem_euclid(6.0)
    } else if (max - c.g).abs() <= f64::EPSILON {
        60.0 * ((c.b - c.r) / d + 2.0)
    } else {
        60.0 * ((c.r - c.g) / d + 4.0)
    };
    (h.rem_euclid(360.0), s.clamp(0.0, 1.0), l)
}

pub(crate) fn from_hsl(h: f64, s: f64, l: f64) -> Rgb {
    let c = (1.0 - (2.0 * l - 1.0).abs()) * s;
    let hp = h.rem_euclid(360.0) / 60.0;
    let x = c * (1.0 - (hp.rem_euclid(2.0) - 1.0).abs());
    let (r, g, b) = match hp {
        h if h < 1.0 => (c, x, 0.0),
        h if h < 2.0 => (x, c, 0.0),
        h if h < 3.0 => (0.0, c, x),
        h if h < 4.0 => (0.0, x, c),
        h if h < 5.0 => (x, 0.0, c),
        _ => (c, 0.0, x),
    };
    let m = l - c / 2.0;
    Rgb::hex(Rgb::new(r + m, g + m, b + m, 1.0).to_hex())
}

/// Chroma (max - min channel), 0...1: how colorful, independent of lightness.
pub(crate) fn chroma(c: Rgb) -> f64 {
    c.r.max(c.g).max(c.b) - c.r.min(c.g).min(c.b)
}

pub(crate) fn hue_distance(a: f64, b: f64) -> f64 {
    let d = (a - b).rem_euclid(360.0);
    d.min(360.0 - d)
}

/// Pushes `color` toward `pole` until `done` holds (at most all the way).
fn toward(color: Rgb, pole: Rgb, done: impl Fn(Rgb) -> bool) -> Rgb {
    let mut t = 0.0;
    let mut out = color;
    while t < 1.0 && !done(out) {
        t += 0.02;
        out = color.mixed(pole, t);
    }
    Rgb::hex(out.to_hex())
}

/// ANSI 1...6's hues: red, green, yellow, blue, magenta, cyan.
pub(crate) const ANSI_HUES: [f64; 6] = [0.0, 120.0, 55.0, 220.0, 300.0, 185.0];

#[derive(Clone, Copy)]
struct SwatchMeta {
    rgb: Rgb,
    share: f64,
    hex: u32,
    lum: f64,
    chroma: f64,
    hue: f64,
    sat: f64,
}

/// The scheme for an image's pixels. `appearance` `None` picks dark or
/// light from the image's average lightness.
pub fn palette_from_image(
    pixels: &Pixels<'_>,
    appearance: Option<Appearance>,
) -> Result<ImagePalette, ImageError> {
    let swatches = median_cut(samples(pixels)?, SWATCHES);
    let spec = spec();
    let (text_minimum, mark_minimum) = (spec.minimum_text_contrast, spec.minimum_mark_contrast);

    let mut metas = [SwatchMeta {
        rgb: Rgb::BLACK,
        share: 0.0,
        hex: 0,
        lum: 0.0,
        chroma: 0.0,
        hue: 0.0,
        sat: 0.0,
    }; SWATCHES];
    let meta_len = swatches.len().min(SWATCHES);
    let mut mean_lightness = 0.0;
    let mut mean_sat_sum = 0.0;
    for (dst, &(c, share)) in metas.iter_mut().zip(&swatches) {
        let lum = c.relative_luminance();
        let (hue, sat, _) = hsl(c);
        mean_lightness += lum * share;
        mean_sat_sum += sat * share;
        *dst = SwatchMeta { rgb: c, share, hex: c.to_hex(), lum, chroma: chroma(c), hue, sat };
    }
    let meta_slice = metas.get(..meta_len).unwrap_or_default();

    let appearance = appearance.unwrap_or(if mean_lightness < 0.35 {
        Appearance::Dark
    } else {
        Appearance::Light
    });
    let dark = appearance == Appearance::Dark;
    let dominant = meta_slice.first().map_or(Rgb::BLACK, |m| m.rgb);

    // Background: the darkest (lightest) color of the image, pushed toward
    // black (white) until it is as dark (light) as a terminal page.
    let by_lightness =
        |a: &&SwatchMeta, b: &&SwatchMeta| a.lum.total_cmp(&b.lum).then(a.hex.cmp(&b.hex));
    let base = if dark {
        meta_slice.iter().min_by(by_lightness)
    } else {
        meta_slice.iter().max_by(by_lightness)
    }
    .map_or(dominant, |m| m.rgb);
    let background = if dark {
        toward(base, Rgb::BLACK, |c| c.relative_luminance() <= 0.02)
    } else {
        toward(base, Rgb::WHITE, |c| c.relative_luminance() >= 0.82)
    };
    let bg_lum = background.relative_luminance();
    let pole = if dark { Rgb::WHITE } else { Rgb::BLACK };
    let foreground =
        Rgb::hex(readable_lum(pole.mixed(dominant, 0.12), bg_lum, text_minimum).to_hex());

    // Accent: the most colorful color that covers a fair part of the image.
    let colorful = meta_slice
        .iter()
        .filter(|m| m.chroma >= 0.12)
        .max_by(|a, b| {
            let score = |m: &SwatchMeta| m.chroma * m.share.sqrt();
            score(a).total_cmp(&score(b)).then(b.hex.cmp(&a.hex))
        })
        .map(|m| m.rgb);
    let mean_saturation = mean_sat_sum.clamp(0.45, 0.75);

    // ANSI 1...6: each hue from the image's nearest colorful swatch within
    // 30 degrees, else the standard hue at the image's saturation.
    let (normal_l, bright_l) = if dark { (0.62, 0.72) } else { (0.40, 0.32) };
    let mut palette = [Rgb::BLACK; 16];
    for (i, &target) in ANSI_HUES.iter().enumerate() {
        let index = i.saturating_add(1);
        let near = meta_slice
            .iter()
            .filter(|m| m.chroma >= 0.12 && hue_distance(m.hue, target) <= 30.0)
            .max_by(|a, b| a.share.total_cmp(&b.share).then(b.hex.cmp(&a.hex)));
        let (h, s) = near.map_or((target, mean_saturation), |m| (m.hue, m.sat.clamp(0.45, 0.85)));
        if let Some(slot) = palette.get_mut(index) {
            *slot = Rgb::hex(readable_lum(from_hsl(h, s, normal_l), bg_lum, mark_minimum).to_hex());
        }
        if let Some(slot) = palette.get_mut(index.saturating_add(8)) {
            *slot = Rgb::hex(readable_lum(from_hsl(h, s, bright_l), bg_lum, mark_minimum).to_hex());
        }
    }
    let quantized = |c: Rgb| Rgb::hex(c.to_hex());
    if let Some(slot) = palette.get_mut(0) {
        *slot = quantized(background.mixed(foreground, 0.12));
    }
    if let Some(slot) = palette.get_mut(7) {
        *slot = quantized(readable_lum(foreground.mixed(background, 0.15), bg_lum, text_minimum));
    }
    if let Some(slot) = palette.get_mut(8) {
        *slot = quantized(readable_lum(background.mixed(foreground, 0.45), bg_lum, mark_minimum));
    }
    if let Some(slot) = palette.get_mut(15) {
        *slot = foreground;
    }

    let accent_seed = colorful.unwrap_or_else(|| palette.get(4).copied().unwrap_or(foreground));
    let accent = quantized(readable_lum(accent_seed, bg_lum, mark_minimum));
    let scheme = Scheme {
        name: None,
        author: None,
        background,
        foreground,
        cursor: Some(accent),
        cursor_text: None,
        selection_background: None,
        selection_foreground: None,
        palette,
        accent: Some(accent),
        base16: None,
    };
    let glass_tint = ThemeTokens::derive(&scheme.theme_input()).glass_tint;
    Ok(ImagePalette { scheme, appearance, accent, glass_tint, swatches })
}

#[cfg(test)]
#[path = "image_palette_tests.rs"]
mod tests;
