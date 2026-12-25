//! Horizontal streaming accumulation and output-row emission kernels for [`crate::Downscaler`].

use crate::{FastDiv, XPlan, div_with_inv, lin, srgb_at};

pub(crate) trait OpaqueRgbPx: Copy {
    fn rgb_lin(self) -> (u64, u64, u64);
}

impl OpaqueRgbPx for [u8; 3] {
    #[inline(always)]
    fn rgb_lin(self) -> (u64, u64, u64) {
        let [r, g, b] = self;
        (lin(r), lin(g), lin(b))
    }
}

impl OpaqueRgbPx for [u8; 4] {
    #[inline(always)]
    fn rgb_lin(self) -> (u64, u64, u64) {
        let [r, g, b, _] = self;
        (lin(r), lin(g), lin(b))
    }
}

pub(crate) trait OpaqueGrayPx: Copy {
    fn gray_lin(self) -> u64;
}

impl OpaqueGrayPx for u8 {
    #[inline(always)]
    fn gray_lin(self) -> u64 {
        lin(self)
    }
}

impl OpaqueGrayPx for [u8; 2] {
    #[inline(always)]
    fn gray_lin(self) -> u64 {
        let [g, _] = self;
        lin(g)
    }
}

// ---------------------------------------------------------------------------
// SIMD-friendly chunked opacity detection (auto-vectorizes without inner branches)
// ---------------------------------------------------------------------------

#[inline]
pub(crate) fn all_rgba_opaque(pixels: &[[u8; 4]]) -> bool {
    let (chunks, tail) = pixels.as_chunks::<16>();
    for chunk in chunks {
        let mut mask = 0xffu8;
        for &[_, _, _, a] in chunk {
            mask &= a;
        }
        if mask != 0xff {
            return false;
        }
    }
    tail.iter().all(|&[_, _, _, a]| a == 255)
}

#[inline]
pub(crate) fn all_ga_opaque(pixels: &[[u8; 2]]) -> bool {
    let (chunks, tail) = pixels.as_chunks::<16>();
    for chunk in chunks {
        let mut mask = 0xffu8;
        for &[_, a] in chunk {
            mask &= a;
        }
        if mask != 0xff {
            return false;
        }
    }
    tail.iter().all(|&[_, a]| a == 255)
}

// ---------------------------------------------------------------------------
// Horizontal streaming fold kernels (monomorphized & inlined into vertical sinks)
// ---------------------------------------------------------------------------

#[inline(always)]
pub(crate) fn fold_opaque_rgb<P: OpaqueRgbPx, Out>(
    x_plan: &XPlan,
    out_wr: u64,
    pixels: &[P],
    out: impl Iterator<Item = Out>,
    mut sink: impl FnMut(Out, u64, u64, u64),
) {
    match x_plan {
        XPlan::Identity => {
            for (&px, dst) in pixels.iter().zip(out) {
                let (r, g, b) = px.rgb_lin();
                sink(dst, r, g, b);
            }
        }
        XPlan::Integer(2) => {
            for (pair, dst) in pixels.as_chunks::<2>().0.iter().zip(out) {
                let [p0, p1] = *pair;
                let (r0, g0, b0) = p0.rgb_lin();
                let (r1, g1, b1) = p1.rgb_lin();
                sink(dst, r0 + r1, g0 + g1, b0 + b1);
            }
        }
        XPlan::Integer(factor) => {
            for (chunk, dst) in pixels.chunks_exact(*factor).zip(out) {
                let (mut r, mut g, mut b) = (0u64, 0u64, 0u64);
                for &px in chunk {
                    let (lr, lg, lb) = px.rgb_lin();
                    r += lr;
                    g += lg;
                    b += lb;
                }
                sink(dst, r, g, b);
            }
        }
        XPlan::General(steps) => {
            let mut rem = pixels;
            let (mut cr, mut cg, mut cb) = (0u64, 0u64, 0u64);
            for (step, dst) in steps.iter().zip(out) {
                let Some((full, rest)) = rem.split_at_checked(step.full_count as usize) else {
                    break;
                };
                let (mut ir, mut ig, mut ib) = (0u64, 0u64, 0u64);
                for &px in full {
                    let (lr, lg, lb) = px.rgb_lin();
                    ir += lr;
                    ig += lg;
                    ib += lb;
                }
                let mut r = cr + ir * out_wr;
                let mut g = cg + ig * out_wr;
                let mut b = cb + ib * out_wr;
                if step.split_w0 != 0 {
                    let Some((&px, after)) = rest.split_first() else { break };
                    let (lr, lg, lb) = px.rgb_lin();
                    let sw0 = u64::from(step.split_w0);
                    let sw1 = u64::from(step.split_w1);
                    r += lr * sw0;
                    g += lg * sw0;
                    b += lb * sw0;
                    cr = lr * sw1;
                    cg = lg * sw1;
                    cb = lb * sw1;
                    rem = after;
                } else {
                    cr = 0;
                    cg = 0;
                    cb = 0;
                    rem = rest;
                }
                sink(dst, r, g, b);
            }
        }
    }
}

#[inline(always)]
pub(crate) fn fold_opaque_gray<P: OpaqueGrayPx, Out>(
    x_plan: &XPlan,
    out_wr: u64,
    pixels: &[P],
    out: impl Iterator<Item = Out>,
    mut sink: impl FnMut(Out, u64),
) {
    match x_plan {
        XPlan::Identity => {
            for (&px, dst) in pixels.iter().zip(out) {
                sink(dst, px.gray_lin());
            }
        }
        XPlan::Integer(factor) => {
            for (chunk, dst) in pixels.chunks_exact(*factor).zip(out) {
                let mut l = 0u64;
                for &px in chunk {
                    l += px.gray_lin();
                }
                sink(dst, l);
            }
        }
        XPlan::General(steps) => {
            let mut rem = pixels;
            let mut carry = 0u64;
            for (step, dst) in steps.iter().zip(out) {
                let Some((full, rest)) = rem.split_at_checked(step.full_count as usize) else {
                    break;
                };
                let mut il = 0u64;
                for &px in full {
                    il += px.gray_lin();
                }
                let mut l = carry + il * out_wr;
                if step.split_w0 != 0 {
                    let Some((&px, after)) = rest.split_first() else { break };
                    let lg = px.gray_lin();
                    l += lg * u64::from(step.split_w0);
                    carry = lg * u64::from(step.split_w1);
                    rem = after;
                } else {
                    carry = 0;
                    rem = rest;
                }
                sink(dst, l);
            }
        }
    }
}

/// Premultiplied alpha horizontal streaming fold. Always visits every slot in `out` even when
/// `pixels` is shorter than `in_w` (missing tail pixels contribute 0), so boundary rows overwrite
/// every slot of `next_*`.
#[inline(always)]
pub(crate) fn fold_alpha_rgba<Out>(
    x_plan: &XPlan,
    out_wr: u64,
    pixels: &[[u8; 4]],
    out: impl Iterator<Item = Out>,
    mut sink: impl FnMut(Out, u64, u64, u64, u64),
) {
    match x_plan {
        XPlan::Identity => {
            let mut rem = pixels;
            for dst in out {
                if let Some((&[pr, pg, pb, pa], after)) = rem.split_first() {
                    rem = after;
                    if pa != 0 {
                        let a = u64::from(pa);
                        sink(dst, lin(pr) * a, lin(pg) * a, lin(pb) * a, a);
                        continue;
                    }
                }
                sink(dst, 0, 0, 0, 0);
            }
        }
        XPlan::Integer(factor) => {
            let mut rem = pixels;
            for dst in out {
                let take = (*factor).min(rem.len());
                let (chunk, rest) = rem.split_at_checked(take).unwrap_or((rem, &[]));
                rem = rest;
                let (mut r, mut g, mut b, mut a_sum) = (0u64, 0u64, 0u64, 0u64);
                for &[pr, pg, pb, pa] in chunk {
                    if pa == 0 {
                        continue;
                    }
                    let a = u64::from(pa);
                    r += lin(pr) * a;
                    g += lin(pg) * a;
                    b += lin(pb) * a;
                    a_sum += a;
                }
                sink(dst, r, g, b, a_sum);
            }
        }
        XPlan::General(steps) => {
            let mut rem = pixels;
            let (mut cr, mut cg, mut cb, mut ca) = (0u64, 0u64, 0u64, 0u64);
            for (step, dst) in steps.iter().zip(out) {
                let take = (step.full_count as usize).min(rem.len());
                let (full, rest) = rem.split_at_checked(take).unwrap_or((rem, &[]));
                let (mut ir, mut ig, mut ib, mut ia) = (0u64, 0u64, 0u64, 0u64);
                for &[pr, pg, pb, pa] in full {
                    if pa == 0 {
                        continue;
                    }
                    let a = u64::from(pa);
                    ir += lin(pr) * a;
                    ig += lin(pg) * a;
                    ib += lin(pb) * a;
                    ia += a;
                }
                let mut r = cr + ir * out_wr;
                let mut g = cg + ig * out_wr;
                let mut b = cb + ib * out_wr;
                let mut a_sum = ca + ia * out_wr;
                if step.split_w0 != 0
                    && let Some((&[pr, pg, pb, pa], after)) = rest.split_first()
                {
                    if pa != 0 {
                        let a = u64::from(pa);
                        let pr = lin(pr) * a;
                        let pg = lin(pg) * a;
                        let pb = lin(pb) * a;
                        let sw0 = u64::from(step.split_w0);
                        let sw1 = u64::from(step.split_w1);
                        r += pr * sw0;
                        g += pg * sw0;
                        b += pb * sw0;
                        a_sum += a * sw0;
                        cr = pr * sw1;
                        cg = pg * sw1;
                        cb = pb * sw1;
                        ca = a * sw1;
                    } else {
                        cr = 0;
                        cg = 0;
                        cb = 0;
                        ca = 0;
                    }
                    rem = after;
                } else {
                    cr = 0;
                    cg = 0;
                    cb = 0;
                    ca = 0;
                    rem = rest;
                }
                sink(dst, r, g, b, a_sum);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Output row emission helpers (also zero consumed accumulators in place)
// ---------------------------------------------------------------------------

pub(crate) fn emit_opaque_single(
    src: &mut [[u64; 3]],
    row_out: &mut [u8],
    alpha: bool,
    out_alpha: u8,
    div: FastDiv,
    half: u64,
    srgb: &[u8; 65536],
) {
    if alpha {
        for (px, out) in src.iter_mut().zip(row_out.as_chunks_mut::<4>().0.iter_mut()) {
            let [r, g, b] = *px;
            *px = [0; 3];
            *out = [
                srgb_at(srgb, div.div(r + half)),
                srgb_at(srgb, div.div(g + half)),
                srgb_at(srgb, div.div(b + half)),
                out_alpha,
            ];
        }
    } else {
        for (px, out) in src.iter_mut().zip(row_out.as_chunks_mut::<3>().0.iter_mut()) {
            let [r, g, b] = *px;
            *px = [0; 3];
            *out = [
                srgb_at(srgb, div.div(r + half)),
                srgb_at(srgb, div.div(g + half)),
                srgb_at(srgb, div.div(b + half)),
            ];
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn emit_opaque_combined(
    cur: &mut [[u64; 3]],
    int: &mut [[u64; 3]],
    out_hr: u64,
    row_out: &mut [u8],
    alpha: bool,
    out_alpha: u8,
    div: FastDiv,
    half: u64,
    srgb: &[u8; 65536],
) {
    if alpha {
        for ((cpx, ipx), out) in
            cur.iter_mut().zip(int.iter_mut()).zip(row_out.as_chunks_mut::<4>().0.iter_mut())
        {
            let [cr, cg, cb] = *cpx;
            let [ir, ig, ib] = *ipx;
            *cpx = [0; 3];
            *ipx = [0; 3];
            *out = [
                srgb_at(srgb, div.div(cr + ir * out_hr + half)),
                srgb_at(srgb, div.div(cg + ig * out_hr + half)),
                srgb_at(srgb, div.div(cb + ib * out_hr + half)),
                out_alpha,
            ];
        }
    } else {
        for ((cpx, ipx), out) in
            cur.iter_mut().zip(int.iter_mut()).zip(row_out.as_chunks_mut::<3>().0.iter_mut())
        {
            let [cr, cg, cb] = *cpx;
            let [ir, ig, ib] = *ipx;
            *cpx = [0; 3];
            *ipx = [0; 3];
            *out = [
                srgb_at(srgb, div.div(cr + ir * out_hr + half)),
                srgb_at(srgb, div.div(cg + ig * out_hr + half)),
                srgb_at(srgb, div.div(cb + ib * out_hr + half)),
            ];
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn emit_alpha(
    cur_rgb: &mut [[u64; 3]],
    cur_alpha: &mut [u64],
    int_rgb: &mut [[u64; 3]],
    int_alpha: &mut [u64],
    has_int: bool,
    out_hr: u64,
    full_alpha_weight: u64,
    full_alpha_div: FastDiv,
    total_div: FastDiv,
    row_out: &mut [u8],
    alpha: bool,
    srgb: &[u8; 65536],
) {
    let full_half = full_alpha_weight / 2;
    let convert = |r: u64, g: u64, b: u64, weight: u64| -> [u8; 4] {
        if weight == 0 {
            return [0, 0, 0, 0];
        }
        if weight == full_alpha_weight {
            return [
                srgb_at(srgb, full_alpha_div.div(r + full_half)),
                srgb_at(srgb, full_alpha_div.div(g + full_half)),
                srgb_at(srgb, full_alpha_div.div(b + full_half)),
                255,
            ];
        }
        let half = weight / 2;
        let (lr, lg, lb) = if weight < FastDiv::MAX_FAST_DENOM {
            let inv = 1.0 / (weight as f64);
            (
                div_with_inv(r + half, weight, inv),
                div_with_inv(g + half, weight, inv),
                div_with_inv(b + half, weight, inv),
            )
        } else {
            ((r + half) / weight, (g + half) / weight, (b + half) / weight)
        };
        let a = total_div.div(weight).min(255) as u8;
        [srgb_at(srgb, lr), srgb_at(srgb, lg), srgb_at(srgb, lb), a]
    };

    if has_int {
        if alpha {
            for ((((cpx, ca), ipx), ia), out) in cur_rgb
                .iter_mut()
                .zip(cur_alpha.iter_mut())
                .zip(int_rgb.iter_mut())
                .zip(int_alpha.iter_mut())
                .zip(row_out.as_chunks_mut::<4>().0.iter_mut())
            {
                let [cr, cg, cb] = *cpx;
                let [ir, ig, ib] = *ipx;
                let weight = *ca + *ia * out_hr;
                *cpx = [0; 3];
                *ca = 0;
                *ipx = [0; 3];
                *ia = 0;
                *out = convert(cr + ir * out_hr, cg + ig * out_hr, cb + ib * out_hr, weight);
            }
        } else {
            for ((((cpx, ca), ipx), ia), out) in cur_rgb
                .iter_mut()
                .zip(cur_alpha.iter_mut())
                .zip(int_rgb.iter_mut())
                .zip(int_alpha.iter_mut())
                .zip(row_out.as_chunks_mut::<3>().0.iter_mut())
            {
                let [cr, cg, cb] = *cpx;
                let [ir, ig, ib] = *ipx;
                let weight = *ca + *ia * out_hr;
                *cpx = [0; 3];
                *ca = 0;
                *ipx = [0; 3];
                *ia = 0;
                let [r, g, b, _] =
                    convert(cr + ir * out_hr, cg + ig * out_hr, cb + ib * out_hr, weight);
                *out = [r, g, b];
            }
        }
    } else if alpha {
        for ((cpx, ca), out) in cur_rgb
            .iter_mut()
            .zip(cur_alpha.iter_mut())
            .zip(row_out.as_chunks_mut::<4>().0.iter_mut())
        {
            let [cr, cg, cb] = *cpx;
            let weight = *ca;
            *cpx = [0; 3];
            *ca = 0;
            *out = convert(cr, cg, cb, weight);
        }
    } else {
        for ((cpx, ca), out) in cur_rgb
            .iter_mut()
            .zip(cur_alpha.iter_mut())
            .zip(row_out.as_chunks_mut::<3>().0.iter_mut())
        {
            let [cr, cg, cb] = *cpx;
            let weight = *ca;
            *cpx = [0; 3];
            *ca = 0;
            let [r, g, b, _] = convert(cr, cg, cb, weight);
            *out = [r, g, b];
        }
    }
}
