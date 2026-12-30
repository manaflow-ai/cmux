//! Direct fused fast paths for [`crate::downscale`]: 1:1 identity, fused 2x2 shift
//! kernels, and L1-hot `u32` integer `fx x fy` box filters. Every path is bit-exact with
//! [`crate::Downscaler`].

use std::mem::MaybeUninit;

use crate::kernels::{all_ga_opaque, all_rgba_opaque};
use crate::{FastDiv, div_with_inv, lin_u32, srgb_at, to_srgb_table};

/// Attempts a direct zero-overhead downscale when `pixels` contains the full `w x h` image
/// and dimensions match an identity (1:1), 2x2, or exact integer `fx x fy` ratio.
pub(crate) fn try_fast_downscale(
    pixels: &[u8],
    channels: usize,
    w: u32,
    h: u32,
    out_w: u32,
    out_h: u32,
) -> Option<Vec<u8>> {
    if w == 0 || h == 0 {
        return None;
    }
    let w_u = usize::try_from(w).ok()?;
    let h_u = usize::try_from(h).ok()?;
    let ow_u = usize::try_from(out_w.clamp(1, w)).ok()?;
    let oh_u = usize::try_from(out_h.clamp(1, h)).ok()?;
    let stride = w_u.checked_mul(channels)?;
    let total_in = stride.checked_mul(h_u)?;
    let exact = pixels.get(..total_in)?;

    // 1:1 identity fast paths (every sRGB code round-trips identically through to_srgb(to_linear(c))).
    if ow_u == w_u && oh_u == h_u {
        return match channels {
            3 => Some(exact.to_vec()),
            4 => Some(identity_rgba(exact)),
            1 => Some(identity_gray(exact)),
            2 => Some(identity_gray_alpha(exact)),
            _ => None,
        };
    }

    // Exact integer downscale ratios (w == ow * fx, h == oh * fy).
    if w_u.checked_rem(ow_u) != Some(0) || h_u.checked_rem(oh_u) != Some(0) {
        return None;
    }
    let fx = w_u.checked_div(ow_u)?;
    let fy = h_u.checked_div(oh_u)?;
    if fx == 2 && fy == 2 {
        return match channels {
            3 => Some(box_2x2_rgb(exact, w_u, ow_u, oh_u)),
            4 => Some(box_2x2_rgba(exact, w_u, ow_u, oh_u)),
            1 => Some(box_2x2_gray(exact, w_u, ow_u, oh_u)),
            2 => Some(box_2x2_gray_alpha(exact, w_u, ow_u, oh_u)),
            _ => None,
        };
    }
    let area = fx.checked_mul(fy)?;
    if fx >= 2 && fy >= 2 && area <= 256 {
        return match channels {
            3 => Some(box_int_rgb(exact, w_u, ow_u, oh_u, fx, fy)),
            4 => Some(box_int_rgba(exact, w_u, ow_u, oh_u, fx, fy)),
            1 => Some(box_int_gray(exact, w_u, ow_u, oh_u, fx, fy)),
            _ => None,
        };
    }
    None
}

fn identity_rgba(exact: &[u8]) -> Vec<u8> {
    let px = exact.as_chunks::<4>().0;
    if all_rgba_opaque(px) {
        return exact.to_vec();
    }
    let mut out = Vec::<u8>::with_capacity(exact.len());
    let spare = out.spare_capacity_mut();
    if let Some(dst_chunks) = spare.get_mut(..exact.len()) {
        for (&[r, g, b, a], dst) in px.iter().zip(dst_chunks.as_chunks_mut::<4>().0.iter_mut()) {
            let [r, g, b, a] = if a == 0 { [0, 0, 0, 0] } else { [r, g, b, a] };
            *dst = [
                MaybeUninit::new(r),
                MaybeUninit::new(g),
                MaybeUninit::new(b),
                MaybeUninit::new(a),
            ];
        }
        // SAFETY: all `exact.len()` bytes were initialized above.
        unsafe { out.set_len(exact.len()) };
    }
    out
}

fn identity_gray(exact: &[u8]) -> Vec<u8> {
    let out_len = exact.len().saturating_mul(3);
    let mut out = Vec::<u8>::with_capacity(out_len);
    let spare = out.spare_capacity_mut();
    if let Some(dst_chunks) = spare.get_mut(..out_len) {
        for (&g, dst) in exact.iter().zip(dst_chunks.as_chunks_mut::<3>().0.iter_mut()) {
            *dst = [MaybeUninit::new(g), MaybeUninit::new(g), MaybeUninit::new(g)];
        }
        // SAFETY: all `out_len` bytes were initialized above.
        unsafe { out.set_len(out_len) };
    }
    out
}

fn identity_gray_alpha(exact: &[u8]) -> Vec<u8> {
    let px = exact.as_chunks::<2>().0;
    let out_len = px.len().saturating_mul(3);
    let mut out = Vec::<u8>::with_capacity(out_len);
    let spare = out.spare_capacity_mut();
    if let Some(dst_chunks) = spare.get_mut(..out_len) {
        for (&[g, a], dst) in px.iter().zip(dst_chunks.as_chunks_mut::<3>().0.iter_mut()) {
            let v = if a == 0 { 0 } else { g };
            *dst = [MaybeUninit::new(v), MaybeUninit::new(v), MaybeUninit::new(v)];
        }
        // SAFETY: all `out_len` bytes were initialized above.
        unsafe { out.set_len(out_len) };
    }
    out
}

fn box_2x2_rgb(exact: &[u8], w: usize, ow: usize, oh: usize) -> Vec<u8> {
    let srgb = to_srgb_table();
    let row_bytes_in = w.saturating_mul(3);
    let row_bytes_out = ow.saturating_mul(3);
    let out_len = row_bytes_out.saturating_mul(oh);
    let mut out = Vec::<u8>::with_capacity(out_len);
    let spare = out.spare_capacity_mut();
    let Some(dst_all) = spare.get_mut(..out_len) else {
        return out;
    };
    let pair_in = row_bytes_in.saturating_mul(2);
    for (in_pair, out_row) in
        exact.chunks_exact(pair_in).zip(dst_all.chunks_exact_mut(row_bytes_out))
    {
        let Some((r0_b, r1_b)) = in_pair.split_at_checked(row_bytes_in) else {
            break;
        };
        let r0 = r0_b.as_chunks::<6>().0;
        let r1 = r1_b.as_chunks::<6>().0;
        for ((&[r00, g00, b00, r01, g01, b01], &[r10, g10, b10, r11, g11, b11]), dst) in
            r0.iter().zip(r1.iter()).zip(out_row.as_chunks_mut::<3>().0.iter_mut())
        {
            let sr = lin_u32(r00)
                .wrapping_add(lin_u32(r01))
                .wrapping_add(lin_u32(r10))
                .wrapping_add(lin_u32(r11))
                .wrapping_add(2)
                >> 2;
            let sg = lin_u32(g00)
                .wrapping_add(lin_u32(g01))
                .wrapping_add(lin_u32(g10))
                .wrapping_add(lin_u32(g11))
                .wrapping_add(2)
                >> 2;
            let sb = lin_u32(b00)
                .wrapping_add(lin_u32(b01))
                .wrapping_add(lin_u32(b10))
                .wrapping_add(lin_u32(b11))
                .wrapping_add(2)
                >> 2;
            *dst = [
                MaybeUninit::new(srgb_at(srgb, u64::from(sr))),
                MaybeUninit::new(srgb_at(srgb, u64::from(sg))),
                MaybeUninit::new(srgb_at(srgb, u64::from(sb))),
            ];
        }
    }
    // SAFETY: all `oh` rows of `row_bytes_out` bytes were written above.
    unsafe { out.set_len(out_len) };
    out
}

fn box_2x2_rgba(exact: &[u8], w: usize, ow: usize, oh: usize) -> Vec<u8> {
    let srgb = to_srgb_table();
    let row_bytes_in = w.saturating_mul(4);
    let row_bytes_out = ow.saturating_mul(4);
    let out_len = row_bytes_out.saturating_mul(oh);
    let mut out = Vec::<u8>::with_capacity(out_len);
    let spare = out.spare_capacity_mut();
    let Some(dst_all) = spare.get_mut(..out_len) else {
        return out;
    };
    let pair_in = row_bytes_in.saturating_mul(2);
    for (in_pair, out_row) in
        exact.chunks_exact(pair_in).zip(dst_all.chunks_exact_mut(row_bytes_out))
    {
        let Some((r0_b, r1_b)) = in_pair.split_at_checked(row_bytes_in) else {
            break;
        };
        let r0_px = r0_b.as_chunks::<4>().0;
        let r1_px = r1_b.as_chunks::<4>().0;
        if all_rgba_opaque(r0_px) && all_rgba_opaque(r1_px) {
            let r0 = r0_b.as_chunks::<8>().0;
            let r1 = r1_b.as_chunks::<8>().0;
            for (
                (&[r00, g00, b00, _, r01, g01, b01, _], &[r10, g10, b10, _, r11, g11, b11, _]),
                dst,
            ) in r0.iter().zip(r1.iter()).zip(out_row.as_chunks_mut::<4>().0.iter_mut())
            {
                let sr = lin_u32(r00)
                    .wrapping_add(lin_u32(r01))
                    .wrapping_add(lin_u32(r10))
                    .wrapping_add(lin_u32(r11))
                    .wrapping_add(2)
                    >> 2;
                let sg = lin_u32(g00)
                    .wrapping_add(lin_u32(g01))
                    .wrapping_add(lin_u32(g10))
                    .wrapping_add(lin_u32(g11))
                    .wrapping_add(2)
                    >> 2;
                let sb = lin_u32(b00)
                    .wrapping_add(lin_u32(b01))
                    .wrapping_add(lin_u32(b10))
                    .wrapping_add(lin_u32(b11))
                    .wrapping_add(2)
                    >> 2;
                *dst = [
                    MaybeUninit::new(srgb_at(srgb, u64::from(sr))),
                    MaybeUninit::new(srgb_at(srgb, u64::from(sg))),
                    MaybeUninit::new(srgb_at(srgb, u64::from(sb))),
                    MaybeUninit::new(255),
                ];
            }
        } else {
            let r0 = r0_b.as_chunks::<8>().0;
            let r1 = r1_b.as_chunks::<8>().0;
            for (
                (
                    &[r00, g00, b00, a00, r01, g01, b01, a01],
                    &[r10, g10, b10, a10, r11, g11, b11, a11],
                ),
                dst,
            ) in r0.iter().zip(r1.iter()).zip(out_row.as_chunks_mut::<4>().0.iter_mut())
            {
                let w00 = u32::from(a00);
                let w01 = u32::from(a01);
                let w10 = u32::from(a10);
                let w11 = u32::from(a11);
                let wt = w00.wrapping_add(w01).wrapping_add(w10).wrapping_add(w11);
                let [r, g, b, a] = if wt == 0 {
                    [0, 0, 0, 0]
                } else if wt == 1020 {
                    let sr = lin_u32(r00)
                        .wrapping_add(lin_u32(r01))
                        .wrapping_add(lin_u32(r10))
                        .wrapping_add(lin_u32(r11))
                        .wrapping_add(2)
                        >> 2;
                    let sg = lin_u32(g00)
                        .wrapping_add(lin_u32(g01))
                        .wrapping_add(lin_u32(g10))
                        .wrapping_add(lin_u32(g11))
                        .wrapping_add(2)
                        >> 2;
                    let sb = lin_u32(b00)
                        .wrapping_add(lin_u32(b01))
                        .wrapping_add(lin_u32(b10))
                        .wrapping_add(lin_u32(b11))
                        .wrapping_add(2)
                        >> 2;
                    [
                        srgb_at(srgb, u64::from(sr)),
                        srgb_at(srgb, u64::from(sg)),
                        srgb_at(srgb, u64::from(sb)),
                        255,
                    ]
                } else {
                    let sr = lin_u32(r00)
                        .wrapping_mul(w00)
                        .wrapping_add(lin_u32(r01).wrapping_mul(w01))
                        .wrapping_add(lin_u32(r10).wrapping_mul(w10))
                        .wrapping_add(lin_u32(r11).wrapping_mul(w11));
                    let sg = lin_u32(g00)
                        .wrapping_mul(w00)
                        .wrapping_add(lin_u32(g01).wrapping_mul(w01))
                        .wrapping_add(lin_u32(g10).wrapping_mul(w10))
                        .wrapping_add(lin_u32(g11).wrapping_mul(w11));
                    let sb = lin_u32(b00)
                        .wrapping_mul(w00)
                        .wrapping_add(lin_u32(b01).wrapping_mul(w01))
                        .wrapping_add(lin_u32(b10).wrapping_mul(w10))
                        .wrapping_add(lin_u32(b11).wrapping_mul(w11));
                    let half = wt >> 1;
                    let wt64 = u64::from(wt);
                    let inv = 1.0 / f64::from(wt);
                    let lr = div_with_inv(u64::from(sr.wrapping_add(half)), wt64, inv);
                    let lg = div_with_inv(u64::from(sg.wrapping_add(half)), wt64, inv);
                    let lb = div_with_inv(u64::from(sb.wrapping_add(half)), wt64, inv);
                    let a = u8::try_from((wt >> 2).min(255)).unwrap_or(255);
                    [srgb_at(srgb, lr), srgb_at(srgb, lg), srgb_at(srgb, lb), a]
                };
                *dst = [
                    MaybeUninit::new(r),
                    MaybeUninit::new(g),
                    MaybeUninit::new(b),
                    MaybeUninit::new(a),
                ];
            }
        }
    }
    // SAFETY: all `oh` rows of `row_bytes_out` bytes were written above.
    unsafe { out.set_len(out_len) };
    out
}

fn box_2x2_gray(exact: &[u8], w: usize, ow: usize, oh: usize) -> Vec<u8> {
    let srgb = to_srgb_table();
    let row_bytes_out = ow.saturating_mul(3);
    let out_len = row_bytes_out.saturating_mul(oh);
    let mut out = Vec::<u8>::with_capacity(out_len);
    let spare = out.spare_capacity_mut();
    let Some(dst_all) = spare.get_mut(..out_len) else {
        return out;
    };
    let pair_in = w.saturating_mul(2);
    for (in_pair, out_row) in
        exact.chunks_exact(pair_in).zip(dst_all.chunks_exact_mut(row_bytes_out))
    {
        let Some((r0_b, r1_b)) = in_pair.split_at_checked(w) else {
            break;
        };
        let r0 = r0_b.as_chunks::<2>().0;
        let r1 = r1_b.as_chunks::<2>().0;
        for ((&[g00, g01], &[g10, g11]), dst) in
            r0.iter().zip(r1.iter()).zip(out_row.as_chunks_mut::<3>().0.iter_mut())
        {
            let sg = lin_u32(g00)
                .wrapping_add(lin_u32(g01))
                .wrapping_add(lin_u32(g10))
                .wrapping_add(lin_u32(g11))
                .wrapping_add(2)
                >> 2;
            let v = srgb_at(srgb, u64::from(sg));
            *dst = [MaybeUninit::new(v), MaybeUninit::new(v), MaybeUninit::new(v)];
        }
    }
    // SAFETY: all `oh` rows of `row_bytes_out` bytes were written above.
    unsafe { out.set_len(out_len) };
    out
}

fn box_2x2_gray_alpha(exact: &[u8], w: usize, ow: usize, oh: usize) -> Vec<u8> {
    let srgb = to_srgb_table();
    let row_bytes_in = w.saturating_mul(2);
    let row_bytes_out = ow.saturating_mul(3);
    let out_len = row_bytes_out.saturating_mul(oh);
    let mut out = Vec::<u8>::with_capacity(out_len);
    let spare = out.spare_capacity_mut();
    let Some(dst_all) = spare.get_mut(..out_len) else {
        return out;
    };
    let pair_in = row_bytes_in.saturating_mul(2);
    for (in_pair, out_row) in
        exact.chunks_exact(pair_in).zip(dst_all.chunks_exact_mut(row_bytes_out))
    {
        let Some((r0_b, r1_b)) = in_pair.split_at_checked(row_bytes_in) else {
            break;
        };
        let r0_px = r0_b.as_chunks::<2>().0;
        let r1_px = r1_b.as_chunks::<2>().0;
        let r0 = r0_b.as_chunks::<4>().0;
        let r1 = r1_b.as_chunks::<4>().0;
        if all_ga_opaque(r0_px) && all_ga_opaque(r1_px) {
            for ((&[g00, _, g01, _], &[g10, _, g11, _]), dst) in
                r0.iter().zip(r1.iter()).zip(out_row.as_chunks_mut::<3>().0.iter_mut())
            {
                let sg = lin_u32(g00)
                    .wrapping_add(lin_u32(g01))
                    .wrapping_add(lin_u32(g10))
                    .wrapping_add(lin_u32(g11))
                    .wrapping_add(2)
                    >> 2;
                let v = srgb_at(srgb, u64::from(sg));
                *dst = [MaybeUninit::new(v), MaybeUninit::new(v), MaybeUninit::new(v)];
            }
        } else {
            for ((&[g00, a00, g01, a01], &[g10, a10, g11, a11]), dst) in
                r0.iter().zip(r1.iter()).zip(out_row.as_chunks_mut::<3>().0.iter_mut())
            {
                let w00 = u32::from(a00);
                let w01 = u32::from(a01);
                let w10 = u32::from(a10);
                let w11 = u32::from(a11);
                let wt = w00.wrapping_add(w01).wrapping_add(w10).wrapping_add(w11);
                let v = if wt == 0 {
                    0
                } else {
                    let sg = lin_u32(g00)
                        .wrapping_mul(w00)
                        .wrapping_add(lin_u32(g01).wrapping_mul(w01))
                        .wrapping_add(lin_u32(g10).wrapping_mul(w10))
                        .wrapping_add(lin_u32(g11).wrapping_mul(w11));
                    let half = wt >> 1;
                    let lg = sg.wrapping_add(half).checked_div(wt).unwrap_or(0);
                    srgb_at(srgb, u64::from(lg))
                };
                *dst = [MaybeUninit::new(v), MaybeUninit::new(v), MaybeUninit::new(v)];
            }
        }
    }
    // SAFETY: all `oh` rows of `row_bytes_out` bytes were written above.
    unsafe { out.set_len(out_len) };
    out
}

#[inline(always)]
fn accum_row_rgb_u32(row: &[[u8; 3]], fx: usize, acc: &mut [[u32; 3]], init: bool) {
    match fx {
        2 => {
            for (&[[r0, g0, b0], [r1, g1, b1]], dst) in
                row.as_chunks::<2>().0.iter().zip(acc.iter_mut())
            {
                let sr = lin_u32(r0).wrapping_add(lin_u32(r1));
                let sg = lin_u32(g0).wrapping_add(lin_u32(g1));
                let sb = lin_u32(b0).wrapping_add(lin_u32(b1));
                if init {
                    *dst = [sr, sg, sb];
                } else {
                    let [ar, ag, ab] = dst;
                    *ar = ar.wrapping_add(sr);
                    *ag = ag.wrapping_add(sg);
                    *ab = ab.wrapping_add(sb);
                }
            }
        }
        3 => {
            for (&[[r0, g0, b0], [r1, g1, b1], [r2, g2, b2]], dst) in
                row.as_chunks::<3>().0.iter().zip(acc.iter_mut())
            {
                let sr = lin_u32(r0).wrapping_add(lin_u32(r1)).wrapping_add(lin_u32(r2));
                let sg = lin_u32(g0).wrapping_add(lin_u32(g1)).wrapping_add(lin_u32(g2));
                let sb = lin_u32(b0).wrapping_add(lin_u32(b1)).wrapping_add(lin_u32(b2));
                if init {
                    *dst = [sr, sg, sb];
                } else {
                    let [ar, ag, ab] = dst;
                    *ar = ar.wrapping_add(sr);
                    *ag = ag.wrapping_add(sg);
                    *ab = ab.wrapping_add(sb);
                }
            }
        }
        4 => {
            for (&[[r0, g0, b0], [r1, g1, b1], [r2, g2, b2], [r3, g3, b3]], dst) in
                row.as_chunks::<4>().0.iter().zip(acc.iter_mut())
            {
                let sr = lin_u32(r0)
                    .wrapping_add(lin_u32(r1))
                    .wrapping_add(lin_u32(r2))
                    .wrapping_add(lin_u32(r3));
                let sg = lin_u32(g0)
                    .wrapping_add(lin_u32(g1))
                    .wrapping_add(lin_u32(g2))
                    .wrapping_add(lin_u32(g3));
                let sb = lin_u32(b0)
                    .wrapping_add(lin_u32(b1))
                    .wrapping_add(lin_u32(b2))
                    .wrapping_add(lin_u32(b3));
                if init {
                    *dst = [sr, sg, sb];
                } else {
                    let [ar, ag, ab] = dst;
                    *ar = ar.wrapping_add(sr);
                    *ag = ag.wrapping_add(sg);
                    *ab = ab.wrapping_add(sb);
                }
            }
        }
        _ => {
            for (chunk, dst) in row.chunks_exact(fx).zip(acc.iter_mut()) {
                let (mut sr, mut sg, mut sb) = (0u32, 0u32, 0u32);
                for &[r, g, b] in chunk {
                    sr = sr.wrapping_add(lin_u32(r));
                    sg = sg.wrapping_add(lin_u32(g));
                    sb = sb.wrapping_add(lin_u32(b));
                }
                if init {
                    *dst = [sr, sg, sb];
                } else {
                    let [ar, ag, ab] = dst;
                    *ar = ar.wrapping_add(sr);
                    *ag = ag.wrapping_add(sg);
                    *ab = ab.wrapping_add(sb);
                }
            }
        }
    }
}

#[inline(always)]
fn accum_row_rgba_opaque_u32(row: &[[u8; 4]], fx: usize, acc: &mut [[u32; 3]], init: bool) {
    match fx {
        4 => {
            for (&[[r0, g0, b0, _], [r1, g1, b1, _], [r2, g2, b2, _], [r3, g3, b3, _]], dst) in
                row.as_chunks::<4>().0.iter().zip(acc.iter_mut())
            {
                let sr = lin_u32(r0)
                    .wrapping_add(lin_u32(r1))
                    .wrapping_add(lin_u32(r2))
                    .wrapping_add(lin_u32(r3));
                let sg = lin_u32(g0)
                    .wrapping_add(lin_u32(g1))
                    .wrapping_add(lin_u32(g2))
                    .wrapping_add(lin_u32(g3));
                let sb = lin_u32(b0)
                    .wrapping_add(lin_u32(b1))
                    .wrapping_add(lin_u32(b2))
                    .wrapping_add(lin_u32(b3));
                if init {
                    *dst = [sr, sg, sb];
                } else {
                    let [ar, ag, ab] = dst;
                    *ar = ar.wrapping_add(sr);
                    *ag = ag.wrapping_add(sg);
                    *ab = ab.wrapping_add(sb);
                }
            }
        }
        6 => {
            for (
                &[
                    [r0, g0, b0, _],
                    [r1, g1, b1, _],
                    [r2, g2, b2, _],
                    [r3, g3, b3, _],
                    [r4, g4, b4, _],
                    [r5, g5, b5, _],
                ],
                dst,
            ) in row.as_chunks::<6>().0.iter().zip(acc.iter_mut())
            {
                let sr = lin_u32(r0)
                    .wrapping_add(lin_u32(r1))
                    .wrapping_add(lin_u32(r2))
                    .wrapping_add(lin_u32(r3))
                    .wrapping_add(lin_u32(r4))
                    .wrapping_add(lin_u32(r5));
                let sg = lin_u32(g0)
                    .wrapping_add(lin_u32(g1))
                    .wrapping_add(lin_u32(g2))
                    .wrapping_add(lin_u32(g3))
                    .wrapping_add(lin_u32(g4))
                    .wrapping_add(lin_u32(g5));
                let sb = lin_u32(b0)
                    .wrapping_add(lin_u32(b1))
                    .wrapping_add(lin_u32(b2))
                    .wrapping_add(lin_u32(b3))
                    .wrapping_add(lin_u32(b4))
                    .wrapping_add(lin_u32(b5));
                if init {
                    *dst = [sr, sg, sb];
                } else {
                    let [ar, ag, ab] = dst;
                    *ar = ar.wrapping_add(sr);
                    *ag = ag.wrapping_add(sg);
                    *ab = ab.wrapping_add(sb);
                }
            }
        }
        _ => {
            for (chunk, dst) in row.chunks_exact(fx).zip(acc.iter_mut()) {
                let (mut sr, mut sg, mut sb) = (0u32, 0u32, 0u32);
                for &[r, g, b, _] in chunk {
                    sr = sr.wrapping_add(lin_u32(r));
                    sg = sg.wrapping_add(lin_u32(g));
                    sb = sb.wrapping_add(lin_u32(b));
                }
                if init {
                    *dst = [sr, sg, sb];
                } else {
                    let [ar, ag, ab] = dst;
                    *ar = ar.wrapping_add(sr);
                    *ag = ag.wrapping_add(sg);
                    *ab = ab.wrapping_add(sb);
                }
            }
        }
    }
}

fn box_int_rgb(exact: &[u8], w: usize, ow: usize, oh: usize, fx: usize, fy: usize) -> Vec<u8> {
    let srgb = to_srgb_table();
    let area = (fx as u64).saturating_mul(fy as u64);
    let half = u32::try_from(area >> 1).unwrap_or(0);
    let div = FastDiv::new(area);
    let row_bytes_in = w.saturating_mul(3);
    let band_in = row_bytes_in.saturating_mul(fy);
    let row_bytes_out = ow.saturating_mul(3);
    let out_len = row_bytes_out.saturating_mul(oh);
    let mut acc = vec![[0u32; 3]; ow];
    let mut out = Vec::<u8>::with_capacity(out_len);
    let spare = out.spare_capacity_mut();
    let Some(dst_all) = spare.get_mut(..out_len) else {
        return out;
    };
    for (band, out_row) in exact.chunks_exact(band_in).zip(dst_all.chunks_exact_mut(row_bytes_out))
    {
        for (ry, row_b) in band.chunks_exact(row_bytes_in).enumerate() {
            accum_row_rgb_u32(row_b.as_chunks::<3>().0, fx, &mut acc, ry == 0);
        }
        for (&[sr, sg, sb], dst) in acc.iter().zip(out_row.as_chunks_mut::<3>().0.iter_mut()) {
            *dst = [
                MaybeUninit::new(srgb_at(srgb, div.div(u64::from(sr.wrapping_add(half))))),
                MaybeUninit::new(srgb_at(srgb, div.div(u64::from(sg.wrapping_add(half))))),
                MaybeUninit::new(srgb_at(srgb, div.div(u64::from(sb.wrapping_add(half))))),
            ];
        }
    }
    // SAFETY: all `oh` rows of `row_bytes_out` bytes were written above.
    unsafe { out.set_len(out_len) };
    out
}

fn box_int_rgba(exact: &[u8], w: usize, ow: usize, oh: usize, fx: usize, fy: usize) -> Vec<u8> {
    let srgb = to_srgb_table();
    let area = (fx as u64).saturating_mul(fy as u64);
    let half = u32::try_from(area >> 1).unwrap_or(0);
    let div = FastDiv::new(area);
    let full_alpha_weight = u32::try_from(area.saturating_mul(255)).unwrap_or(u32::MAX);
    let full_alpha_div = FastDiv::new(u64::from(full_alpha_weight));
    let full_half = full_alpha_weight >> 1;
    let row_bytes_in = w.saturating_mul(4);
    let band_in = row_bytes_in.saturating_mul(fy);
    let row_bytes_out = ow.saturating_mul(4);
    let out_len = row_bytes_out.saturating_mul(oh);
    let mut acc = vec![[0u32; 3]; ow];
    let mut acc_a: Vec<[u32; 4]> = Vec::new();
    let mut out = Vec::<u8>::with_capacity(out_len);
    let spare = out.spare_capacity_mut();
    let Some(dst_all) = spare.get_mut(..out_len) else {
        return out;
    };
    for (band, out_row) in exact.chunks_exact(band_in).zip(dst_all.chunks_exact_mut(row_bytes_out))
    {
        if all_rgba_opaque(band.as_chunks::<4>().0) {
            for (ry, row_b) in band.chunks_exact(row_bytes_in).enumerate() {
                accum_row_rgba_opaque_u32(row_b.as_chunks::<4>().0, fx, &mut acc, ry == 0);
            }
            for (&[sr, sg, sb], dst) in acc.iter().zip(out_row.as_chunks_mut::<4>().0.iter_mut()) {
                *dst = [
                    MaybeUninit::new(srgb_at(srgb, div.div(u64::from(sr.wrapping_add(half))))),
                    MaybeUninit::new(srgb_at(srgb, div.div(u64::from(sg.wrapping_add(half))))),
                    MaybeUninit::new(srgb_at(srgb, div.div(u64::from(sb.wrapping_add(half))))),
                    MaybeUninit::new(255),
                ];
            }
        } else {
            if acc_a.len() != ow {
                acc_a.resize(ow, [0; 4]);
            }
            for (ry, row_b) in band.chunks_exact(row_bytes_in).enumerate() {
                for (chunk, dst) in row_b.as_chunks::<4>().0.chunks_exact(fx).zip(acc_a.iter_mut())
                {
                    let (mut sr, mut sg, mut sb, mut sa) = (0u32, 0u32, 0u32, 0u32);
                    for &[r, g, b, a] in chunk {
                        let wa = u32::from(a);
                        sr = sr.wrapping_add(lin_u32(r).wrapping_mul(wa));
                        sg = sg.wrapping_add(lin_u32(g).wrapping_mul(wa));
                        sb = sb.wrapping_add(lin_u32(b).wrapping_mul(wa));
                        sa = sa.wrapping_add(wa);
                    }
                    if ry == 0 {
                        *dst = [sr, sg, sb, sa];
                    } else {
                        let [ar, ag, ab, aa] = dst;
                        *ar = ar.wrapping_add(sr);
                        *ag = ag.wrapping_add(sg);
                        *ab = ab.wrapping_add(sb);
                        *aa = aa.wrapping_add(sa);
                    }
                }
            }
            for (&[sr, sg, sb, wt], dst) in
                acc_a.iter().zip(out_row.as_chunks_mut::<4>().0.iter_mut())
            {
                let [r, g, b, a] = if wt == 0 {
                    [0, 0, 0, 0]
                } else if wt == full_alpha_weight {
                    [
                        srgb_at(srgb, full_alpha_div.div(u64::from(sr.wrapping_add(full_half)))),
                        srgb_at(srgb, full_alpha_div.div(u64::from(sg.wrapping_add(full_half)))),
                        srgb_at(srgb, full_alpha_div.div(u64::from(sb.wrapping_add(full_half)))),
                        255,
                    ]
                } else {
                    let h_wt = wt >> 1;
                    let wt64 = u64::from(wt);
                    let inv = 1.0 / f64::from(wt);
                    let lr = div_with_inv(u64::from(sr.wrapping_add(h_wt)), wt64, inv);
                    let lg = div_with_inv(u64::from(sg.wrapping_add(h_wt)), wt64, inv);
                    let lb = div_with_inv(u64::from(sb.wrapping_add(h_wt)), wt64, inv);
                    let a = u8::try_from(div.div(wt64).min(255)).unwrap_or(255);
                    [srgb_at(srgb, lr), srgb_at(srgb, lg), srgb_at(srgb, lb), a]
                };
                *dst = [
                    MaybeUninit::new(r),
                    MaybeUninit::new(g),
                    MaybeUninit::new(b),
                    MaybeUninit::new(a),
                ];
            }
        }
    }
    // SAFETY: all `oh` rows of `row_bytes_out` bytes were written above.
    unsafe { out.set_len(out_len) };
    out
}

fn box_int_gray(exact: &[u8], w: usize, ow: usize, oh: usize, fx: usize, fy: usize) -> Vec<u8> {
    let srgb = to_srgb_table();
    let area = (fx as u64).saturating_mul(fy as u64);
    let half = u32::try_from(area >> 1).unwrap_or(0);
    let div = FastDiv::new(area);
    let band_in = w.saturating_mul(fy);
    let row_bytes_out = ow.saturating_mul(3);
    let out_len = row_bytes_out.saturating_mul(oh);
    let mut acc = vec![0u32; ow];
    let mut out = Vec::<u8>::with_capacity(out_len);
    let spare = out.spare_capacity_mut();
    let Some(dst_all) = spare.get_mut(..out_len) else {
        return out;
    };
    for (band, out_row) in exact.chunks_exact(band_in).zip(dst_all.chunks_exact_mut(row_bytes_out))
    {
        for (ry, row_b) in band.chunks_exact(w).enumerate() {
            for (chunk, dst) in row_b.chunks_exact(fx).zip(acc.iter_mut()) {
                let mut sg = 0u32;
                for &g in chunk {
                    sg = sg.wrapping_add(lin_u32(g));
                }
                if ry == 0 {
                    *dst = sg;
                } else {
                    *dst = dst.wrapping_add(sg);
                }
            }
        }
        for (&sg, dst) in acc.iter().zip(out_row.as_chunks_mut::<3>().0.iter_mut()) {
            let v = srgb_at(srgb, div.div(u64::from(sg.wrapping_add(half))));
            *dst = [MaybeUninit::new(v), MaybeUninit::new(v), MaybeUninit::new(v)];
        }
    }
    // SAFETY: all `oh` rows of `row_bytes_out` bytes were written above.
    unsafe { out.set_len(out_len) };
    out
}
