//! The comparison: per-pixel tolerance, SSIM on luma, ignore masks and per-region thresholds.
//!
//! Deterministic: every sum runs in a fixed row-major order in f64 (Rust never fuses multiply-add on its
//! own), and every float in the verdict is rounded to 6 decimals, so the same two images and spec give the
//! same verdict bytes and the same diff image bytes on every machine.

use crate::image::Rgba;
use crate::ssim::{
    LumaRing, STRIDE, WINDOW, changed_boxes, max_channel_diff, render_diff, ssim_window_direct,
};
use serde::{Deserialize, Serialize};

pub const VERDICT_SCHEMA: &str = "cmux-shotdiff.verdict/v1";

/// The defaults match scripts/ci/ios_gate_screen_diff.py (CHANNEL_TOLERANCE 16, CHANGED_RATIO 0.01), so a
/// gate that moves from it to this keeps its outcomes; SSIM then catches structural change the pixel ratio
/// lets through (a moved control, a missing glyph run) and tolerates what it should not count (antialiasing).
pub const DEFAULT_CHANNEL_TOLERANCE: u8 = 16;
pub const DEFAULT_MAX_CHANGED_RATIO: f64 = 0.01;
pub const DEFAULT_MIN_SSIM: f64 = 0.98;

/// Worst-tile SSIM tile size.
const SSIM_TILE: u32 = 32;

/// 4x4 block flag: at least one pixel in this STRIDE x STRIDE block differs between base and head.
const BLOCK_DIFF: u8 = 1;
/// 4x4 block flag: at least one pixel in this STRIDE x STRIDE block is covered by an ignore mask.
const BLOCK_IGNORED: u8 = 2;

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

/// Sets `value` on every cell of a clipped rect in a row-major grid `w` cells wide.
fn fill_rect<T: Copy>(grid: &mut [T], w: u32, rect: (u32, u32, u32, u32), value: T) {
    let (x0, y0, x1, y1) = (rect.0 as usize, rect.1 as usize, rect.2 as usize, rect.3 as usize);
    for row in grid.chunks_exact_mut(w as usize).skip(y0).take(y1.saturating_sub(y0)) {
        if let Some(cells) = row.get_mut(x0..x1) {
            cells.fill(value);
        }
    }
}

/// Bitwise-ORs `mask` onto every cell of a clipped rect in a row-major byte grid `w` cells wide.
fn or_rect(grid: &mut [u8], w: u32, rect: (u32, u32, u32, u32), mask: u8) {
    let (x0, y0, x1, y1) = (rect.0 as usize, rect.1 as usize, rect.2 as usize, rect.3 as usize);
    for row in grid.chunks_exact_mut(w as usize).skip(y0).take(y1.saturating_sub(y0)) {
        if let Some(cells) = row.get_mut(x0..x1) {
            for cell in cells {
                *cell |= mask;
            }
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

/// Window origins along one axis: every STRIDE, plus the last full window so the far edge is covered.
fn origins(len: u32, win: u32) -> Vec<u32> {
    if len <= win {
        return vec![0];
    }
    let mut v: Vec<u32> = (0..=len - win).step_by(STRIDE as usize).collect();
    if *v.last().unwrap_or(&0) != len - win {
        v.push(len - win);
    }
    v
}

#[inline]
fn window_touches_ignore(
    ignored: &[bool],
    w: usize,
    ox: usize,
    oy: usize,
    ww: usize,
    wh: usize,
) -> bool {
    for y in oy..oy + wh {
        let s = y * w + ox;
        if let Some(row) = ignored.get(s..s + ww) {
            if row.contains(&true) {
                return true;
            }
        } else {
            return true;
        }
    }
    false
}

/// Accumulates region pixel stats by iterating only over each region's clipped bounding box.
fn accumulate_region_pixels(
    regions: &[(u32, u32, u32, u32)],
    acc: &mut [RegionAcc],
    w: usize,
    changed: Option<&[bool]>,
    ignored: Option<&[bool]>,
) {
    for (r, a) in regions.iter().zip(acc.iter_mut()) {
        let (x0, y0, x1, y1) = (r.0 as usize, r.1 as usize, r.2 as usize, r.3 as usize);
        if x0 >= x1 || y0 >= y1 {
            continue;
        }
        let area = (x1 - x0) as u64 * (y1 - y0) as u64;
        match (changed, ignored) {
            (None, None) => {
                a.compared += area;
            }
            (None, Some(ign)) => {
                let mut ign_cnt = 0u64;
                for y in y0..y1 {
                    let s = y * w + x0;
                    if let Some(row) = ign.get(s..s + (x1 - x0)) {
                        for &b in row {
                            ign_cnt += u64::from(b);
                        }
                    }
                }
                a.compared += area - ign_cnt;
            }
            (Some(chg), None) => {
                a.compared += area;
                let mut chg_cnt = 0u64;
                for y in y0..y1 {
                    let s = y * w + x0;
                    if let Some(row) = chg.get(s..s + (x1 - x0)) {
                        for &b in row {
                            chg_cnt += u64::from(b);
                        }
                    }
                }
                a.changed += chg_cnt;
            }
            (Some(chg), Some(ign)) => {
                let mut ign_cnt = 0u64;
                let mut chg_cnt = 0u64;
                for y in y0..y1 {
                    let s = y * w + x0;
                    let e = s + (x1 - x0);
                    if let (Some(c_row), Some(i_row)) = (chg.get(s..e), ign.get(s..e)) {
                        for (&c, &i) in c_row.iter().zip(i_row) {
                            ign_cnt += u64::from(i);
                            chg_cnt += u64::from(c);
                        }
                    }
                }
                a.compared += area - ign_cnt;
                a.changed += chg_cnt;
            }
        }
    }
}

pub fn compare(base: &Rgba, head: &Rgba, spec: &Spec) -> Comparison {
    compare_inner(base, head, spec, true)
}

pub(crate) fn compare_with_diff(
    base: &Rgba,
    head: &Rgba,
    spec: &Spec,
    render_diff_img: bool,
) -> Comparison {
    compare_inner(base, head, spec, render_diff_img)
}

fn compare_inner(base: &Rgba, head: &Rgba, spec: &Spec, render_diff_img: bool) -> Comparison {
    let same_pixels =
        base.width == head.width && base.height == head.height && base.data == head.data;
    let base_hash = base.content_hash();
    let head_hash = if same_pixels { base_hash.clone() } else { head.content_hash() };
    let identical = same_pixels || base_hash == head_hash;
    let base_info = ImageInfo { hash: base_hash, width: base.width, height: base.height };
    let head_info = ImageInfo { hash: head_hash, width: head.width, height: head.height };

    if base.width != head.width || base.height != head.height {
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
    let w_usize = w as usize;
    let n = w_usize * h as usize;
    let bw = w.div_ceil(STRIDE);
    let bh = h.div_ceil(STRIDE);
    let bw_usize = bw as usize;

    // Ignore mask (allocated only when at least one non-empty clipped mask exists).
    let mut ignored: Option<Vec<bool>> = None;
    let mut block_flags: Option<Vec<u8>> = None;
    if !spec.ignore.is_empty() && n > 0 {
        for m in &spec.ignore {
            let rect = clip((m.x, m.y, m.w, m.h), spec.scale, w, h);
            if rect.0 < rect.2 && rect.1 < rect.3 {
                let ign = ignored.get_or_insert_with(|| vec![false; n]);
                fill_rect(ign, w, rect, true);
                let bf = block_flags.get_or_insert_with(|| vec![0u8; bw_usize * bh as usize]);
                let brect = (
                    rect.0 / STRIDE,
                    rect.1 / STRIDE,
                    rect.2.div_ceil(STRIDE),
                    rect.3.div_ceil(STRIDE),
                );
                or_rect(bf, bw, brect, BLOCK_IGNORED);
            }
        }
    }

    let regions: Vec<(u32, u32, u32, u32)> =
        spec.regions.iter().map(|r| clip((r.x, r.y, r.w, r.h), spec.scale, w, h)).collect();

    // Per-pixel tolerance override (allocated only when a region with a non-empty rect overrides it).
    let mut tolerance: Option<Vec<u8>> = None;
    if !same_pixels && n > 0 {
        for (r, rect) in spec.regions.iter().zip(&regions) {
            if let Some(t) = r.channel_tolerance
                && rect.0 < rect.2
                && rect.1 < rect.3
            {
                let tol = tolerance.get_or_insert_with(|| vec![spec.channel_tolerance; n]);
                fill_rect(tol, w, *rect, t);
            }
        }
    }

    // Pixel pass.
    let (base_px, head_px) = (base.data.as_chunks::<4>().0, head.data.as_chunks::<4>().0);
    let mut changed: Option<Vec<bool>> = None;
    let (mut changed_count, mut compared, mut ignored_count) = (0u64, 0u64, 0u64);
    let mut acc = vec![RegionAcc::default(); regions.len()];

    if same_pixels {
        if let Some(ign) = ignored.as_deref() {
            for &b in ign {
                ignored_count += u64::from(b);
            }
        }
        compared = n as u64 - ignored_count;
    } else if n > 0 {
        let mut chg_vec = vec![false; n];
        let bf = block_flags.get_or_insert_with(|| vec![0u8; bw_usize * bh as usize]);
        let default_tol = spec.channel_tolerance;
        let full_blocks_x = w_usize / 4;
        let tail_x = full_blocks_x * 4;

        for y in 0..h as usize {
            let row_start = y * w_usize;
            let row_end = row_start + w_usize;
            let (Some(base_row), Some(head_row), Some(chg_row)) = (
                base_px.get(row_start..row_end),
                head_px.get(row_start..row_end),
                chg_vec.get_mut(row_start..row_end),
            ) else {
                continue;
            };
            let ign_row = ignored.as_deref().and_then(|v| v.get(row_start..row_end));
            let tol_row = tolerance.as_deref().and_then(|v| v.get(row_start..row_end));
            let bf_start = (y / STRIDE as usize) * bw_usize;
            let Some(bf_row) = bf.get_mut(bf_start..bf_start + bw_usize) else {
                continue;
            };

            let base_chunks = base_row.as_chunks::<4>().0;
            let head_chunks = head_row.as_chunks::<4>().0;
            let chg_chunks = chg_row.as_chunks_mut::<4>().0;

            match (ign_row, tol_row) {
                (None, None) => {
                    for (((a4, b4), c4), bflag) in
                        base_chunks.iter().zip(head_chunks).zip(chg_chunks).zip(bf_row.iter_mut())
                    {
                        compared += 4;
                        if a4 == b4 {
                            continue;
                        }
                        *bflag |= BLOCK_DIFF;
                        for ((&a, &b), out) in a4.iter().zip(b4).zip(c4.iter_mut()) {
                            if a != b && max_channel_diff(a, b) > default_tol {
                                *out = true;
                                changed_count += 1;
                            }
                        }
                    }
                }
                (Some(i_row), None) => {
                    let ign_chunks = i_row.as_chunks::<4>().0;
                    for ((((a4, b4), i4), c4), bflag) in base_chunks
                        .iter()
                        .zip(head_chunks)
                        .zip(ign_chunks)
                        .zip(chg_chunks)
                        .zip(bf_row.iter_mut())
                    {
                        if a4 == b4 {
                            let ic = u64::from(i4[0])
                                + u64::from(i4[1])
                                + u64::from(i4[2])
                                + u64::from(i4[3]);
                            ignored_count += ic;
                            compared += 4 - ic;
                            continue;
                        }
                        let mut bdiff = false;
                        for (((&a, &b), &ign), out) in a4.iter().zip(b4).zip(i4).zip(c4.iter_mut())
                        {
                            if ign {
                                ignored_count += 1;
                                continue;
                            }
                            compared += 1;
                            if a != b {
                                bdiff = true;
                                if max_channel_diff(a, b) > default_tol {
                                    *out = true;
                                    changed_count += 1;
                                }
                            }
                        }
                        if bdiff {
                            *bflag |= BLOCK_DIFF;
                        }
                    }
                }
                (None, Some(t_row)) => {
                    let tol_chunks = t_row.as_chunks::<4>().0;
                    for ((((a4, b4), t4), c4), bflag) in base_chunks
                        .iter()
                        .zip(head_chunks)
                        .zip(tol_chunks)
                        .zip(chg_chunks)
                        .zip(bf_row.iter_mut())
                    {
                        compared += 4;
                        if a4 == b4 {
                            continue;
                        }
                        *bflag |= BLOCK_DIFF;
                        for (((&a, &b), &tol), out) in a4.iter().zip(b4).zip(t4).zip(c4.iter_mut())
                        {
                            if a != b && max_channel_diff(a, b) > tol {
                                *out = true;
                                changed_count += 1;
                            }
                        }
                    }
                }
                (Some(i_row), Some(t_row)) => {
                    let ign_chunks = i_row.as_chunks::<4>().0;
                    let tol_chunks = t_row.as_chunks::<4>().0;
                    for (((((a4, b4), i4), t4), c4), bflag) in base_chunks
                        .iter()
                        .zip(head_chunks)
                        .zip(ign_chunks)
                        .zip(tol_chunks)
                        .zip(chg_chunks)
                        .zip(bf_row.iter_mut())
                    {
                        if a4 == b4 {
                            let ic = u64::from(i4[0])
                                + u64::from(i4[1])
                                + u64::from(i4[2])
                                + u64::from(i4[3]);
                            ignored_count += ic;
                            compared += 4 - ic;
                            continue;
                        }
                        let mut bdiff = false;
                        for ((((&a, &b), &ign), &tol), out) in
                            a4.iter().zip(b4).zip(i4).zip(t4).zip(c4.iter_mut())
                        {
                            if ign {
                                ignored_count += 1;
                                continue;
                            }
                            compared += 1;
                            if a != b {
                                bdiff = true;
                                if max_channel_diff(a, b) > tol {
                                    *out = true;
                                    changed_count += 1;
                                }
                            }
                        }
                        if bdiff {
                            *bflag |= BLOCK_DIFF;
                        }
                    }
                }
            }

            // Remaining 0..3 pixels when width is not a multiple of 4.
            if tail_x < w_usize {
                let mut bdiff = false;
                for x in tail_x..w_usize {
                    let ign = ign_row.and_then(|r| r.get(x)).copied().unwrap_or(false);
                    if ign {
                        ignored_count += 1;
                        continue;
                    }
                    compared += 1;
                    let (Some(&a), Some(&b)) = (base_row.get(x), head_row.get(x)) else {
                        continue;
                    };
                    if a != b {
                        bdiff = true;
                        let tol = tol_row.and_then(|r| r.get(x)).copied().unwrap_or(default_tol);
                        if max_channel_diff(a, b) > tol {
                            if let Some(out) = chg_row.get_mut(x) {
                                *out = true;
                            }
                            changed_count += 1;
                        }
                    }
                }
                if bdiff && let Some(bflag) = bf_row.get_mut(full_blocks_x) {
                    *bflag |= BLOCK_DIFF;
                }
            }
        }
        changed = Some(chg_vec);
    }

    if !regions.is_empty() {
        accumulate_region_pixels(
            &regions,
            &mut acc,
            w_usize,
            changed.as_deref(),
            ignored.as_deref(),
        );
    }

    // SSIM pass over luma windows that touch no mask.
    let (ww, wh) = (WINDOW.min(w), WINDOW.min(h));
    let (ssim, worst_tile) = if same_pixels && ignored.is_none() && w > 0 && h > 0 {
        // Every pixel is identical and unmasked: every window has exact SSIM = 1.0, every tile with a
        // window has mean SSIM = 1.0, and the first tile (0, 0) wins strict `<` tie-breaking.
        let wt = Some(Tile { x: 0, y: 0, w: SSIM_TILE.min(w), h: SSIM_TILE.min(h), ssim: 1.0 });
        for a in &mut acc {
            a.ssim_sum = 0.0;
            a.ssim_n = 0; // mean(0.0, 0) == 1.0 == mean(k as f64, k)
        }
        (1.0, wt)
    } else {
        let (mut ssim_sum, mut ssim_n) = (0.0f64, 0u64);
        let tiles_x = w.div_ceil(SSIM_TILE) as usize;
        let mut tiles = vec![(0.0f64, 0u64); tiles_x * h.div_ceil(SSIM_TILE) as usize];
        let xs = origins(w, ww);
        let ys = origins(h, wh);
        let dense_threshold = (xs.len() / 4).max(1);
        let mut ring: Option<LumaRing> = None;
        let bf_ref = block_flags.as_deref();
        let ign_ref = ignored.as_deref();
        let mut active_regions: Vec<usize> = Vec::with_capacity(regions.len());

        for &oy in &ys {
            let cy = oy + wh / 2;
            let tile_row_offset = (cy / SSIM_TILE) as usize * tiles_x;
            active_regions.clear();
            for (idx, r) in regions.iter().enumerate() {
                if cy >= r.1 && cy < r.3 {
                    active_regions.push(idx);
                }
            }

            let y_aligned = oy % STRIDE == 0 && wh == WINDOW && ww == WINDOW;
            let by = (oy / STRIDE) as usize;

            // Decide whether this band has enough differing windows to amortize row-strip luma caching.
            let use_ring = if y_aligned
                && !same_pixels
                && let Some(bf) = bf_ref
            {
                let r0 = by * bw_usize;
                let r1 = (by + 1) * bw_usize;
                if let (Some(bf0), Some(bf1)) =
                    (bf.get(r0..r0 + bw_usize), bf.get(r1..r1 + bw_usize))
                {
                    let mut diff_wins = 0usize;
                    for &ox in &xs {
                        if ox % STRIDE != 0 {
                            continue;
                        }
                        let bx = (ox / STRIDE) as usize;
                        let f = bf0.get(bx).copied().unwrap_or(0)
                            | bf0.get(bx + 1).copied().unwrap_or(0)
                            | bf1.get(bx).copied().unwrap_or(0)
                            | bf1.get(bx + 1).copied().unwrap_or(0);
                        if (f & BLOCK_IGNORED) == 0 && (f & BLOCK_DIFF) != 0 {
                            diff_wins += 1;
                            if diff_wins >= dense_threshold {
                                break;
                            }
                        }
                    }
                    diff_wins >= dense_threshold
                } else {
                    false
                }
            } else {
                false
            };

            if use_ring {
                let r = ring.get_or_insert_with(|| LumaRing::new(w_usize));
                r.ensure_rows(base_px, head_px, oy, wh);
            }

            for &ox in &xs {
                let s = if y_aligned && ox % STRIDE == 0 {
                    let bx = (ox / STRIDE) as usize;
                    let flags = bf_ref.map_or(0, |bf| {
                        let r0 = by * bw_usize + bx;
                        let r1 = (by + 1) * bw_usize + bx;
                        bf.get(r0).copied().unwrap_or(0)
                            | bf.get(r0 + 1).copied().unwrap_or(0)
                            | bf.get(r1).copied().unwrap_or(0)
                            | bf.get(r1 + 1).copied().unwrap_or(0)
                    });
                    if (flags & BLOCK_IGNORED) != 0 {
                        continue;
                    }
                    if (flags & BLOCK_DIFF) == 0 {
                        1.0
                    } else if use_ring && let Some(r) = ring.as_ref() {
                        r.ssim_8x8(ox as usize, oy)
                    } else {
                        ssim_window_direct(
                            base_px,
                            head_px,
                            w_usize,
                            ox as usize,
                            oy as usize,
                            ww as usize,
                            wh as usize,
                        )
                    }
                } else {
                    if let Some(ign) = ign_ref
                        && window_touches_ignore(
                            ign,
                            w_usize,
                            ox as usize,
                            oy as usize,
                            ww as usize,
                            wh as usize,
                        )
                    {
                        continue;
                    }
                    if same_pixels && ww > 0 && wh > 0 {
                        1.0
                    } else {
                        ssim_window_direct(
                            base_px,
                            head_px,
                            w_usize,
                            ox as usize,
                            oy as usize,
                            ww as usize,
                            wh as usize,
                        )
                    }
                };

                ssim_sum += s;
                ssim_n += 1;
                // A window counts for a tile or region when its center lies inside it, so small regions
                // still get windows.
                let cx = ox + ww / 2;
                let t = tile_row_offset + (cx / SSIM_TILE) as usize;
                if let Some(tile) = tiles.get_mut(t) {
                    tile.0 += s;
                    tile.1 += 1;
                }
                for &ridx in &active_regions {
                    if let (Some(r), Some(a)) = (regions.get(ridx), acc.get_mut(ridx))
                        && cx >= r.0
                        && cx < r.2
                    {
                        a.ssim_sum += s;
                        a.ssim_n += 1;
                    }
                }
            }
        }

        let ssim = round6(if ssim_n == 0 { 1.0 } else { ssim_sum / ssim_n as f64 });
        let mut worst_tile: Option<Tile> = None;
        for (t, &(sum, k)) in tiles.iter().enumerate() {
            if k == 0 {
                continue;
            }
            let ts = round6(sum / k as f64);
            if worst_tile.as_ref().is_none_or(|b| ts < b.ssim) {
                let (x, y) = ((t % tiles_x) as u32 * SSIM_TILE, (t / tiles_x) as u32 * SSIM_TILE);
                worst_tile =
                    Some(Tile { x, y, w: SSIM_TILE.min(w - x), h: SSIM_TILE.min(h - y), ssim: ts });
            }
        }
        (ssim, worst_tile)
    };

    let mean = |sum: f64, k: u64| if k == 0 { 1.0 } else { sum / k as f64 };
    let ratio = |c: u64, t: u64| if t == 0 { 0.0 } else { c as f64 / t as f64 };

    let changed_ratio = round6(ratio(changed_count, compared));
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
    let diff_image = if render_diff_img {
        Some(render_diff(head, changed.as_deref(), ignored.as_deref(), &boxes))
    } else {
        None
    };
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
