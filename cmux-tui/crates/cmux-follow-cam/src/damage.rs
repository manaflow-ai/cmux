//! Damage from a video's frames: where the pixels changed between two
//! frames, as [`Signal::Damage`] rects, and a [`Signal::Cut`] when most of
//! the frame changed (a scene change), so a recording with no signal trace
//! still gets a camera.
//!
//! Works on small grayscale frames (about 320 pixels wide is plenty, see
//! [`thumbnail`]); the rects come back in the source's pixels.

use crate::Signal;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DamageConfig {
    /// The side of a block, in thumbnail pixels: the damage's grain.
    pub block: usize,
    /// A pixel whose gray level moved by more than this changed (video
    /// compression noise moves a few levels).
    pub pixel_threshold: u8,
    /// A block with at least this many changed pixels changed.
    pub block_pixels: usize,
    /// When more than this share of the blocks changed, the frame is a cut.
    pub cut_share: f64,
}

impl Default for DamageConfig {
    fn default() -> Self {
        Self { block: 8, pixel_threshold: 24, block_pixels: 2, cut_share: 0.5 }
    }
}

const M16: u64 = 0x00FF_00FF_00FF_00FF;
const H16: u64 = 0x8000_8000_8000_8000;
const TLS_THUMB_CAP_LIMIT: usize = 8192;

struct ThumbTls {
    lanes: Vec<u64>,
    sums: Vec<u32>,
    col_widths: Vec<u16>,
}

impl ThumbTls {
    const fn new() -> Self {
        Self { lanes: Vec::new(), sums: Vec::new(), col_widths: Vec::new() }
    }

    fn trim_oversized(&mut self) {
        if self.lanes.capacity() > TLS_THUMB_CAP_LIMIT {
            self.lanes = Vec::new();
        }
        if self.sums.capacity() > TLS_THUMB_CAP_LIMIT {
            self.sums = Vec::new();
        }
        if self.col_widths.capacity() > TLS_THUMB_CAP_LIMIT {
            self.col_widths = Vec::new();
        }
    }
}

std::thread_local! {
    static THUMB_TLS: std::cell::RefCell<ThumbTls> = const { std::cell::RefCell::new(ThumbTls::new()) };
}

/// Precomputed 16-bit SWAR bias `0x7FFF - thresh` broadcast across all four `u16` lanes.
#[inline(always)]
pub(crate) const fn swar_thresh_bias(thresh: u8) -> u64 {
    let k = (0x7FFFu16.wrapping_sub(thresh as u16)) as u64;
    k | (k << 16) | (k << 32) | (k << 48)
}

#[inline(always)]
const fn low_u32(v: u64) -> u32 {
    let [b0, b1, b2, b3, ..] = v.to_le_bytes();
    u32::from_le_bytes([b0, b1, b2, b3])
}

#[inline(always)]
const fn low_u8(v: u64) -> u8 {
    let [b0, ..] = v.to_le_bytes();
    b0
}

/// Counts byte lanes where `a_i.abs_diff(b_i) > thresh` across 8 packed bytes in parallel.
///
/// For each 16-bit lane `i`, `(a_i + (0x7FFF - thresh)) - b_i` stays in `[0x7E01, 0x80FE]`
/// (zero cross-lane borrow or carry) and sets bit 15 iff `a_i - b_i > thresh`, for all
/// `a_i, b_i, thresh in 0..=255`. Requires neither branches nor hardware `POPCNT`.
#[inline(always)]
pub(crate) const fn count_changed_u64(a: u64, b: u64, k_splat: u64) -> u32 {
    let ae = a & M16;
    let be = b & M16;
    let ao = (a >> 8) & M16;
    let bo = (b >> 8) & M16;
    let he = (ae.wrapping_add(k_splat).wrapping_sub(be)
        | be.wrapping_add(k_splat).wrapping_sub(ae))
        & H16;
    let ho = (ao.wrapping_add(k_splat).wrapping_sub(bo)
        | bo.wrapping_add(k_splat).wrapping_sub(ao))
        & H16;
    if (he | ho) == 0 {
        return 0;
    }
    let hits = (he >> 15).wrapping_add(ho >> 15);
    low_u32(hits.wrapping_mul(0x0001_0001_0001_0001) >> 48)
}

#[inline(never)]
fn diff_band_block12(
    gray: &[u8],
    prev: &[u8],
    counts: &mut [u32],
    dims: (usize, usize, usize),
    thresh: u8,
    k_splat: u64,
) {
    let (w, bw, band_bytes) = dims;
    for ((band_g, band_p), counts_row) in
        gray.chunks(band_bytes).zip(prev.chunks(band_bytes)).zip(counts.chunks_mut(bw))
    {
        for (row, prev_row) in band_g.chunks_exact(w).zip(band_p.chunks_exact(w)) {
            let (g_chunks, g_rem) = row.as_chunks::<12>();
            let (p_chunks, p_rem) = prev_row.as_chunks::<12>();
            for ((gc, pc), cnt) in g_chunks.iter().zip(p_chunks).zip(counts_row.iter_mut()) {
                let Some((&g8, g4_s)) = gc.split_first_chunk::<8>() else { continue };
                let Some((&p8, p4_s)) = pc.split_first_chunk::<8>() else { continue };
                let Some(&g4) = g4_s.first_chunk::<4>() else { continue };
                let Some(&p4) = p4_s.first_chunk::<4>() else { continue };
                let a0 = u64::from_ne_bytes(g8);
                let b0 = u64::from_ne_bytes(p8);
                let a1 = u64::from(u32::from_ne_bytes(g4));
                let b1 = u64::from(u32::from_ne_bytes(p4));
                let mut c = 0u32;
                if a0 != b0 {
                    c = count_changed_u64(a0, b0, k_splat);
                }
                if a1 != b1 {
                    c = c.wrapping_add(count_changed_u64(a1, b1, k_splat));
                }
                if c != 0 {
                    *cnt = cnt.wrapping_add(c);
                }
            }
            if !g_rem.is_empty()
                && let Some(last_cnt) = counts_row.last_mut()
            {
                let mut extra = 0u32;
                for (&now, &before) in g_rem.iter().zip(p_rem) {
                    extra = extra.wrapping_add(u32::from(now.abs_diff(before) > thresh));
                }
                *last_cnt = last_cnt.wrapping_add(extra);
            }
        }
    }
}

/// Compares each frame with the one before it.
#[derive(Debug, Clone)]
pub struct FrameDiff {
    config: DamageConfig,
    w: usize,
    h: usize,
    prev: Option<Vec<u8>>,
    counts: Vec<u32>,
    changed: Vec<u8>,
    stack: Vec<(usize, usize)>,
}

impl FrameDiff {
    /// Frames of `w` x `h` gray pixels, row by row.
    pub fn new(config: DamageConfig, w: usize, h: usize) -> Self {
        let config = DamageConfig { block: config.block.max(1), ..config };
        let (counts, changed) = if w > 0 && h > 0 {
            let nblocks = w.div_ceil(config.block).saturating_mul(h.div_ceil(config.block));
            (vec![0u32; nblocks], vec![0u8; nblocks])
        } else {
            (Vec::new(), Vec::new())
        };
        Self { config, w, h, prev: None, counts, changed, stack: Vec::new() }
    }

    /// The signals for the next frame: nothing for the first one, else the
    /// changed regions since the last frame (one rect per group of touching
    /// changed blocks), or one cut. `scale` maps a thumbnail pixel to the
    /// source's pixels (x, y). A frame of the wrong size says nothing and
    /// starts the comparison over.
    pub fn push(&mut self, gray: &[u8], scale: (f64, f64)) -> Vec<Signal> {
        let Some(expected) = self.w.checked_mul(self.h) else {
            self.prev = None;
            return Vec::new();
        };
        if self.w == 0 || self.h == 0 || gray.len() != expected {
            self.prev = None;
            return Vec::new();
        }
        let Some(prev) = self.prev.as_mut() else {
            self.prev = Some(gray.to_vec());
            return Vec::new();
        };
        // Fast path: identical frames (idle/paused screen) skip all per-block work.
        if gray == prev.as_slice() {
            return Vec::new();
        }
        let thresh = self.config.pixel_threshold;
        if thresh == u8::MAX {
            prev.copy_from_slice(gray);
            return Vec::new();
        }
        let block = self.config.block;
        let (bw, bh) = (self.w.div_ceil(block), self.h.div_ceil(block));
        let nblocks = bw.saturating_mul(bh);
        if self.counts.len() != nblocks {
            self.counts.resize(nblocks, 0);
            self.changed.resize(nblocks, 0);
        }
        self.counts.fill(0);

        let k_splat = swar_thresh_bias(thresh);
        let band_bytes = self.w.saturating_mul(block);

        if block == 8 {
            for ((band_g, band_p), counts_row) in
                gray.chunks(band_bytes).zip(prev.chunks(band_bytes)).zip(self.counts.chunks_mut(bw))
            {
                for (row, prev_row) in band_g.chunks_exact(self.w).zip(band_p.chunks_exact(self.w))
                {
                    let (g_chunks, g_rem) = row.as_chunks::<8>();
                    let (p_chunks, p_rem) = prev_row.as_chunks::<8>();
                    for ((&gc, &pc), cnt) in
                        g_chunks.iter().zip(p_chunks).zip(counts_row.iter_mut())
                    {
                        let a = u64::from_ne_bytes(gc);
                        let b = u64::from_ne_bytes(pc);
                        if a != b {
                            let c = count_changed_u64(a, b, k_splat);
                            if c != 0 {
                                *cnt = cnt.wrapping_add(c);
                            }
                        }
                    }
                    if !g_rem.is_empty()
                        && let Some(last_cnt) = counts_row.last_mut()
                    {
                        let mut extra = 0u32;
                        for (&now, &before) in g_rem.iter().zip(p_rem) {
                            extra = extra.wrapping_add(u32::from(now.abs_diff(before) > thresh));
                        }
                        *last_cnt = last_cnt.wrapping_add(extra);
                    }
                }
            }
        } else if block == 12 {
            diff_band_block12(
                gray,
                prev,
                &mut self.counts,
                (self.w, bw, band_bytes),
                thresh,
                k_splat,
            );
        } else {
            for ((band_g, band_p), counts_row) in
                gray.chunks(band_bytes).zip(prev.chunks(band_bytes)).zip(self.counts.chunks_mut(bw))
            {
                for (row, prev_row) in band_g.chunks_exact(self.w).zip(band_p.chunks_exact(self.w))
                {
                    for ((g_blk, p_blk), cnt) in
                        row.chunks(block).zip(prev_row.chunks(block)).zip(counts_row.iter_mut())
                    {
                        let (g8, g_rem8) = g_blk.as_chunks::<8>();
                        let (p8, p_rem8) = p_blk.as_chunks::<8>();
                        let mut c = 0u32;
                        for (&gc, &pc) in g8.iter().zip(p8) {
                            let a = u64::from_ne_bytes(gc);
                            let b = u64::from_ne_bytes(pc);
                            if a != b {
                                c = c.wrapping_add(count_changed_u64(a, b, k_splat));
                            }
                        }
                        let (g4, g_rem4) = g_rem8.as_chunks::<4>();
                        let (p4, p_rem4) = p_rem8.as_chunks::<4>();
                        for (&gc, &pc) in g4.iter().zip(p4) {
                            let a = u64::from(u32::from_ne_bytes(gc));
                            let b = u64::from(u32::from_ne_bytes(pc));
                            if a != b {
                                c = c.wrapping_add(count_changed_u64(a, b, k_splat));
                            }
                        }
                        for (&now, &before) in g_rem4.iter().zip(p_rem4) {
                            c = c.wrapping_add(u32::from(now.abs_diff(before) > thresh));
                        }
                        if c != 0 {
                            *cnt = cnt.wrapping_add(c);
                        }
                    }
                }
            }
        }

        prev.copy_from_slice(gray);

        let min_px = u32::try_from(self.config.block_pixels.max(1)).unwrap_or(u32::MAX);
        let mut total = 0usize;
        for (&n, ch) in self.counts.iter().zip(self.changed.iter_mut()) {
            let hit = u8::from(n >= min_px);
            *ch = hit;
            total = total.wrapping_add(usize::from(hit));
        }
        if total == 0 {
            return Vec::new();
        }
        if total as f64 > self.config.cut_share * nblocks as f64 {
            return vec![Signal::Cut];
        }
        // One rect per 8-connected group of changed blocks.
        let mut signals = Vec::new();
        self.stack.clear();
        let max_bx = bw.saturating_sub(1);
        let max_by = bh.saturating_sub(1);
        for by_start in 0..bh {
            let row_start = by_start.saturating_mul(bw);
            for bx_start in 0..bw {
                let start = row_start.saturating_add(bx_start);
                let Some(slot) = self.changed.get_mut(start) else { continue };
                if *slot == 0 {
                    continue;
                }
                *slot = 0;
                self.stack.push((bx_start, by_start));
                let (mut x0, mut y0, mut x1, mut y1) = (bx_start, by_start, bx_start, by_start);
                while let Some((bx, by)) = self.stack.pop() {
                    (x0, y0, x1, y1) = (x0.min(bx), y0.min(by), x1.max(bx), y1.max(by));
                    for ny in by.saturating_sub(1)..=by.saturating_add(1).min(max_by) {
                        let row_off = ny.saturating_mul(bw);
                        for nx in bx.saturating_sub(1)..=bx.saturating_add(1).min(max_bx) {
                            let n = row_off.saturating_add(nx);
                            if let Some(cell) = self.changed.get_mut(n)
                                && *cell != 0
                            {
                                *cell = 0;
                                self.stack.push((nx, ny));
                            }
                        }
                    }
                }
                let (px0, py0) = (x0.saturating_mul(block), y0.saturating_mul(block));
                let px1 = x1.saturating_add(1).saturating_mul(block).min(self.w);
                let py1 = y1.saturating_add(1).saturating_mul(block).min(self.h);
                signals.push(Signal::Damage {
                    x: px0 as f64 * scale.0,
                    y: py0 as f64 * scale.1,
                    w: px1.saturating_sub(px0) as f64 * scale.0,
                    h: py1.saturating_sub(py0) as f64 * scale.1,
                });
            }
        }
        signals
    }
}

/// The size [`thumbnail`] makes of a `w` x `h` plane for `out_w`.
pub fn thumbnail_size(w: usize, h: usize, out_w: usize) -> (usize, usize) {
    let denom = w.max(1);
    let out_w = out_w.clamp(1, denom);
    let num = h.saturating_mul(out_w).saturating_add(w >> 1);
    let out_h = num.checked_div(denom).unwrap_or(1).clamp(1, h.max(1));
    (out_w, out_h)
}

#[inline(always)]
const fn span(i: usize, n: usize, out: usize) -> (usize, usize) {
    let a = match i.saturating_mul(n).checked_div(out) {
        Some(v) => v,
        None => 0,
    };
    let raw_b = match i.saturating_add(1).saturating_mul(n).checked_div(out) {
        Some(v) => v,
        None => 0,
    };
    let min_b = a.saturating_add(1);
    let b = if raw_b > min_b { raw_b } else { min_b };
    (a, if b < n { b } else { n })
}

/// Exact fixed-point reciprocal `ceil(2^40 / n)` for `1 <= n <= 65_535`.
#[inline(always)]
pub(crate) const fn div_recip_40(n: u32) -> u64 {
    (1u64 << 40).div_ceil(n as u64)
}

/// Exact `((sum + n / 2) / n) as u8` for `1 <= n <= 65_535` and `sum <= 255 * n`.
#[inline(always)]
pub(crate) const fn rounded_div_40(sum: u32, half: u32, recip: u64) -> u8 {
    low_u8(((sum as u64).wrapping_add(half as u64).wrapping_mul(recip)) >> 40)
}

#[inline(always)]
const fn collapse_lanes(lanes: u64) -> u32 {
    low_u32(lanes.wrapping_mul(0x0001_0001_0001_0001) >> 48)
}

#[inline(always)]
fn sum4(bytes: [u8; 4]) -> u32 {
    let v = u32::from_ne_bytes(bytes);
    let s = (v & 0x00FF_00FF).wrapping_add((v >> 8) & 0x00FF_00FF);
    s.wrapping_add(s >> 16) & 0xFFFF
}

#[inline(always)]
fn sum8(bytes: [u8; 8]) -> u32 {
    let v = u64::from_ne_bytes(bytes);
    collapse_lanes((v & M16).wrapping_add((v >> 8) & M16))
}

#[inline(always)]
fn sum_bytes_u32(slice: &[u8]) -> u32 {
    let (chunks8, rem8) = slice.as_chunks::<8>();
    let mut total = 0u32;
    for &c in chunks8 {
        total = total.wrapping_add(sum8(c));
    }
    let (chunks4, rem4) = rem8.as_chunks::<4>();
    for &c in chunks4 {
        total = total.wrapping_add(sum4(c));
    }
    for &b in rem4 {
        total = total.wrapping_add(u32::from(b));
    }
    total
}

/// Accumulates a uniform-width band into four-lane `u16` SWAR accumulators (`row_lanes`)
/// with zero multiplies in the inner row loop. Caller guarantees `bh <= 64` so each 16-bit lane
/// holds up to `4 * bh * 255 <= 65,280 <= u16::MAX` without overflow.
fn accumulate_uniform_lanes(band: &[u8], w: usize, q: usize, row_lanes: &mut [u64]) {
    match q {
        4 => {
            // Pack 2 output columns (8 pixels) per u64 load: low 32 bits -> col 0, high 32 -> col 1.
            for row in band.chunks_exact(w) {
                let (c8, r8) = row.as_chunks::<8>();
                let (l2, l_rem) = row_lanes.as_chunks_mut::<2>();
                for ([acc0, acc1], &chunk) in l2.iter_mut().zip(c8) {
                    let v = u64::from_le_bytes(chunk);
                    let lo = v & 0x0000_0000_FFFF_FFFF;
                    let hi = v >> 32;
                    *acc0 = acc0.wrapping_add((lo & M16).wrapping_add((lo >> 8) & M16));
                    *acc1 = acc1.wrapping_add((hi & M16).wrapping_add((hi >> 8) & M16));
                }
                if let (Some(acc), Some(&c4)) = (l_rem.first_mut(), r8.first_chunk::<4>()) {
                    let v = u64::from(u32::from_le_bytes(c4));
                    *acc = acc.wrapping_add((v & M16).wrapping_add((v >> 8) & M16));
                }
            }
        }
        6 => {
            // Pack 4 output columns (24 bytes) into 3 u64 loads, zero byte destructuring.
            for row in band.chunks_exact(w) {
                let (c24, r24) = row.as_chunks::<24>();
                let (l4, l_rem) = row_lanes.as_chunks_mut::<4>();
                for ([a0, a1, a2, a3], chunk) in l4.iter_mut().zip(c24) {
                    let Some(&[b0, b1, b2]) = chunk.as_chunks::<8>().0.first_chunk::<3>() else {
                        continue;
                    };
                    let w0 = u64::from_le_bytes(b0);
                    let w1 = u64::from_le_bytes(b1);
                    let w2 = u64::from_le_bytes(b2);
                    let p0 = w0 & 0x0000_FFFF_FFFF_FFFF;
                    let p1 = (w0 >> 48) | ((w1 & 0x0000_0000_FFFF_FFFF) << 16);
                    let p2 = (w1 >> 32) | ((w2 & 0x0000_0000_0000_FFFF) << 32);
                    let p3 = w2 >> 16;
                    *a0 = a0.wrapping_add((p0 & M16).wrapping_add((p0 >> 8) & M16));
                    *a1 = a1.wrapping_add((p1 & M16).wrapping_add((p1 >> 8) & M16));
                    *a2 = a2.wrapping_add((p2 & M16).wrapping_add((p2 >> 8) & M16));
                    *a3 = a3.wrapping_add((p3 & M16).wrapping_add((p3 >> 8) & M16));
                }
                for (acc, seg) in l_rem.iter_mut().zip(r24.chunks_exact(6)) {
                    let Some(&[b0, b1, b2, b3, b4, b5]) = seg.first_chunk::<6>() else {
                        continue;
                    };
                    let p = u64::from_le_bytes([b0, b1, b2, b3, b4, b5, 0, 0]);
                    *acc = acc.wrapping_add((p & M16).wrapping_add((p >> 8) & M16));
                }
            }
        }
        8 => {
            for row in band.chunks_exact(w) {
                for (acc, &chunk) in row_lanes.iter_mut().zip(row.as_chunks::<8>().0) {
                    let v = u64::from_ne_bytes(chunk);
                    *acc = acc.wrapping_add((v & M16).wrapping_add((v >> 8) & M16));
                }
            }
        }
        12 => {
            // Pack 2 output columns (24 bytes) into 3 u64 loads, zero byte destructuring.
            for row in band.chunks_exact(w) {
                let (c24, r24) = row.as_chunks::<24>();
                let (l2, l_rem) = row_lanes.as_chunks_mut::<2>();
                for ([a0, a1], chunk) in l2.iter_mut().zip(c24) {
                    let Some(&[b0, b1, b2]) = chunk.as_chunks::<8>().0.first_chunk::<3>() else {
                        continue;
                    };
                    let w0 = u64::from_le_bytes(b0);
                    let w1 = u64::from_le_bytes(b1);
                    let w2 = u64::from_le_bytes(b2);
                    let w1_lo = w1 & 0x0000_0000_FFFF_FFFF;
                    let w1_hi = w1 >> 32;
                    let s0 = (w0 & M16)
                        .wrapping_add((w0 >> 8) & M16)
                        .wrapping_add(w1_lo & M16)
                        .wrapping_add((w1_lo >> 8) & M16);
                    let s1 = (w2 & M16)
                        .wrapping_add((w2 >> 8) & M16)
                        .wrapping_add(w1_hi & M16)
                        .wrapping_add((w1_hi >> 8) & M16);
                    *a0 = a0.wrapping_add(s0);
                    *a1 = a1.wrapping_add(s1);
                }
                for (acc, seg) in l_rem.iter_mut().zip(r24.chunks_exact(12)) {
                    let Some((&c8, tail4)) = seg.split_first_chunk::<8>() else { continue };
                    let Some(&c4) = tail4.first_chunk::<4>() else { continue };
                    let w0 = u64::from_ne_bytes(c8);
                    let w1 = u64::from(u32::from_ne_bytes(c4));
                    let s = (w0 & M16)
                        .wrapping_add((w0 >> 8) & M16)
                        .wrapping_add(w1 & M16)
                        .wrapping_add((w1 >> 8) & M16);
                    *acc = acc.wrapping_add(s);
                }
            }
        }
        16 => {
            for row in band.chunks_exact(w) {
                for (acc, chunk) in row_lanes.iter_mut().zip(row.as_chunks::<16>().0) {
                    let Some(&[b0, b1]) = chunk.as_chunks::<8>().0.first_chunk::<2>() else {
                        continue;
                    };
                    let w0 = u64::from_ne_bytes(b0);
                    let w1 = u64::from_ne_bytes(b1);
                    let s = (w0 & M16)
                        .wrapping_add((w0 >> 8) & M16)
                        .wrapping_add(w1 & M16)
                        .wrapping_add((w1 >> 8) & M16);
                    *acc = acc.wrapping_add(s);
                }
            }
        }
        _ => {}
    }
}

/// Accumulates a 4.5x band (`w * 2 == 9 * out_w`, e.g. 1440x900 -> 320x200) where every pair
/// of output columns spans exactly 4 + 5 = 9 source pixels into four-lane `u16` SWAR lanes.
fn accumulate_half_nine_lanes(band: &[u8], w: usize, row_lanes: &mut [u64]) {
    for row in band.chunks_exact(w) {
        let (c9, _) = row.as_chunks::<9>();
        let (l2, _) = row_lanes.as_chunks_mut::<2>();
        for ([acc0, acc1], &[b0, b1, b2, b3, b4, b5, b6, b7, b8]) in l2.iter_mut().zip(c9) {
            let v0 = u64::from(u32::from_le_bytes([b0, b1, b2, b3]));
            let v1 = u64::from_le_bytes([b4, b5, b6, b7, b8, 0, 0, 0]);
            *acc0 = acc0.wrapping_add((v0 & M16).wrapping_add((v0 >> 8) & M16));
            *acc1 = acc1.wrapping_add((v1 & M16).wrapping_add((v1 >> 8) & M16));
        }
    }
}

fn accumulate_nonuniform_band_u32(
    band: &[u8],
    w: usize,
    q: usize,
    col_widths: &[u16],
    row_sums: &mut [u32],
) {
    let q16 = u16::try_from(q).unwrap_or(u16::MAX);
    match q {
        4 => {
            for row in band.chunks_exact(w) {
                let mut rest = row;
                for (acc, &cw) in row_sums.iter_mut().zip(col_widths) {
                    let Some((&c4, tail)) = rest.split_first_chunk::<4>() else { break };
                    let mut s = sum4(c4);
                    if cw != q16
                        && let Some((&b4, tail2)) = tail.split_first()
                    {
                        s = s.wrapping_add(u32::from(b4));
                        rest = tail2;
                    } else {
                        rest = tail;
                    }
                    *acc = acc.wrapping_add(s);
                }
            }
        }
        5 => {
            for row in band.chunks_exact(w) {
                let mut rest = row;
                for (acc, &cw) in row_sums.iter_mut().zip(col_widths) {
                    let Some((&c4, tail)) = rest.split_first_chunk::<4>() else { break };
                    let Some((&b4, tail)) = tail.split_first() else { break };
                    let mut s = sum4(c4).wrapping_add(u32::from(b4));
                    if cw != q16
                        && let Some((&b5, tail2)) = tail.split_first()
                    {
                        s = s.wrapping_add(u32::from(b5));
                        rest = tail2;
                    } else {
                        rest = tail;
                    }
                    *acc = acc.wrapping_add(s);
                }
            }
        }
        8 => {
            for row in band.chunks_exact(w) {
                let mut rest = row;
                for (acc, &cw) in row_sums.iter_mut().zip(col_widths) {
                    let Some((&c8, tail)) = rest.split_first_chunk::<8>() else { break };
                    let mut s = sum8(c8);
                    if cw != q16
                        && let Some((&b8, tail2)) = tail.split_first()
                    {
                        s = s.wrapping_add(u32::from(b8));
                        rest = tail2;
                    } else {
                        rest = tail;
                    }
                    *acc = acc.wrapping_add(s);
                }
            }
        }
        _ => {
            for row in band.chunks_exact(w) {
                let mut rest = row;
                for (acc, &cw) in row_sums.iter_mut().zip(col_widths) {
                    let Some((seg, tail)) = rest.split_at_checked(usize::from(cw)) else {
                        break;
                    };
                    rest = tail;
                    *acc = acc.wrapping_add(sum_bytes_u32(seg));
                }
            }
        }
    }
}

fn thumbnail_small_with(
    tls: &mut ThumbTls,
    luma: &[u8],
    src_dims: (usize, usize),
    out_dims: (usize, usize),
    q: usize,
    uniform_x: bool,
    max_bh: usize,
) -> Vec<u8> {
    let (w, h) = src_dims;
    let (out_w, out_h) = out_dims;
    let out_len = out_w.saturating_mul(out_h);
    let mut out = vec![0u8; out_len];
    if uniform_x && max_bh <= 64 && matches!(q, 4 | 6 | 8 | 12 | 16) {
        tls.lanes.resize(out_w, 0);
        let row_lanes = tls.lanes.as_mut_slice();
        for (oy, out_row) in out.chunks_exact_mut(out_w).enumerate() {
            let (ya, yb) = span(oy, h, out_h);
            let Some(band) = luma.get(ya.saturating_mul(w)..yb.saturating_mul(w)) else {
                continue;
            };
            row_lanes.fill(0);
            accumulate_uniform_lanes(band, w, q, row_lanes);
            let n = u32::try_from(yb.saturating_sub(ya).saturating_mul(q)).unwrap_or(1).max(1);
            let half = n >> 1;
            let recip = div_recip_40(n);
            for (dst, &lanes) in out_row.iter_mut().zip(row_lanes.iter()) {
                *dst = rounded_div_40(collapse_lanes(lanes), half, recip);
            }
        }
        return out;
    }

    if !uniform_x
        && max_bh <= 64
        && out_w.is_multiple_of(2)
        && w.saturating_mul(2) == out_w.saturating_mul(9)
    {
        tls.lanes.resize(out_w, 0);
        let row_lanes = tls.lanes.as_mut_slice();
        for (oy, out_row) in out.chunks_exact_mut(out_w).enumerate() {
            let (ya, yb) = span(oy, h, out_h);
            let Some(band) = luma.get(ya.saturating_mul(w)..yb.saturating_mul(w)) else {
                continue;
            };
            row_lanes.fill(0);
            accumulate_half_nine_lanes(band, w, row_lanes);
            let bh = yb.saturating_sub(ya);
            let n0 = u32::try_from(bh.saturating_mul(4)).unwrap_or(1).max(1);
            let half0 = n0 >> 1;
            let recip0 = div_recip_40(n0);
            let n1 = u32::try_from(bh.saturating_mul(5)).unwrap_or(1).max(1);
            let half1 = n1 >> 1;
            let recip1 = div_recip_40(n1);
            let (out2, _) = out_row.as_chunks_mut::<2>();
            let (l2, _) = row_lanes.as_chunks::<2>();
            for ([d0, d1], &[l0, l1]) in out2.iter_mut().zip(l2) {
                *d0 = rounded_div_40(collapse_lanes(l0), half0, recip0);
                *d1 = rounded_div_40(collapse_lanes(l1), half1, recip1);
            }
        }
        return out;
    }

    tls.sums.resize(out_w, 0);
    let row_sums = tls.sums.as_mut_slice();
    if uniform_x {
        for (oy, out_row) in out.chunks_exact_mut(out_w).enumerate() {
            let (ya, yb) = span(oy, h, out_h);
            let Some(band) = luma.get(ya.saturating_mul(w)..yb.saturating_mul(w)) else {
                continue;
            };
            row_sums.fill(0);
            for row in band.chunks_exact(w) {
                for (acc, seg) in row_sums.iter_mut().zip(row.chunks_exact(q)) {
                    *acc = acc.wrapping_add(sum_bytes_u32(seg));
                }
            }
            let n = u32::try_from(yb.saturating_sub(ya).saturating_mul(q)).unwrap_or(1).max(1);
            let half = n >> 1;
            let recip = div_recip_40(n);
            for (dst, &sum) in out_row.iter_mut().zip(row_sums.iter()) {
                *dst = rounded_div_40(sum, half, recip);
            }
        }
    } else {
        tls.col_widths.resize(out_w, 0);
        let col_widths = tls.col_widths.as_mut_slice();
        for (i, slot) in col_widths.iter_mut().enumerate() {
            let (xa, xb) = span(i, w, out_w);
            *slot = u16::try_from(xb.saturating_sub(xa)).unwrap_or(u16::MAX);
        }
        let q16 = u16::try_from(q).unwrap_or(u16::MAX);
        for (oy, out_row) in out.chunks_exact_mut(out_w).enumerate() {
            let (ya, yb) = span(oy, h, out_h);
            let Some(band) = luma.get(ya.saturating_mul(w)..yb.saturating_mul(w)) else {
                continue;
            };
            row_sums.fill(0);
            accumulate_nonuniform_band_u32(band, w, q, col_widths, row_sums);
            let bh = yb.saturating_sub(ya);
            let n0 = u32::try_from(bh.saturating_mul(q)).unwrap_or(1).max(1);
            let half0 = n0 >> 1;
            let recip0 = div_recip_40(n0);
            let n1 = u32::try_from(bh.saturating_mul(q.saturating_add(1))).unwrap_or(1).max(1);
            let half1 = n1 >> 1;
            let recip1 = div_recip_40(n1);
            for ((dst, &sum), &cw) in out_row.iter_mut().zip(row_sums.iter()).zip(col_widths.iter())
            {
                *dst = if cw == q16 {
                    rounded_div_40(sum, half0, recip0)
                } else {
                    rounded_div_40(sum, half1, recip1)
                };
            }
        }
    }
    out
}

/// A gray thumbnail `out_w` pixels wide (each pixel the mean of the area it
/// covers) of a `w` x `h` luma plane; returns it with its height.
pub fn thumbnail(luma: &[u8], w: usize, h: usize, out_w: usize) -> (Vec<u8>, usize) {
    let Some(total_px) = w.checked_mul(h) else {
        return (Vec::new(), 0);
    };
    if w == 0 || h == 0 || luma.len() < total_px {
        return (Vec::new(), 0);
    }
    let (out_w, out_h) = thumbnail_size(w, h, out_w);
    if out_w == w && out_h == h {
        return (luma.get(..total_px).unwrap_or_default().to_vec(), out_h);
    }

    let q = w.checked_div(out_w).unwrap_or(1);
    let uniform_x = w.is_multiple_of(out_w);
    let max_cw = if uniform_x { q } else { q.saturating_add(1) };
    let h_div = h.checked_div(out_h).unwrap_or(1);
    let max_bh = if h.is_multiple_of(out_h) { h_div } else { h_div.saturating_add(1) };
    let max_block_px = max_cw.saturating_mul(max_bh);
    let out_len = out_w.saturating_mul(out_h);

    if max_block_px <= 65_535 {
        let out = THUMB_TLS.with(|cell| {
            if let Ok(mut tls) = cell.try_borrow_mut() {
                let res = thumbnail_small_with(
                    &mut tls,
                    luma,
                    (w, h),
                    (out_w, out_h),
                    q,
                    uniform_x,
                    max_bh,
                );
                tls.trim_oversized();
                res
            } else {
                let mut tls = ThumbTls::new();
                thumbnail_small_with(&mut tls, luma, (w, h), (out_w, out_h), q, uniform_x, max_bh)
            }
        });
        return (out, out_h);
    }

    // Extreme downsample ratio (> 65,535 pixels per thumbnail cell): exact u64 row-major fallback.
    let col_widths: Vec<usize> = (0..out_w)
        .map(|i| {
            let (xa, xb) = span(i, w, out_w);
            xb.saturating_sub(xa)
        })
        .collect();
    let mut row_sums = vec![0u64; out_w];
    let mut out = Vec::with_capacity(out_len);
    for oy in 0..out_h {
        let (ya, yb) = span(oy, h, out_h);
        let Some(band) = luma.get(ya.saturating_mul(w)..yb.saturating_mul(w)) else { continue };
        row_sums.fill(0);
        for row in band.chunks_exact(w) {
            let mut rest = row;
            for (acc, &cw) in row_sums.iter_mut().zip(&col_widths) {
                let Some((seg, tail)) = rest.split_at_checked(cw) else { break };
                rest = tail;
                *acc = acc.saturating_add(u64::from(sum_bytes_u32(seg)));
            }
        }
        let bh = yb.saturating_sub(ya);
        for (&sum, &cw) in row_sums.iter().zip(&col_widths) {
            let n = u64::try_from(bh.saturating_mul(cw)).unwrap_or(1).max(1);
            let q_px = sum.saturating_add(n >> 1).checked_div(n).unwrap_or(0);
            out.push(low_u8(q_px));
        }
    }
    (out, out_h)
}

#[cfg(test)]
#[path = "damage_tests.rs"]
mod tests;
