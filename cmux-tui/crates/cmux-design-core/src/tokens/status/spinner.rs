//! The spinners' math: `SpinnerClock` (SpinnerClock.swift), the braille frames and their cell
//! placement (BrailleSpinnerImage.swift) and the native mask's sizing and alpha normalization
//! (NativeSpinnerImage.swift). Rendering the glyphs stays with the host (Core Text, AppKit).

use crate::ops::{OpError, OpResult, parse, reply};
use serde::Deserialize;
use serde_json::{Value, json};

/// `BrailleSpinnerImage.frames`, in order; a still indicator keeps the first.
pub const BRAILLE_FRAMES: [char; 10] = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'];

/// `BrailleSpinnerImage.fullCell`: the six-dot cell every frame is sized and placed from.
pub const FULL_CELL: &str = "⠿";

/// The point size the cell is measured at before it is fitted (`render`'s `reference`).
pub const REFERENCE_SIZE: f64 = 100.0;

/// The caches drop everything once they hold more than this many sizes.
pub const CACHE_LIMIT: usize = 16;

/// `SpinnerClock.phase(cycle:)`: how far through a `cycle`-second loop `unix` is, 0..<1.
pub fn phase(unix: f64, cycle: f64) -> f64 {
    if cycle <= 0.0 {
        return 0.0;
    }
    // Swift's `truncatingRemainder` is Rust's `%` on f64.
    let into = unix % cycle;
    (if into < 0.0 { into + cycle } else { into }) / cycle
}

/// `SpinnerClock.beginTime(cycle:)`: the media time a loop begins at so its phase now is
/// `unix mod cycle`.
pub fn begin_time(media: f64, unix: f64, cycle: f64) -> f64 {
    if cycle <= 0.0 {
        return media;
    }
    media - phase(unix, cycle) * cycle
}

/// Swift's `rounded()` (to nearest, halves away from zero) is Rust's `round`.
fn swift_round(value: f64) -> f64 {
    value.round()
}

/// The pixel side of a `side`-point square at `scale`; nil (nothing drawn) at zero or less.
pub fn pixels(side: f64, scale: f64) -> Option<i64> {
    let pixels = swift_round(side * scale) as i64;
    (pixels > 0).then_some(pixels)
}

/// The braille cache key (`Key`): pixels, rounded scale and font family.
pub fn braille_key(pixels: i64, scale: f64, family: Option<&str>) -> (i64, i64, Option<String>) {
    (pixels, swift_round(scale) as i64, family.map(str::to_owned))
}

/// `NativeSpinnerImage.key`: pixels * 8 + rounded scale.
pub fn native_key(pixels: i64, scale: f64) -> i64 {
    pixels * 8 + swift_round(scale) as i64
}

/// The native control's point side for `pixels` at `scale`.
pub fn native_points(pixels: i64, scale: f64) -> f64 {
    pixels as f64 / scale
}

/// The factor the reference font size is scaled by so the cell's larger side fills `pixels`;
/// nil when the cell measured empty.
pub fn braille_fit(pixels: i64, cell_width: f64, cell_height: f64) -> Option<f64> {
    if !(cell_width > 0.0 && cell_height > 0.0) {
        return None;
    }
    Some(pixels as f64 / cell_width.max(cell_height))
}

/// The text position that centers the fitted cell's image bounds in the square, on whole
/// pixels so 1x dots land on the grid.
pub fn braille_origin(pixels: i64, min_x: f64, min_y: f64, width: f64, height: f64) -> (f64, f64) {
    let side = pixels as f64;
    (swift_round((side - width) / 2.0 - min_x), swift_round((side - height) / 2.0 - min_y))
}

/// Which mask a normalization is for: braille leaves an already opaque mask alone; the native
/// spokes are always rescaled.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MaskKind {
    Braille,
    Native,
}

/// `normalized`: scales an alpha mask so its strongest pixel is opaque. Nil when the mask is
/// empty (peak 0).
pub fn normalize(bytes: &[u8], kind: MaskKind) -> Option<Vec<u8>> {
    let peak = bytes.iter().copied().max().unwrap_or(0);
    if peak == 0 {
        return None;
    }
    if kind == MaskKind::Braille && peak == u8::MAX {
        return Some(bytes.to_vec());
    }
    let factor = 255.0 / f64::from(peak);
    Some(bytes.iter().map(|&b| swift_round(f64::from(b) * factor).min(255.0) as u8).collect())
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CellBounds {
    #[serde(default)]
    x: f64,
    #[serde(default)]
    y: f64,
    width: f64,
    height: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FrameRequest {
    #[serde(default)]
    media_time: Option<f64>,
    #[serde(default)]
    unix_time: Option<f64>,
    #[serde(default)]
    cycle: Option<f64>,
    #[serde(default)]
    side: Option<f64>,
    #[serde(default)]
    scale: Option<f64>,
    #[serde(default)]
    family: Option<String>,
    /// The cell measured at `REFERENCE_SIZE`.
    #[serde(default)]
    cell: Option<CellBounds>,
    /// The cell measured again at the fitted size.
    #[serde(default)]
    fitted: Option<CellBounds>,
    #[serde(default)]
    mask: Option<Vec<u8>>,
    #[serde(default)]
    mask_kind: Option<MaskKind>,
}

/// `status.spinner_frame`: the clock (`mediaTime`, `unixTime`, `cycle` give phase and
/// beginTime), the frames, and with `side`/`scale` the pixel side and cache keys; a measured
/// `cell` gives the fit and font size, `fitted` its origin; a `mask` comes back normalized.
pub(super) fn op(request: &Value) -> OpResult {
    let r: FrameRequest = parse(request)?;
    let mut out = match json!({
        "frames": BRAILLE_FRAMES.iter().map(char::to_string).collect::<Vec<_>>(),
        "fullCell": FULL_CELL,
        "referenceSize": REFERENCE_SIZE,
        "cacheLimit": CACHE_LIMIT,
    }) {
        Value::Object(map) => map,
        _ => serde_json::Map::new(),
    };
    if let Some(cycle) = r.cycle {
        let unix = r.unix_time.ok_or_else(|| OpError::Invalid("cycle needs unixTime".into()))?;
        out.insert("phase".into(), json!(phase(unix, cycle)));
        if let Some(media) = r.media_time {
            out.insert("beginTime".into(), json!(begin_time(media, unix, cycle)));
        }
    }
    if let (Some(side), Some(scale)) = (r.side, r.scale) {
        let px = pixels(side, scale);
        out.insert("pixels".into(), json!(px));
        if let Some(px) = px {
            let (p, s, family) = braille_key(px, scale, r.family.as_deref());
            out.insert("brailleKey".into(), json!({"pixels": p, "scale": s, "family": family}));
            out.insert("nativeKey".into(), json!(native_key(px, scale)));
            out.insert("nativePoints".into(), json!(native_points(px, scale)));
            if let Some(cell) = &r.cell {
                let fit = braille_fit(px, cell.width, cell.height);
                out.insert("fit".into(), json!(fit));
                out.insert("fontSize".into(), json!(fit.map(|f| REFERENCE_SIZE * f)));
            }
            if let Some(b) = &r.fitted {
                let (x, y) = braille_origin(px, b.x, b.y, b.width, b.height);
                out.insert("origin".into(), json!({"x": x, "y": y}));
            }
        }
    }
    if let Some(mask) = &r.mask {
        let kind = r.mask_kind.unwrap_or(MaskKind::Braille);
        out.insert("mask".into(), json!(normalize(mask, kind)));
    }
    reply(&out)
}
