use super::*;
use crate::{I420, bgrx_rect_to_i420};

#[derive(Default)]
struct W(Vec<bool>);
impl W {
    fn put(&mut self, v: u32, n: u32) {
        (0..n).rev().for_each(|i| self.0.push((v >> i) & 1 == 1));
    }
    fn ue(&mut self, v: u32) {
        let bits = 32 - (v + 1).leading_zeros();
        self.put(0, bits - 1);
        self.put(v + 1, bits);
    }
    fn nal(&self) -> Vec<u8> {
        let mut bits = self.0.clone();
        bits.push(true);
        while !bits.len().is_multiple_of(8) {
            bits.push(false);
        }
        let mut out = vec![0x67];
        out.extend(bits.chunks(8).map(|c| c.iter().fold(0u8, |a, &b| (a << 1) | u8::from(b))));
        out
    }
}

fn sps(high: bool, vui: Option<Option<Vui>>) -> Vec<u8> {
    let mut w = W::default();
    w.put(if high { 100 } else { 66 }, 8);
    w.put(0xc0, 8);
    w.put(31, 8);
    w.ue(0);
    if high {
        w.ue(1);
        w.ue(0);
        w.ue(0);
        w.put(0, 1);
        w.put(0, 1);
    }
    w.ue(0);
    w.ue(2);
    w.ue(1);
    w.put(0, 1);
    w.ue(79);
    w.ue(44);
    w.put(1, 1);
    w.put(1, 1);
    w.put(0, 1);
    let Some(signal) = vui else {
        w.put(0, 1);
        return w.nal();
    };
    w.put(1, 1);
    w.put(0, 1);
    w.put(0, 1);
    match signal {
        None => w.put(0, 1),
        Some(c) => {
            w.put(1, 1);
            w.put(5, 3);
            w.put(u32::from(c.full_range), 1);
            w.put(1, 1);
            w.put(c.primaries.into(), 8);
            w.put(c.transfer.into(), 8);
            w.put(c.matrix.into(), 8);
        }
    }
    w.put(0, 6);
    w.nal()
}

#[test]
fn the_sps_colour_fields_read_back() {
    for high in [false, true] {
        assert_eq!(parse_sps(&sps(high, None)), Some(UNTAGGED));
        assert_eq!(parse_sps(&sps(high, Some(None))), Some(UNTAGGED));
        assert_eq!(parse_sps(&sps(high, Some(Some(SCREEN)))), Some(SCREEN));
        let full = Vui { full_range: true, matrix: MATRIX_SMPTE170M, ..SCREEN };
        assert_eq!(parse_sps(&sps(high, Some(Some(full)))), Some(full));
    }
    let mut au = vec![0, 0, 0, 1];
    au.extend(sps(false, Some(Some(SCREEN))));
    au.extend([0, 0, 0, 1, 0x68, 0xce, 0x3c, 0x80]);
    assert_eq!(sps_vui(&au), Some(SCREEN));
    assert_eq!(sps_vui(&[0, 0, 0, 1, 0x65, 0x88]), None);
}

#[test]
fn untagged_means_bt601_and_bt709_is_honored() {
    assert_eq!(UNTAGGED.yuv(), Yuv { matrix: Matrix::Bt601, full_range: false });
    assert_eq!(SCREEN.yuv(), Yuv::SCREEN);
}

/// The host's conversion and the viewer's are inverses: a flat patch of every primary,
/// secondary and grey comes back within 2 of the source on each channel.
#[test]
fn the_host_conversion_round_trips_through_the_viewer_conversion() {
    let colors: [[u8; 3]; 9] = [
        [0, 0, 0],
        [16, 16, 16],
        [128, 128, 128],
        [255, 255, 255],
        [255, 0, 0],
        [0, 255, 0],
        [0, 0, 255],
        [0, 128, 128],
        [255, 255, 0],
    ];
    for rgb in colors {
        let src: Vec<u8> = (0..16).flat_map(|_| [rgb[2], rgb[1], rgb[0], 0]).collect();
        let mut pic = I420::new(4, 4);
        bgrx_rect_to_i420(&src, &mut pic, 0, 0, 4, 4, 1);
        let mut out = vec![0; 64];
        i420_to_bgrx(&pic.y, &pic.u, &pic.v, (4, 2, 2), 4, 4, SCREEN.yuv(), &mut out);
        for (a, b) in out.iter().zip(&src) {
            assert!(a.abs_diff(*b) <= 2, "{rgb:?}: {:?}", &out[..4]);
        }
    }
}

/// Exact scalar reference oracle matching the original `i420_to_bgrx` specification.
#[allow(clippy::too_many_arguments)]
fn i420_to_bgrx_oracle(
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
    let (ky, rv, gu, gv, bu) = match (yuv.matrix, yuv.full_range) {
        (Matrix::Bt601, false) => (76309, 104597, 25675, 53279, 132201),
        (Matrix::Bt601, true) => (65536, 91881, 22553, 46802, 116130),
        (Matrix::Bt709, false) => (76309, 117489, 13975, 34925, 138438),
        (Matrix::Bt709, true) => (65536, 103206, 12276, 30679, 121609),
    };
    let y0 = if yuv.full_range { 0 } else { 16 };
    let clamp = |val: i32| u8::try_from((val >> 16).clamp(0, 255)).unwrap_or(u8::MAX);
    for (row, o) in out.chunks_exact_mut(w * 4).take(h).enumerate() {
        let (Some(yr), Some(ur), Some(vr)) = (
            y.get(row * strides.0..).and_then(|r| r.get(..w)),
            u.get((row / 2) * strides.1..),
            v.get((row / 2) * strides.2..),
        ) else {
            return;
        };
        for (col, (px, &luma)) in o.chunks_exact_mut(4).zip(yr).enumerate() {
            let (Some(&cb), Some(&cr)) = (ur.get(col / 2), vr.get(col / 2)) else {
                return;
            };
            let c = (i32::from(luma) - y0) * ky + 32768;
            let d = i32::from(cb) - 128;
            let e = i32::from(cr) - 128;
            px.copy_from_slice(&[
                clamp(c + bu * d),
                clamp(c - gu * d - gv * e),
                clamp(c + rv * e),
                0,
            ]);
        }
    }
}

#[test]
fn i420_to_bgrx_bit_exact_across_all_matrices_dims_and_strides() {
    let modes = [
        Yuv { matrix: Matrix::Bt601, full_range: false },
        Yuv { matrix: Matrix::Bt601, full_range: true },
        Yuv { matrix: Matrix::Bt709, full_range: false },
        Yuv { matrix: Matrix::Bt709, full_range: true },
    ];
    let dims: [(usize, usize); 11] = [
        (0, 0),
        (1, 1),
        (1, 3),
        (2, 1),
        (3, 2),
        (3, 3),
        (7, 5),
        (15, 4),
        (16, 4),
        (17, 5),
        (33, 19),
    ];
    for yuv in modes {
        for (w, h) in dims {
            let (sy, su, sv) = (w + 7, w.div_ceil(2) + 5, w.div_ceil(2) + 3);
            let y: Vec<u8> = (0..sy * h.max(1)).map(|i| ((i * 73 + 19) & 0xff) as u8).collect();
            let u: Vec<u8> =
                (0..su * h.div_ceil(2).max(1)).map(|i| ((i * 131 + 7) & 0xff) as u8).collect();
            let v: Vec<u8> =
                (0..sv * h.div_ceil(2).max(1)).map(|i| ((i * 197 + 211) & 0xff) as u8).collect();
            let mut got = vec![0xaa; w * h * 4];
            let mut want = vec![0xaa; w * h * 4];
            i420_to_bgrx(&y, &u, &v, (sy, su, sv), w, h, yuv, &mut got);
            i420_to_bgrx_oracle(&y, &u, &v, (sy, su, sv), w, h, yuv, &mut want);
            assert_eq!(got, want, "mismatch for {yuv:?} {w}x{h}");
        }
    }
}

#[test]
fn i420_to_bgrx_bit_exact_extreme_clamping_and_truncation() {
    // Sweep all 256 Y values against extreme/boundary U and V values to test underflow & overflow clamp.
    let chroma_pts: [u8; 10] = [0, 1, 16, 64, 127, 128, 129, 192, 240, 255];
    let w = 256usize;
    let h = 2usize;
    let y: Vec<u8> = (0..512).map(|i| (i & 0xff) as u8).collect();
    for matrix in [Matrix::Bt601, Matrix::Bt709] {
        for full_range in [false, true] {
            let yuv = Yuv { matrix, full_range };
            for &cb in &chroma_pts {
                for &cr in &chroma_pts {
                    let u = vec![cb; w / 2];
                    let v = vec![cr; w / 2];
                    let mut got = vec![0x55; w * h * 4];
                    let mut want = vec![0x55; w * h * 4];
                    i420_to_bgrx(&y, &u, &v, (w, w / 2, w / 2), w, h, yuv, &mut got);
                    i420_to_bgrx_oracle(&y, &u, &v, (w, w / 2, w / 2), w, h, yuv, &mut want);
                    assert_eq!(got, want, "{yuv:?} cb={cb} cr={cr}");
                }
            }
        }
    }

    // Truncated Y, U, V, and out planes must match exact early-stop behavior with zero panics.
    let (w, h) = (18usize, 6usize);
    let y_full: Vec<u8> = (0..w * h).map(|i| (i * 29) as u8).collect();
    let u_full: Vec<u8> = (0..(w / 2) * (h / 2)).map(|i| (i * 53) as u8).collect();
    let v_full: Vec<u8> = (0..(w / 2) * (h / 2)).map(|i| (i * 97) as u8).collect();
    for y_len in [0, 10, w, w + 5, w * 3 + 2] {
        for u_len in [0, 4, w / 2, w / 2 + 3] {
            let mut got = vec![0xcc; w * h * 4];
            let mut want = vec![0xcc; w * h * 4];
            i420_to_bgrx(
                y_full.get(..y_len).unwrap_or(&y_full),
                u_full.get(..u_len).unwrap_or(&u_full),
                &v_full,
                (w, w / 2, w / 2),
                w,
                h,
                Yuv::SCREEN,
                &mut got,
            );
            i420_to_bgrx_oracle(
                y_full.get(..y_len).unwrap_or(&y_full),
                u_full.get(..u_len).unwrap_or(&u_full),
                &v_full,
                (w, w / 2, w / 2),
                w,
                h,
                Yuv::SCREEN,
                &mut want,
            );
            assert_eq!(got, want, "truncated y_len={y_len} u_len={u_len}");
        }
    }
}

#[test]
fn parse_sps_handles_emulation_prevention_bytes() {
    // Insert emulation-prevention byte 00 00 03 inside an SPS with SAR=255 (32-bit SAR containing 00 00 01).
    let mut raw = sps(false, Some(Some(SCREEN)));
    // Inject an artificial 00 00 03 00 sequence at the end (after VUI) so unescape takes the owned path.
    raw.extend_from_slice(&[0x00, 0x00, 0x03, 0x00]);
    assert_eq!(parse_sps(&raw), Some(SCREEN));
    // Verify unescape directly with multiple consecutive 00 00 03 sequences.
    assert_eq!(unescape(&[1, 2, 3]).as_ref(), &[1, 2, 3]);
    assert_eq!(unescape(&[0, 0, 3, 1, 0, 0, 3, 0, 0, 3, 2]).as_ref(), &[0, 0, 1, 0, 0, 0, 0, 2]);
}
