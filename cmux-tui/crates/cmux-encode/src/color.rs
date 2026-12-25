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

/// Drops emulation-prevention bytes (`00 00 03 -> 00 00`). Borrows directly without allocating
/// when the NAL contains no `00 00 03` sequence (the common case for SPS).
fn unescape(data: &[u8]) -> Cow<'_, [u8]> {
    let first_epb = data.windows(3).position(|w| w == [0, 0, 3]);
    let Some(first) = first_epb else {
        return Cow::Borrowed(data);
    };
    let mut out = Vec::with_capacity(data.len().saturating_sub(1));
    if let Some(prefix) = data.get(..first + 2) {
        out.extend_from_slice(prefix);
    }
    let mut zeros = 0u32;
    for &b in data.get(first + 3..).unwrap_or(&[]) {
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
    #[inline]
    fn u(&mut self, mut n: u32) -> Option<u32> {
        let mut v = 0u32;
        while n > 0 {
            let byte = *self.data.get(self.pos >> 3)?;
            let bit_off = (self.pos & 7) as u32;
            let avail = 8 - bit_off;
            let take = n.min(avail);
            let shift = avail - take;
            let mask = (1u32 << take) - 1;
            v = (v << take) | ((u32::from(byte) >> shift) & mask);
            self.pos += take as usize;
            n -= take;
        }
        Some(v)
    }

    #[inline]
    fn ue(&mut self) -> Option<u32> {
        let mut zeros = 0u32;
        while self.u(1)? == 0 {
            zeros += 1;
            if zeros > 31 {
                return None;
            }
        }
        Some((1u32 << zeros) - 1 + self.u(zeros)?)
    }

    #[inline]
    fn se(&mut self) -> Option<i64> {
        let k = i64::from(self.ue()?);
        Some(if k % 2 == 1 { (k + 1) / 2 } else { -(k / 2) })
    }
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
    match (yuv.matrix, yuv.full_range) {
        (Matrix::Bt601, false) => {
            i420_to_bgrx_impl::<76309, 16, 104597, 25675, 53279, 132201>(
                y, u, v, strides, w, h, out,
            );
        }
        (Matrix::Bt601, true) => {
            i420_to_bgrx_impl::<65536, 0, 91881, 22553, 46802, 116130>(y, u, v, strides, w, h, out);
        }
        (Matrix::Bt709, false) => {
            i420_to_bgrx_impl::<76309, 16, 117489, 13975, 34925, 138438>(
                y, u, v, strides, w, h, out,
            );
        }
        (Matrix::Bt709, true) => {
            i420_to_bgrx_impl::<65536, 0, 103206, 12276, 30679, 121609>(
                y, u, v, strides, w, h, out,
            );
        }
    }
}

/// Branchless 16.16 fixed-point to 8-bit saturating clamp: exact for every `x = v >> 16` in
/// `[-32768, 32767]` (actual YUV range is `[-289, +568]`), zero `Ord::clamp` panic overhead
/// even under `opt-level = "z"`.
#[inline(always)]
fn code(v: i32) -> u8 {
    let x = v >> 16;
    let x = x & !(x >> 31);
    let over = (255 - x) >> 31;
    (x | over) as u8
}

#[allow(clippy::too_many_arguments)]
fn i420_to_bgrx_impl<
    const KY: i32,
    const Y0: i32,
    const RV: i32,
    const GU: i32,
    const GV: i32,
    const BU: i32,
>(
    y: &[u8],
    u: &[u8],
    v: &[u8],
    strides: (usize, usize, usize),
    w: usize,
    h: usize,
    out: &mut [u8],
) {
    let row_bytes = w * 4;
    let cw = w.div_ceil(2);
    let mut rows_out = out.chunks_exact_mut(row_bytes).take(h);
    let mut row = 0usize;

    while let Some(o0) = rows_out.next() {
        let Some(ur) = u.get((row / 2).saturating_mul(strides.1)..) else {
            return;
        };
        let Some(vr) = v.get((row / 2).saturating_mul(strides.2)..) else {
            return;
        };
        let Some(yr0) = y.get(row.saturating_mul(strides.0)..).and_then(|r| r.get(..w)) else {
            return;
        };

        // Fast path: full row pair sharing one chroma row (`row` is even and `row + 1 < h`).
        if let (Some(ur_c), Some(vr_c)) = (ur.get(..cw), vr.get(..cw)) {
            if let Some(o1) = rows_out.next() {
                if let Some(yr1) =
                    y.get((row + 1).saturating_mul(strides.0)..).and_then(|r| r.get(..w))
                {
                    convert_row_pair::<KY, Y0, RV, GU, GV, BU>(yr0, yr1, ur_c, vr_c, o0, o1);
                    row += 2;
                    continue;
                }
                // Second row's Y plane was truncated: convert row 0 cleanly, then stop.
                convert_row::<KY, Y0, RV, GU, GV, BU>(yr0, ur_c, vr_c, o0);
                return;
            }
            // Last odd row of an odd-height frame.
            convert_row::<KY, Y0, RV, GU, GV, BU>(yr0, ur_c, vr_c, o0);
            return;
        }

        // Truncated chroma plane fallback: match exact pixel-by-pixel early stop.
        for (col, (px, &luma)) in o0.chunks_exact_mut(4).zip(yr0).enumerate() {
            let (Some(&cb), Some(&cr)) = (ur.get(col / 2), vr.get(col / 2)) else {
                return;
            };
            let c = (i32::from(luma) - Y0) * KY + 32768;
            let d = i32::from(cb) - 128;
            let e = i32::from(cr) - 128;
            px.copy_from_slice(&[code(c + BU * d), code(c - GU * d - GV * e), code(c + RV * e), 0]);
        }
        row += 1;
    }
}

/// Converts a pair of luma rows sharing one chroma row in a single register-only pass:
/// chroma products are computed once per 2x2 pixel block (4x fewer chroma multiplies),
/// with zero per-pixel bounds checks and branchless saturation.
#[inline]
fn convert_row_pair<
    const KY: i32,
    const Y0: i32,
    const RV: i32,
    const GU: i32,
    const GV: i32,
    const BU: i32,
>(
    y0: &[u8],
    y1: &[u8],
    ur: &[u8],
    vr: &[u8],
    o0: &mut [u8],
    o1: &mut [u8],
) {
    let (y0_pairs, y0_odd) = y0.as_chunks::<2>();
    let (y1_pairs, y1_odd) = y1.as_chunks::<2>();
    let (o0_pairs, o0_odd) = o0.as_chunks_mut::<8>();
    let (o1_pairs, o1_odd) = o1.as_chunks_mut::<8>();

    for (((((&[y0a, y0b], &[y1a, y1b]), &cb), &cr), dst0), dst1) in
        y0_pairs.iter().zip(y1_pairs).zip(ur).zip(vr).zip(o0_pairs).zip(o1_pairs)
    {
        let d = i32::from(cb) - 128;
        let e = i32::from(cr) - 128;
        let bc = BU * d;
        let gc = -(GU * d + GV * e);
        let rc = RV * e;

        let c0a = i32::from(y0a) * KY + (32768 - Y0 * KY);
        let c0b = i32::from(y0b) * KY + (32768 - Y0 * KY);
        *dst0 = [
            code(c0a + bc),
            code(c0a + gc),
            code(c0a + rc),
            0,
            code(c0b + bc),
            code(c0b + gc),
            code(c0b + rc),
            0,
        ];

        let c1a = i32::from(y1a) * KY + (32768 - Y0 * KY);
        let c1b = i32::from(y1b) * KY + (32768 - Y0 * KY);
        *dst1 = [
            code(c1a + bc),
            code(c1a + gc),
            code(c1a + rc),
            0,
            code(c1b + bc),
            code(c1b + gc),
            code(c1b + rc),
            0,
        ];
    }

    if let (Some(&y0a), Some(&y1a), Some(&cb), Some(&cr), Some(dst0), Some(dst1)) = (
        y0_odd.first(),
        y1_odd.first(),
        ur.get(y0_pairs.len()),
        vr.get(y0_pairs.len()),
        o0_odd.get_mut(..4),
        o1_odd.get_mut(..4),
    ) {
        let d = i32::from(cb) - 128;
        let e = i32::from(cr) - 128;
        let bc = BU * d;
        let gc = -(GU * d + GV * e);
        let rc = RV * e;
        let c0 = (i32::from(y0a) - Y0) * KY + 32768;
        let c1 = (i32::from(y1a) - Y0) * KY + 32768;
        dst0.copy_from_slice(&[code(c0 + bc), code(c0 + gc), code(c0 + rc), 0]);
        dst1.copy_from_slice(&[code(c1 + bc), code(c1 + gc), code(c1 + rc), 0]);
    }
}

#[inline]
fn convert_row<
    const KY: i32,
    const Y0: i32,
    const RV: i32,
    const GU: i32,
    const GV: i32,
    const BU: i32,
>(
    yr: &[u8],
    ur: &[u8],
    vr: &[u8],
    out: &mut [u8],
) {
    let (y_pairs, y_odd) = yr.as_chunks::<2>();
    let (o_pairs, o_odd) = out.as_chunks_mut::<8>();
    for (((&[ya, yb], &cb), &cr), dst) in y_pairs.iter().zip(ur).zip(vr).zip(o_pairs) {
        let d = i32::from(cb) - 128;
        let e = i32::from(cr) - 128;
        let bc = BU * d;
        let gc = -(GU * d + GV * e);
        let rc = RV * e;
        let ca = (i32::from(ya) - Y0) * KY + 32768;
        let cb_l = (i32::from(yb) - Y0) * KY + 32768;
        *dst = [
            code(ca + bc),
            code(ca + gc),
            code(ca + rc),
            0,
            code(cb_l + bc),
            code(cb_l + gc),
            code(cb_l + rc),
            0,
        ];
    }

    if let (Some(&ya), Some(&cb), Some(&cr), Some(dst)) =
        (y_odd.first(), ur.get(y_pairs.len()), vr.get(y_pairs.len()), o_odd.get_mut(..4))
    {
        let d = i32::from(cb) - 128;
        let e = i32::from(cr) - 128;
        let c = (i32::from(ya) - Y0) * KY + 32768;
        dst.copy_from_slice(&[code(c + BU * d), code(c - GU * d - GV * e), code(c + RV * e), 0]);
    }
}

#[cfg(test)]
#[path = "color_tests.rs"]
mod tests;
