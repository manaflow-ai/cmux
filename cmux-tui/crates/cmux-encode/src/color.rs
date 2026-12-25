//! The colour of a stream, end to end: what [`crate::bgrx_rect_to_i420`] writes, how every
//! encoder tags it in the H.264 VUI, and how a viewer reads the tag back from the SPS and
//! converts the decoded picture to RGB with the same matrix and range.
//!
//! Captured screens are sRGB. Hosts convert them with the BT.709 matrix in video range (what
//! ScreenCaptureKit hands the Mac host and what decoders assume for an untagged HD stream) and
//! tag primaries BT.709, transfer IEC 61966-2-1 (sRGB) and matrix BT.709, so a colour-managed
//! viewer neither shifts hue nor applies a camera gamma to screen pixels.

use std::borrow::Cow;

/// The VUI colour fields of an SPS (H.264 E.2.1; ITU-T H.273 code points). A stream without
/// `video_signal_type` reads as video range with every code point 2 (unspecified).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Vui {
    pub primaries: u8,
    pub transfer: u8,
    pub matrix: u8,
    pub full_range: bool,
}

/// H.273 code points the hosts use.
pub const PRIMARIES_BT709: u8 = 1;
pub const UNSPECIFIED: u8 = 2;
pub const TRANSFER_SRGB: u8 = 13;
pub const MATRIX_BT709: u8 = 1;
pub const MATRIX_BT470BG: u8 = 5;
pub const MATRIX_SMPTE170M: u8 = 6;

/// What [`crate::bgrx_rect_to_i420`] produces from a captured sRGB screen, and what every
/// encoder of those pictures writes into its SPS.
pub const SCREEN: Vui = Vui {
    primaries: PRIMARIES_BT709,
    transfer: TRANSFER_SRGB,
    matrix: MATRIX_BT709,
    full_range: false,
};

/// A stream with no colour description.
pub const UNTAGGED: Vui =
    Vui { primaries: UNSPECIFIED, transfer: UNSPECIFIED, matrix: UNSPECIFIED, full_range: false };

/// A YCbCr to RGB matrix.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Matrix {
    Bt601,
    Bt709,
}

/// How a viewer turns a decoded picture back into RGB.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Yuv {
    pub matrix: Matrix,
    pub full_range: bool,
}

impl Yuv {
    /// What the hosts send ([`SCREEN`]).
    pub const SCREEN: Yuv = Yuv { matrix: Matrix::Bt709, full_range: false };
}

impl Default for Yuv {
    fn default() -> Self {
        Self::SCREEN
    }
}

impl Vui {
    /// The conversion this tag asks for. An unspecified matrix is BT.601: every cmux host that
    /// sent untagged streams (OpenH264, VAAPI and Media Foundation before they tagged) converted
    /// with BT.601; the Mac host has always tagged BT.709.
    pub fn yuv(&self) -> Yuv {
        let matrix = match self.matrix {
            MATRIX_BT709 => Matrix::Bt709,
            _ => Matrix::Bt601,
        };
        Yuv { matrix, full_range: self.full_range }
    }
}

/// The colour fields of the first SPS in an Annex-B access unit, or `None` when it has no SPS
/// (or one this parser cannot read).
pub fn sps_vui(au: &[u8]) -> Option<Vui> {
    crate::annexb_nals(au).find(|n| n.first().is_some_and(|b| b & 0x1f == 7)).and_then(parse_sps)
}

/// Parses an SPS NAL unit (header byte included) as far as its VUI colour fields.
pub fn parse_sps(nal: &[u8]) -> Option<Vui> {
    let rbsp = unescape(nal.get(1..)?);
    let mut r = Bits { data: &rbsp, pos: 0 };
    let profile = r.u(8)?;
    r.u(16)?; // constraint flags, level_idc
    r.ue()?; // seq_parameter_set_id
    if matches!(profile, 100 | 110 | 122 | 244 | 44 | 83 | 86 | 118 | 128 | 138 | 139 | 134 | 135) {
        if r.ue()? == 3 {
            r.u(1)?; // separate_colour_plane_flag
        }
        r.ue()?;
        r.ue()?;
        r.u(1)?;
        if r.u(1)? == 1 {
            for i in 0..8 {
                if r.u(1)? == 1 {
                    let size = if i < 6 { 16 } else { 64 };
                    let (mut last, mut next) = (8i64, 8i64);
                    for _ in 0..size {
                        if next != 0 {
                            next = (last + r.se()? + 256) % 256;
                        }
                        last = if next == 0 { last } else { next };
                    }
                }
            }
        }
    }
    r.ue()?; // log2_max_frame_num_minus4
    match r.ue()? {
        0 => {
            r.ue()?;
        }
        1 => {
            r.u(1)?;
            r.se()?;
            r.se()?;
            for _ in 0..r.ue()? {
                r.se()?;
            }
        }
        _ => {}
    }
    r.ue()?; // max_num_ref_frames
    r.u(1)?; // gaps_in_frame_num_value_allowed_flag
    r.ue()?;
    r.ue()?;
    if r.u(1)? == 0 {
        r.u(1)?; // mb_adaptive_frame_field_flag
    }
    r.u(1)?; // direct_8x8_inference_flag
    if r.u(1)? == 1 {
        for _ in 0..4 {
            r.ue()?;
        }
    }
    if r.u(1)? == 0 {
        return Some(UNTAGGED);
    }
    if r.u(1)? == 1 && r.u(8)? == 255 {
        r.u(32)?; // sar_width, sar_height
    }
    if r.u(1)? == 1 {
        r.u(1)?; // overscan_appropriate_flag
    }
    if r.u(1)? == 0 {
        return Some(UNTAGGED);
    }
    r.u(3)?; // video_format
    let full_range = r.u(1)? == 1;
    if r.u(1)? == 0 {
        return Some(Vui { full_range, ..UNTAGGED });
    }
    let (primaries, transfer, matrix) = (r.u(8)? as u8, r.u(8)? as u8, r.u(8)? as u8);
    Some(Vui { primaries, transfer, matrix, full_range })
}

/// Drops the emulation-prevention bytes (00 00 03 -> 00 00).
fn unescape(data: &[u8]) -> Cow<'_, [u8]> {
    if !data.windows(3).any(|w| w == [0, 0, 3]) {
        return Cow::Borrowed(data);
    }
    let mut out = Vec::with_capacity(data.len());
    let mut zeros = 0;
    for &b in data {
        if zeros >= 2 && b == 3 {
            zeros = 0;
            continue;
        }
        zeros = if b == 0 { zeros + 1 } else { 0 };
        out.push(b);
    }
    Cow::Owned(out)
}

struct Bits<'a> {
    data: &'a [u8],
    pos: usize,
}

impl Bits<'_> {
    fn u(&mut self, n: u32) -> Option<u32> {
        let mut v = 0u32;
        for _ in 0..n {
            let byte = *self.data.get(self.pos / 8)?;
            v = (v << 1) | u32::from((byte >> (7 - self.pos % 8)) & 1);
            self.pos += 1;
        }
        Some(v)
    }

    fn ue(&mut self) -> Option<u32> {
        let mut zeros = 0;
        while self.u(1)? == 0 {
            zeros += 1;
            if zeros > 31 {
                return None;
            }
        }
        Some((1u32 << zeros) - 1 + self.u(zeros)?)
    }

    fn se(&mut self) -> Option<i64> {
        let k = i64::from(self.ue()?);
        Some(if k % 2 == 1 { (k + 1) / 2 } else { -(k / 2) })
    }
}

/// 16-bit fixed point coefficients: luma scale, Cr to R, Cb to G, Cr to G, Cb to B.
const fn coefficients(yuv: Yuv) -> (i32, i32, i32, i32, i32) {
    match (yuv.matrix, yuv.full_range) {
        (Matrix::Bt601, false) => (76309, 104597, 25675, 53279, 132201),
        (Matrix::Bt601, true) => (65536, 91881, 22553, 46802, 116130),
        (Matrix::Bt709, false) => (76309, 117489, 13975, 34925, 138438),
        (Matrix::Bt709, true) => (65536, 103206, 12276, 30679, 121609),
    }
}

/// A 16.16 fixed-point value as an 8-bit code, clamped.
#[inline(always)]
fn code(v: i32) -> u8 {
    (v >> 16).clamp(0, 255) as u8
}

#[inline(always)]
fn write_px(dst: &mut [u8], c: i32, b_uv: i32, g_uv: i32, r_uv: i32) {
    if let [b, g, r, x] = dst {
        *b = code(c + b_uv);
        *g = code(c + g_uv);
        *r = code(c + r_uv);
        *x = 0;
    }
}

#[inline(always)]
#[allow(clippy::too_many_arguments)]
fn convert_row_fast(
    yr: &[u8],
    ur: &[u8],
    vr: &[u8],
    out_row: &mut [u8],
    y0: i32,
    ky: i32,
    rv: i32,
    gu: i32,
    gv: i32,
    bu: i32,
) {
    let mut y_pairs = yr.chunks_exact(2);
    let mut o_pairs = out_row.chunks_exact_mut(8);
    for (((yp, op), &cb), &cr) in y_pairs.by_ref().zip(o_pairs.by_ref()).zip(ur).zip(vr) {
        let &[l0, l1] = yp else { continue };
        let [b0, g0, r0, x0, b1, g1, r1, x1] = op else { continue };
        let d = i32::from(cb) - 128;
        let e = i32::from(cr) - 128;
        let b_uv = bu * d;
        let g_uv = -gu * d - gv * e;
        let r_uv = rv * e;
        let c0 = (i32::from(l0) - y0) * ky + 32768;
        let c1 = (i32::from(l1) - y0) * ky + 32768;
        *b0 = code(c0 + b_uv);
        *g0 = code(c0 + g_uv);
        *r0 = code(c0 + r_uv);
        *x0 = 0;
        *b1 = code(c1 + b_uv);
        *g1 = code(c1 + g_uv);
        *r1 = code(c1 + r_uv);
        *x1 = 0;
    }
    if let (Some(&l), Some(&cb), Some(&cr)) =
        (y_pairs.remainder().first(), ur.get(yr.len() / 2), vr.get(yr.len() / 2))
    {
        let d = i32::from(cb) - 128;
        let e = i32::from(cr) - 128;
        let c = (i32::from(l) - y0) * ky + 32768;
        write_px(o_pairs.into_remainder(), c, bu * d, -gu * d - gv * e, rv * e);
    }
}

#[allow(clippy::too_many_arguments)]
fn convert_band_fast(
    y0r: &[u8],
    y1r: &[u8],
    ur: &[u8],
    vr: &[u8],
    o0: &mut [u8],
    o1: &mut [u8],
    y0: i32,
    ky: i32,
    rv: i32,
    gu: i32,
    gv: i32,
    bu: i32,
) {
    let mut y0_pairs = y0r.chunks_exact(2);
    let mut y1_pairs = y1r.chunks_exact(2);
    let mut o0_pairs = o0.chunks_exact_mut(8);
    let mut o1_pairs = o1.chunks_exact_mut(8);

    // Compute chroma terms once per 2x2 block (4x fewer chroma loads and multiplies)
    // with zero inner-loop bounds checks so LLVM vectorizes cleanly.
    for ((((yp0, yp1), (op0, op1)), &cb), &cr) in y0_pairs
        .by_ref()
        .zip(y1_pairs.by_ref())
        .zip(o0_pairs.by_ref().zip(o1_pairs.by_ref()))
        .zip(ur)
        .zip(vr)
    {
        let &[l00, l01] = yp0 else { continue };
        let &[l10, l11] = yp1 else { continue };
        let [b00, g00, r00, x00, b01, g01, r01, x01] = op0 else { continue };
        let [b10, g10, r10, x10, b11, g11, r11, x11] = op1 else { continue };
        let d = i32::from(cb) - 128;
        let e = i32::from(cr) - 128;
        let b_uv = bu * d;
        let g_uv = -gu * d - gv * e;
        let r_uv = rv * e;

        let c00 = (i32::from(l00) - y0) * ky + 32768;
        let c01 = (i32::from(l01) - y0) * ky + 32768;
        let c10 = (i32::from(l10) - y0) * ky + 32768;
        let c11 = (i32::from(l11) - y0) * ky + 32768;

        *b00 = code(c00 + b_uv);
        *g00 = code(c00 + g_uv);
        *r00 = code(c00 + r_uv);
        *x00 = 0;

        *b01 = code(c01 + b_uv);
        *g01 = code(c01 + g_uv);
        *r01 = code(c01 + r_uv);
        *x01 = 0;

        *b10 = code(c10 + b_uv);
        *g10 = code(c10 + g_uv);
        *r10 = code(c10 + r_uv);
        *x10 = 0;

        *b11 = code(c11 + b_uv);
        *g11 = code(c11 + g_uv);
        *r11 = code(c11 + r_uv);
        *x11 = 0;
    }

    if let (Some(&l0), Some(&l1), Some(&cb), Some(&cr)) = (
        y0_pairs.remainder().first(),
        y1_pairs.remainder().first(),
        ur.get(y0r.len() / 2),
        vr.get(y0r.len() / 2),
    ) {
        let d = i32::from(cb) - 128;
        let e = i32::from(cr) - 128;
        let b_uv = bu * d;
        let g_uv = -gu * d - gv * e;
        let r_uv = rv * e;
        write_px(o0_pairs.into_remainder(), (i32::from(l0) - y0) * ky + 32768, b_uv, g_uv, r_uv);
        write_px(o1_pairs.into_remainder(), (i32::from(l1) - y0) * ky + 32768, b_uv, g_uv, r_uv);
    }
}

#[allow(clippy::too_many_arguments)]
fn convert_row_checked(
    y: &[u8],
    u: &[u8],
    v: &[u8],
    strides: (usize, usize, usize),
    w: usize,
    row: usize,
    o: &mut [u8],
    y0: i32,
    ky: i32,
    rv: i32,
    gu: i32,
    gv: i32,
    bu: i32,
) -> bool {
    let (Some(yr), Some(ur), Some(vr)) = (
        y.get(row * strides.0..).and_then(|r| r.get(..w)),
        u.get((row / 2) * strides.1..),
        v.get((row / 2) * strides.2..),
    ) else {
        return false;
    };
    for (col, (px, &luma)) in o.chunks_exact_mut(4).zip(yr).enumerate() {
        let (Some(&cb), Some(&cr)) = (ur.get(col / 2), vr.get(col / 2)) else {
            return false;
        };
        let c = (i32::from(luma) - y0) * ky + 32768;
        let d = i32::from(cb) - 128;
        let e = i32::from(cr) - 128;
        write_px(px, c, bu * d, -gu * d - gv * e, rv * e);
    }
    true
}

/// Planar 4:2:0 to BGRX with `yuv`'s matrix and range (integer math, rounded), `w` x `h`
/// pixels; `strides` are the Y, U and V row strides; `out` holds `w * h * 4` bytes.
#[allow(clippy::too_many_arguments)]
pub fn i420_to_bgrx(
    y: &[u8],
    u: &[u8],
    v: &[u8],
    strides: (usize, usize, usize),
    w: usize,
    h: usize,
    yuv: Yuv,
    out: &mut [u8],
) {
    if w == 0 || h == 0 {
        return;
    }
    let (ky, rv, gu, gv, bu) = coefficients(yuv);
    let y0 = if yuv.full_range { 0 } else { 16 };
    let row_bytes = w * 4;
    let chroma_w = w.div_ceil(2);
    let bands = h / 2;
    let mut band_iter = out.chunks_exact_mut(row_bytes * 2);

    // Process 2 rows at a time sharing each chroma row; a truncated plane falls back to
    // pixel-by-pixel checked conversion and stops at the exact same pixel.
    for band in 0..bands {
        let Some(band_out) = band_iter.next() else {
            return;
        };
        let row0 = band * 2;
        let row1 = row0 + 1;
        let (o0, o1) = band_out.split_at_mut(row_bytes);
        if let (Some(y0r), Some(y1r), Some(ur), Some(vr)) = (
            y.get(row0 * strides.0..).and_then(|r| r.get(..w)),
            y.get(row1 * strides.0..).and_then(|r| r.get(..w)),
            u.get(band * strides.1..).and_then(|r| r.get(..chroma_w)),
            v.get(band * strides.2..).and_then(|r| r.get(..chroma_w)),
        ) {
            convert_band_fast(y0r, y1r, ur, vr, o0, o1, y0, ky, rv, gu, gv, bu);
        } else {
            if !convert_row_checked(y, u, v, strides, w, row0, o0, y0, ky, rv, gu, gv, bu) {
                return;
            }
            if !convert_row_checked(y, u, v, strides, w, row1, o1, y0, ky, rv, gu, gv, bu) {
                return;
            }
        }
    }

    if h % 2 == 1 {
        let row = h - 1;
        let Some(o_last) = band_iter.into_remainder().get_mut(..row_bytes) else {
            return;
        };
        if let (Some(yr), Some(ur), Some(vr)) = (
            y.get(row * strides.0..).and_then(|r| r.get(..w)),
            u.get((row / 2) * strides.1..).and_then(|r| r.get(..chroma_w)),
            v.get((row / 2) * strides.2..).and_then(|r| r.get(..chroma_w)),
        ) {
            convert_row_fast(yr, ur, vr, o_last, y0, ky, rv, gu, gv, bu);
        } else {
            let _ = convert_row_checked(y, u, v, strides, w, row, o_last, y0, ky, rv, gu, gv, bu);
        }
    }
}

#[cfg(test)]
#[path = "color_tests.rs"]
mod tests;
