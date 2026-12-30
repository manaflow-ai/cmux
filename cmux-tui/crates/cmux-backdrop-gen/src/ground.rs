//! What the sky meets: lagoon water with caustics and glitter, a still mirror of the sky,
//! glossy rolling hills and a fringe of grass.

use crate::canvas::{Canvas, Rgb, gradient, smoothstep};
use crate::noise::{Rng, fbm3_seeded, fbm4_seeded, hash2, hash2_seed, value};

/// Bright, web-like caustic lines (ridges of warped noise) in 0..1.
#[derive(Clone, Copy)]
struct CausticSeeds {
    wx: [u64; 3],
    wy: [u64; 3],
    s1: u64,
    s2: u64,
}

impl CausticSeeds {
    fn new(seed: u64) -> Self {
        let sx = seed ^ 0x11;
        let sy = seed ^ 0x12;
        Self {
            wx: [
                hash2_seed(sx),
                hash2_seed(sx.wrapping_add(0x632B_E59B)),
                hash2_seed(sx.wrapping_add(2u64.wrapping_mul(0x632B_E59B))),
            ],
            wy: [
                hash2_seed(sy),
                hash2_seed(sy.wrapping_add(0x632B_E59B)),
                hash2_seed(sy.wrapping_add(2u64.wrapping_mul(0x632B_E59B))),
            ],
            s1: seed ^ 0x21,
            s2: seed ^ 0x22,
        }
    }

    #[inline]
    fn eval(&self, x: f32, y: f32) -> f32 {
        let [wx0, wx1, wx2] = self.wx;
        let [wy0, wy1, wy2] = self.wy;
        let warp_x = fbm3_seeded(x * 0.6, y * 0.6, wx0, wx1, wx2);
        let warp_y = fbm3_seeded(x * 0.6 + 5.2, y * 0.6 + 1.3, wy0, wy1, wy2);
        let n1 = value(x + warp_x * 2.5, y + warp_y * 2.5, self.s1);
        let r1 = 1.0 - (2.0 * n1 - 1.0).abs();
        let r1_2 = r1 * r1;
        let r1_6 = r1_2 * r1_2 * r1_2;
        let n2 = value(x * 1.9 + warp_x * 2.5, y * 1.9 + warp_y * 2.5, self.s2);
        let r2 = 1.0 - (2.0 * n2 - 1.0).abs();
        let r2_2 = r2 * r2;
        let r2_6 = r2_2 * r2_2 * r2_2;
        r1_6 * 0.8 + r2_6 * 0.45
    }
}

/// Points of sunlight on water: one in a few cells of `cell` pixels lights a tiny, wide spark.
#[inline]
fn glitter(x: f32, y: f32, cell: f32, seed: u64) -> f32 {
    let (cx, cy) = ((x / (cell * 2.0)).floor(), (y / cell).floor());
    let (ix, iy) = (cx as i32, cy as i32);
    let n = hash2(ix, iy, seed ^ 0x41);
    if n < 0.9 {
        return 0.0;
    }
    let sx = (cx + 0.2 + 0.6 * hash2(ix, iy, seed ^ 0x42)) * cell * 2.0;
    let sy = (cy + 0.5) * cell;
    let (dx, dy) = ((x - sx) / (cell * 0.5), (y - sy) / (cell * 0.18));
    (-(dx * dx + dy * dy)).exp() * (n - 0.9) * 14.0
}

/// Lagoon water below `horizon` (a height fraction): deep turquoise turning to clear aqua at
/// the front, the sky mirrored near the horizon, caustics on the shallows, the sun's glitter.
pub fn lagoon(canvas: &mut Canvas, horizon: f32, stops: &[(f32, Rgb)], sun_x: f32, seed: u64) {
    let (u, w, h) = (canvas.unit(), canvas.width as f32, canvas.height as f32);
    let (width, height) = (canvas.width, canvas.height);
    let hy = horizon * h;
    // Maximum reflected y is `2*hy - (hy - 1.5) + max_ripple*2 <= hy + 8`; only clone up to there.
    let sky_rows = ((hy + 12.0).ceil().max(1.0) as usize).min(height);
    let sky = canvas.clone_top_rows(sky_rows);
    let y0 = ((hy - 1.5).floor().max(0.0) as usize).min(height);
    let rseed = seed ^ 0x31;
    let rs0 = hash2_seed(rseed);
    let rs1 = hash2_seed(rseed.wrapping_add(0x632B_E59B));
    let rs2 = hash2_seed(rseed.wrapping_add(2u64.wrapping_mul(0x632B_E59B)));
    let rs3 = hash2_seed(rseed.wrapping_add(3u64.wrapping_mul(0x632B_E59B)));
    let caustics = CausticSeeds::new(seed);
    canvas.shade_rows_par(0, y0, width, height, |yi, x0, row| {
        let y = yi as f32 + 0.5;
        if y < hy - 1.5 {
            return;
        }
        let t = ((y - hy) / (h - hy)).clamp(0.0, 1.0);
        let depth = t + 0.06;
        let wz = 1.0 / depth;
        let base = gradient(stops, t);
        let one_minus_t = 1.0 - t;
        let omt2 = one_minus_t * one_minus_t;
        let fresnel = omt2 * omt2 * one_minus_t * 0.85;
        let caustic_fade = smoothstep(0.12, 0.7, t);
        let col_scale = 0.04 + 0.3 * t;
        let glitter_cell = 2.0 + 7.0 * t;
        let glitter_fade = 1.0 - t * 0.5;
        let line = (-((y - hy) / 2.5).powi(2)).exp() * 0.7;
        let blend = smoothstep(hy - 1.5, hy + 1.5, y);
        let y_mirror = 2.0 * hy - y;
        let caustic_color = Rgb::new(0.85, 1.0, 0.98);
        for (dx_i, pixel) in row.iter_mut().enumerate() {
            let x = (x0 + dx_i) as f32 + 0.5;
            let wx = (x - w * 0.5) / u / depth;
            let ripple =
                (fbm4_seeded(wx * 1.2, wz * 3.0, rs0, rs1, rs2, rs3) - 0.5) * 6.0 * one_minus_t;
            let mirrored = sky.sample(x + ripple, (y_mirror - ripple * 2.0).max(0.0));
            let mut out = base.mix(mirrored, fresnel);
            // Caustics, stronger in the shallows at the front.
            if caustic_fade > 0.0 {
                let caustic_amt = caustics.eval(wx * 4.0, wz * 3.0) * caustic_fade * 0.9;
                out = out.screen(caustic_color, caustic_amt);
            }
            // The sun's glitter: a column of sparks under it (check sparse spark before exp!).
            let spark = glitter(x, y, glitter_cell, seed);
            if spark > 0.0 {
                let column = (-((x / u - sun_x) / col_scale).powi(2)).exp();
                out = out.screen(Rgb::WHITE, column * spark * glitter_fade);
            }
            // A bright line where water meets sky.
            *pixel = pixel.mix(out.screen(Rgb::WHITE, line), blend);
        }
    });
}

/// A calm, dark mirror below `horizon`: the sky above reflected, dimmed and gently rippled.
pub fn mirror(canvas: &mut Canvas, horizon: f32, tint: Rgb, seed: u64) {
    let (u, h) = (canvas.unit(), canvas.height as f32);
    let (width, height) = (canvas.width, canvas.height);
    let hy = horizon * h;
    let sky_rows = ((hy + 2.0).ceil().max(1.0) as usize).min(height);
    let sky = canvas.clone_top_rows(sky_rows);
    let y0 = (hy.floor().max(0.0) as usize).min(height);
    let line_tint = Rgb::new(0.7, 0.95, 1.0);
    canvas.shade_rows_par(0, y0, width, height, |yi, x0, row| {
        let y = yi as f32 + 0.5;
        if y < hy {
            return;
        }
        let t = ((y - hy) / (h - hy)).clamp(0.0, 1.0);
        let y_noise = (y - hy) / u * 40.0 / (t + 0.1);
        let wobble_t = 0.3 + t;
        let y_reflected = (2.0 * hy - y).max(0.0);
        let dim = 0.75 - 0.35 * t;
        let line = (-((y - hy) / 2.0).powi(2)).exp() * 0.5;
        let blend = smoothstep(hy, hy + 1.5, y);
        for (dx_i, pixel) in row.iter_mut().enumerate() {
            let x = (x0 + dx_i) as f32 + 0.5;
            let wobble = (value(x / u * 3.0, y_noise, seed ^ 0x61) - 0.5) * 10.0 * wobble_t;
            let reflected = sky.sample(x + wobble, y_reflected);
            let out = reflected.times(tint).scale(dim);
            *pixel = pixel.mix(out.screen(line_tint, line), blend);
        }
    });
}

/// One rolling hill line: its ridge height at x, colours and gloss.
#[derive(Clone, Copy, Debug)]
pub struct Hill {
    pub base: f32,
    pub waves: [(f32, f32, f32); 2],
    pub top: Rgb,
    pub bottom: Rgb,
    pub gloss: f32,
    pub seed: u64,
}

impl Hill {
    pub fn random(rng: &mut Rng, base: f32, top: Rgb, bottom: Rgb, gloss: f32) -> Self {
        Hill {
            base,
            waves: [
                (rng.range(0.05, 0.09), rng.range(1.1, 2.0), rng.angle()),
                (rng.range(0.015, 0.03), rng.range(2.5, 4.5), rng.angle()),
            ],
            top,
            bottom,
            gloss,
            seed: rng.next_u64(),
        }
    }

    fn ridge(&self, px: f32) -> f32 {
        let [(a1, f1, p1), (a2, f2, p2)] = self.waves;
        self.base - a1 * (f1 * px + p1).sin() - a2 * (f2 * px + p2).sin()
    }
}

pub fn hill(canvas: &mut Canvas, hill: Hill) {
    let u = canvas.unit();
    let px_unit = 1.0 / u;
    let (width, height) = (canvas.width, canvas.height);
    let mut ridges = Vec::with_capacity(width);
    let mut min_ridge = f32::INFINITY;
    for xi in 0..width {
        let r = hill.ridge((xi as f32 + 0.5) / u);
        min_ridge = min_ridge.min(r);
        ridges.push(r);
    }
    let y0 = (((min_ridge - px_unit * 2.0) * u).floor().max(0.0) as usize).min(height);
    let gloss_tint = Rgb::new(0.92, 1.0, 0.75);
    let hs0 = hash2_seed(hill.seed);
    let hs1 = hash2_seed(hill.seed.wrapping_add(0x632B_E59B));
    let hs2 = hash2_seed(hill.seed.wrapping_add(2u64.wrapping_mul(0x632B_E59B)));
    let hs3 = hash2_seed(hill.seed.wrapping_add(3u64.wrapping_mul(0x632B_E59B)));
    canvas.shade_rows_par(0, y0, width, height, |yi, x0, row| {
        let py = (yi as f32 + 0.5) / u;
        for (dx_i, pixel) in row.iter_mut().enumerate() {
            let ridge = ridges.get(x0 + dx_i).copied().unwrap_or(hill.base);
            let below = py - ridge;
            if below < -px_unit * 2.0 {
                continue;
            }
            let px = ((x0 + dx_i) as f32 + 0.5) / u;
            let cover = smoothstep(-px_unit, px_unit, below);
            let shade = smoothstep(0.0, 0.28, below);
            // Soft lit and shaded patches, like light across turf.
            let patch = fbm4_seeded(px * 2.2, py * 4.0, hs0, hs1, hs2, hs3);
            let mut col = hill.top.mix(hill.bottom, shade).scale(0.86 + 0.28 * patch);
            // Gloss: a bright rim just under the ridge and a broad sheen below it.
            let rim = if below < 0.72 { (-below / 0.008).exp() * 0.4 } else { 0.0 };
            let sq = (below - 0.05) / 0.04;
            let sq2 = sq * sq;
            let sheen = if sq2 < 90.0 { (-sq2).exp() * 0.1 } else { 0.0 };
            let g_amt = (rim + sheen) * hill.gloss;
            if g_amt > 0.0 {
                col = col.screen(gloss_tint, g_amt);
            }
            *pixel = pixel.mix(col, cover);
        }
    });
}

/// A fringe of grass blades along the bottom edge.
#[derive(Clone, Copy, Debug)]
pub struct Grass {
    /// Where the blades are rooted, in units from the top.
    pub ground: f32,
    /// The tallest blade, in units.
    pub height: f32,
    pub spacing: f32,
    /// Extra edge softness in pixels, like an out-of-focus foreground.
    pub blur: f32,
    pub base: Rgb,
    pub tip: Rgb,
    pub seed: u64,
}

#[derive(Clone, Copy)]
struct Blade {
    tall: f32,
    lean_scale: f32,
    base_centre: f32,
}

pub fn grass(canvas: &mut Canvas, g: Grass) {
    let Grass { ground, height, spacing, blur, base, tip, seed } = g;
    let u = canvas.unit();
    let soft = (1.0 + blur) / u;
    let (width, canvas_h) = (canvas.width, canvas.height);

    let mut roots = Vec::with_capacity(width);
    let mut min_root = f32::INFINITY;
    for xi in 0..width {
        let px = (xi as f32 + 0.5) / u;
        let root = ground + 0.01 * (px * 3.0).sin();
        min_root = min_root.min(root);
        roots.push(root);
    }
    let y0 = (((min_root - height * 1.6) * u).floor().max(0.0) as usize).min(canvas_h);
    if y0 >= canvas_h {
        return;
    }

    let min_cell = ((0.5 / u / spacing).floor() as i32) - 2;
    let max_cell = ((((width as f32 - 0.5) / u) / spacing).floor() as i32) + 2;
    let blade_count = (max_cell - min_cell + 1).max(0) as usize;
    let mut blades = Vec::with_capacity(blade_count);
    for i in min_cell..=max_cell {
        let tall = height * (0.45 + 0.9 * hash2(i, 7, seed));
        let lean = (hash2(i, 11, seed) - 0.5) * 2.2;
        let base_centre = (i as f32 + 0.5 + (hash2(i, 13, seed) - 0.5) * 0.8) * spacing;
        blades.push(Blade { tall, lean_scale: lean * tall * 0.6, base_centre });
    }
    let dark_base = base.scale(0.8);

    canvas.shade_rows_par(0, y0, width, canvas_h, |yi, x0, row| {
        let py = (yi as f32 + 0.5) / u;
        for (dx_i, pixel) in row.iter_mut().enumerate() {
            let root = roots.get(x0 + dx_i).copied().unwrap_or(ground);
            let rise = root - py;
            if rise > height * 1.6 {
                continue;
            }
            if rise < 0.0 {
                *pixel = pixel.mix(dark_base, smoothstep(0.0, soft, -rise));
                continue;
            }
            let px = ((x0 + dx_i) as f32 + 0.5) / u;
            let mut cover: f32 = 0.0;
            let mut tipness: f32 = 0.0;
            let cell = (px / spacing).floor() as i32;
            for k in -2..=2 {
                let idx = (cell + k - min_cell) as usize;
                let Some(blade) = blades.get(idx) else {
                    continue;
                };
                if rise > blade.tall {
                    continue;
                }
                let along = rise / blade.tall;
                let centre = blade.base_centre + blade.lean_scale * along * along;
                let dist = (px - centre).abs();
                if dist >= spacing * 0.55 + soft {
                    continue;
                }
                let half = spacing * 0.55 * (1.0 - along).powf(0.8);
                let inside = smoothstep(half + soft, half - soft, dist);
                if inside > cover {
                    cover = inside;
                    tipness = along;
                }
            }
            if cover <= 0.0 {
                continue;
            }
            let shade = value(px * 30.0, py * 2.0, seed ^ 0x71);
            let col = base.mix(tip, smoothstep(0.0, 1.0, tipness) * (0.7 + 0.3 * shade));
            *pixel = pixel.mix(col, cover);
        }
    });
}
