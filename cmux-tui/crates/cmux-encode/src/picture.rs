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
        Self {
            width,
            y: vec![16; width * height],
            u: vec![128; width * height / 4],
            v: vec![128; width * height / 4],
        }
    }
}

struct Band<'a> {
    src: &'a [u8],
    y0: &'a mut [u8],
    y1: &'a mut [u8],
    u: &'a mut [u8],
    v: &'a mut [u8],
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
    if cores <= 2 { 1 } else { (cores / 2).min(4) }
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
    if w == 0 || h == 0 || dst.width == 0 {
        return;
    }
    let (dw, cw) = (dst.width, dst.width / 2);
    let (Some(y_slice), Some(u_slice), Some(v_slice)) = (
        dst.y.get_mut(y * dw..(y + h) * dw),
        dst.u.get_mut((y / 2) * cw..((y + h) / 2) * cw),
        dst.v.get_mut((y / 2) * cw..((y + h) / 2) * cw),
    ) else {
        return;
    };
    let y_rows = y_slice.chunks_exact_mut(2 * dw);
    let u_rows = u_slice.chunks_exact_mut(cw);
    let v_rows = v_slice.chunks_exact_mut(cw);

    // Small rects or single-threaded calls convert inline with zero `Vec<Band>` allocation.
    if threads <= 1 || w * h < 256 * 1024 {
        for ((s, yy), (u, v)) in src.chunks_exact(2 * w * 4).zip(y_rows).zip(u_rows.zip(v_rows)) {
            let (y0, y1) = yy.split_at_mut(dw);
            if let (Some(y0), Some(y1), Some(u), Some(v)) = (
                y0.get_mut(x..x + w),
                y1.get_mut(x..x + w),
                u.get_mut(x / 2..(x + w) / 2),
                v.get_mut(x / 2..(x + w) / 2),
            ) {
                convert_rows(s, w, y0, y1, u, v);
            }
        }
        return;
    }

    let mut bands: Vec<Band> = src
        .chunks_exact(2 * w * 4)
        .zip(y_rows)
        .zip(u_rows.zip(v_rows))
        .filter_map(|((s, yy), (u, v))| {
            let (y0, y1) = yy.split_at_mut(dw);
            Some(Band {
                src: s,
                y0: y0.get_mut(x..x + w)?,
                y1: y1.get_mut(x..x + w)?,
                u: u.get_mut(x / 2..(x + w) / 2)?,
                v: v.get_mut(x / 2..(x + w) / 2)?,
            })
        })
        .collect();
    if bands.is_empty() {
        return;
    }
    let per = bands.len().div_ceil(threads);
    std::thread::scope(|s| {
        for chunk in bands.chunks_mut(per) {
            s.spawn(move || {
                for b in chunk {
                    convert_rows(b.src, w, b.y0, b.y1, b.u, b.v);
                }
            });
        }
    });
}

#[inline(always)]
fn luma_u16(r: u16, g: u16, b: u16) -> u8 {
    // Max value: (47 + 157 + 16) * 255 + 128 = 56,228 <= u16::MAX (exact match to i32).
    (((47u16 * r + 157u16 * g + 16u16 * b + 128u16) >> 8) + 16u16) as u8
}

#[inline(always)]
fn chroma_u_i16(r: i16, g: i16, b: i16) -> u8 {
    // Range [-28,432 ..= 28,688] fits in i16 without overflow (exact match to i32).
    (((-26i16 * r - 86i16 * g + 112i16 * b + 128i16) >> 8) + 128i16) as u8
}

#[inline(always)]
fn chroma_v_i16(r: i16, g: i16, b: i16) -> u8 {
    // Range [-28,432 ..= 28,688] fits in i16 without overflow (exact match to i32).
    (((112i16 * r - 102i16 * g - 10i16 * b + 128i16) >> 8) + 128i16) as u8
}

fn convert_rows(src: &[u8], w: usize, y0: &mut [u8], y1: &mut [u8], u: &mut [u8], v: &mut [u8]) {
    let (s0, s1) = src.split_at(w * 4);
    let pairs = s0.chunks_exact(8).zip(s1.chunks_exact(8));
    let outs =
        y0.chunks_exact_mut(2).zip(y1.chunks_exact_mut(2)).zip(u.iter_mut().zip(v.iter_mut()));
    for ((p0, p1), ((ya, yb), (uc, vc))) in pairs.zip(outs) {
        let &[b00, g00, r00, _, b01, g01, r01, _] = p0 else { continue };
        let &[b10, g10, r10, _, b11, g11, r11, _] = p1 else { continue };
        let [ya0, ya1] = ya else { continue };
        let [yb0, yb1] = yb else { continue };
        let (r00, g00, b00) = (u16::from(r00), u16::from(g00), u16::from(b00));
        let (r01, g01, b01) = (u16::from(r01), u16::from(g01), u16::from(b01));
        let (r10, g10, b10) = (u16::from(r10), u16::from(g10), u16::from(b10));
        let (r11, g11, b11) = (u16::from(r11), u16::from(g11), u16::from(b11));
        *ya0 = luma_u16(r00, g00, b00);
        *ya1 = luma_u16(r01, g01, b01);
        *yb0 = luma_u16(r10, g10, b10);
        *yb1 = luma_u16(r11, g11, b11);
        let r = ((r00 + r01 + r10 + r11 + 2) >> 2) as i16;
        let g = ((g00 + g01 + g10 + g11 + 2) >> 2) as i16;
        let bl = ((b00 + b01 + b10 + b11 + 2) >> 2) as i16;
        *uc = chroma_u_i16(r, g, bl);
        *vc = chroma_v_i16(r, g, bl);
    }
}

#[cfg(test)]
#[path = "picture_tests.rs"]
mod tests;
