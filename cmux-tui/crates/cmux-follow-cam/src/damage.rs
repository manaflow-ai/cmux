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

/// Precomputed 16-bit SWAR bias `0x7FFF - thresh` broadcast across all four `u16` lanes.
#[inline(always)]
pub(crate) const fn swar_thresh_bias(thresh: u8) -> u64 {
    let k = (0x7FFFu16 - thresh as u16) as u64;
    k | (k << 16) | (k << 32) | (k << 48)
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
    let hits = (he >> 15) + (ho >> 15);
    if hits == 0 { 0 } else { (hits.wrapping_mul(0x0001_0001_0001_0001) >> 48) as u32 }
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
    stack: Vec<usize>,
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
        let nblocks = bw * bh;
        if self.counts.len() != nblocks {
            self.counts.resize(nblocks, 0);
            self.changed.resize(nblocks, 0);
        }
        self.counts.fill(0);

        let k_splat = swar_thresh_bias(thresh);
        let band_bytes = self.w * block;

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
                                *cnt += c;
                            }
                        }
                    }
                    if !g_rem.is_empty()
                        && let Some(last_cnt) = counts_row.last_mut()
                    {
                        let mut extra = 0u32;
                        for (&now, &before) in g_rem.iter().zip(p_rem) {
                            extra += u32::from(now.abs_diff(before) > thresh);
                        }
                        *last_cnt += extra;
                    }
                }
            }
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
                                c += count_changed_u64(a, b, k_splat);
                            }
                        }
                        let (g4, g_rem4) = g_rem8.as_chunks::<4>();
                        let (p4, p_rem4) = p_rem8.as_chunks::<4>();
                        for (&gc, &pc) in g4.iter().zip(p4) {
                            let a = u64::from(u32::from_ne_bytes(gc));
                            let b = u64::from(u32::from_ne_bytes(pc));
                            if a != b {
                                c += count_changed_u64(a, b, k_splat);
                            }
                        }
                        for (&now, &before) in g_rem4.iter().zip(p_rem4) {
                            c += u32::from(now.abs_diff(before) > thresh);
                        }
                        if c != 0 {
                            *cnt += c;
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
            total += usize::from(hit);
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
        for start in 0..self.changed.len() {
            let Some(slot) = self.changed.get_mut(start) else { continue };
            if *slot == 0 {
                continue;
            }
            *slot = 0;
            self.stack.push(start);
            let (mut x0, mut y0, mut x1, mut y1) = (usize::MAX, usize::MAX, 0, 0);
            while let Some(i) = self.stack.pop() {
                let (bx, by) = (i % bw, i / bw);
                (x0, y0, x1, y1) = (x0.min(bx), y0.min(by), x1.max(bx), y1.max(by));
                for ny in by.saturating_sub(1)..=(by + 1).min(bh - 1) {
                    let row_off = ny * bw;
                    for nx in bx.saturating_sub(1)..=(bx + 1).min(bw - 1) {
                        let n = row_off + nx;
                        if let Some(cell) = self.changed.get_mut(n)
                            && *cell != 0
                        {
                            *cell = 0;
                            self.stack.push(n);
                        }
                    }
                }
            }
            let (px0, py0) = (x0 * block, y0 * block);
            let (px1, py1) = (((x1 + 1) * block).min(self.w), ((y1 + 1) * block).min(self.h));
            signals.push(Signal::Damage {
                x: px0 as f64 * scale.0,
                y: py0 as f64 * scale.1,
                w: (px1 - px0) as f64 * scale.0,
                h: (py1 - py0) as f64 * scale.1,
            });
        }
        signals
    }
}

/// The size [`thumbnail`] makes of a `w` x `h` plane for `out_w`.
pub fn thumbnail_size(w: usize, h: usize, out_w: usize) -> (usize, usize) {
    let out_w = out_w.clamp(1, w.max(1));
    (out_w, ((h * out_w + w / 2) / w.max(1)).clamp(1, h.max(1)))
}

#[inline(always)]
const fn span(i: usize, n: usize, out: usize) -> (usize, usize) {
    let a = i * n / out;
    let raw_b = (i + 1) * n / out;
    let b = if raw_b > a + 1 { raw_b } else { a + 1 };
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
    (((sum as u64 + half as u64).wrapping_mul(recip)) >> 40) as u8
}

#[inline(always)]
const fn collapse_lanes(lanes: u64) -> u32 {
    (lanes.wrapping_mul(0x0001_0001_0001_0001) >> 48) as u32
}

#[inline(always)]
fn sum4(bytes: [u8; 4]) -> u32 {
    let v = u32::from_ne_bytes(bytes);
    let s = (v & 0x00FF_00FF) + ((v >> 8) & 0x00FF_00FF);
    (s + (s >> 16)) & 0xFFFF
}

#[inline(always)]
fn sum8(bytes: [u8; 8]) -> u32 {
    let v = u64::from_ne_bytes(bytes);
    collapse_lanes((v & M16) + ((v >> 8) & M16))
}

#[inline(always)]
fn sum_bytes_u32(slice: &[u8]) -> u32 {
    let (chunks8, rem8) = slice.as_chunks::<8>();
    let mut total = 0u32;
    for &c in chunks8 {
        total += sum8(c);
    }
    let (chunks4, rem4) = rem8.as_chunks::<4>();
    for &c in chunks4 {
        total += sum4(c);
    }
    for &b in rem4 {
        total += u32::from(b);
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
                    *acc0 += (lo & M16) + ((lo >> 8) & M16);
                    *acc1 += (hi & M16) + ((hi >> 8) & M16);
                }
                if let (Some(acc), Some(&c4)) = (l_rem.first_mut(), r8.first_chunk::<4>()) {
                    let v = u64::from(u32::from_le_bytes(c4));
                    *acc += (v & M16) + ((v >> 8) & M16);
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
                    *a0 += (p0 & M16) + ((p0 >> 8) & M16);
                    *a1 += (p1 & M16) + ((p1 >> 8) & M16);
                    *a2 += (p2 & M16) + ((p2 >> 8) & M16);
                    *a3 += (p3 & M16) + ((p3 >> 8) & M16);
                }
                for (acc, seg) in l_rem.iter_mut().zip(r24.chunks_exact(6)) {
                    let Some(&[b0, b1, b2, b3, b4, b5]) = seg.first_chunk::<6>() else {
                        continue;
                    };
                    let p = u64::from_le_bytes([b0, b1, b2, b3, b4, b5, 0, 0]);
                    *acc += (p & M16) + ((p >> 8) & M16);
                }
            }
        }
        8 => {
            for row in band.chunks_exact(w) {
                for (acc, &chunk) in row_lanes.iter_mut().zip(row.as_chunks::<8>().0) {
                    let v = u64::from_ne_bytes(chunk);
                    *acc += (v & M16) + ((v >> 8) & M16);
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
                    *a0 += (w0 & M16) + ((w0 >> 8) & M16) + (w1_lo & M16) + ((w1_lo >> 8) & M16);
                    *a1 += (w2 & M16) + ((w2 >> 8) & M16) + (w1_hi & M16) + ((w1_hi >> 8) & M16);
                }
                for (acc, seg) in l_rem.iter_mut().zip(r24.chunks_exact(12)) {
                    let Some((&c8, tail4)) = seg.split_first_chunk::<8>() else { continue };
                    let Some(&c4) = tail4.first_chunk::<4>() else { continue };
                    let w0 = u64::from_ne_bytes(c8);
                    let w1 = u64::from(u32::from_ne_bytes(c4));
                    *acc += (w0 & M16) + ((w0 >> 8) & M16) + (w1 & M16) + ((w1 >> 8) & M16);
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
                    *acc += (w0 & M16) + ((w0 >> 8) & M16) + (w1 & M16) + ((w1 >> 8) & M16);
                }
            }
        }
        _ => {}
    }
}

fn accumulate_nonuniform_band_u32(
    band: &[u8],
    w: usize,
    q: usize,
    col_widths: &[u16],
    row_sums: &mut [u32],
) {
    let q16 = q as u16;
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
                        s += u32::from(b4);
                        rest = tail2;
                    } else {
                        rest = tail;
                    }
                    *acc += s;
                }
            }
        }
        5 => {
            for row in band.chunks_exact(w) {
                let mut rest = row;
                for (acc, &cw) in row_sums.iter_mut().zip(col_widths) {
                    let Some((&c4, tail)) = rest.split_first_chunk::<4>() else { break };
                    let Some((&b4, tail)) = tail.split_first() else { break };
                    let mut s = sum4(c4) + u32::from(b4);
                    if cw != q16
                        && let Some((&b5, tail2)) = tail.split_first()
                    {
                        s += u32::from(b5);
                        rest = tail2;
                    } else {
                        rest = tail;
                    }
                    *acc += s;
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
                        s += u32::from(b8);
                        rest = tail2;
                    } else {
                        rest = tail;
                    }
                    *acc += s;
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
                    *acc += sum_bytes_u32(seg);
                }
            }
        }
    }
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

    let q = w / out_w;
    let uniform_x = w.is_multiple_of(out_w);
    let max_cw = if uniform_x { q } else { q + 1 };
    let max_bh = if h.is_multiple_of(out_h) { h / out_h } else { h / out_h + 1 };
    let max_block_px = max_cw.saturating_mul(max_bh);

    if max_block_px <= 65_535 {
        let mut out = vec![0u8; out_w * out_h];
        if uniform_x && max_bh <= 64 && matches!(q, 4 | 6 | 8 | 12 | 16) {
            let mut row_lanes = vec![0u64; out_w];
            for (oy, out_row) in out.chunks_exact_mut(out_w).enumerate() {
                let (ya, yb) = span(oy, h, out_h);
                let Some(band) = luma.get(ya * w..yb * w) else { continue };
                row_lanes.fill(0);
                accumulate_uniform_lanes(band, w, q, &mut row_lanes);
                let n = ((yb - ya) * q) as u32;
                let half = n >> 1;
                let recip = div_recip_40(n);
                for (dst, &lanes) in out_row.iter_mut().zip(&row_lanes) {
                    *dst = rounded_div_40(collapse_lanes(lanes), half, recip);
                }
            }
            return (out, out_h);
        }

        let mut row_sums = vec![0u32; out_w];
        if uniform_x {
            for (oy, out_row) in out.chunks_exact_mut(out_w).enumerate() {
                let (ya, yb) = span(oy, h, out_h);
                let Some(band) = luma.get(ya * w..yb * w) else { continue };
                row_sums.fill(0);
                for row in band.chunks_exact(w) {
                    for (acc, seg) in row_sums.iter_mut().zip(row.chunks_exact(q)) {
                        *acc += sum_bytes_u32(seg);
                    }
                }
                let n = ((yb - ya) * q) as u32;
                let half = n >> 1;
                let recip = div_recip_40(n);
                for (dst, &sum) in out_row.iter_mut().zip(&row_sums) {
                    *dst = rounded_div_40(sum, half, recip);
                }
            }
        } else {
            let col_widths: Vec<u16> = (0..out_w)
                .map(|i| {
                    let (xa, xb) = span(i, w, out_w);
                    (xb - xa) as u16
                })
                .collect();
            let q16 = q as u16;
            for (oy, out_row) in out.chunks_exact_mut(out_w).enumerate() {
                let (ya, yb) = span(oy, h, out_h);
                let Some(band) = luma.get(ya * w..yb * w) else { continue };
                row_sums.fill(0);
                accumulate_nonuniform_band_u32(band, w, q, &col_widths, &mut row_sums);
                let bh = yb - ya;
                let n0 = (bh * q) as u32;
                let half0 = n0 >> 1;
                let recip0 = div_recip_40(n0);
                let n1 = (bh * (q + 1)) as u32;
                let half1 = n1 >> 1;
                let recip1 = div_recip_40(n1);
                for ((dst, &sum), &cw) in out_row.iter_mut().zip(&row_sums).zip(&col_widths) {
                    *dst = if cw == q16 {
                        rounded_div_40(sum, half0, recip0)
                    } else {
                        rounded_div_40(sum, half1, recip1)
                    };
                }
            }
        }
        return (out, out_h);
    }

    // Extreme downsample ratio (> 65,535 pixels per thumbnail cell): exact u64 row-major fallback.
    let col_widths: Vec<usize> = (0..out_w)
        .map(|i| {
            let (xa, xb) = span(i, w, out_w);
            xb - xa
        })
        .collect();
    let mut row_sums = vec![0u64; out_w];
    let mut out = Vec::with_capacity(out_w * out_h);
    for oy in 0..out_h {
        let (ya, yb) = span(oy, h, out_h);
        let Some(band) = luma.get(ya * w..yb * w) else { continue };
        row_sums.fill(0);
        for row in band.chunks_exact(w) {
            let mut rest = row;
            for (acc, &cw) in row_sums.iter_mut().zip(&col_widths) {
                let Some((seg, tail)) = rest.split_at_checked(cw) else { break };
                rest = tail;
                *acc += u64::from(sum_bytes_u32(seg));
            }
        }
        let bh = yb - ya;
        for (&sum, &cw) in row_sums.iter().zip(&col_widths) {
            let n = (bh * cw) as u64;
            out.push(((sum + n / 2) / n) as u8);
        }
    }
    (out, out_h)
}

#[cfg(test)]
#[path = "damage_tests.rs"]
mod tests;
