//! Wallpaper lighting (`appearance.wallpaperLighting`): the wallpaper read as
//! a light source for the glass in front of it. [`light_field`] reads a small
//! decode of the picture once per picture (never per frame) and finds its key
//! light (the brightest region: where, what color, how strong, how wide), its
//! ambient color and its dominant colors. From those it derives the three
//! colors the glass draws: a rim light, a bloom and a tint.
//! [`light_point`] places the key light on the container the picture fills,
//! and [`light_rim`] gives a rectangle's radial rim gradient toward it.
//!
//! All color math runs in linear light: pixels are decoded with the sRGB
//! curve (IEC 61966-2-1), averaged, weighed and scaled linearly, luminance is
//! Rec. 709 Y of the linear channels, clusters are compared in OKLab, and each
//! output is encoded back to sRGB once. Pure: no globals, no allocation past
//! the pixel copy, and no panic on any input.

use std::sync::LazyLock;

use crate::color::{gamma, linear};

/// Precomputed sRGB byte -> linear RGB lookup table for opaque pixels (`a == 255`),
/// avoiding 3 `powf(2.4)` calls per pixel in [`light_field`].
static SRGB_TO_LINEAR: LazyLock<[f64; 256]> =
    LazyLock::new(|| std::array::from_fn(|i| linear(i as f64 / 255.0)));

/// How many dominant colors [`light_field`] keeps.
pub const LIGHT_DOMINANT_COUNT: usize = 4;
/// The most pixels [`light_field`] reads; a bigger picture is rejected (the
/// host decodes small: 64 px on the long side is 4096).
pub const LIGHT_MAX_PIXELS: usize = 128 * 128;

/// The rim light's luminance (linear Y): bright enough to read on dark glass
/// whatever the picture's own brightness, never white-hot.
const RIM_LUMINANCE: f64 = 0.62;
/// The bloom's luminance: a glow, not a lamp.
const BLOOM_LUMINANCE: f64 = 0.30;
/// The share of pixels at or above the key light's threshold (the top 8%).
const KEY_QUANTILE: f64 = 0.92;
/// The k-means rounds; 4096 pixels settle well before this.
const CLUSTER_ROUNDS: usize = 12;

/// What a wallpaper shines on the glass. Colors are straight sRGB, 0..=1.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LightField {
    /// The picture's mean color (averaged in linear light).
    pub ambient: [f64; 3],
    /// The picture's mean luminance, linear Y 0..=1.
    pub ambient_luminance: f64,
    /// The key light's color: the brightest region's mean, at its own brightness.
    pub key: [f64; 3],
    /// The key light's center in the picture, 0..=1 from the left and the top.
    pub key_x: f64,
    pub key_y: f64,
    /// How much the key light stands out from the rest of the picture, 0..=1:
    /// 0 for an even picture (no rim), 1 for a sun on a night sky.
    pub key_strength: f64,
    /// How wide the bright region is, 0..=1 of the picture's diagonal: a soft
    /// sky is wide, a lamp is narrow. The rim's falloff follows it.
    pub key_spread: f64,
    /// The dominant colors, the most-covering first; `dominant_count` are set.
    pub dominant: [[f64; 3]; LIGHT_DOMINANT_COUNT],
    /// Each dominant color's share of the picture, 0..=1, summing to 1.
    pub dominant_weight: [f64; LIGHT_DOMINANT_COUNT],
    pub dominant_count: usize,
    /// The rim light: the key light's hue at [`RIM_LUMINANCE`].
    pub rim: [f64; 3],
    /// The bloom: the most colorful dominant color that covers enough of the
    /// picture, at [`BLOOM_LUMINANCE`].
    pub bloom: [f64; 3],
    /// The glass tint: the ambient hue at the ambient brightness, chroma kept.
    pub tint: [f64; 3],
}

/// The light field of an RGBA8 picture with premultiplied alpha (what a
/// `CGContext` with `premultipliedLast` writes), rows top first,
/// `bytes_per_row` apart. None for an empty picture, one larger than
/// [`LIGHT_MAX_PIXELS`], a buffer too short for its size, or a fully
/// transparent one.
pub fn light_field(
    pixels: &[u8],
    width: usize,
    height: usize,
    bytes_per_row: usize,
) -> Option<LightField> {
    let count = width.checked_mul(height)?;
    if count == 0 || count > LIGHT_MAX_PIXELS || bytes_per_row < width.checked_mul(4)? {
        return None;
    }
    let needed =
        bytes_per_row.checked_mul(height.checked_sub(1)?)?.checked_add(width.checked_mul(4)?)?;
    if pixels.len() < needed {
        return None;
    }

    // Linear RGB per pixel, alpha as a weight (transparent pixels count for nothing), rows top first.
    let lut = &*SRGB_TO_LINEAR;
    let mut samples: Vec<Sample> = Vec::with_capacity(count);
    let mut total = 0.0_f64;
    let mut mean = [0.0_f64; 3];
    for row in pixels.chunks(bytes_per_row).take(height) {
        for px in row.chunks_exact(4).take(width) {
            let sample = match *px {
                [r, g, b, 255] => {
                    let rgb = [
                        lut.get(usize::from(r)).copied().unwrap_or(0.0),
                        lut.get(usize::from(g)).copied().unwrap_or(0.0),
                        lut.get(usize::from(b)).copied().unwrap_or(0.0),
                    ];
                    total += 1.0;
                    mean[0] += rgb[0];
                    mean[1] += rgb[1];
                    mean[2] += rgb[2];
                    Sample { rgb, weight: 1.0, luma: luminance(rgb) }
                }
                [r, g, b, a] if a > 0 => {
                    let alpha = f64::from(a) / 255.0;
                    let straight = |v: u8| linear((f64::from(v) / 255.0 / alpha).clamp(0.0, 1.0));
                    let rgb = [straight(r), straight(g), straight(b)];
                    total += alpha;
                    mean[0] += rgb[0] * alpha;
                    mean[1] += rgb[1] * alpha;
                    mean[2] += rgb[2] * alpha;
                    Sample { rgb, weight: alpha, luma: luminance(rgb) }
                }
                _ => Sample { rgb: [0.0; 3], weight: 0.0, luma: 0.0 },
            };
            samples.push(sample);
        }
    }
    if total <= 0.0 {
        return None;
    }

    let mean = mean.map(|v| v / total);
    let ambient_luminance = luminance(mean);

    let key = key_light(&samples, width, height);
    let (dominant, dominant_weight, dominant_count) = dominant_colors(&samples);

    // The bloom: chroma times the square root of coverage, so a small vivid
    // accent beats a wide grey, and a speck never wins.
    let score = |(color, share): &([f64; 3], f64)| chroma(*color) * share.sqrt();
    let bloom_source = dominant
        .iter()
        .copied()
        .zip(dominant_weight)
        .take(dominant_count)
        .filter(|(_, share)| *share >= 0.03)
        .max_by(|a, b| score(a).total_cmp(&score(b)))
        .map_or(mean, |(color, _)| color);

    let encode = |c: [f64; 3]| c.map(|v| gamma(v.clamp(0.0, 1.0)).clamp(0.0, 1.0));
    Some(LightField {
        ambient: encode(mean),
        ambient_luminance,
        key: encode(key.color),
        key_x: key.x,
        key_y: key.y,
        key_strength: key.strength,
        key_spread: key.spread,
        dominant: dominant.map(encode),
        dominant_weight,
        dominant_count,
        rim: encode(at_luminance(key.color, RIM_LUMINANCE)),
        bloom: encode(at_luminance(bloom_source, BLOOM_LUMINANCE)),
        tint: encode(mean),
    })
}

/// Where the key light falls on a container of `width` by `height` that the
/// picture fills (aspect fill, centered: what macOS does with a desktop
/// picture and the window does with its art), in the container's points from
/// its top left. A light cropped off the container lies outside it.
pub fn light_point(field: &LightField, picture_aspect: f64, width: f64, height: f64) -> (f64, f64) {
    if !(picture_aspect.is_finite() && picture_aspect > 0.0 && width > 0.0 && height > 0.0) {
        return (field.key_x * width.max(0.0), field.key_y * height.max(0.0));
    }
    // The drawn picture's size: as wide as the container or as tall, whichever covers it.
    let (drawn_w, drawn_h) = if width / height > picture_aspect {
        (width, width / picture_aspect)
    } else {
        (height * picture_aspect, height)
    };
    let x = (width - drawn_w) / 2.0 + field.key_x * drawn_w;
    let y = (height - drawn_h) / 2.0 + field.key_y * drawn_h;
    (x, y)
}

/// A rectangle's rim light: a radial gradient centered on the light, in the
/// rectangle's unit space (0..=1 across it; a light outside it is outside
/// 0..=1), the shape a `CAGradientLayer` of type radial and a CSS
/// `radial-gradient` both take, and the rim's peak opacity.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LightRim {
    /// The gradient's center, the light, in the rectangle's unit space.
    pub center_x: f64,
    pub center_y: f64,
    /// The gradient's radii in the rectangle's unit space (one container
    /// radius in points, divided by the rectangle's width and height).
    pub radius_x: f64,
    pub radius_y: f64,
    /// The rim's opacity where it is nearest the light, 0..=1.
    pub alpha: f64,
}

/// The rim light on the rectangle `x, y, width, height` of a container whose
/// key light sits at `light_x, light_y` (both in the container's points; see
/// [`light_point`]), for a container `diagonal` points across. The reach
/// grows with the key light's spread; the opacity follows its strength and
/// falls off with the rectangle's distance from the light, so the pane nearest
/// the bright region glows most. None for a degenerate rectangle.
#[allow(clippy::too_many_arguments)]
pub fn light_rim(
    field: &LightField,
    light_x: f64,
    light_y: f64,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    diagonal: f64,
) -> Option<LightRim> {
    let valid = width > 0.0
        && height > 0.0
        && diagonal > 0.0
        && [light_x, light_y, x, y].iter().all(|v| v.is_finite());
    if !valid {
        return None;
    }
    // A narrow light reaches half the container; a sky reaches all of it.
    let reach = diagonal * (0.5 + 0.7 * field.key_spread.clamp(0.0, 1.0));
    // The rectangle's nearest point to the light.
    let near_x = light_x.clamp(x, x + width);
    let near_y = light_y.clamp(y, y + height);
    let distance = ((near_x - light_x).powi(2) + (near_y - light_y).powi(2)).sqrt();
    let falloff = (1.0 - distance / reach).clamp(0.0, 1.0);
    // A floor keeps a far pane faintly lit on its facing edge.
    let alpha = field.key_strength.clamp(0.0, 1.0) * (0.25 + 0.75 * falloff * falloff);
    Some(LightRim {
        center_x: (light_x - x) / width,
        center_y: (light_y - y) / height,
        radius_x: (distance + reach) / width,
        radius_y: (distance + reach) / height,
        alpha,
    })
}

/// What a page's glass draws from the light (`webviews` glass.css WALLPAPER
/// LIGHTING): the direction toward the light, and the strength of the rim,
/// the bloom and the tint.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LightStyle {
    /// The unit direction from the rectangle's center toward the key light,
    /// y down; straight up for a light at the center.
    pub dx: f64,
    pub dy: f64,
    /// The rim's opacity ([`light_rim`]'s), 0..=1.
    pub rim_alpha: f64,
    /// The bloom's opacity, 0..=1: more on a dark picture, where a glow
    /// reads, than on a bright one, where it would only grey the glass.
    pub bloom_alpha: f64,
    /// How far the glass surface leans toward the picture's mean color, 0..=1.
    pub tint_share: f64,
}

/// The light style of the rectangle `x, y, width, height` (a window, in the
/// container's points), with the same inputs as [`light_rim`]. None for a
/// degenerate rectangle.
#[allow(clippy::too_many_arguments)]
pub fn light_style(
    field: &LightField,
    light_x: f64,
    light_y: f64,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    diagonal: f64,
) -> Option<LightStyle> {
    let rim = light_rim(field, light_x, light_y, x, y, width, height, diagonal)?;
    let (vx, vy) = (light_x - (x + width / 2.0), light_y - (y + height / 2.0));
    let length = (vx * vx + vy * vy).sqrt();
    let (dx, dy) = if length > 1e-6 { (vx / length, vy / length) } else { (0.0, -1.0) };
    let dark = 1.0 - field.ambient_luminance.clamp(0.0, 1.0).sqrt();
    Some(LightStyle {
        dx,
        dy,
        rim_alpha: rim.alpha,
        bloom_alpha: (0.12 + 0.38 * dark) * (0.6 + 0.4 * field.key_strength.clamp(0.0, 1.0)),
        tint_share: 0.08 + 0.10 * dark,
    })
}

fn luminance(c: [f64; 3]) -> f64 {
    0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
}

/// A linear color's distance from the grey of its own luminance.
fn chroma(c: [f64; 3]) -> f64 {
    let y = luminance(c);
    ((c[0] - y).powi(2) + (c[1] - y).powi(2) + (c[2] - y).powi(2)).sqrt()
}

/// `c` (linear) scaled to luminance `target`, hue kept; a channel that would
/// pass 1 is pulled toward white at the same luminance, so a saturated blue
/// brightened stays blue rather than clipping to cyan. A black `c` gives grey.
fn at_luminance(c: [f64; 3], target: f64) -> [f64; 3] {
    let y = luminance(c);
    if y <= 1e-6 {
        return [target; 3];
    }
    let scaled = c.map(|v| v * target / y);
    let peak = scaled.iter().cloned().fold(0.0, f64::max);
    if peak <= 1.0 {
        return scaled;
    }
    // Mix toward grey `target` until the peak channel is 1.
    let t = (peak - 1.0) / (peak - target);
    scaled.map(|v| v + (target - v) * t)
}

struct KeyLight {
    color: [f64; 3],
    x: f64,
    y: f64,
    strength: f64,
    spread: f64,
}

/// One pixel, decoded: linear RGB, its alpha as a weight, and its luminance.
#[derive(Clone, Copy)]
struct Sample {
    rgb: [f64; 3],
    weight: f64,
    luma: f64,
}

/// The brightest region: the peak of the luminance blurred over a ninth of
/// the picture, then the luminance-weighted center and color of the bright
/// pixels around that peak (pixels past the top [`KEY_QUANTILE`] within the
/// blur's reach twice over), so two separate highlights never average into
/// the dark between them.
fn key_light(samples: &[Sample], width: usize, height: usize) -> KeyLight {
    let radius = (width.max(height) / 9).max(1);
    let (peak, peak_value) = box_blur_peak(samples, width, height, radius);
    let (peak_x, peak_y) =
        (peak.checked_rem(width).unwrap_or(0), peak.checked_div(width).unwrap_or(0));

    let mut lumas: Vec<f64> = Vec::with_capacity(samples.len());
    for s in samples {
        if s.weight > 0.0 {
            lumas.push(s.luma);
        }
    }
    let (threshold, median) = if lumas.is_empty() {
        (0.0, 0.0)
    } else {
        let last = lumas.len().saturating_sub(1);
        let idx_q = (last as f64 * KEY_QUANTILE) as usize;
        let idx_m = (last as f64 * 0.5) as usize;
        let (_, threshold_ref, _) = lumas.select_nth_unstable_by(idx_q, f64::total_cmp);
        let threshold = *threshold_ref;
        let median = if let Some(prefix) = lumas.get_mut(..=idx_q) {
            let (_, median_ref, _) = prefix.select_nth_unstable_by(idx_m, f64::total_cmp);
            *median_ref
        } else {
            threshold
        };
        (threshold, median)
    };

    let reach = radius.saturating_mul(2);
    let x_start = peak_x.saturating_sub(reach);
    let x_end = peak_x.saturating_add(reach).min(width.saturating_sub(1));
    let y_start = peak_y.saturating_sub(reach);
    let y_end = peak_y.saturating_add(reach).min(height.saturating_sub(1));
    // Weight, the weighted x, y, x squared and y squared (pixel centers), and the weighted color.
    let mut sum = (0.0, 0.0, 0.0, 0.0, 0.0, [0.0; 3]);
    for y in y_start..=y_end {
        let row_start = y.saturating_mul(width);
        let Some(slice) =
            samples.get(row_start.saturating_add(x_start)..=row_start.saturating_add(x_end))
        else {
            continue;
        };
        let py = y as f64 + 0.5;
        let py2 = py * py;
        for (dx, s) in slice.iter().enumerate() {
            if s.weight <= 0.0 || s.luma < threshold {
                continue;
            }
            let w = (s.luma - threshold + 1e-4) * s.weight;
            let px = x_start.saturating_add(dx) as f64 + 0.5;
            sum.0 += w;
            sum.1 += w * px;
            sum.2 += w * py;
            sum.3 += w * px * px;
            sum.4 += w * py2;
            sum.5[0] += w * s.rgb[0];
            sum.5[1] += w * s.rgb[1];
            sum.5[2] += w * s.rgb[2];
        }
    }
    let (cx, cy, color, rms) = if sum.0 > 0.0 {
        let (mx, my) = (sum.1 / sum.0, sum.2 / sum.0);
        // The bright region's RMS radius around its center, in pixels.
        let variance = (sum.3 / sum.0 - mx * mx).max(0.0) + (sum.4 / sum.0 - my * my).max(0.0);
        (mx / width as f64, my / height as f64, sum.5.map(|v| v / sum.0), variance.sqrt())
    } else {
        let peak_color = samples.get(peak).map_or([0.0; 3], |s| s.rgb);
        (
            (peak_x as f64 + 0.5) / width as f64,
            (peak_y as f64 + 0.5) / height as f64,
            peak_color,
            0.0,
        )
    };
    // Contrast of the blurred peak over the median, as a Weber fraction squashed to 0..=1.
    let contrast = (peak_value - median).max(0.0) / (median + 0.05);
    let strength = (contrast / (contrast + 0.75)).clamp(0.0, 1.0);
    // How far the bright region reaches: its RMS radius against a quarter of the picture's
    // diagonal, so a sun a few pixels wide is narrow and a lit sky across the top is wide.
    let diagonal =
        (width.saturating_mul(width).saturating_add(height.saturating_mul(height)) as f64).sqrt();
    let spread = (rms / (0.25 * diagonal)).clamp(0.0, 1.0);
    KeyLight { color, x: cx, y: cy, strength, spread }
}

/// The peak `(index, value)` of the alpha-weighted mean luminance over a square
/// of `radius` around each pixel, through summed-area tables (one row and one
/// column of zeros first) streamed without allocating an output image.
fn box_blur_peak(samples: &[Sample], width: usize, height: usize, radius: usize) -> (usize, f64) {
    let stride = width.saturating_add(1);
    let cells = stride.saturating_mul(height.saturating_add(1));
    let mut sat: Vec<(f64, f64)> = Vec::with_capacity(cells);
    sat.resize(stride, (0.0, 0.0));
    for (row_idx, row) in samples.chunks(width).take(height).enumerate() {
        let prev_start = row_idx.saturating_mul(stride);
        let mut row_v = 0.0_f64;
        let mut row_w = 0.0_f64;
        sat.push((0.0, 0.0));
        for (x, s) in row.iter().enumerate() {
            row_v += s.luma * s.weight;
            row_w += s.weight;
            let (up_v, up_w) = sat
                .get(prev_start.saturating_add(x).saturating_add(1))
                .copied()
                .unwrap_or((0.0, 0.0));
            sat.push((up_v + row_v, up_w + row_w));
        }
    }
    let mut best_idx = 0usize;
    let mut best_val = f64::MIN;
    let mut idx = 0usize;
    for y in 0..height {
        let y0 = y.saturating_sub(radius);
        let y1 = y.saturating_add(radius).saturating_add(1).min(height);
        let r0 = y0.saturating_mul(stride);
        let r1 = y1.saturating_mul(stride);
        let (Some(row0), Some(row1)) =
            (sat.get(r0..r0.saturating_add(stride)), sat.get(r1..r1.saturating_add(stride)))
        else {
            idx = idx.saturating_add(width);
            continue;
        };
        for x in 0..width {
            let x0 = x.saturating_sub(radius);
            let x1 = x.saturating_add(radius).saturating_add(1).min(width);
            let (v11, w11) = row1.get(x1).copied().unwrap_or((0.0, 0.0));
            let (v01, w01) = row0.get(x1).copied().unwrap_or((0.0, 0.0));
            let (v10, w10) = row1.get(x0).copied().unwrap_or((0.0, 0.0));
            let (v00, w00) = row0.get(x0).copied().unwrap_or((0.0, 0.0));
            let w = w11 - w01 - w10 + w00;
            let val = if w > 0.0 { (v11 - v01 - v10 + v00) / w } else { 0.0 };
            if val > best_val {
                best_idx = idx;
                best_val = val;
            }
            idx = idx.saturating_add(1);
        }
    }
    (best_idx, best_val)
}

fn oklab(c: [f64; 3]) -> [f64; 3] {
    let l = (0.412_221_470_8 * c[0] + 0.536_332_536_3 * c[1] + 0.051_445_992_9 * c[2]).cbrt();
    let m = (0.211_903_498_2 * c[0] + 0.680_699_545_1 * c[1] + 0.107_396_956_6 * c[2]).cbrt();
    let s = (0.088_302_461_9 * c[0] + 0.281_718_837_6 * c[1] + 0.629_978_700_5 * c[2]).cbrt();
    [
        0.210_454_255_3 * l + 0.793_617_785 * m - 0.004_072_046_8 * s,
        1.977_998_495_1 * l - 2.428_592_205 * m + 0.450_593_709_9 * s,
        0.025_904_037_1 * l + 0.782_771_766_2 * m - 0.808_675_766 * s,
    ]
}

#[inline]
fn distance2(a: [f64; 3], b: [f64; 3]) -> f64 {
    let d0 = a[0] - b[0];
    let d1 = a[1] - b[1];
    let d2 = a[2] - b[2];
    d0 * d0 + d1 * d1 + d2 * d2
}

type Dominant = ([[f64; 3]; LIGHT_DOMINANT_COUNT], [f64; LIGHT_DOMINANT_COUNT], usize);

/// A pixel that counts (alpha above zero), with its OKLab color for the
/// assignment and the center it is assigned to.
struct Member {
    rgb: [f64; 3],
    lab: [f64; 3],
    weight: f64,
    center: usize,
}

/// K-means over the pixels: assigned by OKLab distance (perceptual), each
/// center the alpha-weighted mean of its pixels in linear light. Seeded
/// deterministically: the pixel farthest from the mean, then each next
/// farthest from every seed so far, so one picture always gives one answer.
/// Clusters that end empty or nearly identical are dropped; sorted by weight.
fn dominant_colors(samples: &[Sample]) -> Dominant {
    let mut members: Vec<Member> = Vec::with_capacity(samples.len());
    let mut lab_mean = [0.0_f64; 3];
    for s in samples {
        if s.weight > 0.0 {
            let lab = oklab(s.rgb);
            lab_mean[0] += lab[0];
            lab_mean[1] += lab[1];
            lab_mean[2] += lab[2];
            members.push(Member { rgb: s.rgb, lab, weight: s.weight, center: 0 });
        }
    }
    if members.is_empty() {
        return ([[0.0; 3]; LIGHT_DOMINANT_COUNT], [0.0; LIGHT_DOMINANT_COUNT], 0);
    }
    let inv_len = 1.0 / members.len() as f64;
    let lab_mean = [lab_mean[0] * inv_len, lab_mean[1] * inv_len, lab_mean[2] * inv_len];

    let mut centers = [[0.0_f64; 3]; LIGHT_DOMINANT_COUNT];
    let mut center_count = 0usize;
    let mut nearest: Vec<f64> = members.iter().map(|m| distance2(m.lab, lab_mean)).collect();
    while center_count < LIGHT_DOMINANT_COUNT {
        let mut best_seed = [0.0_f64; 3];
        let mut best_far = f64::NEG_INFINITY;
        for (m, &far) in members.iter().zip(&nearest) {
            if far >= best_far {
                best_far = far;
                best_seed = m.lab;
            }
        }
        // Every pixel already sits on a center: fewer colors than slots.
        if center_count > 0 && best_far < 1e-5 {
            break;
        }
        if let Some(slot) = centers.get_mut(center_count) {
            *slot = best_seed;
        }
        center_count = center_count.saturating_add(1);
        if center_count < LIGHT_DOMINANT_COUNT {
            for (n, m) in nearest.iter_mut().zip(&members) {
                let d = distance2(m.lab, best_seed);
                if d < *n {
                    *n = d;
                }
            }
        }
    }

    // Each center's linear mean and weight after the last round.
    let mut clusters = [([0.0_f64; 3], 0.0_f64); LIGHT_DOMINANT_COUNT];
    let active_centers = centers.get_mut(..center_count).unwrap_or(&mut []);
    let active_clusters = clusters.get_mut(..center_count).unwrap_or(&mut []);
    for _ in 0..CLUSTER_ROUNDS {
        let mut changed = false;
        active_clusters.fill(([0.0; 3], 0.0));
        for m in &mut members {
            let mut best = 0usize;
            let mut best_d = f64::INFINITY;
            for (i, &c) in active_centers.iter().enumerate() {
                let d = distance2(m.lab, c);
                if d < best_d {
                    best_d = d;
                    best = i;
                }
            }
            if m.center != best {
                changed = true;
                m.center = best;
            }
            if let Some((sum, weight)) = active_clusters.get_mut(best) {
                let w = m.weight;
                *weight += w;
                sum[0] += m.rgb[0] * w;
                sum[1] += m.rgb[1] * w;
                sum[2] += m.rgb[2] * w;
            }
        }
        for (center, (sum, weight)) in active_centers.iter_mut().zip(active_clusters.iter_mut()) {
            if *weight > 0.0 {
                let inv_w = 1.0 / *weight;
                sum[0] *= inv_w;
                sum[1] *= inv_w;
                sum[2] *= inv_w;
            }
            *center = oklab(*sum);
        }
        if !changed {
            break;
        }
    }

    let mut total = 0.0_f64;
    let mut kept = [([0.0_f64; 3], 0.0_f64); LIGHT_DOMINANT_COUNT];
    let mut kept_len = 0usize;
    for &(linear, weight) in active_clusters.iter() {
        total += weight;
        if weight > 0.0
            && let Some(slot) = kept.get_mut(kept_len)
        {
            *slot = (linear, weight);
            kept_len = kept_len.saturating_add(1);
        }
    }
    if let Some(slice) = kept.get_mut(..kept_len) {
        slice.sort_by(|a, b| b.1.total_cmp(&a.1));
    }
    let mut colors = [[0.0; 3]; LIGHT_DOMINANT_COUNT];
    let mut shares = [0.0; LIGHT_DOMINANT_COUNT];
    for ((color, share), &(linear, weight)) in
        colors.iter_mut().zip(shares.iter_mut()).zip(kept.iter().take(kept_len))
    {
        *color = linear;
        *share = if total > 0.0 { weight / total } else { 0.0 };
    }
    (colors, shares, kept_len)
}

#[cfg(test)]
#[path = "light_tests.rs"]
mod tests;
