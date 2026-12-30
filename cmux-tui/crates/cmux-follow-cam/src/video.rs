//! The pure parts of cutting a recording by the camera path: output aspects
//! and sizes, the YUV4MPEG2 stream header the cutter reads frames through,
//! fitting a signal trace to the video's pixels, and cropping a plane.

use std::cell::RefCell;
use std::str::FromStr;

use crate::{Event, Rect, Signal};

/// A vertical cut's shape.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Aspect {
    /// 9:16, a phone's full screen.
    Tall,
    /// 4:5, a feed post.
    Portrait,
    /// 1:1.
    Square,
}

impl Aspect {
    /// Width over height.
    pub fn ratio(self) -> f64 {
        match self {
            Aspect::Tall => 9.0 / 16.0,
            Aspect::Portrait => 4.0 / 5.0,
            Aspect::Square => 1.0,
        }
    }

    /// The output size for `width` pixels wide (even, for H.264).
    pub fn output_size(self, width: u32) -> (u32, u32) {
        let w = (width & !1).max(2);
        let half = f64_to_u32_clamped((f64::from(w) / self.ratio() / 2.0).round());
        let h = half.saturating_mul(2);
        (w, h.max(2))
    }
}

impl FromStr for Aspect {
    type Err = String;

    fn from_str(s: &str) -> Result<Self, String> {
        match s {
            "9:16" => Ok(Aspect::Tall),
            "4:5" => Ok(Aspect::Portrait),
            "1:1" => Ok(Aspect::Square),
            _ => Err(format!("unknown aspect {s}: use 9:16, 4:5 or 1:1")),
        }
    }
}

/// Converts a finite non-negative `f64` in `[0, 2^52)` to `usize` by floor truncation with zero
/// `as` casts and no external libc `floor()` call.
#[inline(always)]
fn floor_nonneg_usize(v: f64) -> usize {
    if v.is_nan() || v < 1.0 {
        return 0;
    }
    let bits = v.to_bits();
    let exp = ((bits >> 52) & 0x7FF).wrapping_sub(1023);
    if exp >= 52 {
        return usize::MAX;
    }
    let mant = (bits & 0x000F_FFFF_FFFF_FFFF) | 0x0010_0000_0000_0000;
    let shifted = mant >> 52u64.wrapping_sub(exp);
    usize::try_from(shifted).unwrap_or(usize::MAX)
}

#[inline(always)]
fn f64_to_u32_clamped(v: f64) -> u32 {
    if v.is_nan() || v < 1.0 {
        return 0;
    }
    let bits = v.to_bits();
    let exp = ((bits >> 52) & 0x7FF).wrapping_sub(1023);
    if exp >= 32 {
        return u32::MAX;
    }
    let mant = (bits & 0x000F_FFFF_FFFF_FFFF) | 0x0010_0000_0000_0000;
    let shifted = mant >> 52u64.wrapping_sub(exp);
    u32::try_from(shifted).unwrap_or(u32::MAX)
}

/// IEEE-754 round-to-nearest-even `f64 -> f32` for non-negative fractional weights in `[0.0, 1.0]`.
#[inline(always)]
fn f64_frac_to_f32(v: f64) -> f32 {
    if v <= 0.0 {
        return 0.0;
    }
    let bits = v.to_bits();
    let exp64 = (bits >> 52) & 0x7FF;
    let Some(exp32_i) = exp64.checked_sub(896) else {
        return 0.0;
    };
    if exp32_i >= 255 {
        return f32::INFINITY;
    }
    let mant64 = bits & 0x000F_FFFF_FFFF_FFFF;
    let low = mant64 & 0x1FFF_FFFF;
    let half = 0x1000_0000u64;
    let mant23 = mant64 >> 29;
    let round_up = u64::from(low > half || (low == half && (mant23 & 1) != 0));
    let raw = ((exp32_i << 23) | mant23).wrapping_add(round_up);
    let raw32 = u32::try_from(raw).unwrap_or(0x7F80_0000);
    f32::from_bits(raw32)
}

/// A YUV4MPEG2 stream's header line (without its newline).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Y4mHeader {
    pub w: usize,
    pub h: usize,
    pub fps_num: u64,
    pub fps_den: u64,
    /// The `C` tag, "420jpeg" when absent.
    pub chroma: String,
}

impl Y4mHeader {
    pub fn parse(line: &str) -> Result<Self, String> {
        let mut tokens = line.trim_end().split(' ');
        if tokens.next() != Some("YUV4MPEG2") {
            return Err(format!("not a YUV4MPEG2 header: {line}"));
        }
        let (mut w, mut h, mut fps, mut chroma) = (None, None, (30, 1), "420jpeg".to_string());
        for token in tokens {
            let (tag, value) = token.split_at(token.len().min(1));
            match tag {
                "W" => w = value.parse().ok(),
                "H" => h = value.parse().ok(),
                "F" => {
                    let (n, d) = value.split_once(':').ok_or(format!("bad rate {value}"))?;
                    fps = (
                        n.parse().map_err(|_| format!("bad rate {value}"))?,
                        d.parse().map_err(|_| format!("bad rate {value}"))?,
                    );
                }
                "C" => chroma = value.to_string(),
                _ => {}
            }
        }
        match (w, h) {
            (Some(w), Some(h)) if w > 0 && h > 0 && fps.0 > 0 && fps.1 > 0 => {
                Ok(Self { w, h, fps_num: fps.0, fps_den: fps.1, chroma })
            }
            _ => Err(format!("YUV4MPEG2 header without a size or rate: {line}")),
        }
    }

    /// Bytes of one frame's planes (after its FRAME line).
    pub fn frame_bytes(&self) -> Result<usize, String> {
        let luma =
            self.w.checked_mul(self.h).ok_or_else(|| "frame dimensions overflow".to_string())?;
        let (cw, ch) = (self.w.div_ceil(2), self.h.div_ceil(2));
        if self.chroma.starts_with("444") {
            luma.checked_mul(3).ok_or_else(|| "frame size overflow".to_string())
        } else if self.chroma.starts_with("422") {
            cw.checked_mul(self.h)
                .and_then(|c| c.checked_mul(2))
                .and_then(|c| luma.checked_add(c))
                .ok_or_else(|| "frame size overflow".to_string())
        } else if self.chroma.starts_with("420") {
            cw.checked_mul(ch)
                .and_then(|c| c.checked_mul(2))
                .and_then(|c| luma.checked_add(c))
                .ok_or_else(|| "frame size overflow".to_string())
        } else if self.chroma == "mono" {
            Ok(luma)
        } else {
            Err(format!("unsupported chroma {}", self.chroma))
        }
    }

    /// The time of frame `index`, in microseconds from the first.
    pub fn frame_time_us(&self, index: u64) -> u64 {
        let num =
            u128::from(index).saturating_mul(1_000_000).saturating_mul(u128::from(self.fps_den));
        let q = num.checked_div(u128::from(self.fps_num)).unwrap_or(0);
        u64::try_from(q).unwrap_or(u64::MAX)
    }
}

/// A trace fitted to a `video_w` x `video_h` recording: a trace that says
/// its screen size (a [`Signal::Source`] event) is scaled from it to the
/// video's pixels, and its source events are dropped (the video's size is
/// the camera's source).
pub fn fit_trace(events: &[Event], video_w: f64, video_h: f64) -> Vec<Event> {
    let mut scale = (1.0, 1.0);
    let mut out = Vec::with_capacity(events.len());
    for event in events {
        let (sx, sy) = scale;
        let signal = match event.signal {
            Signal::Source { w, h } => {
                if w > 0.0 && h > 0.0 {
                    scale = (video_w / w, video_h / h);
                }
                continue;
            }
            Signal::Pointer { x, y } => Signal::Pointer { x: x * sx, y: y * sy },
            Signal::Caret { x, y, w, h } => {
                Signal::Caret { x: x * sx, y: y * sy, w: w * sx, h: h * sy }
            }
            Signal::Window { id, x, y, w, h } => {
                Signal::Window { id, x: x * sx, y: y * sy, w: w * sx, h: h * sy }
            }
            Signal::Damage { x, y, w, h } => {
                Signal::Damage { x: x * sx, y: y * sy, w: w * sx, h: h * sy }
            }
            Signal::Cut => Signal::Cut,
        };
        out.push(Event { t_us: event.t_us, signal });
    }
    out
}

/// Exact integer start index when an axis maps 1:1 with zero fractional phase.
#[inline]
fn exact_identity_start(start: f64, len: f64, out: usize, src: usize) -> Option<usize> {
    if len == out as f64 && start >= 0.0 && start.fract() == 0.0 && out <= (1 << 24) {
        let start_u = floor_nonneg_usize(start);
        if start_u.saturating_add(out) <= src {
            return Some(start_u);
        }
    }
    None
}

/// Bit-exact equivalent of `v.round().clamp(0.0, 255.0) as u8` for all `v` in `[0.0, 255.0]`.
///
/// Adding `0.5 - 2^-25` (`0x3effffff`) matches half-away-from-zero rounding on every representable
/// `f32` in `[0.0, 255.0]`, and adding `256.0` in `f64` places the exact integer result in bits
/// `51..44` with zero precision loss, zero saturating float-to-int clamps, and zero casts.
#[inline(always)]
pub(crate) fn round_u8(v: f32) -> u8 {
    const HALF_DOWN_ULP: f32 = f32::from_bits(0x3eff_ffff);
    let bits = (f64::from(v + HALF_DOWN_ULP) + 256.0).to_bits();
    let [byte, ..] = (bits >> 44).to_le_bytes();
    byte
}

#[inline(always)]
fn sample_h_pair(src_row: &[u8], xa: u32, fx: f32) -> f32 {
    let i = usize::try_from(xa).unwrap_or(usize::MAX);
    if let Some(&[p0, p1]) = src_row.get(i..).and_then(|s| s.first_chunk::<2>()) {
        let a = f32::from(p0);
        a + (f32::from(p1) - a) * fx
    } else {
        f32::from(src_row.get(i).copied().unwrap_or(0))
    }
}

#[inline(always)]
fn sample_h_interior(src_base: &[u8], src_next: &[u8], xa: u32, fx: f32) -> f32 {
    let i = usize::try_from(xa).unwrap_or(usize::MAX);
    let a = f32::from(src_base.get(i).copied().unwrap_or(0));
    let b = f32::from(src_next.get(i).copied().unwrap_or(0));
    a + (b - a) * fx
}

fn resample_row_x(src_row: &[u8], xs: &[(u32, f32)], all_interior: bool, out: &mut [f32]) {
    let (xs_c, xs_r) = xs.as_chunks::<4>();
    let (out_c, out_r) = out.as_chunks_mut::<4>();
    if all_interior && let Some((_, src_next)) = src_row.split_first() {
        let src_base = src_row.get(..src_next.len()).unwrap_or_default();
        for (d, &[(x0, f0), (x1, f1), (x2, f2), (x3, f3)]) in out_c.iter_mut().zip(xs_c) {
            *d = [
                sample_h_interior(src_base, src_next, x0, f0),
                sample_h_interior(src_base, src_next, x1, f1),
                sample_h_interior(src_base, src_next, x2, f2),
                sample_h_interior(src_base, src_next, x3, f3),
            ];
        }
        for (d, &(x, f)) in out_r.iter_mut().zip(xs_r) {
            *d = sample_h_interior(src_base, src_next, x, f);
        }
    } else {
        for (d, &[(x0, f0), (x1, f1), (x2, f2), (x3, f3)]) in out_c.iter_mut().zip(xs_c) {
            *d = [
                sample_h_pair(src_row, x0, f0),
                sample_h_pair(src_row, x1, f1),
                sample_h_pair(src_row, x2, f2),
                sample_h_pair(src_row, x3, f3),
            ];
        }
        for (d, &(x, f)) in out_r.iter_mut().zip(xs_r) {
            *d = sample_h_pair(src_row, x, f);
        }
    }
}

fn copy_row_u8_to_f32(src_seg: &[u8], out: &mut [f32]) {
    let (src_c, src_r) = src_seg.as_chunks::<4>();
    let (out_c, out_r) = out.as_chunks_mut::<4>();
    for (d, &[p0, p1, p2, p3]) in out_c.iter_mut().zip(src_c) {
        *d = [f32::from(p0), f32::from(p1), f32::from(p2), f32::from(p3)];
    }
    for (d, &p) in out_r.iter_mut().zip(src_r) {
        *d = f32::from(p);
    }
}

fn copy_rounded(ha: &[f32], dst: &mut [u8]) {
    let (ha_c, ha_r) = ha.as_chunks::<4>();
    let (dst_c, dst_r) = dst.as_chunks_mut::<4>();
    for (d, &[a0, a1, a2, a3]) in dst_c.iter_mut().zip(ha_c) {
        *d = [round_u8(a0), round_u8(a1), round_u8(a2), round_u8(a3)];
    }
    for (d, &a) in dst_r.iter_mut().zip(ha_r) {
        *d = round_u8(a);
    }
}

fn blend_row_y(ha: &[f32], hb: &[f32], fy: f32, dst: &mut [u8]) {
    let (ha_c, ha_r) = ha.as_chunks::<4>();
    let (hb_c, hb_r) = hb.as_chunks::<4>();
    let (dst_c, dst_r) = dst.as_chunks_mut::<4>();
    for ((d, &[a0, a1, a2, a3]), &[b0, b1, b2, b3]) in dst_c.iter_mut().zip(ha_c).zip(hb_c) {
        *d = [
            round_u8(a0 + (b0 - a0) * fy),
            round_u8(a1 + (b1 - a1) * fy),
            round_u8(a2 + (b2 - a2) * fy),
            round_u8(a3 + (b3 - a3) * fy),
        ];
    }
    for ((d, &a), &b) in dst_r.iter_mut().zip(ha_r).zip(hb_r) {
        *d = round_u8(a + (b - a) * fy);
    }
}

/// Upper bound on retained thread-local crop scratch length so an oversized call cannot pin RAM.
const TLS_ROW_CAP_LIMIT: usize = 16_384;

struct CropTls {
    xs: Vec<(u32, f32)>,
    h_a: Vec<f32>,
    h_b: Vec<f32>,
}

impl CropTls {
    const fn new() -> Self {
        Self { xs: Vec::new(), h_a: Vec::new(), h_b: Vec::new() }
    }

    fn trim_oversized(&mut self) {
        if self.xs.capacity() > TLS_ROW_CAP_LIMIT {
            self.xs = Vec::new();
        }
        if self.h_a.capacity() > TLS_ROW_CAP_LIMIT {
            self.h_a = Vec::new();
        }
        if self.h_b.capacity() > TLS_ROW_CAP_LIMIT {
            self.h_b = Vec::new();
        }
    }
}

thread_local! {
    static CROP_TLS: RefCell<CropTls> = const { RefCell::new(CropTls::new()) };
}

fn crop_plane_with(
    tls: &mut CropTls,
    src: &[u8],
    src_dims: (usize, usize),
    rect: Rect,
    out: &mut [u8],
    out_dims: (usize, usize),
) {
    let (sw, sh) = src_dims;
    let (ow, oh) = out_dims;
    let id_x = exact_identity_start(rect.x, rect.w, ow, sw);
    let id_y = exact_identity_start(rect.y, rect.h, oh, sh);

    // Fast path: 1:1 integer-aligned crop with no scaling on either axis.
    if let (Some(x0), Some(y0)) = (id_x, id_y) {
        for (src_row, dst_row) in
            src.chunks_exact(sw).skip(y0).take(oh).zip(out.chunks_exact_mut(ow))
        {
            if let Some(seg) = src_row.get(x0..x0.saturating_add(ow)) {
                dst_row.copy_from_slice(seg);
            }
        }
        return;
    }

    // Precompute compact horizontal taps only when horizontal resampling is needed.
    // Note: keep `/ ow as f64` identical to the original expression so tap coordinates are bit-exact.
    tls.xs.clear();
    let mut all_interior = true;
    if id_x.is_none() {
        tls.xs.reserve(ow);
        let last_x = sw.saturating_sub(1) as f64;
        let ow_f = ow as f64;
        for i in 0..ow {
            let s = (rect.x + (i as f64 + 0.5) * rect.w / ow_f - 0.5).clamp(0.0, last_x);
            let a = floor_nonneg_usize(s);
            if a.saturating_add(1) >= sw {
                all_interior = false;
            }
            tls.xs.push((u32::try_from(a).unwrap_or(u32::MAX), f64_frac_to_f32(s - a as f64)));
        }
    }

    // Separable two-row horizontal cache: each unique source row is horizontally interpolated once
    // even when upscaling (2x-5.3x fewer horizontal passes on portrait cuts) and feeds contiguous
    // 4-wide vertical blending.
    tls.h_a.resize(ow, 0.0);
    tls.h_b.resize(ow, 0.0);
    let mut cached_a = usize::MAX;
    let mut cached_b = usize::MAX;

    let xs = tls.xs.as_slice();
    let h_a = &mut tls.h_a;
    let h_b = &mut tls.h_b;

    let fill_h = |y: usize, buf: &mut [f32]| {
        let row_start = y.saturating_mul(sw);
        let Some(src_row) = src.get(row_start..row_start.saturating_add(sw)) else {
            buf.fill(0.0);
            return;
        };
        if let Some(x0) = id_x {
            if let Some(seg) = src_row.get(x0..x0.saturating_add(ow)) {
                copy_row_u8_to_f32(seg, buf);
            }
        } else {
            resample_row_x(src_row, xs, all_interior, buf);
        }
    };

    let last_y_idx = sh.saturating_sub(1);
    let last_y = last_y_idx as f64;
    let oh_f = oh as f64;
    for (oy, out_row) in out.chunks_exact_mut(ow).take(oh).enumerate() {
        let (ya, yb, fy) = if let Some(y0) = id_y {
            let y = y0.saturating_add(oy);
            (y, y, 0.0f32)
        } else {
            let s = (rect.y + (oy as f64 + 0.5) * rect.h / oh_f - 0.5).clamp(0.0, last_y);
            let a = floor_nonneg_usize(s);
            let b = a.saturating_add(1).min(last_y_idx);
            (a, b, f64_frac_to_f32(s - a as f64))
        };

        if ya != cached_a {
            if ya == cached_b {
                std::mem::swap(h_a, h_b);
                std::mem::swap(&mut cached_a, &mut cached_b);
            } else {
                fill_h(ya, h_a);
                cached_a = ya;
            }
        }

        if fy == 0.0 || yb == ya {
            copy_rounded(h_a, out_row);
            continue;
        }

        if yb != cached_b {
            fill_h(yb, h_b);
            cached_b = yb;
        }
        blend_row_y(h_a, h_b, fy, out_row);
    }
}

/// Samples `rect` of a `sw` x `sh` plane into `out` (`ow` x `oh`),
/// bilinear.
pub fn crop_plane(
    src: &[u8],
    sw: usize,
    sh: usize,
    rect: Rect,
    out: &mut [u8],
    ow: usize,
    oh: usize,
) {
    let (Some(src_need), Some(out_need)) = (sw.checked_mul(sh), ow.checked_mul(oh)) else {
        return;
    };
    if sw == 0 || sh == 0 || ow == 0 || oh == 0 || src.len() < src_need || out.len() < out_need {
        return;
    }

    CROP_TLS.with(|cell| {
        if let Ok(mut tls) = cell.try_borrow_mut() {
            crop_plane_with(&mut tls, src, (sw, sh), rect, out, (ow, oh));
            tls.trim_oversized();
        } else {
            let mut tls = CropTls::new();
            crop_plane_with(&mut tls, src, (sw, sh), rect, out, (ow, oh));
        }
    });
}

#[cfg(test)]
#[path = "video_tests.rs"]
mod tests;
