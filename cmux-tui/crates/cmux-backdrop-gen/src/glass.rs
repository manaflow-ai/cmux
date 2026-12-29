//! The glass: orbs and bubbles that refract what is behind them, with a glossy top, a fresnel
//! rim and light focused at the bottom; soft bokeh discs; star sparkles; and a bloom pass.

use crate::canvas::{Canvas, Rgb, smoothstep};
use crate::noise::Rng;

/// A glass sphere or soap bubble, in units of the short side.
#[derive(Clone, Copy, Debug)]
pub struct Orb {
    pub x: f32,
    pub y: f32,
    pub r: f32,
    pub tint: Rgb,
    /// 0 a thin soap bubble (clear, iridescent rim), 1 a tinted glass marble.
    pub body: f32,
    /// How far out of focus, 0 sharp.
    pub blur: f32,
}

/// Where the orbs go: one hero sphere near (`hero_x`, `hero_y`), a few companions around it and a
/// drift of small bubbles, most of them on the hero's side so the other side stays quiet.
pub struct OrbPlan {
    pub hero_x: f32,
    pub hero_y: f32,
    pub hero_r: f32,
    pub companions: usize,
    pub bubbles: usize,
    pub tints: Vec<Rgb>,
    /// The picture's width in units, so bubbles stay on canvas.
    pub aspect: f32,
    /// The lowest a bubble may sit, in units (above a horizon or the grass).
    pub floor: f32,
}

pub fn plan_orbs(rng: &mut Rng, plan: &OrbPlan) -> Vec<Orb> {
    let tint = |rng: &mut Rng| rng.pick(&plan.tints).copied().unwrap_or(Rgb::WHITE);
    let mut orbs = vec![Orb {
        x: plan.hero_x,
        y: plan.hero_y,
        r: plan.hero_r,
        tint: tint(rng),
        body: 1.0,
        blur: 0.0,
    }];
    let fits = |orbs: &[Orb], x: f32, y: f32, r: f32| {
        orbs.iter().all(|o| ((o.x - x).powi(2) + (o.y - y).powi(2)).sqrt() > o.r + r + 0.015)
    };
    let mut tries = 0;
    while orbs.len() < 1 + plan.companions && tries < 400 {
        tries += 1;
        let r = plan.hero_r * rng.range(0.22, 0.5);
        let angle = rng.angle();
        let reach = plan.hero_r + r + rng.range(0.03, 0.22);
        let (x, y) = (plan.hero_x + angle.cos() * reach * 1.3, plan.hero_y + angle.sin() * reach);
        if x - r > 0.2
            && x + r < plan.aspect - 0.02
            && y - r > 0.03
            && y + r < plan.floor
            && fits(&orbs, x, y, r)
        {
            orbs.push(Orb { x, y, r, tint: tint(rng), body: rng.range(0.45, 0.85), blur: 0.0 });
        }
    }
    tries = 0;
    let wanted = orbs.len() + plan.bubbles;
    while orbs.len() < wanted && tries < 3000 {
        tries += 1;
        let r = 0.006 + 0.03 * rng.unit().powf(2.2);
        // Most bubbles drift on the hero's side.
        let x = plan.aspect * (1.0 - rng.unit().powf(1.6) * 0.85);
        let y = rng.range(0.04, plan.floor - r);
        if fits(&orbs, x, y, r) {
            let blur = if rng.unit() < 0.3 { rng.range(0.15, 0.5) } else { 0.0 };
            orbs.push(Orb { x, y, r, tint: tint(rng), body: rng.range(0.0, 0.35), blur });
        }
    }
    // Small and far first, so the big ones lie on top.
    orbs.sort_by(|a, b| a.r.total_cmp(&b.r));
    orbs
}

/// Draws `orb` over `canvas`, refracting `behind` (the picture before any glass was drawn).
pub fn orb(canvas: &mut Canvas, behind: &Canvas, orb: Orb) {
    let u = canvas.unit();
    let (cx, cy, r) = (orb.x * u, orb.y * u, (orb.r * u).max(1.0));
    let soft = 0.75 + orb.blur * r * 0.35;
    let reach = r * 1.25 + soft + 2.0;
    let (x0, y0) = ((cx - reach).max(0.0) as usize, (cy - reach).max(0.0) as usize);
    let (x1, y1) = ((cx + reach).max(0.0) as usize + 1, (cy + reach).max(0.0) as usize + 1);
    let rim_tint = orb.tint.mix(Rgb::WHITE, 0.3);
    let body_tint = Rgb::WHITE.mix(orb.tint, 0.35 + 0.5 * orb.body);
    let body_scale = 1.0 + 0.15 * orb.body;
    let gather_tint = orb.tint.mix(Rgb::WHITE, 0.4);
    let outline_tint = orb.tint.scale(0.45);
    let outline_w = 0.9 + r * 0.012;
    let outline_strength = 0.25 + 0.2 * orb.body;
    let sheen_strength = 0.5 + 0.3 * orb.body;
    let crescent_tint = orb.tint.mix(Rgb::WHITE, 0.55);
    let cover_scale = 1.0 - orb.blur * 0.45;
    let one_minus_blur = 1.0 - orb.blur;
    canvas.shade_rows_par(x0, y0, x1, y1, |yi, row_x0, row| {
        let y = yi as f32 + 0.5;
        let qy = (y - cy) / r;
        let qy2 = qy * qy;
        let ey = (qy + 0.43) / 0.47;
        let ey2 = ey * ey;
        let ey_pow = smoothstep(0.75, -0.95, ey).powf(1.6);
        let gather_s = smoothstep(-0.1, 0.9, qy);
        let crescent_s = smoothstep(0.35, 0.95, qy);
        let hot_y2 = (qy + 0.55).powi(2);
        let max_d = 1.24f32.max(1.0 + soft / r);
        let max_d2 = max_d * max_d;
        for (dx_i, pixel) in row.iter_mut().enumerate() {
            let x = (row_x0 + dx_i) as f32 + 0.5;
            let qx = (x - cx) / r;
            let d2 = qx * qx + qy2;
            if d2 >= max_d2 {
                continue;
            }
            let d = d2.sqrt();
            let inside_px = (1.0 - d) * r;
            let halo = if d >= 1.24 {
                0.0
            } else {
                (-(d - 1.0).max(0.0) * 14.0).exp()
                    * 0.10
                    * one_minus_blur
                    * smoothstep(1.24, 1.05, d)
            };
            let cover = smoothstep(-soft, soft, inside_px);
            if cover <= 0.0 {
                if halo > 0.0 {
                    *pixel = pixel.screen(rim_tint, halo);
                }
                continue;
            }
            let z = (1.0 - d2.min(1.0)).sqrt();
            let edge = 1.0 - z;
            // A lens: toward the rim it shows what is nearer the centre, magnified, colours parting.
            let bend = 0.55 * edge.powf(1.4);
            let rx = qx * r;
            let ry = qy * r;
            let k_r = 1.0 - bend;
            let k_g = 1.0 - bend * 1.08;
            let k_b = 1.0 - bend * 1.16;
            let refracted = Rgb::new(
                behind.sample_r(cx + rx * k_r, cy + ry * k_r),
                behind.sample_g(cx + rx * k_g, cy + ry * k_g),
                behind.sample_b(cx + rx * k_b, cy + ry * k_b),
            );
            let mut col = refracted.times(body_tint).scale(body_scale);
            // Light gathers in the lower half, as in a marble held up to the sky.
            let gather = gather_s * (1.0 - edge) * 0.35 * orb.body;
            col = col.screen(gather_tint, gather);
            // The fresnel rim: the glass turns to reflected light at grazing angles.
            let film = if orb.body < 0.4 {
                let a = qy.atan2(qx) * 2.0 + qy * 3.0;
                Rgb::new(
                    0.6 + 0.4 * a.sin(),
                    0.75 + 0.25 * (a + 2.1).sin(),
                    0.8 + 0.2 * (a + 4.2).sin(),
                )
                .mix(rim_tint, 0.4)
            } else {
                rim_tint
            };
            col = col.mix(film, edge * edge * edge * 0.8);
            // A crisp, slightly darker line at the very edge gives the glass its outline.
            let oq = (inside_px - 0.9) / outline_w;
            let oq2 = oq * oq;
            let outline = if oq2 < 90.0 { (-oq2).exp() } else { 0.0 };
            col = col.mix(outline_tint, outline * outline_strength);
            // The gloss: a broad white sheen over the top, fading downward (the Aero highlight).
            let ex = (qx + 0.02) / 0.74;
            let e = ex * ex + ey2;
            let sheen = smoothstep(1.0, 0.72, e) * 0.92 * ey_pow;
            col = col.screen(Rgb::WHITE, sheen * sheen_strength);
            // A hot spot and the light focused in a crescent opposite it.
            let hx = qx + 0.3;
            let hot_q = (hx * hx + hot_y2) / 0.004;
            let hot = if hot_q < 90.0 { (-hot_q).exp() } else { 0.0 };
            let crescent = if crescent_s > 0.0 {
                let cq = (d - 0.91) / 0.055;
                let cq2 = cq * cq;
                if cq2 < 90.0 { (-cq2).exp() * crescent_s * 0.55 } else { 0.0 }
            } else {
                0.0
            };
            col = col.screen(Rgb::WHITE, hot).screen(crescent_tint, crescent);
            *pixel = pixel.mix(col, cover * cover_scale).screen(rim_tint, halo);
        }
    });
}

/// A soft disc of out-of-focus light.
pub fn bokeh(canvas: &mut Canvas, x: f32, y: f32, r: f32, color: Rgb, alpha: f32) {
    let u = canvas.unit();
    let (cx, cy, pr) = (x * u, y * u, (r * u).max(1.0));
    let soft = pr * 0.18 + 1.0;
    let reach = pr + soft * 2.0;
    let (x0, y0) = ((cx - reach).max(0.0) as usize, (cy - reach).max(0.0) as usize);
    let (x1, y1) = ((cx + reach).max(0.0) as usize + 1, (cy + reach).max(0.0) as usize + 1);
    let ring_center = pr * 0.9;
    let ring_width = pr * 0.1 + 0.5;
    canvas.shade_rows_par(x0, y0, x1, y1, |yi, row_x0, row| {
        let py = yi as f32 + 0.5;
        let dy = py - cy;
        let dy2 = dy * dy;
        for (dx_i, pixel) in row.iter_mut().enumerate() {
            let dx = (row_x0 + dx_i) as f32 + 0.5 - cx;
            let d = (dx * dx + dy2).sqrt();
            let disc = smoothstep(pr + soft, pr - soft, d);
            let rq = (d - ring_center) / ring_width;
            let rq2 = rq * rq;
            let ring = if rq2 < 90.0 { (-rq2).exp() * 0.35 } else { 0.0 };
            let amt = (disc * 0.8 + ring) * alpha;
            if amt > 0.0 {
                *pixel = pixel.screen(color, amt);
            }
        }
    });
}

/// A scatter of bokeh discs in `colors`, sizes `r_range` units, kept to x from `x_from` (units).
pub fn bokeh_field(
    canvas: &mut Canvas,
    rng: &mut Rng,
    count: usize,
    colors: &[Rgb],
    r_range: (f32, f32),
    alpha: (f32, f32),
    x_from: f32,
) {
    let aspect = canvas.width as f32 / canvas.unit();
    let height = canvas.height as f32 / canvas.unit();
    for _ in 0..count {
        let x = rng.range(x_from, aspect);
        let y = rng.range(0.0, height);
        let r = rng.range(r_range.0, r_range.1);
        let color = rng.pick(colors).copied().unwrap_or(Rgb::WHITE);
        let a = rng.range(alpha.0, alpha.1);
        bokeh(canvas, x, y, r, color, a);
    }
}

/// A four-pointed star glint of `size` units.
pub fn sparkle(canvas: &mut Canvas, x: f32, y: f32, size: f32, strength: f32) {
    let u = canvas.unit();
    let (cx, cy, s) = (x * u, y * u, (size * u).max(2.0));
    let (x0, y0) = ((cx - s).max(0.0) as usize, (cy - s).max(0.0) as usize);
    let x1 = ((cx + s).max(0.0) as usize + 1).min(canvas.width);
    let y1 = ((cy + s).max(0.0) as usize + 1).min(canvas.height);
    if x0 >= x1 || y0 >= y1 {
        return;
    }
    let thin = s * 0.018 + 0.6;
    let arm_div = s * 0.16;
    let diag_div = s * 0.07;
    let core_div = s * s * 0.004;
    let x_count = x1 - x0;
    let mut x_table = Vec::with_capacity(x_count);
    for xi in x0..x1 {
        let dx = (xi as f32 + 0.5 - cx).abs();
        let arm_along = (-dx / arm_div).exp();
        let qx = dx / thin;
        let qx2 = qx * qx;
        let arm_across = if qx2 < 90.0 { (-qx2).exp() } else { 0.0 };
        x_table.push((dx, arm_along, arm_across));
    }
    canvas.shade_rows_par(x0, y0, x1, y1, |yi, _row_x0, row| {
        let dy = (yi as f32 + 0.5 - cy).abs();
        let y_arm_along = (-dy / arm_div).exp();
        let qy = dy / thin;
        let qy2 = qy * qy;
        let y_arm_across = if qy2 < 90.0 { (-qy2).exp() } else { 0.0 };
        let dy2 = dy * dy;
        for (pixel, &(dx, x_arm_along, x_arm_across)) in row.iter_mut().zip(&x_table) {
            let a1 = x_arm_along * y_arm_across;
            let a2 = y_arm_along * x_arm_across;
            let p = (dx + dy) * std::f32::consts::FRAC_1_SQRT_2;
            let q = (dx - dy).abs() * std::f32::consts::FRAC_1_SQRT_2;
            let dq = q / thin;
            let dq2 = dq * dq;
            let diag = if dq2 < 90.0 { (-p / diag_div).exp() * (-dq2).exp() * 0.4 } else { 0.0 };
            let cq = (dx * dx + dy2) / core_div;
            let core = if cq < 90.0 { (-cq).exp() } else { 0.0 };
            let light = a1 + a2 + diag + core;
            if light > 0.0 {
                *pixel = pixel.screen(Rgb::WHITE, light * strength);
            }
        }
    });
}

/// Bloom: the brightest light spills softly into its surroundings.
#[inline]
fn sample_1d_half(slice: &[Rgb], max_idx: usize, idx_2x: isize) -> Rgb {
    // Evaluates `sample` along a 1D axis at coordinate `idx_2x * 0.5` (clamped to `0..=max_idx`).
    let max_2x = (max_idx as isize).saturating_mul(2);
    let clamped = idx_2x.clamp(0, max_2x);
    let i0 = (clamped >> 1) as usize;
    let p0 = slice.get(i0).copied().unwrap_or_default();
    if (clamped & 1) == 0 {
        p0
    } else {
        let i1 = i0.saturating_add(1).min(max_idx);
        let p1 = slice.get(i1).copied().unwrap_or_default();
        p0.mix(p1, 0.5)
    }
}

pub fn bloom(canvas: &mut Canvas, threshold: f32, strength: f32) {
    let scale = 8;
    let (cw, ch) = (canvas.width, canvas.height);
    let (w, h) = ((cw / scale).max(1), (ch / scale).max(1));
    let mut small = Canvas::new(w, h);
    let mut scratch = Canvas::new(w, h);
    let sx = cw as f32 / w as f32;
    let sy = ch as f32 / h as f32;
    let denom = (1.0 - threshold).max(1e-3);
    {
        let source = &*canvas;
        small.shade(|x, y, _| {
            let c = source.sample(x * sx, y * sy);
            let over = (c.luminance() - threshold).max(0.0) / denom;
            c.scale(over.min(1.5))
        });
    }
    let max_x = w.saturating_sub(1);
    let max_y = h.saturating_sub(1);
    const OFFSETS_2X: [isize; 7] = [-9, -6, -3, 0, 3, 6, 9];
    for _ in 0..3 {
        // Horizontal 1D blur: y is exact pixel centre (`ty == 0`), offsets are multiples of 1.5 px.
        for (src_row, dst_row) in
            small.pixels().chunks_exact(w).zip(scratch.pixels_mut().chunks_exact_mut(w))
        {
            for (xi, dst) in dst_row.iter_mut().enumerate() {
                let c2 = (xi as isize).saturating_mul(2);
                let mut sum = Rgb::default();
                for off in OFFSETS_2X {
                    sum = sum.plus(sample_1d_half(src_row, max_x, c2.saturating_add(off)));
                }
                *dst = sum.scale(1.0 / 7.0);
            }
        }
        // Vertical 1D blur: x is exact pixel centre (`tx == 0`), offsets are multiples of 1.5 px.
        let src_px = scratch.pixels();
        let max_y2 = (max_y as isize).saturating_mul(2);
        for (yi, dst_row) in small.pixels_mut().chunks_exact_mut(w).enumerate() {
            let c2 = (yi as isize).saturating_mul(2);
            let mut taps: [(usize, usize, bool); 7] = [(0, 0, false); 7];
            for (slot, off) in taps.iter_mut().zip(OFFSETS_2X) {
                let cl = c2.saturating_add(off).clamp(0, max_y2);
                let r0 = ((cl >> 1) as usize).saturating_mul(w);
                let half = (cl & 1) != 0;
                let r1 = if half {
                    ((cl >> 1) as usize).saturating_add(1).min(max_y).saturating_mul(w)
                } else {
                    r0
                };
                *slot = (r0, r1, half);
            }
            for (xi, dst) in dst_row.iter_mut().enumerate() {
                let mut sum = Rgb::default();
                for &(r0, r1, half) in &taps {
                    let p0 = src_px.get(r0.saturating_add(xi)).copied().unwrap_or_default();
                    let sample = if half {
                        let p1 = src_px.get(r1.saturating_add(xi)).copied().unwrap_or_default();
                        p0.mix(p1, 0.5)
                    } else {
                        p0
                    };
                    sum = sum.plus(sample);
                }
                *dst = sum.scale(1.0 / 7.0);
            }
        }
    }
    // Precompute 1D horizontal bilinear interpolation table once for the full-res upsample pass.
    let max_x_f = max_x as f32;
    let max_y_f = max_y as f32;
    let mut x_lut = Vec::with_capacity(cw);
    for xi in 0..cw {
        let fx = (((xi as f32 + 0.5) / sx) - 0.5).clamp(0.0, max_x_f);
        let fxf = fx.floor();
        let x0 = fxf as usize;
        let x1 = x0.saturating_add(1).min(max_x);
        x_lut.push((x0, x1, fx - fxf));
    }
    let small_px = small.pixels();
    canvas.shade_rows_par(0, 0, cw, ch, |yi, x0_start, row| {
        let fy = (((yi as f32 + 0.5) / sy) - 0.5).clamp(0.0, max_y_f);
        let fyf = fy.floor();
        let y0 = fyf as usize;
        let y1 = y0.saturating_add(1).min(max_y);
        let ty = fy - fyf;
        let r0 = small_px
            .get(y0.saturating_mul(w)..y0.saturating_add(1).saturating_mul(w))
            .unwrap_or(&[]);
        let r1 = small_px
            .get(y1.saturating_mul(w)..y1.saturating_add(1).saturating_mul(w))
            .unwrap_or(&[]);
        if let Some(xs) = x_lut.get(x0_start..x0_start.saturating_add(row.len())) {
            for (pixel, &(sx0, sx1, tx)) in row.iter_mut().zip(xs) {
                let p00 = r0.get(sx0).copied().unwrap_or_default();
                let p10 = r0.get(sx1).copied().unwrap_or_default();
                let p01 = r1.get(sx0).copied().unwrap_or_default();
                let p11 = r1.get(sx1).copied().unwrap_or_default();
                let s = p00.mix(p10, tx).mix(p01.mix(p11, tx), ty);
                *pixel = pixel.screen(s, strength);
            }
        }
    });
}

/// Darkens the corners a touch so the eye stays in the picture.
pub fn vignette(canvas: &mut Canvas, amount: f32) {
    let (cw, ch) = (canvas.width, canvas.height);
    let (w, h) = (cw as f32, ch as f32);
    canvas.shade_rows_par(0, 0, cw, ch, |yi, x0, row| {
        let dy = (yi as f32 + 0.5) / h - 0.5;
        let dy2 = dy * dy;
        for (dx_i, pixel) in row.iter_mut().enumerate() {
            let dx = ((x0 + dx_i) as f32 + 0.5) / w - 0.5;
            *pixel = pixel.scale(1.0 - amount * (dx * dx + dy2) * 2.0);
        }
    });
}
