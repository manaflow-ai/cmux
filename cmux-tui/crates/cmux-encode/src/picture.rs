//! BGRX -> I420 (BT.709, video range: [`crate::color::SCREEN`]), one pass per 2-row band,
//! optionally split across threads.

/// A planar 4:2:0 picture (BT.709, video range: [`crate::color::SCREEN`]), even width and height.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct I420 {
    pub width: usize,
    pub y: Vec<u8>,
    pub u: Vec<u8>,
    pub v: Vec<u8>,
}

impl I420 {
    pub fn new(width: usize, height: usize) -> Self {
        let pixels = width.saturating_mul(height);
        let chroma = pixels >> 2;
        Self { width, y: vec![16; pixels], u: vec![128; chroma], v: vec![128; chroma] }
    }
}

/// The converter threads for this machine: [`threads_for_cores`] of the cores this process
/// may run on (its affinity and cgroup quota), read once.
pub fn convert_threads() -> usize {
    static THREADS: std::sync::OnceLock<usize> = std::sync::OnceLock::new();
    *THREADS.get_or_init(|| {
        threads_for_cores(std::thread::available_parallelism().map_or(1, |n| n.get()))
    })
}

/// One thread up to two cores, where a second thread only competes with the encoder and
/// the session's loop thread (a 2-vCPU VM: 1080p convert p95 14.1 ms on two threads, 5.1
/// on one); half the cores past that, at most four (8 cores: 1.3 ms on one, 0.65 on four).
pub fn threads_for_cores(cores: usize) -> usize {
    if cores <= 2 { 1 } else { (cores >> 1).min(4) }
}

/// Converts a BGRX rectangle (rows of `w * 4` bytes, `h` rows) into `dst` at (`x`, `y`).
/// `x`, `y`, `w`, `h` must be even and inside `dst`.
pub fn bgrx_rect_to_i420(
    src: &[u8],
    dst: &mut I420,
    x: usize,
    y: usize,
    w: usize,
    h: usize,
    threads: usize,
) {
    if w == 0 || h == 0 {
        return;
    }
    let (dw, cw) = (dst.width, dst.width >> 1);
    let bands = h >> 1;
    let src_band_bytes = w.saturating_mul(8);
    let y_band_bytes = dw.saturating_mul(2);
    let Some(src_used) = src.get(..bands.saturating_mul(src_band_bytes)) else {
        return;
    };
    let y_end = y.saturating_add(h);
    let Some(y_area) = dst.y.get_mut(y.saturating_mul(dw)..y_end.saturating_mul(dw)) else {
        return;
    };
    let Some(u_area) = dst.u.get_mut((y >> 1).saturating_mul(cw)..(y_end >> 1).saturating_mul(cw))
    else {
        return;
    };
    let Some(v_area) = dst.v.get_mut((y >> 1).saturating_mul(cw)..(y_end >> 1).saturating_mul(cw))
    else {
        return;
    };
    // Small rects (the marker) are cheaper on one thread than the spawn cost.
    if threads <= 1 || w.saturating_mul(h) < 256 * 1024 {
        convert_strip(src_used, y_area, u_area, v_area, dw, cw, x, w);
        return;
    }
    let per_bands = bands.div_ceil(threads);
    let s_chunk_len = per_bands.saturating_mul(src_band_bytes);
    let y_chunk_len = per_bands.saturating_mul(y_band_bytes);
    let c_chunk_len = per_bands.saturating_mul(cw);
    if s_chunk_len == 0 || y_chunk_len == 0 || c_chunk_len == 0 {
        convert_strip(src_used, y_area, u_area, v_area, dw, cw, x, w);
        return;
    }
    let s_chunks = src_used.chunks(s_chunk_len);
    let y_chunks = y_area.chunks_mut(y_chunk_len);
    let u_chunks = u_area.chunks_mut(c_chunk_len);
    let v_chunks = v_area.chunks_mut(c_chunk_len);
    std::thread::scope(|scope| {
        for (((sc, yc), uc), vc) in s_chunks.zip(y_chunks).zip(u_chunks).zip(v_chunks) {
            scope.spawn(move || convert_strip(sc, yc, uc, vc, dw, cw, x, w));
        }
    });
}

#[allow(clippy::too_many_arguments)]
fn convert_strip(
    src: &[u8],
    y_area: &mut [u8],
    u_area: &mut [u8],
    v_area: &mut [u8],
    dw: usize,
    cw: usize,
    x: usize,
    w: usize,
) {
    let cx = x >> 1;
    let x_end = x.saturating_add(w);
    let cend = x_end >> 1;
    let row_bytes = w.saturating_mul(4);
    let band_bytes = w.saturating_mul(8);
    let y_band_bytes = dw.saturating_mul(2);
    if band_bytes == 0 || y_band_bytes == 0 || cw == 0 {
        return;
    }
    #[cfg(target_arch = "x86_64")]
    let use_avx2 = crate::picture_simd::has_avx2();

    for (((s_band, yy), u_row), v_row) in src
        .chunks_exact(band_bytes)
        .zip(y_area.chunks_exact_mut(y_band_bytes))
        .zip(u_area.chunks_exact_mut(cw))
        .zip(v_area.chunks_exact_mut(cw))
    {
        let (s0, s1) = s_band.split_at(row_bytes);
        let (y0_full, y1_full) = yy.split_at_mut(dw);
        let (Some(y0), Some(y1), Some(u), Some(v)) = (
            y0_full.get_mut(x..x_end),
            y1_full.get_mut(x..x_end),
            u_row.get_mut(cx..cend),
            v_row.get_mut(cx..cend),
        ) else {
            continue;
        };
        let done = {
            #[cfg(target_arch = "x86_64")]
            {
                if use_avx2 {
                    // SAFETY: runtime AVX2 feature verified above.
                    unsafe { crate::picture_simd::convert_band_avx2(s0, s1, y0, y1, u, v) }
                } else {
                    0
                }
            }
            #[cfg(target_arch = "aarch64")]
            {
                crate::picture_simd::convert_band_neon(s0, s1, y0, y1, u, v)
            }
            #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
            {
                0
            }
        };
        if done < w {
            let sdone = done.saturating_mul(4);
            let cdone = done >> 1;
            if let (Some(s0t), Some(s1t), Some(y0t), Some(y1t), Some(ut), Some(vt)) = (
                s0.get(sdone..),
                s1.get(sdone..),
                y0.get_mut(done..),
                y1.get_mut(done..),
                u.get_mut(cdone..),
                v.get_mut(cdone..),
            ) {
                convert_band_swar(s0t, s1t, y0t, y1t, ut, vt);
            }
        }
    }
}

/// Processes one 2x2 BGRX block (`w0` = 2 pixels of row 0, `w1` = 2 pixels of row 1, little-endian)
/// using 4-lane `u16` SWAR inside `u64`.
///
/// Exactness:
/// - Luma per lane: `47*r + 157*g + 16*b + 128 <= 56,228 <= u16::MAX` (zero cross-lane carry).
/// - 2x2 average: `(p00 + p01 + p10 + p11 + 2) >> 2` in `0..=255` (sum `<= 1022`).
#[inline(always)]
fn swar_2x2(w0: u64, w1: u64) -> ([u8; 2], [u8; 2], u64, u64, u64) {
    const MASK_LO: u64 = 0x0000_00FF_0000_00FF;
    const ROUND_128: u64 = 0x0080_0080_0080_0080;
    const MASK_BYTE: u64 = 0x00FF_00FF_00FF_00FF;
    const ADD_16: u64 = 0x0010_0010_0010_0010;

    // 4 x u16 lanes: [p11 (48..64) | p01 (32..48) | p10 (16..32) | p00 (0..16)]
    let b4 = (w0 & MASK_LO) | ((w1 & MASK_LO) << 16);
    let g4 = ((w0 >> 8) & MASK_LO) | (((w1 >> 8) & MASK_LO) << 16);
    let r4 = ((w0 >> 16) & MASK_LO) | (((w1 >> 16) & MASK_LO) << 16);

    let y_sum = r4
        .wrapping_mul(47)
        .wrapping_add(g4.wrapping_mul(157))
        .wrapping_add(b4 << 4)
        .wrapping_add(ROUND_128);
    let y4 = ((y_sum >> 8) & MASK_BYTE).wrapping_add(ADD_16);
    let [y00, _, y10, _, y01, _, y11, _] = y4.to_le_bytes();
    let ya = [y00, y01];
    let yb = [y10, y11];

    let rs = r4.wrapping_add(r4 >> 32);
    let r_avg = (rs.wrapping_add(rs >> 16).wrapping_add(2) >> 2) & 0xFF;
    let gs = g4.wrapping_add(g4 >> 32);
    let g_avg = (gs.wrapping_add(gs >> 16).wrapping_add(2) >> 2) & 0xFF;
    let bs = b4.wrapping_add(b4 >> 32);
    let b_avg = (bs.wrapping_add(bs >> 16).wrapping_add(2) >> 2) & 0xFF;

    (ya, yb, r_avg, g_avg, b_avg)
}

/// Converts one 2-row BGRX band to I420 using 4-lane `u16` SWAR inside `u64` (8 pixels / 4 chroma
/// pairs per iteration) as portable fallback and SIMD tail.
fn convert_band_swar(
    s0: &[u8],
    s1: &[u8],
    y0: &mut [u8],
    y1: &mut [u8],
    u: &mut [u8],
    v: &mut [u8],
) {
    // 0x8080 = 32896 = 128 * 256 + 128 per u16 lane: keeps chroma sums in [4336, 61456],
    // preventing negative borrow or positive overflow across all 4 u16 lanes.
    const CHROMA_BIAS: u64 = 0x8080_8080_8080_8080;

    let (s0_chunks, s0_rem) = s0.as_chunks::<32>();
    let (s1_chunks, s1_rem) = s1.as_chunks::<32>();
    let (y0_chunks, y0_rem) = y0.as_chunks_mut::<8>();
    let (y1_chunks, y1_rem) = y1.as_chunks_mut::<8>();
    let (u_chunks, u_rem) = u.as_chunks_mut::<4>();
    let (v_chunks, v_rem) = v.as_chunks_mut::<4>();

    for (((((s0c, s1c), y0c), y1c), uc), vc) in
        s0_chunks.iter().zip(s1_chunks).zip(y0_chunks).zip(y1_chunks).zip(u_chunks).zip(v_chunks)
    {
        let (s0w, _) = s0c.as_chunks::<8>();
        let (s1w, _) = s1c.as_chunks::<8>();
        let ([a0, a1, a2, a3], [c0, c1, c2, c3]) = (s0w, s1w) else {
            continue;
        };
        let (ya0, yb0, r0, g0, b0) = swar_2x2(u64::from_le_bytes(*a0), u64::from_le_bytes(*c0));
        let (ya1, yb1, r1, g1, b1) = swar_2x2(u64::from_le_bytes(*a1), u64::from_le_bytes(*c1));
        let (ya2, yb2, r2, g2, b2) = swar_2x2(u64::from_le_bytes(*a2), u64::from_le_bytes(*c2));
        let (ya3, yb3, r3, g3, b3) = swar_2x2(u64::from_le_bytes(*a3), u64::from_le_bytes(*c3));

        *y0c = [ya0[0], ya0[1], ya1[0], ya1[1], ya2[0], ya2[1], ya3[0], ya3[1]];
        *y1c = [yb0[0], yb0[1], yb1[0], yb1[1], yb2[0], yb2[1], yb3[0], yb3[1]];

        let r4 = r0 | (r1 << 16) | (r2 << 32) | (r3 << 48);
        let g4 = g0 | (g1 << 16) | (g2 << 32) | (g3 << 48);
        let b4 = b0 | (b1 << 16) | (b2 << 32) | (b3 << 48);

        let u4 = CHROMA_BIAS
            .wrapping_add(b4.wrapping_mul(112))
            .wrapping_sub(r4.wrapping_mul(26))
            .wrapping_sub(g4.wrapping_mul(86));
        let v4 = CHROMA_BIAS
            .wrapping_add(r4.wrapping_mul(112))
            .wrapping_sub(g4.wrapping_mul(102))
            .wrapping_sub(b4.wrapping_mul(10));

        let [_, u0, _, u1, _, u2, _, u3] = u4.to_le_bytes();
        let [_, v0, _, v1, _, v2, _, v3] = v4.to_le_bytes();
        *uc = [u0, u1, u2, u3];
        *vc = [v0, v1, v2, v3];
    }

    // Remaining 2-pixel pairs (at most 3 pairs when width is not a multiple of 8).
    for (((((a, c), ya), yb), uo), vo) in s0_rem
        .as_chunks::<8>()
        .0
        .iter()
        .zip(s1_rem.as_chunks::<8>().0)
        .zip(y0_rem.as_chunks_mut::<2>().0)
        .zip(y1_rem.as_chunks_mut::<2>().0)
        .zip(u_rem)
        .zip(v_rem)
    {
        let (y_top, y_bot, r, g, b) = swar_2x2(u64::from_le_bytes(*a), u64::from_le_bytes(*c));
        *ya = y_top;
        *yb = y_bot;
        let u_val = 32896u64
            .wrapping_add(112u64.wrapping_mul(b))
            .wrapping_sub(26u64.wrapping_mul(r))
            .wrapping_sub(86u64.wrapping_mul(g));
        let v_val = 32896u64
            .wrapping_add(112u64.wrapping_mul(r))
            .wrapping_sub(102u64.wrapping_mul(g))
            .wrapping_sub(10u64.wrapping_mul(b));
        let [_, ub, ..] = u_val.to_le_bytes();
        let [_, vb, ..] = v_val.to_le_bytes();
        *uo = ub;
        *vo = vb;
    }
}

#[cfg(test)]
#[path = "picture_tests.rs"]
mod tests;
