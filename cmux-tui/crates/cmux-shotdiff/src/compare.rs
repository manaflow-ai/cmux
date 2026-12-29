//! The comparison: per-pixel tolerance, SSIM on luma, ignore masks and per-region thresholds.
//!
//! Deterministic: every sum runs in a fixed row-major order in f64 (Rust never fuses multiply-add on its
//! own), and every float in the verdict is rounded to 6 decimals, so the same two images and spec give the
//! same verdict bytes and the same diff image bytes on every machine.

use crate::image::Rgba;
use serde::{Deserialize, Serialize};

pub const VERDICT_SCHEMA: &str = "cmux-shotdiff.verdict/v1";

/// The defaults match scripts/ci/ios_gate_screen_diff.py (CHANNEL_TOLERANCE 16, CHANGED_RATIO 0.01), so a
/// gate that moves from it to this keeps its outcomes; SSIM then catches structural change the pixel ratio
/// lets through (a moved control, a missing glyph run) and tolerates what it should not count (antialiasing).
pub const DEFAULT_CHANNEL_TOLERANCE: u8 = 16;
pub const DEFAULT_MAX_CHANGED_RATIO: f64 = 0.01;
pub const DEFAULT_MIN_SSIM: f64 = 0.98;

const WINDOW: u32 = 8;
const STRIDE: u32 = 4;
const TILE: u32 = 16;
/// Worst-tile SSIM tile size.
const SSIM_TILE: u32 = 32;
const MAX_BOXES: usize = 64;

/// A rectangle in spec units (pixels times `scale`, see `Spec::scale`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Rect {
    pub x: u32,
    pub y: u32,
    pub w: u32,
    pub h: u32,
}

/// A region nothing is compared in: a caret, a clock, an animation, a live avatar.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
// skew: strict local spec file: a typo in a region or mask key must fail, not silently widen the tolerance
#[serde(deny_unknown_fields)]
pub struct Mask {
    pub x: u32,
    pub y: u32,
    pub w: u32,
    pub h: u32,
    /// Why it is ignored; required so a mask never hides a real change without a reason on record.
    pub why: String,
}

/// A named region with its own thresholds (unset fields take the spec's).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
// skew: strict local spec file: a typo in a region or mask key must fail, not silently widen the tolerance
#[serde(deny_unknown_fields)]
pub struct Region {
    pub name: String,
    pub x: u32,
    pub y: u32,
    pub w: u32,
    pub h: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_tolerance: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_changed_ratio: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub min_ssim: Option<f64>,
}

/// How two screenshots are judged. A pass needs both the changed-pixel ratio at or under
/// `max_changed_ratio` and SSIM at or over `min_ssim`, globally and in every region. Set
/// `max_changed_ratio` to 1 for SSIM alone (cross-renderer: lavapipe against Metal), or `min_ssim` to 0 for
/// the pixel ratio alone.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
// skew: strict local spec file: a typo in a region or mask key must fail, not silently widen the tolerance
#[serde(deny_unknown_fields, default)]
pub struct Spec {
    /// A pixel changes when any channel moves by more than this (0..255).
    pub channel_tolerance: u8,
    /// Changed pixels over compared (unmasked) pixels, 0..1.
    pub max_changed_ratio: f64,
    /// Mean SSIM of luma over 8x8 windows (stride 4) that touch no mask, 0..1.
    pub min_ssim: f64,
    /// Worst 32x32 tile's mean SSIM, 0..1 (0 = report only). Catches a short label or a nudged button that
    /// moves well under 1% of pixels and barely moves the mean.
    pub min_tile_ssim: f64,
    /// Pixels per spec unit: 2 for rects written in points against a Retina capture.
    pub scale: u32,
    pub ignore: Vec<Mask>,
    pub regions: Vec<Region>,
}

impl Default for Spec {
    fn default() -> Self {
        Spec {
            channel_tolerance: DEFAULT_CHANNEL_TOLERANCE,
            max_changed_ratio: DEFAULT_MAX_CHANGED_RATIO,
            min_ssim: DEFAULT_MIN_SSIM,
            min_tile_ssim: 0.0,
            scale: 1,
            ignore: Vec::new(),
            regions: Vec::new(),
        }
    }
}

impl Spec {
    pub fn validate(&self) -> Result<(), String> {
        if self.scale == 0 {
            return Err("spec: scale must be at least 1".into());
        }
        let ratio_ok = |r: f64| (0.0..=1.0).contains(&r);
        if !ratio_ok(self.max_changed_ratio)
            || !ratio_ok(self.min_ssim)
            || !ratio_ok(self.min_tile_ssim)
        {
            return Err("spec: max_changed_ratio, min_ssim and min_tile_ssim are 0..1".into());
        }
        for m in &self.ignore {
            if m.why.trim().is_empty() {
                return Err(format!("spec: ignore mask at {},{} has no why", m.x, m.y));
            }
        }
        for r in &self.regions {
            if r.max_changed_ratio.is_some_and(|v| !ratio_ok(v))
                || r.min_ssim.is_some_and(|v| !ratio_ok(v))
            {
                return Err(format!("spec: region {} thresholds are 0..1", r.name));
            }
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ImageInfo {
    pub hash: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RegionVerdict {
    pub name: String,
    pub pass: bool,
    pub changed_pixels: u64,
    pub compared_pixels: u64,
    pub changed_ratio: f64,
    pub ssim: f64,
    pub reasons: Vec<String>,
}

/// The JSON verdict every caller reads.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Verdict {
    pub schema: String,
    pub pass: bool,
    /// Same pixels exactly (same content hash).
    pub identical: bool,
    pub reasons: Vec<String>,
    pub base: ImageInfo,
    pub head: ImageInfo,
    pub changed_pixels: u64,
    pub compared_pixels: u64,
    pub ignored_pixels: u64,
    pub changed_ratio: f64,
    pub ssim: f64,
    /// The 32x32 tile with the lowest mean SSIM (its windows' centers inside it); None when no tile has a window.
    pub worst_tile: Option<Tile>,
    /// Changed areas, merged on a 16-pixel grid, top to bottom (at most 64).
    pub boxes: Vec<Rect>,
    pub regions: Vec<RegionVerdict>,
    pub spec: Spec,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Tile {
    pub x: u32,
    pub y: u32,
    pub w: u32,
    pub h: u32,
    pub ssim: f64,
}

pub struct Comparison {
    pub verdict: Verdict,
    /// Head dimmed to gray, changed pixels red, ignored areas blue, changed boxes outlined. None when
    /// the sizes differ.
    pub diff_image: Option<Rgba>,
}

fn round6(v: f64) -> f64 {
    (v * 1e6).round() / 1e6
}

fn clip(r: (u32, u32, u32, u32), scale: u32, w: u32, h: u32) -> (u32, u32, u32, u32) {
    let x0 = r.0.saturating_mul(scale).min(w);
    let y0 = r.1.saturating_mul(scale).min(h);
    let x1 = r.0.saturating_add(r.2).saturating_mul(scale).min(w);
    let y1 = r.1.saturating_add(r.3).saturating_mul(scale).min(h);
    (x0, y0, x1, y1)
}

#[inline]
fn luma_milli(p: [u8; 4]) -> u32 {
    let [r, g, b, _] = p;
    299u32
        .saturating_mul(u32::from(r))
        .saturating_add(587u32.saturating_mul(u32::from(g)))
        .saturating_add(114u32.saturating_mul(u32::from(b)))
}

#[inline]
fn luma_int(p: [u8; 4]) -> u32 {
    luma_milli(p).checked_div(1000).unwrap_or(0)
}

#[inline]
fn luma(p: [u8; 4]) -> f64 {
    // Rec. 601 in integers, then to f64: identical on every machine.
    f64::from(luma_milli(p)) / 1000.0
}

#[inline]
fn diff_gray(p: [u8; 4]) -> u8 {
    let scaled = 170u32.saturating_add(luma_int(p).checked_div(3).unwrap_or(0));
    u8::try_from(scaled).unwrap_or(255)
}

fn ssim_window(a: &[f64], b: &[f64]) -> f64 {
    const C1: f64 = (0.01 * 255.0) * (0.01 * 255.0);
    const C2: f64 = (0.03 * 255.0) * (0.03 * 255.0);
    let n = a.len() as f64;
    let (mut sa, mut sb) = (0.0, 0.0);
    for (&x, &y) in a.iter().zip(b) {
        sa += x;
        sb += y;
    }
    let (ma, mb) = (sa / n, sb / n);
    let (mut va, mut vb, mut cov) = (0.0, 0.0, 0.0);
    for (&x, &y) in a.iter().zip(b) {
        let (da, db) = (x - ma, y - mb);
        va += da * da;
        vb += db * db;
        cov += da * db;
    }
    let denom = if n > 1.0 { n - 1.0 } else { 1.0 };
    let (va, vb, cov) = (va / denom, vb / denom, cov / denom);
    ((2.0 * ma * mb + C1) * (2.0 * cov + C2)) / ((ma * ma + mb * mb + C1) * (va + vb + C2))
}

/// Sets `value` on every cell of a clipped rect in a row-major grid `w` cells wide.
fn fill_rect<T: Copy>(grid: &mut [T], w: u32, rect: (u32, u32, u32, u32), value: T) {
    let (x0, y0, x1, y1) = (rect.0 as usize, rect.1 as usize, rect.2 as usize, rect.3 as usize);
    for row in grid.chunks_exact_mut(w as usize).skip(y0).take(y1.saturating_sub(y0)) {
        if let Some(cells) = row.get_mut(x0..x1) {
            cells.fill(value);
        }
    }
}

/// Per-region running totals for the pixel and SSIM passes.
#[derive(Clone, Copy, Default)]
struct RegionAcc {
    changed: u64,
    compared: u64,
    ssim_sum: f64,
    ssim_n: u64,
}

fn inside(r: &(u32, u32, u32, u32), x: u32, y: u32) -> bool {
    x >= r.0 && x < r.2 && y >= r.1 && y < r.3
}

/// Window origins along one axis: every STRIDE, plus the last full window so the far edge is covered.
fn origins(len: u32, win: u32) -> Vec<u32> {
    let Some(last) = len.checked_sub(win).filter(|&d| d > 0) else {
        return vec![0];
    };
    let mut v: Vec<u32> = (0..=last).step_by(STRIDE as usize).collect();
    if *v.last().unwrap_or(&0) != last {
        v.push(last);
    }
    v
}

#[inline]
fn pixel_delta(a: [u8; 4], b: [u8; 4]) -> u8 {
    let [ar, ag, ab, aa] = a;
    let [br, bg, bb, ba] = b;
    ar.abs_diff(br).max(ag.abs_diff(bg)).max(ab.abs_diff(bb)).max(aa.abs_diff(ba))
}

pub fn compare(base: &Rgba, head: &Rgba, spec: &Spec) -> Comparison {
    let same_dims = base.width == head.width && base.height == head.height;
    let same_pixels = same_dims && base.data == head.data;
    let base_info = ImageInfo { hash: base.content_hash(), width: base.width, height: base.height };
    let head_info = if same_pixels {
        base_info.clone()
    } else {
        ImageInfo { hash: head.content_hash(), width: head.width, height: head.height }
    };
    let identical = same_pixels || base_info.hash == head_info.hash;

    if !same_dims {
        let verdict = Verdict {
            schema: VERDICT_SCHEMA.into(),
            pass: false,
            identical: false,
            reasons: vec![format!(
                "size: base {}x{}, head {}x{}",
                base.width, base.height, head.width, head.height
            )],
            base: base_info,
            head: head_info,
            changed_pixels: 0,
            compared_pixels: 0,
            ignored_pixels: 0,
            changed_ratio: 1.0,
            ssim: 0.0,
            worst_tile: None,
            boxes: Vec::new(),
            regions: Vec::new(),
            spec: spec.clone(),
        };
        return Comparison { verdict, diff_image: None };
    }

    let (w, h) = (base.width, base.height);
    let n = (w as usize).saturating_mul(h as usize);

    // Fast path: byte-identical images with no ignore masks or per-region specs.
    if same_pixels && spec.ignore.is_empty() && spec.regions.is_empty() {
        let worst_tile = (w > 0 && h > 0).then_some(Tile {
            x: 0,
            y: 0,
            w: SSIM_TILE.min(w),
            h: SSIM_TILE.min(h),
            ssim: 1.0,
        });
        let mut reasons = Vec::new();
        if 0.0 > spec.max_changed_ratio {
            reasons.push(format!("changed_ratio 0 > {}", spec.max_changed_ratio));
        }
        if 1.0 < spec.min_ssim {
            reasons.push(format!("ssim 1 < {}", spec.min_ssim));
        }
        if let Some(t) = worst_tile.as_ref().filter(|t| t.ssim < spec.min_tile_ssim) {
            reasons.push(format!("tile {},{} ssim {} < {}", t.x, t.y, t.ssim, spec.min_tile_ssim));
        }
        let diff_image = Some(render_diff_plain(head));
        let verdict = Verdict {
            schema: VERDICT_SCHEMA.into(),
            pass: reasons.is_empty(),
            identical,
            reasons,
            base: base_info,
            head: head_info,
            changed_pixels: 0,
            compared_pixels: n as u64,
            ignored_pixels: 0,
            changed_ratio: 0.0,
            ssim: 1.0,
            worst_tile,
            boxes: Vec::new(),
            regions: Vec::new(),
            spec: spec.clone(),
        };
        return Comparison { verdict, diff_image };
    }

    // Ignore mask and per-pixel tolerance (the last region covering a pixel sets its tolerance).
    let ignored: Option<Vec<bool>> = if spec.ignore.is_empty() {
        None
    } else {
        let mut grid = vec![false; n];
        for m in &spec.ignore {
            fill_rect(&mut grid, w, clip((m.x, m.y, m.w, m.h), spec.scale, w, h), true);
        }
        Some(grid)
    };
    let regions: Vec<(u32, u32, u32, u32)> =
        spec.regions.iter().map(|r| clip((r.x, r.y, r.w, r.h), spec.scale, w, h)).collect();
    let tolerance: Option<Vec<u8>> = if spec.regions.iter().any(|r| r.channel_tolerance.is_some()) {
        let mut grid = vec![spec.channel_tolerance; n];
        for (r, rect) in spec.regions.iter().zip(&regions) {
            if let Some(t) = r.channel_tolerance {
                fill_rect(&mut grid, w, *rect, t);
            }
        }
        Some(grid)
    } else {
        None
    };

    // Pixel pass (row-by-row: avoids per-pixel division and skips delta math on equal pixels).
    let (base_px, head_px) = (base.data.as_chunks::<4>().0, head.data.as_chunks::<4>().0);
    let mut changed: Option<Vec<bool>> = (!same_pixels).then(|| vec![false; n]);
    let (mut changed_count, mut compared, mut ignored_count) = (0u64, 0u64, 0u64);
    let mut acc = vec![RegionAcc::default(); regions.len()];
    let w_usize = w as usize;
    let default_tol = spec.channel_tolerance;
    if w_usize > 0 {
        for y in 0..h {
            let row_start = (y as usize).saturating_mul(w_usize);
            let row_end = row_start.saturating_add(w_usize);
            let (Some(b_row), Some(h_row)) =
                (base_px.get(row_start..row_end), head_px.get(row_start..row_end))
            else {
                break;
            };
            let ign_row = ignored.as_deref().and_then(|g| g.get(row_start..row_end));
            let tol_row = tolerance.as_deref().and_then(|g| g.get(row_start..row_end));
            let mut chg_row = changed.as_deref_mut().and_then(|g| g.get_mut(row_start..row_end));
            if same_pixels && regions.is_empty() {
                if let Some(ign) = ign_row {
                    let row_ign = ign.iter().filter(|&&v| v).count() as u64;
                    ignored_count = ignored_count.saturating_add(row_ign);
                    compared = compared.saturating_add(u64::from(w).saturating_sub(row_ign));
                } else {
                    compared = compared.saturating_add(u64::from(w));
                }
                continue;
            }
            if regions.is_empty() && ign_row.is_none() && tol_row.is_none() {
                compared = compared.saturating_add(u64::from(w));
                if let Some(out_row) = chg_row.as_deref_mut() {
                    for ((&a, &b), out) in b_row.iter().zip(h_row).zip(out_row.iter_mut()) {
                        if a != b && pixel_delta(a, b) > default_tol {
                            *out = true;
                            changed_count = changed_count.saturating_add(1);
                        }
                    }
                }
                continue;
            }
            for x in 0..w {
                let xi = x as usize;
                if ign_row.and_then(|r| r.get(xi)).copied().unwrap_or(false) {
                    ignored_count = ignored_count.saturating_add(1);
                    continue;
                }
                compared = compared.saturating_add(1);
                let is_changed = if same_pixels {
                    false
                } else {
                    let (Some(&a), Some(&b)) = (b_row.get(xi), h_row.get(xi)) else { continue };
                    let tol = tol_row.and_then(|r| r.get(xi)).copied().unwrap_or(default_tol);
                    if a != b && pixel_delta(a, b) > tol {
                        if let Some(out) = chg_row.as_deref_mut().and_then(|r| r.get_mut(xi)) {
                            *out = true;
                        }
                        changed_count = changed_count.saturating_add(1);
                        true
                    } else {
                        false
                    }
                };
                for (r, a) in regions.iter().zip(acc.iter_mut()) {
                    if inside(r, x, y) {
                        a.compared = a.compared.saturating_add(1);
                        if is_changed {
                            a.changed = a.changed.saturating_add(1);
                        }
                    }
                }
            }
        }
    }

    // SSIM pass over luma windows that touch no mask.
    // Identical windows evaluate to 1.0 bit-for-bit without allocating or computing luma; differing
    // windows compute luma into stack buffers in the exact same row-major order.
    let (ww, wh) = (WINDOW.min(w), WINDOW.min(h));
    let (mut ssim_sum, mut ssim_n) = (0.0f64, 0u64);
    let mut wa = [0.0f64; (WINDOW * WINDOW) as usize];
    let mut wb = [0.0f64; (WINDOW * WINDOW) as usize];
    let win_len = ww.saturating_mul(wh) as usize;
    let tiles_x = w.div_ceil(SSIM_TILE) as usize;
    let mut tiles = vec![(0.0f64, 0u64); tiles_x.saturating_mul(h.div_ceil(SSIM_TILE) as usize)];
    let xs = origins(w, ww);
    for oy in origins(h, wh) {
        let oy_end = oy.saturating_add(wh);
        'win: for &ox in &xs {
            if let Some(ign_grid) = ignored.as_deref() {
                for y in oy..oy_end {
                    let s = (y as usize).saturating_mul(w_usize).saturating_add(ox as usize);
                    let e = s.saturating_add(ww as usize);
                    let Some(ign) = ign_grid.get(s..e) else { continue 'win };
                    if ign.iter().any(|&b| b) {
                        continue 'win;
                    }
                }
            }
            let s = if same_pixels {
                1.0
            } else {
                let mut win_same = true;
                for y in oy..oy_end {
                    let st = (y as usize).saturating_mul(w_usize).saturating_add(ox as usize);
                    let en = st.saturating_add(ww as usize);
                    let (Some(ra), Some(rb)) = (base_px.get(st..en), head_px.get(st..en)) else {
                        continue 'win;
                    };
                    if ra != rb {
                        win_same = false;
                        break;
                    }
                }
                if win_same {
                    1.0
                } else {
                    let mut pos = 0usize;
                    for y in oy..oy_end {
                        let st = (y as usize).saturating_mul(w_usize).saturating_add(ox as usize);
                        let en = st.saturating_add(ww as usize);
                        let (Some(ra), Some(rb)) = (base_px.get(st..en), head_px.get(st..en))
                        else {
                            continue 'win;
                        };
                        let next_pos = pos.saturating_add(ra.len());
                        if let (Some(dst_a), Some(dst_b)) =
                            (wa.get_mut(pos..next_pos), wb.get_mut(pos..next_pos))
                        {
                            for ((da, db), (&pa, &pb)) in
                                dst_a.iter_mut().zip(dst_b.iter_mut()).zip(ra.iter().zip(rb))
                            {
                                *da = luma(pa);
                                *db = luma(pb);
                            }
                        }
                        pos = next_pos;
                    }
                    ssim_window(wa.get(..win_len).unwrap_or(&[]), wb.get(..win_len).unwrap_or(&[]))
                }
            };
            ssim_sum += s;
            ssim_n = ssim_n.saturating_add(1);
            // A window counts for a tile or region when its center lies inside it, so small regions
            // still get windows.
            let (cx, cy) = (ox.saturating_add(ww >> 1), oy.saturating_add(wh >> 1));
            let ty = cy.checked_div(SSIM_TILE).unwrap_or(0) as usize;
            let tx = cx.checked_div(SSIM_TILE).unwrap_or(0) as usize;
            let t = ty.saturating_mul(tiles_x).saturating_add(tx);
            if let Some(tile) = tiles.get_mut(t) {
                tile.0 += s;
                tile.1 = tile.1.saturating_add(1);
            }
            for (r, a) in regions.iter().zip(acc.iter_mut()) {
                if inside(r, cx, cy) {
                    a.ssim_sum += s;
                    a.ssim_n = a.ssim_n.saturating_add(1);
                }
            }
        }
    }
    let mean = |sum: f64, k: u64| if k == 0 { 1.0 } else { sum / k as f64 };
    let ratio = |c: u64, t: u64| if t == 0 { 0.0 } else { c as f64 / t as f64 };

    let ssim = round6(mean(ssim_sum, ssim_n));
    let changed_ratio = round6(ratio(changed_count, compared));
    let mut worst_tile: Option<Tile> = None;
    for (t, &(sum, k)) in tiles.iter().enumerate() {
        if k == 0 {
            continue;
        }
        let ts = round6(sum / k as f64);
        if worst_tile.as_ref().is_none_or(|b| ts < b.ssim) {
            let x = u32::try_from(t.checked_rem(tiles_x).unwrap_or(0))
                .unwrap_or(u32::MAX)
                .saturating_mul(SSIM_TILE);
            let y = u32::try_from(t.checked_div(tiles_x).unwrap_or(0))
                .unwrap_or(u32::MAX)
                .saturating_mul(SSIM_TILE);
            worst_tile = Some(Tile {
                x,
                y,
                w: SSIM_TILE.min(w.saturating_sub(x)),
                h: SSIM_TILE.min(h.saturating_sub(y)),
                ssim: ts,
            });
        }
    }
    let mut reasons = Vec::new();
    if changed_ratio > spec.max_changed_ratio {
        reasons.push(format!("changed_ratio {changed_ratio} > {}", spec.max_changed_ratio));
    }
    if ssim < spec.min_ssim {
        reasons.push(format!("ssim {ssim} < {}", spec.min_ssim));
    }
    if let Some(t) = worst_tile.as_ref().filter(|t| t.ssim < spec.min_tile_ssim) {
        reasons.push(format!("tile {},{} ssim {} < {}", t.x, t.y, t.ssim, spec.min_tile_ssim));
    }

    let mut region_verdicts = Vec::new();
    for (r, a) in spec.regions.iter().zip(&acc) {
        let max_ratio = r.max_changed_ratio.unwrap_or(spec.max_changed_ratio);
        let min_ssim = r.min_ssim.unwrap_or(spec.min_ssim);
        let cr = round6(ratio(a.changed, a.compared));
        let rs = round6(mean(a.ssim_sum, a.ssim_n));
        let mut rr = Vec::new();
        if cr > max_ratio {
            rr.push(format!("changed_ratio {cr} > {max_ratio}"));
        }
        if rs < min_ssim {
            rr.push(format!("ssim {rs} < {min_ssim}"));
        }
        for reason in &rr {
            reasons.push(format!("region {}: {reason}", r.name));
        }
        region_verdicts.push(RegionVerdict {
            name: r.name.clone(),
            pass: rr.is_empty(),
            changed_pixels: a.changed,
            compared_pixels: a.compared,
            changed_ratio: cr,
            ssim: rs,
            reasons: rr,
        });
    }

    let boxes = if changed_count == 0 {
        Vec::new()
    } else if let Some(chg) = changed.as_deref() {
        changed_boxes(chg, w, h)
    } else {
        Vec::new()
    };
    let diff_image = Some(render_diff(head, changed.as_deref(), ignored.as_deref(), &boxes));
    let verdict = Verdict {
        schema: VERDICT_SCHEMA.into(),
        pass: reasons.is_empty(),
        identical,
        reasons,
        base: base_info,
        head: head_info,
        changed_pixels: changed_count,
        compared_pixels: compared,
        ignored_pixels: ignored_count,
        changed_ratio,
        ssim,
        worst_tile,
        boxes,
        regions: region_verdicts,
        spec: spec.clone(),
    };
    Comparison { verdict, diff_image }
}

/// Connected groups of 16-pixel tiles that hold a changed pixel, as pixel boxes, top to bottom.
fn changed_boxes(changed: &[bool], w: u32, h: u32) -> Vec<Rect> {
    let (tw, th) = (w.div_ceil(TILE), h.div_ceil(TILE));
    // unvisited[j]: tile j has a changed pixel and has not yet been assigned to a box.
    let mut unvisited = vec![false; tw.saturating_mul(th) as usize];
    for (y, row) in changed.chunks_exact(w as usize).enumerate() {
        let row_t =
            u32::try_from(y).unwrap_or(u32::MAX).checked_div(TILE).unwrap_or(0).saturating_mul(tw);
        for (x, _) in row.iter().enumerate().filter(|(_, c)| **c) {
            let tx = u32::try_from(x).unwrap_or(u32::MAX).checked_div(TILE).unwrap_or(0);
            let t = row_t.saturating_add(tx);
            if let Some(tile) = unvisited.get_mut(t as usize) {
                *tile = true;
            }
        }
    }
    let mut boxes = Vec::new();
    let mut stack = Vec::new();
    for start in 0..unvisited.len() {
        match unvisited.get_mut(start) {
            Some(s) if *s => *s = false,
            _ => continue,
        }
        let (mut x0, mut y0, mut x1, mut y1) = (u32::MAX, u32::MAX, 0u32, 0u32);
        stack.clear();
        stack.push(start);
        while let Some(t) = stack.pop() {
            let t_u32 = u32::try_from(t).unwrap_or(u32::MAX);
            let (tx, ty) = (t_u32.checked_rem(tw).unwrap_or(0), t_u32.checked_div(tw).unwrap_or(0));
            x0 = x0.min(tx);
            y0 = y0.min(ty);
            x1 = x1.max(tx);
            y1 = y1.max(ty);
            let mut push = |nx: u32, ny: u32| {
                let j = ny.saturating_mul(tw).saturating_add(nx) as usize;
                if let Some(s) = unvisited.get_mut(j).filter(|s| **s) {
                    *s = false;
                    stack.push(j);
                }
            };
            if let Some(left) = tx.checked_sub(1) {
                push(left, ty);
            }
            let right = tx.saturating_add(1);
            if right < tw {
                push(right, ty);
            }
            if let Some(up) = ty.checked_sub(1) {
                push(tx, up);
            }
            let down = ty.saturating_add(1);
            if down < th {
                push(tx, down);
            }
        }
        let px0 = x0.saturating_mul(TILE);
        let py0 = y0.saturating_mul(TILE);
        let px1 = x1.saturating_add(1).saturating_mul(TILE).min(w);
        let py1 = y1.saturating_add(1).saturating_mul(TILE).min(h);
        boxes.push(Rect { x: px0, y: py0, w: px1.saturating_sub(px0), h: py1.saturating_sub(py0) });
        if boxes.len() == MAX_BOXES {
            break;
        }
    }
    boxes
}

fn render_diff_plain(head: &Rgba) -> Rgba {
    let (w, h) = (head.width, head.height);
    let mut out = Rgba::new(w, h, [0, 0, 0, 0]);
    for (o, p) in out.data.as_chunks_mut::<4>().0.iter_mut().zip(head.data.as_chunks::<4>().0) {
        let gray = diff_gray(*p);
        *o = [gray, gray, gray, 255];
    }
    out
}

fn render_diff(
    head: &Rgba,
    changed: Option<&[bool]>,
    ignored: Option<&[bool]>,
    boxes: &[Rect],
) -> Rgba {
    if changed.is_none() && ignored.is_none() && boxes.is_empty() {
        return render_diff_plain(head);
    }
    let (w, h) = (head.width, head.height);
    let mut out = Rgba::new(w, h, [0, 0, 0, 0]);
    let out_px = out.data.as_chunks_mut::<4>().0;
    let head_px = head.data.as_chunks::<4>().0;
    match (changed, ignored) {
        (Some(changed), Some(ignored)) => {
            for (((o, p), &c), &ign) in out_px.iter_mut().zip(head_px).zip(changed).zip(ignored) {
                let gray = diff_gray(*p);
                *o = if c {
                    [255, 0, 64, 255]
                } else if ign {
                    let half = gray >> 1;
                    [half, half.saturating_add(40), 255, 255]
                } else {
                    [gray, gray, gray, 255]
                };
            }
        }
        (Some(changed), None) => {
            for ((o, p), &c) in out_px.iter_mut().zip(head_px).zip(changed) {
                let gray = diff_gray(*p);
                *o = if c { [255, 0, 64, 255] } else { [gray, gray, gray, 255] };
            }
        }
        (None, Some(ignored)) => {
            for ((o, p), &ign) in out_px.iter_mut().zip(head_px).zip(ignored) {
                let gray = diff_gray(*p);
                *o = if ign {
                    let half = gray >> 1;
                    [half, half.saturating_add(40), 255, 255]
                } else {
                    [gray, gray, gray, 255]
                };
            }
        }
        (None, None) => {
            for (o, p) in out_px.iter_mut().zip(head_px) {
                let gray = diff_gray(*p);
                *o = [gray, gray, gray, 255];
            }
        }
    }
    let outline = [255, 160, 0, 255];
    for b in boxes {
        let (x1, y1) =
            (b.x.saturating_add(b.w).saturating_sub(1), b.y.saturating_add(b.h).saturating_sub(1));
        for x in b.x..=x1 {
            out.set(x, b.y, outline);
            out.set(x, y1, outline);
        }
        for y in b.y..=y1 {
            out.set(b.x, y, outline);
            out.set(x1, y, outline);
        }
    }
    out
}
