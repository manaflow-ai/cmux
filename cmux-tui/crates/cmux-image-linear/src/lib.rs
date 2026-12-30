//! Image downscaling that averages light, not sRGB code values.
//!
//! An 8-bit sRGB value is gamma-encoded: 128 is about 22% of the light of 255,
//! not half. Averaging the encoded values (what a plain box or triangle filter
//! over `u8` pixels does) darkens every fine detail: a 1 px black and white
//! checkerboard scaled down becomes 128, a visibly darker grey than the 188
//! the eye sees from a distance (linear 0.5). Text and thin lines in a
//! screenshot get darker and heavier the same way. So every downscale in cmux
//! goes through here: each pixel to 16-bit linear light by a 256-entry table,
//! averaged by area (colour weighted by alpha), and back to sRGB by a
//! 64 KiB table, nearest code. Both tables are built once; the cost per pixel
//! is constant and the memory is a few output rows of sums, whatever the image.

use std::mem::MaybeUninit;
use std::sync::OnceLock;

/// Exact 16-bit linear light of each 8-bit sRGB code `0..=255`, matching
/// `(decode(code as f64 / 255.0) * 65535.0).round() as u16`.
/// Stored in `.rodata` so hot pixel loops never touch a `OnceLock`.
const TO_LINEAR: [u16; 256] = [
    0, 20, 40, 60, 80, 99, 119, 139, 159, 179, 199, 219, 241, 264, 288, 313, 340, 367, 396, 427,
    458, 491, 526, 562, 599, 637, 677, 718, 761, 805, 851, 898, 947, 997, 1048, 1101, 1156, 1212,
    1270, 1330, 1391, 1453, 1517, 1583, 1651, 1720, 1790, 1863, 1937, 2013, 2090, 2170, 2250, 2333,
    2418, 2504, 2592, 2681, 2773, 2866, 2961, 3058, 3157, 3258, 3360, 3464, 3570, 3678, 3788, 3900,
    4014, 4129, 4247, 4366, 4488, 4611, 4736, 4864, 4993, 5124, 5257, 5392, 5530, 5669, 5810, 5953,
    6099, 6246, 6395, 6547, 6700, 6856, 7014, 7174, 7335, 7500, 7666, 7834, 8004, 8177, 8352, 8528,
    8708, 8889, 9072, 9258, 9445, 9635, 9828, 10022, 10219, 10417, 10619, 10822, 11028, 11235,
    11446, 11658, 11873, 12090, 12309, 12530, 12754, 12980, 13209, 13440, 13673, 13909, 14146,
    14387, 14629, 14874, 15122, 15371, 15623, 15878, 16135, 16394, 16656, 16920, 17187, 17456,
    17727, 18001, 18277, 18556, 18837, 19121, 19407, 19696, 19987, 20281, 20577, 20876, 21177,
    21481, 21787, 22096, 22407, 22721, 23038, 23357, 23678, 24002, 24329, 24658, 24990, 25325,
    25662, 26001, 26344, 26688, 27036, 27386, 27739, 28094, 28452, 28813, 29176, 29542, 29911,
    30282, 30656, 31033, 31412, 31794, 32179, 32567, 32957, 33350, 33745, 34143, 34544, 34948,
    35355, 35764, 36176, 36591, 37008, 37429, 37852, 38278, 38706, 39138, 39572, 40009, 40449,
    40891, 41337, 41785, 42236, 42690, 43147, 43606, 44069, 44534, 45002, 45473, 45947, 46423,
    46903, 47385, 47871, 48359, 48850, 49344, 49841, 50341, 50844, 51349, 51858, 52369, 52884,
    53401, 53921, 54445, 54971, 55500, 56032, 56567, 57105, 57646, 58190, 58737, 59287, 59840,
    60396, 60955, 61517, 62082, 62650, 63221, 63795, 64372, 64952, 65535,
];

/// Fixed-size 64 KiB table mapping every 16-bit linear value to its nearest 8-bit sRGB code.
/// Returning `&'static [u8; 65536]` lets LLVM prove `usize::from(u16) < 65536` and elide bounds
/// checks in `.get(...)`.
fn to_srgb_table() -> &'static [u8; 65536] {
    static TABLE: OnceLock<Box<[u8; 65536]>> = OnceLock::new();
    TABLE.get_or_init(|| {
        let mut table = vec![255u8; 65536];
        // Code `k` holds every linear value below the light of code k + 0.5.
        let mut start = 0usize;
        for code in 0..255u8 {
            let end = usize::try_from(f64_trunc_u64(
                (decode((f64::from(code) + 0.5) / 255.0) * 65535.0).ceil(),
            ))
            .unwrap_or(table.len())
            .clamp(start, table.len());
            if let Some(run) = table.get_mut(start..end) {
                run.fill(code);
            }
            start = end;
        }
        table.into_boxed_slice().try_into().unwrap_or_else(|_| Box::new([255u8; 65536]))
    })
}

/// The sRGB transfer function: encoded 0..=1 to linear 0..=1.
fn decode(v: f64) -> f64 {
    if v <= 0.04045 { v / 12.92 } else { ((v + 0.055) / 1.055).powf(2.4) }
}

/// The 16-bit linear light of 8-bit sRGB `code`.
#[inline]
pub fn to_linear(code: u8) -> u16 {
    // A u8 always indexes the 256 entries.
    TO_LINEAR.get(usize::from(code)).copied().unwrap_or(0)
}

/// The 8-bit sRGB code nearest 16-bit linear light `linear`.
#[inline]
pub fn to_srgb(linear: u16) -> u8 {
    // A u16 always indexes the 65536 entries.
    to_srgb_table().get(usize::from(linear)).copied().unwrap_or(255)
}

#[inline(always)]
pub(crate) fn lin(code: u8) -> u64 {
    u64::from(TO_LINEAR.get(usize::from(code)).copied().unwrap_or(0))
}

#[inline(always)]
pub(crate) fn lin_u32(code: u8) -> u32 {
    u32::from(TO_LINEAR.get(usize::from(code)).copied().unwrap_or(0))
}

#[inline(always)]
pub(crate) fn srgb_at(table: &[u8; 65536], linear: u64) -> u8 {
    let idx = usize::try_from(linear.min(65535)).unwrap_or(65535);
    table.get(idx).copied().unwrap_or(255)
}

#[inline(always)]
fn u128_low_u64(v: u128) -> u64 {
    let [b0, b1, b2, b3, b4, b5, b6, b7, ..] = v.to_le_bytes();
    u64::from_le_bytes([b0, b1, b2, b3, b4, b5, b6, b7])
}

/// Exact IEEE-754 non-negative float truncation to `u64` without truncating casts.
#[inline(always)]
fn f64_trunc_u64(val: f64) -> u64 {
    if !val.is_finite() || val <= 0.0 {
        return 0;
    }
    let bits = val.to_bits();
    let exp = (bits >> 52) & 0x7ff;
    if exp < 1023 {
        return 0;
    }
    let shift = exp.wrapping_sub(1023);
    if shift >= 64 {
        return u64::MAX;
    }
    let mantissa = (bits & ((1u64 << 52) - 1)) | (1u64 << 52);
    if shift >= 52 {
        mantissa << shift.wrapping_sub(52)
    } else {
        mantissa >> 52u64.wrapping_sub(shift)
    }
}

const fn gcd(mut a: u64, mut b: u64) -> u64 {
    while b != 0 {
        let Some(r) = a.checked_rem(b) else {
            break;
        };
        a = b;
        b = r;
    }
    a
}

/// Branchless exact reciprocal division `num / denom` for bounded quotients (`<= 65535`)
/// and divisors `1 <= denom < 2^46`.
#[derive(Clone, Copy, Debug)]
pub(crate) struct FastDiv {
    denom: u64,
    mul: u64,
    shift: u32,
}

impl FastDiv {
    /// For any `denom < 2^46` and quotient `q <= 65535` (`q + 1 <= 2^16`),
    /// `(q + 1) * denom < 2^62 < 2^63 <= mul`, guaranteeing exact floor division.
    pub(crate) const MAX_FAST_DENOM: u64 = 1u64 << 46;

    pub(crate) fn new(denom: u64) -> Self {
        if denom == 0 || denom >= Self::MAX_FAST_DENOM {
            return Self { denom, mul: 0, shift: 0 };
        }
        if denom.is_power_of_two() {
            return Self {
                denom,
                mul: 1u64 << 63,
                shift: 63u32.wrapping_add(denom.trailing_zeros()),
            };
        }
        let s = denom.ilog2();
        let shift = 64u32.wrapping_add(s);
        let q = (1u128 << shift).checked_div(u128::from(denom)).unwrap_or(0).wrapping_add(1);
        let mul = u128_low_u64(q);
        Self { denom, mul, shift }
    }

    #[inline(always)]
    pub(crate) fn div(self, num: u64) -> u64 {
        if self.mul != 0 {
            u128_low_u64(u128::from(num).wrapping_mul(u128::from(self.mul)) >> self.shift)
        } else {
            num.checked_div(self.denom).unwrap_or(0)
        }
    }
}

/// Exact division of `num` by `weight` using a precomputed `inv = 1.0 / (weight as f64)` with
/// integer correction. Valid when `weight > 0`, `weight < 2^46`, and `num / weight <= 65535`.
#[inline(always)]
pub(crate) fn div_with_inv(num: u64, weight: u64, inv: f64) -> u64 {
    let mut q = f64_trunc_u64((num as f64) * inv);
    if q.saturating_mul(weight) > num {
        q = q.wrapping_sub(1);
    } else if q.saturating_add(1).saturating_mul(weight) <= num {
        q = q.wrapping_add(1);
    }
    q
}

/// One output column's horizontal streaming step: consume `full_count` whole input pixels
/// (each with constant weight `out_wr`), then optionally one straddling pixel split between
/// this output column (`split_w0`) and the next (`split_w1 = out_wr - split_w0`).
#[derive(Clone, Copy, Debug)]
pub(crate) struct XStep {
    pub(crate) full_count: u32,
    pub(crate) split_w0: u32,
    pub(crate) split_w1: u32,
}

#[derive(Clone, Debug)]
pub(crate) enum XPlan {
    /// 1:1 horizontal (`in_w == out_w`, `in_wr == out_wr == 1`).
    Identity,
    /// Exact integer horizontal downscale (`out_wr == 1`, `factor == in_wr >= 2`).
    Integer(usize),
    /// General fractional horizontal downscale (`out_wr >= 2`).
    General(Vec<XStep>),
}

mod fast_downscale;
mod kernels;
use kernels::{
    OpaqueGrayPx, OpaqueRgbPx, all_ga_opaque, all_rgba_opaque, emit_alpha, emit_opaque_combined,
    emit_opaque_single, fold_alpha_rgba, fold_opaque_gray, fold_opaque_rgb,
};

/// A downscale by exact area averaging in linear light, fed one input row at a time.
///
/// Input pixels are straight-alpha RGBA with sRGB colour. Colour is averaged
/// premultiplied (weighted by alpha), so a transparent pixel's colour, which
/// nobody sees, does not tint the opaque ones next to it. The output is RGB, or
/// RGBA when `alpha`, 8-bit sRGB, row by row.
pub struct Downscaler {
    in_w: usize,
    in_h: u64,
    out_w: usize,
    out_h: u64,
    /// Reduced horizontal/vertical ratios after dividing out `gcd(in, out)`.
    in_wr: u64,
    out_wr: u64,
    in_hr: u64,
    out_hr: u64,
    alpha: bool,
    x_plan: XPlan,
    /// Hoisted reference to the 64 KiB sRGB table so `emit` never touches `OnceLock`.
    srgb: &'static [u8; 65536],
    /// Precomputed reciprocal for a full opaque output row (`denom = in_wr * in_hr`).
    opaque_div: FastDiv,
    /// Cached reciprocal for dynamic per-row interior-only denominators.
    last_dyn_div: (u64, FastDiv),
    /// Precomputed reciprocal for a full opaque pixel inside a mixed-alpha row
    /// (`denom = 255 * in_wr * in_hr`).
    full_alpha_weight: u64,
    full_alpha_div: FastDiv,
    /// Precomputed reciprocal for output alpha (`weight / (in_wr * in_hr)`).
    total_div: FastDiv,
    /// Incremental `y_pos = (row * out_hr) % in_hr` so `y_weights()` needs zero divisions.
    y_pos: u64,
    /// Boundary-weighted sums of the output row currently being filled.
    /// When `cur_opaque` is true, RGB sums omit the constant `* 255` alpha factor and
    /// `cur_alpha` is unused (weight is implicitly `cur_opaque_y * in_wr * 255`).
    cur_rgb: Vec<[u64; 3]>,
    cur_alpha: Vec<u64>,
    cur_opaque: bool,
    cur_opaque_y: u64,
    /// Unscaled sums of interior input rows (`rows.w1 == 0`, each with implicit vertical
    /// weight `out_hr`) belonging to the current output row.
    int_rgb: Vec<[u64; 3]>,
    int_alpha: Vec<u64>,
    int_count: u64,
    /// Boundary-weighted sums of the next output row (written directly on `rows.w1 > 0`).
    next_rgb: Vec<[u64; 3]>,
    next_alpha: Vec<u64>,
    next_opaque: bool,
    next_opaque_y: u64,
    /// Reusable row staging buffer for `push_row(impl IntoIterator)` (allocated lazily).
    rgba_scratch: Vec<[u8; 4]>,
    /// The next input row, and the output row `cur_*` fills.
    row: u64,
    out_row: u64,
    out: Vec<u8>,
}

impl Downscaler {
    /// A downscale of an `in_w`x`in_h` image to `out_w`x`out_h`. The output is
    /// clamped to the input (never scaled up) and to at least 1x1.
    pub fn new(in_w: u32, in_h: u32, out_w: u32, out_h: u32, alpha: bool) -> Self {
        let (in_w_u64, in_h) = (u64::from(in_w.max(1)), u64::from(in_h.max(1)));
        let in_w = usize::try_from(in_w_u64).unwrap_or(1);
        let out_w_u64 = u64::from(out_w).clamp(1, in_w_u64);
        let out_h = u64::from(out_h).clamp(1, in_h);
        let out_w = usize::try_from(out_w_u64).unwrap_or(1);

        let gx = gcd(in_w_u64, out_w_u64);
        let in_wr = in_w_u64.checked_div(gx).unwrap_or(1);
        let out_wr = out_w_u64.checked_div(gx).unwrap_or(1);
        let gy = gcd(in_h, out_h);
        let in_hr = in_h.checked_div(gy).unwrap_or(1);
        let out_hr = out_h.checked_div(gy).unwrap_or(1);

        let x_plan = if in_wr == 1 {
            XPlan::Identity
        } else if out_wr == 1 {
            XPlan::Integer(usize::try_from(in_wr).unwrap_or(1))
        } else {
            let mut steps = Vec::with_capacity(out_w);
            let mut carry_w = 0u64;
            let out_wr_u32 = u32::try_from(out_wr).unwrap_or(u32::MAX);
            for _ in 0..out_w {
                let rem = in_wr.saturating_sub(carry_w);
                let full_count =
                    u32::try_from(rem.checked_div(out_wr).unwrap_or(0)).unwrap_or(u32::MAX);
                let split_w0 = u32::try_from(rem.checked_rem(out_wr).unwrap_or(0)).unwrap_or(0);
                let split_w1 = if split_w0 > 0 { out_wr_u32.saturating_sub(split_w0) } else { 0 };
                steps.push(XStep { full_count, split_w0, split_w1 });
                carry_w = u64::from(split_w1);
            }
            XPlan::General(steps)
        };

        let total_area = in_wr.saturating_mul(in_hr);
        let full_alpha_weight = total_area.saturating_mul(255);
        let channels = if alpha { 4usize } else { 3usize };
        let opaque_div = FastDiv::new(total_area);
        let out_cap =
            out_w.saturating_mul(usize::try_from(out_h).unwrap_or(1)).saturating_mul(channels);
        Self {
            in_w,
            in_h,
            out_w,
            out_h,
            in_wr,
            out_wr,
            in_hr,
            out_hr,
            alpha,
            x_plan,
            srgb: to_srgb_table(),
            opaque_div,
            last_dyn_div: (total_area, opaque_div),
            full_alpha_weight,
            full_alpha_div: FastDiv::new(full_alpha_weight),
            total_div: opaque_div,
            y_pos: 0,
            cur_rgb: vec![[0; 3]; out_w],
            cur_alpha: Vec::new(),
            cur_opaque: true,
            cur_opaque_y: 0,
            int_rgb: vec![[0; 3]; out_w],
            int_alpha: Vec::new(),
            int_count: 0,
            next_rgb: vec![[0; 3]; out_w],
            next_alpha: Vec::new(),
            next_opaque: true,
            next_opaque_y: 0,
            rgba_scratch: Vec::new(),
            row: 0,
            out_row: 0,
            out: Vec::with_capacity(out_cap),
        }
    }

    /// The output width and height.
    pub fn output_size(&self) -> (u32, u32) {
        (
            u32::try_from(self.out_w).unwrap_or(u32::MAX),
            u32::try_from(self.out_h).unwrap_or(u32::MAX),
        )
    }

    #[inline(always)]
    fn y_weights(&self) -> (u64, u64) {
        let end = self.y_pos.wrapping_add(self.out_hr);
        if end <= self.in_hr {
            (self.out_hr, 0)
        } else {
            (self.in_hr.wrapping_sub(self.y_pos), end.wrapping_sub(self.in_hr))
        }
    }

    #[inline(always)]
    fn advance_row(&mut self) {
        self.row = self.row.wrapping_add(1);
        let next_pos = self.y_pos.wrapping_add(self.out_hr);
        if next_pos >= self.in_hr {
            self.y_pos = next_pos.wrapping_sub(self.in_hr);
            self.emit();
        } else {
            self.y_pos = next_pos;
        }
    }

    /// Promotes the current output row's opaque unmultiplied sums into premultiplied alpha sums
    /// when a non-opaque (or short) input row arrives for the same output row.
    #[cold]
    fn promote_current_to_alpha(&mut self) {
        if !self.cur_opaque {
            return;
        }
        if self.cur_alpha.len() != self.out_w {
            self.cur_alpha.resize(self.out_w, 0);
        }
        if self.int_alpha.len() != self.out_w {
            self.int_alpha.resize(self.out_w, 0);
        }
        if self.cur_opaque_y > 0 {
            let a_val = self.cur_opaque_y.wrapping_mul(self.in_wr).wrapping_mul(255);
            for ([r, g, b], a) in self.cur_rgb.iter_mut().zip(self.cur_alpha.iter_mut()) {
                *r = r.wrapping_mul(255);
                *g = g.wrapping_mul(255);
                *b = b.wrapping_mul(255);
                *a = a_val;
            }
        }
        if self.int_count > 0 {
            let a_val = self.int_count.wrapping_mul(self.in_wr).wrapping_mul(255);
            for ([r, g, b], a) in self.int_rgb.iter_mut().zip(self.int_alpha.iter_mut()) {
                *r = r.wrapping_mul(255);
                *g = g.wrapping_mul(255);
                *b = b.wrapping_mul(255);
                *a = a_val;
            }
        }
        self.cur_opaque = false;
        self.cur_opaque_y = 0;
    }

    /// Adds the next input row, `in_w` RGBA pixels (more are ignored, fewer leave the
    /// rest of the row transparent). Rows past `in_h` are ignored.
    pub fn push_row(&mut self, pixels: impl IntoIterator<Item = [u8; 4]>) {
        if self.row >= self.in_h {
            return;
        }
        let need = self.in_w;
        let mut scratch = std::mem::take(&mut self.rgba_scratch);
        scratch.clear();
        if scratch.capacity() < need {
            scratch.reserve(need.saturating_sub(scratch.capacity()));
        }
        scratch.extend(pixels.into_iter().take(need));
        if scratch.len() == need && all_rgba_opaque(&scratch) {
            self.push_opaque_rgb_slice(&scratch);
        } else {
            self.push_alpha_rgba_pixels(&scratch);
        }
        self.rgba_scratch = scratch;
    }

    /// Adds the next input row of packed 8-bit RGB bytes (`in_w * 3` bytes, opaque).
    /// Extra bytes are ignored; fewer bytes leave the remaining pixels transparent.
    pub fn push_rgb_row(&mut self, row: &[u8]) {
        if self.row >= self.in_h {
            return;
        }
        let pixels = row.as_chunks::<3>().0;
        let need = self.in_w;
        if let Some(full) = pixels.get(..need) {
            self.push_opaque_rgb_slice(full);
        } else {
            self.push_row(pixels.iter().map(|&[r, g, b]| [r, g, b, 255]));
        }
    }

    /// Adds the next input row of packed 8-bit RGBA bytes (`in_w * 4` bytes).
    /// Extra bytes are ignored; fewer bytes leave the remaining pixels transparent.
    pub fn push_rgba_row(&mut self, row: &[u8]) {
        if self.row >= self.in_h {
            return;
        }
        let pixels = row.as_chunks::<4>().0;
        let need = self.in_w;
        if let Some(full) = pixels.get(..need) {
            if all_rgba_opaque(full) {
                self.push_opaque_rgb_slice(full);
            } else {
                self.push_alpha_rgba_pixels(full);
            }
        } else {
            self.push_alpha_rgba_pixels(pixels);
        }
    }

    /// Adds the next input row of packed 8-bit grayscale bytes (`in_w` bytes, opaque).
    /// Extra bytes are ignored; fewer bytes leave the remaining pixels transparent.
    pub fn push_gray_row(&mut self, row: &[u8]) {
        if self.row >= self.in_h {
            return;
        }
        let need = self.in_w;
        if let Some(full) = row.get(..need) {
            self.push_opaque_gray_slice(full);
        } else {
            self.push_row(row.iter().map(|&g| [g, g, g, 255]));
        }
    }

    /// Adds the next input row of packed 8-bit grayscale+alpha bytes (`in_w * 2` bytes).
    /// Extra bytes are ignored; fewer bytes leave the remaining pixels transparent.
    pub fn push_gray_alpha_row(&mut self, row: &[u8]) {
        if self.row >= self.in_h {
            return;
        }
        let pixels = row.as_chunks::<2>().0;
        let need = self.in_w;
        if let Some(full) = pixels.get(..need)
            && all_ga_opaque(full)
        {
            self.push_opaque_gray_slice(full);
        } else {
            self.push_row(pixels.iter().take(need).map(|&[g, a]| [g, g, g, a]));
        }
    }

    fn push_opaque_rgb_slice<P: OpaqueRgbPx>(&mut self, pixels: &[P]) {
        let (w0, w1) = self.y_weights();
        let in_wr = self.in_wr;
        let out_wr = self.out_wr;

        if w1 == 0 {
            if self.cur_opaque {
                fold_opaque_rgb(
                    &self.x_plan,
                    out_wr,
                    pixels,
                    self.int_rgb.iter_mut(),
                    |[dr, dg, db], r, g, b| {
                        *dr = dr.wrapping_add(r);
                        *dg = dg.wrapping_add(g);
                        *db = db.wrapping_add(b);
                    },
                );
            } else {
                let a_add = in_wr.wrapping_mul(255);
                fold_opaque_rgb(
                    &self.x_plan,
                    out_wr,
                    pixels,
                    self.int_rgb.iter_mut().zip(self.int_alpha.iter_mut()),
                    |([dr, dg, db], da), r, g, b| {
                        *dr = dr.wrapping_add(r.wrapping_mul(255));
                        *dg = dg.wrapping_add(g.wrapping_mul(255));
                        *db = db.wrapping_add(b.wrapping_mul(255));
                        *da = da.wrapping_add(a_add);
                    },
                );
            }
            self.int_count = self.int_count.wrapping_add(1);
        } else {
            if self.cur_opaque {
                fold_opaque_rgb(
                    &self.x_plan,
                    out_wr,
                    pixels,
                    self.cur_rgb.iter_mut().zip(self.next_rgb.iter_mut()),
                    |([cr, cg, cb], [nr, ng, nb]), r, g, b| {
                        *cr = cr.wrapping_add(r.wrapping_mul(w0));
                        *cg = cg.wrapping_add(g.wrapping_mul(w0));
                        *cb = cb.wrapping_add(b.wrapping_mul(w0));
                        *nr = r.wrapping_mul(w1);
                        *ng = g.wrapping_mul(w1);
                        *nb = b.wrapping_mul(w1);
                    },
                );
                self.cur_opaque_y = self.cur_opaque_y.wrapping_add(w0);
            } else {
                let cw0 = w0.wrapping_mul(255);
                let a_add = in_wr.wrapping_mul(cw0);
                fold_opaque_rgb(
                    &self.x_plan,
                    out_wr,
                    pixels,
                    self.cur_rgb
                        .iter_mut()
                        .zip(self.cur_alpha.iter_mut())
                        .zip(self.next_rgb.iter_mut()),
                    |(([cr, cg, cb], ca), [nr, ng, nb]), r, g, b| {
                        *cr = cr.wrapping_add(r.wrapping_mul(cw0));
                        *cg = cg.wrapping_add(g.wrapping_mul(cw0));
                        *cb = cb.wrapping_add(b.wrapping_mul(cw0));
                        *ca = ca.wrapping_add(a_add);
                        *nr = r.wrapping_mul(w1);
                        *ng = g.wrapping_mul(w1);
                        *nb = b.wrapping_mul(w1);
                    },
                );
            }
            self.next_opaque = true;
            self.next_opaque_y = w1;
        }
        self.advance_row();
    }

    fn push_opaque_gray_slice<P: OpaqueGrayPx>(&mut self, pixels: &[P]) {
        let (w0, w1) = self.y_weights();
        let in_wr = self.in_wr;
        let out_wr = self.out_wr;

        if w1 == 0 {
            if self.cur_opaque {
                fold_opaque_gray(
                    &self.x_plan,
                    out_wr,
                    pixels,
                    self.int_rgb.iter_mut(),
                    |[dr, dg, db], l| {
                        *dr = dr.wrapping_add(l);
                        *dg = dg.wrapping_add(l);
                        *db = db.wrapping_add(l);
                    },
                );
            } else {
                let a_add = in_wr.wrapping_mul(255);
                fold_opaque_gray(
                    &self.x_plan,
                    out_wr,
                    pixels,
                    self.int_rgb.iter_mut().zip(self.int_alpha.iter_mut()),
                    |([dr, dg, db], da), l| {
                        let l255 = l.wrapping_mul(255);
                        *dr = dr.wrapping_add(l255);
                        *dg = dg.wrapping_add(l255);
                        *db = db.wrapping_add(l255);
                        *da = da.wrapping_add(a_add);
                    },
                );
            }
            self.int_count = self.int_count.wrapping_add(1);
        } else {
            if self.cur_opaque {
                fold_opaque_gray(
                    &self.x_plan,
                    out_wr,
                    pixels,
                    self.cur_rgb.iter_mut().zip(self.next_rgb.iter_mut()),
                    |([cr, cg, cb], [nr, ng, nb]), l| {
                        let l0 = l.wrapping_mul(w0);
                        let l1 = l.wrapping_mul(w1);
                        *cr = cr.wrapping_add(l0);
                        *cg = cg.wrapping_add(l0);
                        *cb = cb.wrapping_add(l0);
                        *nr = l1;
                        *ng = l1;
                        *nb = l1;
                    },
                );
                self.cur_opaque_y = self.cur_opaque_y.wrapping_add(w0);
            } else {
                let cw0 = w0.wrapping_mul(255);
                let a_add = in_wr.wrapping_mul(cw0);
                fold_opaque_gray(
                    &self.x_plan,
                    out_wr,
                    pixels,
                    self.cur_rgb
                        .iter_mut()
                        .zip(self.cur_alpha.iter_mut())
                        .zip(self.next_rgb.iter_mut()),
                    |(([cr, cg, cb], ca), [nr, ng, nb]), l| {
                        let l0 = l.wrapping_mul(cw0);
                        let l1 = l.wrapping_mul(w1);
                        *cr = cr.wrapping_add(l0);
                        *cg = cg.wrapping_add(l0);
                        *cb = cb.wrapping_add(l0);
                        *ca = ca.wrapping_add(a_add);
                        *nr = l1;
                        *ng = l1;
                        *nb = l1;
                    },
                );
            }
            self.next_opaque = true;
            self.next_opaque_y = w1;
        }
        self.advance_row();
    }

    fn push_alpha_rgba_pixels(&mut self, pixels: &[[u8; 4]]) {
        self.promote_current_to_alpha();
        let (w0, w1) = self.y_weights();
        let out_wr = self.out_wr;

        if w1 == 0 {
            fold_alpha_rgba(
                &self.x_plan,
                out_wr,
                pixels,
                self.int_rgb.iter_mut().zip(self.int_alpha.iter_mut()),
                |([dr, dg, db], da), r, g, b, a| {
                    *dr = dr.wrapping_add(r);
                    *dg = dg.wrapping_add(g);
                    *db = db.wrapping_add(b);
                    *da = da.wrapping_add(a);
                },
            );
            self.int_count = self.int_count.wrapping_add(1);
        } else {
            if self.next_alpha.len() != self.out_w {
                self.next_alpha.resize(self.out_w, 0);
            }
            fold_alpha_rgba(
                &self.x_plan,
                out_wr,
                pixels,
                self.cur_rgb
                    .iter_mut()
                    .zip(self.cur_alpha.iter_mut())
                    .zip(self.next_rgb.iter_mut())
                    .zip(self.next_alpha.iter_mut()),
                |((([cr, cg, cb], ca), [nr, ng, nb]), na), r, g, b, a| {
                    *cr = cr.wrapping_add(r.wrapping_mul(w0));
                    *cg = cg.wrapping_add(g.wrapping_mul(w0));
                    *cb = cb.wrapping_add(b.wrapping_mul(w0));
                    *ca = ca.wrapping_add(a.wrapping_mul(w0));
                    *nr = r.wrapping_mul(w1);
                    *ng = g.wrapping_mul(w1);
                    *nb = b.wrapping_mul(w1);
                    *na = a.wrapping_mul(w1);
                },
            );
            self.next_opaque = false;
            self.next_opaque_y = 0;
        }
        self.advance_row();
    }

    #[inline(always)]
    fn cached_div(&mut self, denom: u64) -> FastDiv {
        if self.last_dyn_div.0 == denom {
            self.last_dyn_div.1
        } else {
            let d = FastDiv::new(denom);
            self.last_dyn_div = (denom, d);
            d
        }
    }

    /// Writes `cur_*` (plus `int_* * out_hr`) as the next output row and moves on to `next_*`.
    fn emit(&mut self) {
        if self.out_row >= self.out_h {
            return;
        }
        let channels = if self.alpha { 4usize } else { 3usize };
        let row_bytes = self.out_w.saturating_mul(channels);
        let start = self.out.len();
        self.out.reserve(row_bytes);
        let srgb = self.srgb;

        if self.cur_opaque {
            let y_total = self.cur_opaque_y.wrapping_add(self.int_count.wrapping_mul(self.out_hr));
            if y_total > 0 {
                let out_alpha = if y_total == self.in_hr {
                    255u8
                } else {
                    u8::try_from(
                        y_total.wrapping_mul(255).checked_div(self.in_hr).unwrap_or(0).min(255),
                    )
                    .unwrap_or(255)
                };
                if self.cur_opaque_y == 0 {
                    // Only interior rows contributed: `out_hr` cancels out cleanly.
                    let denom = self.int_count.wrapping_mul(self.in_wr);
                    let div = if self.int_count.wrapping_mul(self.out_hr) == self.in_hr
                        && self.out_hr == 1
                    {
                        self.opaque_div
                    } else {
                        self.cached_div(denom)
                    };
                    let half = denom >> 1;
                    if let Some(row_out) = self.out.spare_capacity_mut().get_mut(..row_bytes) {
                        emit_opaque_single(
                            &mut self.int_rgb,
                            row_out,
                            self.alpha,
                            out_alpha,
                            div,
                            half,
                            srgb,
                        );
                        // SAFETY: `emit_opaque_single` initializes all `out_w * channels` bytes.
                        unsafe { self.out.set_len(start.saturating_add(row_bytes)) };
                    }
                } else if self.int_count == 0 {
                    let denom = y_total.wrapping_mul(self.in_wr);
                    let div = if y_total == self.in_hr {
                        self.opaque_div
                    } else {
                        self.cached_div(denom)
                    };
                    let half = denom >> 1;
                    if let Some(row_out) = self.out.spare_capacity_mut().get_mut(..row_bytes) {
                        emit_opaque_single(
                            &mut self.cur_rgb,
                            row_out,
                            self.alpha,
                            out_alpha,
                            div,
                            half,
                            srgb,
                        );
                        // SAFETY: `emit_opaque_single` initializes all `out_w * channels` bytes.
                        unsafe { self.out.set_len(start.saturating_add(row_bytes)) };
                    }
                } else {
                    let denom = y_total.wrapping_mul(self.in_wr);
                    let div = if y_total == self.in_hr {
                        self.opaque_div
                    } else {
                        self.cached_div(denom)
                    };
                    let half = denom >> 1;
                    if let Some(row_out) = self.out.spare_capacity_mut().get_mut(..row_bytes) {
                        emit_opaque_combined(
                            &mut self.cur_rgb,
                            &mut self.int_rgb,
                            self.out_hr,
                            row_out,
                            self.alpha,
                            out_alpha,
                            div,
                            half,
                            srgb,
                        );
                        // SAFETY: `emit_opaque_combined` initializes all `out_w * channels` bytes.
                        unsafe { self.out.set_len(start.saturating_add(row_bytes)) };
                    }
                }
            } else if let Some(row_out) = self.out.spare_capacity_mut().get_mut(..row_bytes) {
                row_out.fill(MaybeUninit::new(0));
                // SAFETY: all `row_bytes` bytes were zero-initialized above.
                unsafe { self.out.set_len(start.saturating_add(row_bytes)) };
            }
        } else if let Some(row_out) = self.out.spare_capacity_mut().get_mut(..row_bytes) {
            emit_alpha(
                &mut self.cur_rgb,
                &mut self.cur_alpha,
                &mut self.int_rgb,
                &mut self.int_alpha,
                self.int_count > 0,
                self.out_hr,
                self.full_alpha_weight,
                self.full_alpha_div,
                self.total_div,
                row_out,
                self.alpha,
                srgb,
            );
            // SAFETY: `emit_alpha` initializes all `out_w * channels` bytes.
            unsafe { self.out.set_len(start.saturating_add(row_bytes)) };
        }

        std::mem::swap(&mut self.cur_rgb, &mut self.next_rgb);
        if !self.cur_alpha.is_empty() || !self.next_alpha.is_empty() {
            std::mem::swap(&mut self.cur_alpha, &mut self.next_alpha);
        }
        self.cur_opaque = self.next_opaque;
        self.cur_opaque_y = self.next_opaque_y;
        self.int_count = 0;
        self.next_opaque = true;
        self.next_opaque_y = 0;
        self.out_row = self.out_row.wrapping_add(1);
    }

    /// The output pixels; rows never pushed come out transparent black.
    pub fn finish(mut self) -> Vec<u8> {
        while self.out_row < self.out_h {
            self.emit();
        }
        self.out
    }
}

/// `pixels`, `channels` (3 RGB or 4 RGBA) 8-bit sRGB bytes of a `w`x`h` image, scaled
/// down to `out_w`x`out_h` in linear light: RGB out of RGB, RGBA out of RGBA.
pub fn downscale(
    pixels: &[u8],
    channels: usize,
    w: u32,
    h: u32,
    out_w: u32,
    out_h: u32,
) -> Vec<u8> {
    if let Some(fast) = fast_downscale::try_fast_downscale(pixels, channels, w, h, out_w, out_h) {
        return fast;
    }
    let alpha = channels == 4;
    let mut scaler = Downscaler::new(w, h, out_w, out_h, alpha);
    let stride = (w as usize).saturating_mul(channels);
    if stride == 0 {
        return scaler.finish();
    }
    match channels {
        3 => {
            for row in pixels.chunks_exact(stride).take(h as usize) {
                scaler.push_rgb_row(row);
            }
        }
        4 => {
            for row in pixels.chunks_exact(stride).take(h as usize) {
                scaler.push_rgba_row(row);
            }
        }
        1 => {
            for row in pixels.chunks_exact(stride).take(h as usize) {
                scaler.push_gray_row(row);
            }
        }
        2 => {
            for row in pixels.chunks_exact(stride).take(h as usize) {
                scaler.push_gray_alpha_row(row);
            }
        }
        _ => {
            for row in pixels.chunks_exact(stride).take(h as usize) {
                scaler.push_row(row.chunks_exact(channels).map(|_| [0, 0, 0, 0]));
            }
        }
    }
    scaler.finish()
}

/// The size of a `w`x`h` image scaled to fit `max_edge` on its long side, never up.
pub fn fit(w: u32, h: u32, max_edge: u32) -> (u32, u32) {
    let scale = (f64::from(max_edge) / f64::from(w.max(h).max(1))).min(1.0);
    let side = |v: u32| {
        u32::try_from(f64_trunc_u64((f64::from(v) * scale).round())).unwrap_or(u32::MAX).max(1)
    };
    (side(w), side(h))
}

#[cfg(test)]
mod tests;
