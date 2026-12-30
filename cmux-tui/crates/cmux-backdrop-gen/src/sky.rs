//! The air: the sky gradient and sun, soft clouds, rays and light streaks, glossy ribbons,
//! stars and aurora curtains. Positions are in units of the canvas's short side.

use crate::canvas::{Canvas, Rgb, gradient, smoothstep};
use crate::noise::{Fbm6Seeds, Rng, fbm, fbm3_seeded, hash2, hash2_seed, value};

/// Where the light comes from and how it glows.
#[derive(Clone, Copy, Debug)]
pub struct Sun {
    pub x: f32,
    pub y: f32,
    pub color: Rgb,
    /// The tight core's strength.
    pub core: f32,
    /// The wide halo's strength.
    pub halo: f32,
}

/// The vertical sky gradient (`stops` by height, 0 top) with the sun's glow over it.
pub fn sky(canvas: &mut Canvas, stops: &[(f32, Rgb)], sun: Sun) {
    let (u, h) = (canvas.unit(), canvas.height as f32);
    let (w, height) = (canvas.width, canvas.height);
    let row_base: Vec<Rgb> = (0..height).map(|yi| gradient(stops, (yi as f32 + 0.5) / h)).collect();
    canvas.shade_rows_par(0, 0, w, height, |yi, x0, row| {
        let base = row_base.get(yi).copied().unwrap_or_default();
        let dy = (yi as f32 + 0.5) / u - sun.y;
        let dy2 = dy * dy;
        for (dx_i, pixel) in row.iter_mut().enumerate() {
            let dx = (x0 + dx_i) as f32 + 0.5;
            let dx = dx / u - sun.x;
            let d2 = dx * dx + dy2;
            let glow = sun.core * (-d2 * 22.0).exp() + sun.halo * (-d2.sqrt() * 2.2).exp();
            *pixel = base.plus(sun.color.scale(glow));
        }
    });
}

/// Soft white cloud wisps, stretched sideways, thinning toward `floor` (a height fraction).
pub fn clouds(canvas: &mut Canvas, seed: u64, amount: f32, floor: f32, puffiness: f32) {
    let (u, h) = (canvas.unit(), canvas.height as f32);
    let (w, height) = (canvas.width, canvas.height);
    let seed = seed ^ 0xC10D;
    let warp_seed = seed ^ 7;
    let ws0 = hash2_seed(warp_seed);
    let ws1 = hash2_seed(warp_seed.wrapping_add(0x632B_E59B));
    let ws2 = hash2_seed(warp_seed.wrapping_add(2u64.wrapping_mul(0x632B_E59B)));
    let fbm6 = Fbm6Seeds::new(seed);
    let y1 = ((floor * h).ceil().max(0.0) as usize).min(height);
    if y1 == 0 {
        return;
    }
    let shade_tint = Rgb::new(0.72, 0.82, 0.95);
    canvas.shade_rows_par(0, 0, w, y1, |yi, x0, row| {
        let y = yi as f32 + 0.5;
        let fade = 1.0 - smoothstep(floor * 0.6, floor, y / h);
        if fade <= 0.0 {
            return;
        }
        let py = y / u;
        let py_warp = py * 0.8;
        let py_scaled = py * 2.4 * puffiness;
        let py_lit = (py - 0.02) * 2.4 * puffiness;
        let amount_fade = amount * fade;
        for (dx_i, pixel) in row.iter_mut().enumerate() {
            let px = ((x0 + dx_i) as f32 + 0.5) / u;
            let warp = fbm3_seeded(px * 0.8, py_warp, ws0, ws1, ws2);
            let cx = px * 0.9 * puffiness + warp * 1.4;
            let n = fbm6.eval_gt(cx, py_scaled + warp, 0.50);
            let shape = smoothstep(0.50, 0.78, n);
            if shape <= 0.0 {
                continue;
            }
            // Lit tops, slightly shaded undersides.
            let lit = smoothstep(0.45, 0.85, fbm6.eval(cx, py_lit + warp));
            let white = Rgb::WHITE.mix(shade_tint, (1.0 - lit) * 0.5);
            *pixel = pixel.mix(white, shape * amount_fade);
        }
    });
}

/// Rays fanning out of the sun, each a soft wedge of light.
pub fn rays(canvas: &mut Canvas, sun: Sun, seed: u64, amount: f32) {
    let u = canvas.unit();
    let (w, height) = (canvas.width, canvas.height);
    canvas.shade_rows_par(0, 0, w, height, |yi, x0, row| {
        let dy = (yi as f32 + 0.5) / u - sun.y;
        let dy2 = dy * dy;
        for (dx_i, pixel) in row.iter_mut().enumerate() {
            let dx = ((x0 + dx_i) as f32 + 0.5) / u - sun.x;
            let d = (dx * dx + dy2).sqrt().max(1e-4);
            let (ax, ay) = (dx / d, dy / d);
            let n = value(ax * 6.0 + 50.0, ay * 6.0 + 50.0, seed ^ 0x4A75);
            let fine = value(ax * 19.0 + 9.0, ay * 19.0 + 9.0, seed ^ 0x77);
            let v = n * 0.75 + fine * 0.25;
            let v2 = v * v;
            let ray = v2 * v2 * 3.0;
            *pixel =
                pixel.screen(sun.color, ray * amount * (-d * 1.1).exp() * smoothstep(0.0, 0.12, d));
        }
    });
}

/// Long, thin streaks of light crossing the frame from the sun, like a lens catching it.
pub fn streaks(canvas: &mut Canvas, sun: Sun, rng: &mut Rng, count: usize, amount: f32) {
    let u = canvas.unit();
    let (w, height) = (canvas.width, canvas.height);
    let lines: Vec<(f32, f32, f32, f32)> = (0..count)
        .map(|_| {
            let angle = rng.range(0.15, 1.2);
            (angle.cos(), angle.sin(), rng.range(0.0015, 0.006), rng.range(0.3, 1.0))
        })
        .collect();
    canvas.shade_rows_par(0, 0, w, height, |yi, x0, row| {
        let py = (yi as f32 + 0.5) / u - sun.y;
        for (dx_i, pixel) in row.iter_mut().enumerate() {
            let px = ((x0 + dx_i) as f32 + 0.5) / u - sun.x;
            let mut light = 0.0;
            for &(cx, cy, width, strength) in &lines {
                let along = px * cx + py * cy;
                let across = px * cy - py * cx;
                if along > 0.0 {
                    let w = width * (1.0 + along * 1.5);
                    let q = across / w;
                    let q2 = q * q;
                    if q2 < 90.0 {
                        light += strength
                            * (-q2).exp()
                            * (-along * 0.9).exp()
                            * smoothstep(0.0, 0.2, along);
                    }
                }
            }
            *pixel = pixel.screen(sun.color, light * amount);
        }
    });
}

/// A glossy ribbon swept across the picture: a translucent band with bright edges, thick in
/// places and pinched to a hairline in others (the "swoosh").
#[derive(Clone, Copy, Debug)]
pub struct Ribbon {
    pub base: f32,
    pub tilt: f32,
    pub waves: [(f32, f32, f32); 2],
    pub thickness: f32,
    pub pinch: (f32, f32),
    pub color: Rgb,
    pub alpha: f32,
    pub span: (f32, f32),
}

impl Ribbon {
    /// A ribbon around height `base`, its shape from `rng`.
    pub fn random(
        rng: &mut Rng,
        base: f32,
        thickness: f32,
        color: Rgb,
        alpha: f32,
        aspect: f32,
    ) -> Self {
        Ribbon {
            base,
            tilt: rng.range(-0.22, 0.05),
            waves: [
                (rng.range(0.04, 0.10), rng.range(1.2, 2.4), rng.angle()),
                (rng.range(0.01, 0.03), rng.range(3.0, 5.5), rng.angle()),
            ],
            thickness,
            pinch: (rng.range(1.6, 3.2), rng.angle()),
            color,
            alpha,
            span: (rng.range(-0.3, 0.2), aspect + rng.range(-0.2, 0.3)),
        }
    }

    fn center(&self, px: f32) -> f32 {
        let [(a1, f1, p1), (a2, f2, p2)] = self.waves;
        self.base + self.tilt * px + a1 * (f1 * px + p1).sin() + a2 * (f2 * px + p2).sin()
    }
}

#[derive(Clone, Copy)]
struct RibbonCol {
    fade: f32,
    center: f32,
    th: f32,
}

pub fn ribbon(canvas: &mut Canvas, r: Ribbon) {
    let u = canvas.unit();
    let hair = 1.0 / u;
    let (w, height) = (canvas.width, canvas.height);
    let mut cols: Vec<Option<RibbonCol>> = Vec::with_capacity(w);
    let mut x_first = w;
    let mut x_last = 0usize;
    let mut min_y = f32::INFINITY;
    let mut max_y = f32::NEG_INFINITY;
    for xi in 0..w {
        let px = (xi as f32 + 0.5) / u;
        let fade = smoothstep(r.span.0, r.span.0 + 0.35, px)
            * (1.0 - smoothstep(r.span.1 - 0.35, r.span.1, px));
        if fade <= 0.0 {
            cols.push(None);
            continue;
        }
        let pinch = 0.5 + 0.5 * (r.pinch.0 * px + r.pinch.1).sin();
        let th = r.thickness * (0.08 + 0.92 * pinch * pinch) + hair;
        let center = r.center(px);
        let reach = 2.5 * th;
        min_y = min_y.min((center - reach) * u);
        max_y = max_y.max((center + reach) * u);
        x_first = x_first.min(xi);
        x_last = xi + 1;
        cols.push(Some(RibbonCol { fade, center, th }));
    }
    if x_first >= x_last || !min_y.is_finite() {
        return;
    }
    let y0 = (min_y.floor().max(0.0) as usize).min(height);
    let y1 = ((max_y.ceil().max(0.0) as usize) + 1).min(height);
    canvas.shade_rows_par(x_first, y0, x_last, y1, |yi, x0, row| {
        let py = (yi as f32 + 0.5) / u;
        for (dx_i, pixel) in row.iter_mut().enumerate() {
            let Some(col) = cols.get(x0 + dx_i).and_then(|c| *c) else {
                continue;
            };
            let d = (py - col.center) / col.th;
            let ad = d.abs();
            if ad > 2.5 {
                continue;
            }
            // The band: brighter toward its upper edge, like light catching a curved sheet.
            let body = smoothstep(1.0 + hair / col.th, 1.0 - hair / col.th, ad)
                * (0.18 + 0.32 * smoothstep(1.0, -1.0, d));
            // Bright hairlines along both edges, the top one stronger.
            let edge_w = (1.4 * hair) / col.th;
            let t_q = (d + 1.0) / edge_w;
            let t_q2 = t_q * t_q;
            let top = if t_q2 < 90.0 { (-t_q2).exp() * 0.9 } else { 0.0 };
            let b_q = (d - 1.0) / edge_w;
            let b_q2 = b_q * b_q;
            let bottom = if b_q2 < 90.0 { (-b_q2).exp() * 0.45 } else { 0.0 };
            let glow = if ad <= 1.0 { 0.06 } else { (-(ad - 1.0) * 5.0).exp() * 0.06 };
            *pixel = pixel.screen(r.color, (body + top + bottom + glow) * r.alpha * col.fade);
        }
    });
}

/// Faint stars, denser and brighter toward the top.
pub fn stars(canvas: &mut Canvas, seed: u64, floor: f32) {
    let (w, height) = (canvas.width, canvas.height);
    let h = height as f32;
    let cell = (canvas.unit() / 140.0).max(3.0);
    let y_limit = height;
    let max_cx = (((w as f32 - 0.5) / cell).floor().max(0.0) as i32) + 1;
    let max_cy = (((y_limit as f32 - 0.5) / cell).floor().max(0.0) as i32) + 1;
    let star_color = Rgb::new(0.85, 0.92, 1.0);
    for iy in 0..=max_cy {
        let cy = iy as f32;
        let py_start = ((cy * cell - 0.5).floor().max(0.0) as usize).min(y_limit);
        let py_end = ((((cy + 1.0) * cell).ceil().max(0.0) as usize) + 1).min(y_limit);
        for ix in 0..=max_cx {
            let n = hash2(ix, iy, seed ^ 0x57A8);
            if n < 0.965 {
                continue;
            }
            let cx = ix as f32;
            let ox = hash2(ix, iy, seed ^ 0x51) * cell;
            let oy = hash2(ix, iy, seed ^ 0x52) * cell;
            let sx = cx * cell + ox;
            let sy = cy * cell + oy;
            let size = 0.5 + (n - 0.965) * 30.0;
            let size2 = size * size;
            let brightness = 0.4 + (n - 0.965) * 18.0;
            let px_start = ((cx * cell - 0.5).floor().max(0.0) as usize).min(w);
            let px_end = ((((cx + 1.0) * cell).ceil().max(0.0) as usize) + 1).min(w);
            for yi in py_start..py_end {
                let y = yi as f32 + 0.5;
                if (y / cell).floor() as i32 != iy {
                    continue;
                }
                let fade = 1.0 - smoothstep(0.0, floor, y / h);
                let dy = y - sy;
                let dy2 = dy * dy;
                if let Some(row) = canvas.row_mut(yi)
                    && let Some(span) = row.get_mut(px_start..px_end)
                {
                    for (dx_i, pixel) in span.iter_mut().enumerate() {
                        let x = (px_start + dx_i) as f32 + 0.5;
                        if (x / cell).floor() as i32 != ix {
                            continue;
                        }
                        let dx = x - sx;
                        let star = (-(dx * dx + dy2) / size2).exp() * fade;
                        *pixel = pixel.screen(star_color, star * brightness);
                    }
                }
            }
        }
    }
}

#[derive(Clone, Copy)]
struct AuroraCol {
    line: f32,
    up_scale: f32,
    rays: f32,
    presence: f32,
    strength: f32,
}

/// Aurora curtains: folds of light hanging from a wavering line, rays rising from it.
pub fn aurora(canvas: &mut Canvas, rng: &mut Rng, curtains: usize, colors: [Rgb; 3], amount: f32) {
    let u = canvas.unit();
    let (w, height) = (canvas.width, canvas.height);
    let [low, mid, high] = colors;
    let seed = rng.next_u64();
    let folds: Vec<(f32, f32, f32, f32, f32)> = (0..curtains)
        .map(|i| {
            let i = i as f32;
            (
                rng.range(0.32, 0.42) + i * 0.08,
                rng.range(0.05, 0.12),
                rng.range(1.0, 2.2),
                rng.angle(),
                rng.range(0.6, 1.0),
            )
        })
        .collect();
    if folds.is_empty() {
        return;
    }
    // Every noise octave and wave term depends only on `px`, never `py`: precompute once per column.
    let mut table: Vec<AuroraCol> = Vec::with_capacity(w.saturating_mul(folds.len()));
    for xi in 0..w {
        let px = (xi as f32 + 0.5) / u;
        for (k, &(base, amp, freq, phase, strength)) in folds.iter().enumerate() {
            let k = k as u64;
            let wander = fbm(px * 0.9, k as f32 * 3.0, seed ^ k, 4) - 0.5;
            let line = base + amp * (freq * px + phase).sin() + 0.12 * wander;
            let presence = smoothstep(
                0.3,
                0.56,
                fbm(px * 0.7 + 11.0, k as f32 * 7.0 + 1.0, seed ^ 0xB0 ^ k, 3),
            );
            let warp = fbm(px * 2.0, 0.5 + k as f32, seed ^ 0xF0 ^ k, 3) * 3.0;
            let striae = value(px * 34.0 + warp * 6.0, k as f32 * 5.0, seed ^ 0xA1 ^ k);
            let rays = 0.2 + 0.8 * striae * striae;
            table.push(AuroraCol {
                line,
                up_scale: 0.15 + 0.08 * wander,
                rays,
                presence,
                strength,
            });
        }
    }
    let fold_count = folds.len();
    canvas.shade_rows_par(0, 0, w, height, |yi, x0, row| {
        let py = (yi as f32 + 0.5) / u;
        for (dx_i, pixel) in row.iter_mut().enumerate() {
            let base_idx = (x0 + dx_i).saturating_mul(fold_count);
            let Some(cols) = table.get(base_idx..base_idx.saturating_add(fold_count)) else {
                continue;
            };
            let mut out = *pixel;
            for col in cols {
                let dy = py - col.line;
                let fall = if dy > 0.0 { (-dy / 0.018).exp() } else { (dy / col.up_scale).exp() };
                let height = (-dy).max(0.0);
                let color = low
                    .mix(mid, smoothstep(0.02, 0.14, height))
                    .mix(high, smoothstep(0.12, 0.34, height));
                let cq = dy / 0.008;
                let cq2 = cq * cq;
                let core = if cq2 < 90.0 { (-cq2).exp() * 0.3 } else { 0.0 };
                out = out.plus(
                    color.scale((fall * col.rays + core) * col.presence * col.strength * amount),
                );
            }
            *pixel = out;
        }
    });
}
