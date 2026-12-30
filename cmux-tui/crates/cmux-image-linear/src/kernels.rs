//! Horizontal streaming accumulation and output-row emission kernels for [`crate::Downscaler`].

use std::mem::MaybeUninit;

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
// SIMD-friendly chunked opacity detection (auto-vectorizes to vpand / vand)
// ---------------------------------------------------------------------------

#[inline]
pub(crate) fn all_rgba_opaque(pixels: &[[u8; 4]]) -> bool {
    const ALPHA_MASK: u32 = u32::from_ne_bytes([0, 0, 0, 0xff]);
    let (chunks, tail) = pixels.as_chunks::<16>();
    for chunk in chunks {
        let (mut a0, mut a1, mut a2, mut a3) = (ALPHA_MASK, ALPHA_MASK, ALPHA_MASK, ALPHA_MASK);
        for &[p0, p1, p2, p3] in chunk.as_chunks::<4>().0 {
            a0 &= u32::from_ne_bytes(p0);
            a1 &= u32::from_ne_bytes(p1);
            a2 &= u32::from_ne_bytes(p2);
            a3 &= u32::from_ne_bytes(p3);
        }
        if (a0 & a1 & a2 & a3) != ALPHA_MASK {
            return false;
        }
    }
    let mut acc = ALPHA_MASK;
    for &px in tail {
        acc &= u32::from_ne_bytes(px);
    }
    acc == ALPHA_MASK
}

#[inline]
pub(crate) fn all_ga_opaque(pixels: &[[u8; 2]]) -> bool {
    const ALPHA_MASK: u16 = u16::from_ne_bytes([0, 0xff]);
    let (chunks, tail) = pixels.as_chunks::<16>();
    for chunk in chunks {
        let mut acc = ALPHA_MASK;
        for &px in chunk {
            acc &= u16::from_ne_bytes(px);
        }
        if acc != ALPHA_MASK {
            return false;
        }
    }
    let mut acc = ALPHA_MASK;
    for &px in tail {
        acc &= u16::from_ne_bytes(px);
    }
    acc == ALPHA_MASK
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
            for (&[p0, p1], dst) in pixels.as_chunks::<2>().0.iter().zip(out) {
                let (r0, g0, b0) = p0.rgb_lin();
                let (r1, g1, b1) = p1.rgb_lin();
                sink(dst, r0.wrapping_add(r1), g0.wrapping_add(g1), b0.wrapping_add(b1));
            }
        }
        XPlan::Integer(3) => {
            for (&[p0, p1, p2], dst) in pixels.as_chunks::<3>().0.iter().zip(out) {
                let (r0, g0, b0) = p0.rgb_lin();
                let (r1, g1, b1) = p1.rgb_lin();
                let (r2, g2, b2) = p2.rgb_lin();
                sink(
                    dst,
                    r0.wrapping_add(r1).wrapping_add(r2),
                    g0.wrapping_add(g1).wrapping_add(g2),
                    b0.wrapping_add(b1).wrapping_add(b2),
                );
            }
        }
        XPlan::Integer(4) => {
            for (&[p0, p1, p2, p3], dst) in pixels.as_chunks::<4>().0.iter().zip(out) {
                let (r0, g0, b0) = p0.rgb_lin();
                let (r1, g1, b1) = p1.rgb_lin();
                let (r2, g2, b2) = p2.rgb_lin();
                let (r3, g3, b3) = p3.rgb_lin();
                sink(
                    dst,
                    r0.wrapping_add(r1).wrapping_add(r2).wrapping_add(r3),
                    g0.wrapping_add(g1).wrapping_add(g2).wrapping_add(g3),
                    b0.wrapping_add(b1).wrapping_add(b2).wrapping_add(b3),
                );
            }
        }
        XPlan::Integer(factor) => {
            for (chunk, dst) in pixels.chunks_exact(*factor).zip(out) {
                let (mut r, mut g, mut b) = (0u64, 0u64, 0u64);
                for &px in chunk {
                    let (lr, lg, lb) = px.rgb_lin();
                    r = r.wrapping_add(lr);
                    g = g.wrapping_add(lg);
                    b = b.wrapping_add(lb);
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
                rem = rest;
                let (mut ir, mut ig, mut ib) = (0u64, 0u64, 0u64);
                for &px in full {
                    let (lr, lg, lb) = px.rgb_lin();
                    ir = ir.wrapping_add(lr);
                    ig = ig.wrapping_add(lg);
                    ib = ib.wrapping_add(lb);
                }
                let mut r = cr.wrapping_add(ir.wrapping_mul(out_wr));
                let mut g = cg.wrapping_add(ig.wrapping_mul(out_wr));
                let mut b = cb.wrapping_add(ib.wrapping_mul(out_wr));
                if step.split_w0 != 0 {
                    let Some((&px, after)) = rem.split_first() else { break };
                    let (lr, lg, lb) = px.rgb_lin();
                    let sw0 = u64::from(step.split_w0);
                    let sw1 = u64::from(step.split_w1);
                    r = r.wrapping_add(lr.wrapping_mul(sw0));
                    g = g.wrapping_add(lg.wrapping_mul(sw0));
                    b = b.wrapping_add(lb.wrapping_mul(sw0));
                    cr = lr.wrapping_mul(sw1);
                    cg = lg.wrapping_mul(sw1);
                    cb = lb.wrapping_mul(sw1);
                    rem = after;
                } else {
                    cr = 0;
                    cg = 0;
                    cb = 0;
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
        XPlan::Integer(2) => {
            for (&[p0, p1], dst) in pixels.as_chunks::<2>().0.iter().zip(out) {
                sink(dst, p0.gray_lin().wrapping_add(p1.gray_lin()));
            }
        }
        XPlan::Integer(4) => {
            for (&[p0, p1, p2, p3], dst) in pixels.as_chunks::<4>().0.iter().zip(out) {
                let s = p0
                    .gray_lin()
                    .wrapping_add(p1.gray_lin())
                    .wrapping_add(p2.gray_lin())
                    .wrapping_add(p3.gray_lin());
                sink(dst, s);
            }
        }
        XPlan::Integer(factor) => {
            for (chunk, dst) in pixels.chunks_exact(*factor).zip(out) {
                let mut l = 0u64;
                for &px in chunk {
                    l = l.wrapping_add(px.gray_lin());
                }
                sink(dst, l);
            }
        }
        XPlan::General(steps) => {
            let mut rem = pixels;
            let mut carry = 0u64;
            for (step, dst) in steps.iter().zip(out) {
                let mut l = match step.full_count {
                    0 => carry,
                    1 => {
                        let Some((&p0, rest)) = rem.split_first() else { break };
                        rem = rest;
                        carry.wrapping_add(p0.gray_lin().wrapping_mul(out_wr))
                    }
                    2 => {
                        let Some((&[p0, p1], rest)) = rem.split_first_chunk::<2>() else { break };
                        rem = rest;
                        carry.wrapping_add(
                            p0.gray_lin().wrapping_add(p1.gray_lin()).wrapping_mul(out_wr),
                        )
                    }
                    n => {
                        let Some((full, rest)) = rem.split_at_checked(n as usize) else {
                            break;
                        };
                        rem = rest;
                        let mut il = 0u64;
                        for &px in full {
                            il = il.wrapping_add(px.gray_lin());
                        }
                        carry.wrapping_add(il.wrapping_mul(out_wr))
                    }
                };
                if step.split_w0 != 0 {
                    let Some((&px, after)) = rem.split_first() else { break };
                    let lg = px.gray_lin();
                    l = l.wrapping_add(lg.wrapping_mul(u64::from(step.split_w0)));
                    carry = lg.wrapping_mul(u64::from(step.split_w1));
                    rem = after;
                } else {
                    carry = 0;
                }
                sink(dst, l);
            }
        }
    }
}

/// Premultiplied alpha horizontal streaming fold (branchless on `pa == 0`). Always visits every
/// slot in `out` even when `pixels` is shorter than `in_w` (missing tail pixels contribute 0), so
/// boundary rows overwrite every slot of `next_*`.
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
                    let a = u64::from(pa);
                    sink(
                        dst,
                        lin(pr).wrapping_mul(a),
                        lin(pg).wrapping_mul(a),
                        lin(pb).wrapping_mul(a),
                        a,
                    );
                } else {
                    sink(dst, 0, 0, 0, 0);
                }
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
                    let a = u64::from(pa);
                    r = r.wrapping_add(lin(pr).wrapping_mul(a));
                    g = g.wrapping_add(lin(pg).wrapping_mul(a));
                    b = b.wrapping_add(lin(pb).wrapping_mul(a));
                    a_sum = a_sum.wrapping_add(a);
                }
                sink(dst, r, g, b, a_sum);
            }
        }
        XPlan::General(steps) => {
            let mut rem = pixels;
            let (mut cr, mut cg, mut cb, mut ca) = (0u64, 0u64, 0u64, 0u64);
            for (step, dst) in steps.iter().zip(out) {
                let (mut r, mut g, mut b, mut a_sum) = match step.full_count {
                    0 => (cr, cg, cb, ca),
                    1 if !rem.is_empty() => {
                        let Some((&[pr, pg, pb, pa], rest)) = rem.split_first() else {
                            break;
                        };
                        rem = rest;
                        let a = u64::from(pa);
                        let aw = a.wrapping_mul(out_wr);
                        (
                            cr.wrapping_add(lin(pr).wrapping_mul(aw)),
                            cg.wrapping_add(lin(pg).wrapping_mul(aw)),
                            cb.wrapping_add(lin(pb).wrapping_mul(aw)),
                            ca.wrapping_add(aw),
                        )
                    }
                    2 if rem.len() >= 2 => {
                        let Some((&[[r0, g0, b0, a0], [r1, g1, b1, a1]], rest)) =
                            rem.split_first_chunk::<2>()
                        else {
                            break;
                        };
                        rem = rest;
                        let w0 = u64::from(a0);
                        let w1 = u64::from(a1);
                        let ir = lin(r0).wrapping_mul(w0).wrapping_add(lin(r1).wrapping_mul(w1));
                        let ig = lin(g0).wrapping_mul(w0).wrapping_add(lin(g1).wrapping_mul(w1));
                        let ib = lin(b0).wrapping_mul(w0).wrapping_add(lin(b1).wrapping_mul(w1));
                        let ia = w0.wrapping_add(w1);
                        (
                            cr.wrapping_add(ir.wrapping_mul(out_wr)),
                            cg.wrapping_add(ig.wrapping_mul(out_wr)),
                            cb.wrapping_add(ib.wrapping_mul(out_wr)),
                            ca.wrapping_add(ia.wrapping_mul(out_wr)),
                        )
                    }
                    n => {
                        let take = (n as usize).min(rem.len());
                        let (full, rest) = rem.split_at_checked(take).unwrap_or((rem, &[]));
                        rem = rest;
                        let (mut ir, mut ig, mut ib, mut ia) = (0u64, 0u64, 0u64, 0u64);
                        for &[pr, pg, pb, pa] in full {
                            let a = u64::from(pa);
                            ir = ir.wrapping_add(lin(pr).wrapping_mul(a));
                            ig = ig.wrapping_add(lin(pg).wrapping_mul(a));
                            ib = ib.wrapping_add(lin(pb).wrapping_mul(a));
                            ia = ia.wrapping_add(a);
                        }
                        (
                            cr.wrapping_add(ir.wrapping_mul(out_wr)),
                            cg.wrapping_add(ig.wrapping_mul(out_wr)),
                            cb.wrapping_add(ib.wrapping_mul(out_wr)),
                            ca.wrapping_add(ia.wrapping_mul(out_wr)),
                        )
                    }
                };
                if step.split_w0 != 0
                    && let Some((&[pr, pg, pb, pa], after)) = rem.split_first()
                {
                    let a = u64::from(pa);
                    let lr = lin(pr).wrapping_mul(a);
                    let lg = lin(pg).wrapping_mul(a);
                    let lb = lin(pb).wrapping_mul(a);
                    let sw0 = u64::from(step.split_w0);
                    let sw1 = u64::from(step.split_w1);
                    r = r.wrapping_add(lr.wrapping_mul(sw0));
                    g = g.wrapping_add(lg.wrapping_mul(sw0));
                    b = b.wrapping_add(lb.wrapping_mul(sw0));
                    a_sum = a_sum.wrapping_add(a.wrapping_mul(sw0));
                    cr = lr.wrapping_mul(sw1);
                    cg = lg.wrapping_mul(sw1);
                    cb = lb.wrapping_mul(sw1);
                    ca = a.wrapping_mul(sw1);
                    rem = after;
                } else {
                    cr = 0;
                    cg = 0;
                    cb = 0;
                    ca = 0;
                }
                sink(dst, r, g, b, a_sum);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Output row emission helpers (write directly to MaybeUninit, zero accumulators in place)
// ---------------------------------------------------------------------------

pub(crate) fn emit_opaque_single(
    src: &mut [[u64; 3]],
    row_out: &mut [MaybeUninit<u8>],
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
                MaybeUninit::new(srgb_at(srgb, div.div(r.wrapping_add(half)))),
                MaybeUninit::new(srgb_at(srgb, div.div(g.wrapping_add(half)))),
                MaybeUninit::new(srgb_at(srgb, div.div(b.wrapping_add(half)))),
                MaybeUninit::new(out_alpha),
            ];
        }
    } else {
        for (px, out) in src.iter_mut().zip(row_out.as_chunks_mut::<3>().0.iter_mut()) {
            let [r, g, b] = *px;
            *px = [0; 3];
            *out = [
                MaybeUninit::new(srgb_at(srgb, div.div(r.wrapping_add(half)))),
                MaybeUninit::new(srgb_at(srgb, div.div(g.wrapping_add(half)))),
                MaybeUninit::new(srgb_at(srgb, div.div(b.wrapping_add(half)))),
            ];
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn emit_opaque_combined(
    cur: &mut [[u64; 3]],
    int: &mut [[u64; 3]],
    out_hr: u64,
    row_out: &mut [MaybeUninit<u8>],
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
                MaybeUninit::new(srgb_at(
                    srgb,
                    div.div(cr.wrapping_add(ir.wrapping_mul(out_hr)).wrapping_add(half)),
                )),
                MaybeUninit::new(srgb_at(
                    srgb,
                    div.div(cg.wrapping_add(ig.wrapping_mul(out_hr)).wrapping_add(half)),
                )),
                MaybeUninit::new(srgb_at(
                    srgb,
                    div.div(cb.wrapping_add(ib.wrapping_mul(out_hr)).wrapping_add(half)),
                )),
                MaybeUninit::new(out_alpha),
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
                MaybeUninit::new(srgb_at(
                    srgb,
                    div.div(cr.wrapping_add(ir.wrapping_mul(out_hr)).wrapping_add(half)),
                )),
                MaybeUninit::new(srgb_at(
                    srgb,
                    div.div(cg.wrapping_add(ig.wrapping_mul(out_hr)).wrapping_add(half)),
                )),
                MaybeUninit::new(srgb_at(
                    srgb,
                    div.div(cb.wrapping_add(ib.wrapping_mul(out_hr)).wrapping_add(half)),
                )),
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
    row_out: &mut [MaybeUninit<u8>],
    alpha: bool,
    srgb: &[u8; 65536],
) {
    let full_half = full_alpha_weight >> 1;
    let convert = |r: u64, g: u64, b: u64, weight: u64| -> [u8; 4] {
        if weight == 0 {
            return [0, 0, 0, 0];
        }
        if weight == full_alpha_weight {
            return [
                srgb_at(srgb, full_alpha_div.div(r.wrapping_add(full_half))),
                srgb_at(srgb, full_alpha_div.div(g.wrapping_add(full_half))),
                srgb_at(srgb, full_alpha_div.div(b.wrapping_add(full_half))),
                255,
            ];
        }
        let half = weight >> 1;
        let (lr, lg, lb) = if weight < FastDiv::MAX_FAST_DENOM {
            let inv = 1.0 / (weight as f64);
            (
                div_with_inv(r.wrapping_add(half), weight, inv),
                div_with_inv(g.wrapping_add(half), weight, inv),
                div_with_inv(b.wrapping_add(half), weight, inv),
            )
        } else {
            (
                r.wrapping_add(half).checked_div(weight).unwrap_or(0),
                g.wrapping_add(half).checked_div(weight).unwrap_or(0),
                b.wrapping_add(half).checked_div(weight).unwrap_or(0),
            )
        };
        let a = u8::try_from(total_div.div(weight).min(255)).unwrap_or(255);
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
                let weight = (*ca).wrapping_add((*ia).wrapping_mul(out_hr));
                *cpx = [0; 3];
                *ca = 0;
                *ipx = [0; 3];
                *ia = 0;
                let [r, g, b, a] = convert(
                    cr.wrapping_add(ir.wrapping_mul(out_hr)),
                    cg.wrapping_add(ig.wrapping_mul(out_hr)),
                    cb.wrapping_add(ib.wrapping_mul(out_hr)),
                    weight,
                );
                *out = [
                    MaybeUninit::new(r),
                    MaybeUninit::new(g),
                    MaybeUninit::new(b),
                    MaybeUninit::new(a),
                ];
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
                let weight = (*ca).wrapping_add((*ia).wrapping_mul(out_hr));
                *cpx = [0; 3];
                *ca = 0;
                *ipx = [0; 3];
                *ia = 0;
                let [r, g, b, _] = convert(
                    cr.wrapping_add(ir.wrapping_mul(out_hr)),
                    cg.wrapping_add(ig.wrapping_mul(out_hr)),
                    cb.wrapping_add(ib.wrapping_mul(out_hr)),
                    weight,
                );
                *out = [MaybeUninit::new(r), MaybeUninit::new(g), MaybeUninit::new(b)];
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
            let [r, g, b, a] = convert(cr, cg, cb, weight);
            *out = [
                MaybeUninit::new(r),
                MaybeUninit::new(g),
                MaybeUninit::new(b),
                MaybeUninit::new(a),
            ];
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
            *out = [MaybeUninit::new(r), MaybeUninit::new(g), MaybeUninit::new(b)];
        }
    }
}
