//! Luma, row-major SSIM window math, L2-resident rolling luma ring, changed-box clustering,
//! and diff-image rendering helpers for [`crate::compare`].

use crate::compare::Rect;
use crate::image::Rgba;

pub(crate) const WINDOW: u32 = 8;
pub(crate) const STRIDE: u32 = 4;
const TILE: u32 = 16;
const MAX_BOXES: usize = 64;

const SSIM_C1: f64 = (0.01 * 255.0) * (0.01 * 255.0);
const SSIM_C2: f64 = (0.03 * 255.0) * (0.03 * 255.0);

#[inline]
pub(crate) fn luma_scaled(p: [u8; 4]) -> u32 {
    299 * u32::from(p[0]) + 587 * u32::from(p[1]) + 114 * u32::from(p[2])
}

#[inline]
pub(crate) fn luma(p: [u8; 4]) -> f64 {
    // Rec. 601 in integers, then to f64: identical on every machine.
    f64::from(luma_scaled(p)) / 1000.0
}

#[inline]
pub(crate) fn gray_of(p: [u8; 4]) -> u8 {
    // Exact integer equivalent of `(170 + luma(p) as u32 / 3) as u8` for all RGB in 0..=255.
    (170 + luma_scaled(p) / 3000) as u8
}

#[inline]
pub(crate) fn max_channel_diff(a: [u8; 4], b: [u8; 4]) -> u8 {
    a[0].abs_diff(b[0]).max(a[1].abs_diff(b[1])).max(a[2].abs_diff(b[2])).max(a[3].abs_diff(b[3]))
}

pub(crate) fn ssim_window(a: &[f64], b: &[f64]) -> f64 {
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
    ((2.0 * ma * mb + SSIM_C1) * (2.0 * cov + SSIM_C2))
        / ((ma * ma + mb * mb + SSIM_C1) * (va + vb + SSIM_C2))
}

/// Computes exact row-major SSIM over an arbitrary (<= 8x8) window directly from RGBA pixels without
/// heap allocations. Returns exact 1.0 when all pixels in the window match.
pub(crate) fn ssim_window_direct(
    base_px: &[[u8; 4]],
    head_px: &[[u8; 4]],
    w: usize,
    ox: usize,
    oy: usize,
    ww: usize,
    wh: usize,
) -> f64 {
    let mut wa = [0.0f64; (WINDOW * WINDOW) as usize];
    let mut wb = [0.0f64; (WINDOW * WINDOW) as usize];
    let mut k = 0usize;
    let mut any_diff = false;
    for y in oy..oy + wh {
        let s = y * w + ox;
        let e = s + ww;
        let (Some(ra), Some(rb)) = (base_px.get(s..e), head_px.get(s..e)) else {
            return 1.0;
        };
        if ra != rb {
            any_diff = true;
        }
        for (&pa, &pb) in ra.iter().zip(rb) {
            if let (Some(oa), Some(ob)) = (wa.get_mut(k), wb.get_mut(k)) {
                *oa = luma(pa);
                *ob = luma(pb);
            }
            k += 1;
        }
    }
    if !any_diff && k > 0 {
        return 1.0;
    }
    match (wa.get(..k), wb.get(..k)) {
        (Some(a), Some(b)) => ssim_window(a, b),
        _ => 1.0,
    }
}

/// Rolling 8-row luma cache (L2-resident: 2 * 8 * w * 8 bytes instead of 2 * w * h * 8 bytes).
/// Allocated lazily only for dense bands where >= 25% of aligned windows differ.
pub(crate) struct LumaRing {
    w: usize,
    la: Vec<f64>,
    lb: Vec<f64>,
    row_y: [u32; WINDOW as usize],
}

impl LumaRing {
    pub(crate) fn new(w: usize) -> Self {
        let len = WINDOW as usize * w;
        Self { w, la: vec![0.0; len], lb: vec![0.0; len], row_y: [u32::MAX; WINDOW as usize] }
    }

    pub(crate) fn ensure_rows(
        &mut self,
        base_px: &[[u8; 4]],
        head_px: &[[u8; 4]],
        oy: u32,
        wh: u32,
    ) {
        for y in oy..oy + wh {
            let slot = (y as usize) & 7;
            if self.row_y.get(slot).copied() == Some(y) {
                continue;
            }
            let src_start = y as usize * self.w;
            let src_end = src_start + self.w;
            let dst_start = slot * self.w;
            let dst_end = dst_start + self.w;
            if let (Some(sa), Some(sb), Some(da), Some(db)) = (
                base_px.get(src_start..src_end),
                head_px.get(src_start..src_end),
                self.la.get_mut(dst_start..dst_end),
                self.lb.get_mut(dst_start..dst_end),
            ) {
                for (((&pa, &pb), oa), ob) in sa.iter().zip(sb).zip(da).zip(db) {
                    *oa = luma(pa);
                    *ob = luma(pb);
                }
            }
            if let Some(ry) = self.row_y.get_mut(slot) {
                *ry = y;
            }
        }
    }

    /// Exact row-major SSIM on an 8x8 window from the cached luma ring (zero `wa`/`wb` copies).
    #[inline]
    pub(crate) fn ssim_8x8(&self, ox: usize, oy: u32) -> f64 {
        let mut rows_a = [&[0.0f64; 8]; 8];
        let mut rows_b = [&[0.0f64; 8]; 8];
        for r in 0..8usize {
            let slot = (oy as usize + r) & 7;
            let start = slot * self.w + ox;
            let end = start + 8;
            let (Some(ra), Some(rb)) = (
                self.la.get(start..end).and_then(|s| s.first_chunk::<8>()),
                self.lb.get(start..end).and_then(|s| s.first_chunk::<8>()),
            ) else {
                return 1.0;
            };
            if let (Some(oa), Some(ob)) = (rows_a.get_mut(r), rows_b.get_mut(r)) {
                *oa = ra;
                *ob = rb;
            }
        }
        const N: f64 = 64.0;
        const DENOM: f64 = 63.0;
        let (mut sa, mut sb) = (0.0, 0.0);
        for (ra, rb) in rows_a.iter().zip(&rows_b) {
            for (&x, &y) in ra.iter().zip(*rb) {
                sa += x;
                sb += y;
            }
        }
        let (ma, mb) = (sa / N, sb / N);
        let (mut va, mut vb, mut cov) = (0.0, 0.0, 0.0);
        for (ra, rb) in rows_a.iter().zip(&rows_b) {
            for (&x, &y) in ra.iter().zip(*rb) {
                let (da, db) = (x - ma, y - mb);
                va += da * da;
                vb += db * db;
                cov += da * db;
            }
        }
        let (va, vb, cov) = (va / DENOM, vb / DENOM, cov / DENOM);
        ((2.0 * ma * mb + SSIM_C1) * (2.0 * cov + SSIM_C2))
            / ((ma * ma + mb * mb + SSIM_C1) * (va + vb + SSIM_C2))
    }
}

/// Connected groups of 16-pixel tiles that hold a changed pixel, as pixel boxes, top to bottom.
pub(crate) fn changed_boxes(changed: &[bool], w: u32, h: u32) -> Vec<Rect> {
    let (tw, th) = (w.div_ceil(TILE), h.div_ceil(TILE));
    let tw_usize = tw as usize;
    let mut tiles = vec![false; tw_usize * th as usize];
    for (y, row) in changed.chunks_exact(w as usize).enumerate() {
        let tile_row_base = (y / TILE as usize) * tw_usize;
        let Some(tile_row) = tiles.get_mut(tile_row_base..tile_row_base + tw_usize) else {
            continue;
        };
        let (chunks, rem) = row.as_chunks::<16>();
        for (tx, chunk) in chunks.iter().enumerate() {
            if let Some(tile) = tile_row.get_mut(tx)
                && !*tile
                && chunk.contains(&true)
            {
                *tile = true;
            }
        }
        if !rem.is_empty()
            && let Some(tile) = tile_row.get_mut(chunks.len())
            && !*tile
            && rem.contains(&true)
        {
            *tile = true;
        }
    }
    // seen[j]: tile j is changed and already in a box; starts true for unchanged tiles.
    let mut seen: Vec<bool> = tiles.iter().map(|t| !t).collect();
    let mut boxes = Vec::new();
    for start in 0..seen.len() {
        match seen.get_mut(start) {
            Some(s) if !*s => *s = true,
            _ => continue,
        }
        let (mut x0, mut y0, mut x1, mut y1) = (u32::MAX, u32::MAX, 0u32, 0u32);
        let mut stack = vec![start];
        while let Some(t) = stack.pop() {
            let (tx, ty) = (t as u32 % tw, t as u32 / tw);
            x0 = x0.min(tx);
            y0 = y0.min(ty);
            x1 = x1.max(tx);
            y1 = y1.max(ty);
            let mut push = |nx: u32, ny: u32| {
                let j = (ny * tw + nx) as usize;
                if let Some(s) = seen.get_mut(j).filter(|s| !**s) {
                    *s = true;
                    stack.push(j);
                }
            };
            if tx > 0 {
                push(tx - 1, ty);
            }
            if tx + 1 < tw {
                push(tx + 1, ty);
            }
            if ty > 0 {
                push(tx, ty - 1);
            }
            if ty + 1 < th {
                push(tx, ty + 1);
            }
        }
        let px0 = x0 * TILE;
        let py0 = y0 * TILE;
        let px1 = ((x1 + 1) * TILE).min(w);
        let py1 = ((y1 + 1) * TILE).min(h);
        boxes.push(Rect { x: px0, y: py0, w: px1 - px0, h: py1 - py0 });
        if boxes.len() == MAX_BOXES {
            break;
        }
    }
    boxes
}

pub(crate) fn render_diff(
    head: &Rgba,
    changed: Option<&[bool]>,
    ignored: Option<&[bool]>,
    boxes: &[Rect],
) -> Rgba {
    let (w, h) = (head.width, head.height);
    let mut out = Rgba { width: w, height: h, data: vec![0u8; w as usize * h as usize * 4] };
    let out_px = out.data.as_chunks_mut::<4>().0;
    let head_px = head.data.as_chunks::<4>().0;
    match (changed, ignored) {
        (None, None) => {
            for (o, &p) in out_px.iter_mut().zip(head_px) {
                let gray = gray_of(p);
                *o = [gray, gray, gray, 255];
            }
        }
        (Some(chg), None) => {
            for ((o, &p), &c) in out_px.iter_mut().zip(head_px).zip(chg) {
                *o = if c {
                    [255, 0, 64, 255]
                } else {
                    let gray = gray_of(p);
                    [gray, gray, gray, 255]
                };
            }
        }
        (None, Some(ign)) => {
            for ((o, &p), &i) in out_px.iter_mut().zip(head_px).zip(ign) {
                let gray = gray_of(p);
                *o = if i { [gray / 2, gray / 2 + 40, 255, 255] } else { [gray, gray, gray, 255] };
            }
        }
        (Some(chg), Some(ign)) => {
            for (((o, &p), &c), &i) in out_px.iter_mut().zip(head_px).zip(chg).zip(ign) {
                *o = if c {
                    [255, 0, 64, 255]
                } else {
                    let gray = gray_of(p);
                    if i { [gray / 2, gray / 2 + 40, 255, 255] } else { [gray, gray, gray, 255] }
                };
            }
        }
    }
    let outline = [255, 160, 0, 255];
    for b in boxes {
        let (x1, y1) = (b.x + b.w - 1, b.y + b.h - 1);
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
