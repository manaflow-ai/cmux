//! The agent cursor's shape, platform-free: cmux Computer Use's logo without
//! its midnight tile, the rounded blue kite
//! (https://github.com/manaflow-ai/cmux/issues/65900). The macOS overlay draws
//! it with CoreGraphics from these constants (`platform/macos/overlay.rs`);
//! the Linux overlays (X11, wlroots), which have no 2D library, draw it with
//! [`bitmap`], a small software rasterizer, so a Cloud machine's desktop shows
//! the same cursor as the Mac.

/// The cursor's side, in points.
pub const SIZE: f64 = 24.0;
/// The kite's tip inside the cursor's box (points from its top-left): the
/// event's point is where it lands.
pub const TIP: (f64, f64) = (2.5, 2.5);

/// The kite's corners in the tile's 192-pixel grid (y down), each with the
/// radius it is rounded by: the tip, the right wing, the notch, the tail
/// (`computerUseTile.png` in webviews, also `ComputerUseIcon.icns`).
pub const KITE: [(f64, f64, f64); 4] =
    [(21.0, 28.0, 16.0), (168.0, 91.0, 8.0), (112.0, 124.0, 6.0), (84.5, 190.0, 15.0)];
/// The rounded tip's apex in the tile's grid: it lands on [`TIP`].
pub const KITE_APEX: (f64, f64) = (38.4, 45.9);
/// Cursor points per tile pixel (the kite is about 19 points across).
pub const KITE_SCALE: f64 = 0.15;
/// The logo's fill, top-left to bottom-right: sky, cmux blue, deep blue
/// (sampled from the tile), at these places along the gradient.
pub const KITE_STOPS: [([u8; 3], f64); 3] =
    [([0x62, 0xD8, 0xFB], 0.0), ([0x26, 0x91, 0xFC], 0.45), ([0x30, 0x60, 0xF6], 1.0)];
/// The gradient's ends in the tile's grid.
pub const KITE_GRADIENT: [(f64, f64); 2] = [(38.4, 45.9), (115.0, 145.0)];
/// The soft shadow under the kite, so it reads on light and dark content
/// alike: its color (0 to 1), opacity, downward offset and blur, in points.
pub const SHADOW_RGB: [f64; 3] = [0.0, 0.05, 0.2];
pub const SHADOW_ALPHA: f64 = 0.45;
pub const SHADOW_OFFSET: f64 = 0.5;
pub const SHADOW_BLUR: f64 = 1.5;

/// A point of the tile's grid in cursor points (y down).
pub fn point((x, y): (f64, f64)) -> (f64, f64) {
    (TIP.0 + (x - KITE_APEX.0) * KITE_SCALE, TIP.1 + (y - KITE_APEX.1) * KITE_SCALE)
}

/// The kite's outline in cursor points (y down): each corner rounded as
/// CoreGraphics' arc-to-point rounds it (the arc of its radius tangent to
/// both edges), the arcs sampled finely enough for a 24-point cursor.
pub fn outline() -> Vec<(f64, f64)> {
    const STEPS: usize = 12;
    let n = KITE.len();
    let mut out = Vec::with_capacity(n * (STEPS + 1));
    for i in 0..n {
        let (cx, cy, radius) = KITE[i];
        let (px, py, _) = KITE[(i + n - 1) % n];
        let (nx, ny, _) = KITE[(i + 1) % n];
        let unit = |dx: f64, dy: f64| {
            let len = dx.hypot(dy);
            (dx / len, dy / len)
        };
        let (ax, ay) = unit(px - cx, py - cy);
        let (bx, by) = unit(nx - cx, ny - cy);
        let angle = (ax * bx + ay * by).clamp(-1.0, 1.0).acos();
        let half = angle / 2.0;
        // The tangent points on both edges, and the arc's center on the bisector.
        let reach = radius / half.tan();
        let (sx, sy) = unit(ax + bx, ay + by);
        let center = (cx + sx * radius / half.sin(), cy + sy * radius / half.sin());
        let from = (cx + ax * reach, cy + ay * reach);
        let to = (cx + bx * reach, cy + by * reach);
        let a0 = (from.1 - center.1).atan2(from.0 - center.0);
        let a1 = (to.1 - center.1).atan2(to.0 - center.0);
        // The short way round (the arc inside the corner).
        let mut sweep = a1 - a0;
        while sweep > std::f64::consts::PI {
            sweep -= std::f64::consts::TAU;
        }
        while sweep < -std::f64::consts::PI {
            sweep += std::f64::consts::TAU;
        }
        for step in 0..=STEPS {
            let a = a0 + sweep * step as f64 / STEPS as f64;
            out.push(point((center.0 + radius * a.cos(), center.1 + radius * a.sin())));
        }
    }
    out
}

fn inside(x: f64, y: f64, poly: &[(f64, f64)]) -> bool {
    let mut hit = false;
    let previous = poly.iter().cycle().skip(poly.len().saturating_sub(1));
    for (&(xi, yi), &(xj, yj)) in poly.iter().zip(previous) {
        if (yi > y) != (yj > y) && x < (xj - xi) * (y - yi) / (yj - yi) + xi {
            hit = !hit;
        }
    }
    hit
}

/// The gradient's color at a cursor point, extended past both ends.
fn fill(x: f64, y: f64) -> [f64; 3] {
    let (g0, g1) = (point(KITE_GRADIENT[0]), point(KITE_GRADIENT[1]));
    let (dx, dy) = (g1.0 - g0.0, g1.1 - g0.1);
    let t = (((x - g0.0) * dx + (y - g0.1) * dy) / (dx * dx + dy * dy)).clamp(0.0, 1.0);
    let mut lower = KITE_STOPS[0];
    for stop in KITE_STOPS {
        if stop.1 <= t {
            lower = stop;
        }
    }
    let upper = KITE_STOPS.iter().find(|s| s.1 >= t).copied().unwrap_or(lower);
    let span = upper.1 - lower.1;
    let k = if span > 0.0 { (t - lower.1) / span } else { 0.0 };
    std::array::from_fn(|c| {
        (f64::from(lower.0[c]) + (f64::from(upper.0[c]) - f64::from(lower.0[c])) * k) / 255.0
    })
}

/// One horizontal then one vertical box blur of `radius` pixels.
fn blur(values: &[f64], side: usize, radius: usize) -> Vec<f64> {
    if radius == 0 {
        return values.to_vec();
    }
    let pass = |src: &[f64], horizontal: bool| -> Vec<f64> {
        let mut out = vec![0.0; src.len()];
        for row in 0..side {
            for col in 0..side {
                let mut sum = 0.0;
                for k in col.saturating_sub(radius)..=(col + radius).min(side - 1) {
                    sum += if horizontal { src[row * side + k] } else { src[k * side + row] };
                }
                let at = if horizontal { row * side + col } else { col * side + row };
                out[at] = sum / (2 * radius + 1) as f64;
            }
        }
        out
    };
    pass(&pass(values, true), false)
}

/// The kite at `scale` pixels per point: premultiplied BGRA pixels (rows
/// top-down; the byte order of X11 ARGB visuals and wl_shm ARGB8888), the
/// side in pixels, and a mask of the kite's own pixels (at least half
/// covered; the shadow is not in it), for a window that has no alpha and is
/// cut to the kite's shape instead.
pub fn bitmap(scale: f64) -> (Vec<u8>, usize, Vec<bool>) {
    const SUB: usize = 4;
    let side = (SIZE * scale).round() as usize;
    let poly = outline();
    let mut coverage = vec![0.0; side * side];
    for row in 0..side {
        for col in 0..side {
            let mut hits = 0;
            for sy in 0..SUB {
                for sx in 0..SUB {
                    let x = (col as f64 + (sx as f64 + 0.5) / SUB as f64) / scale;
                    let y = (row as f64 + (sy as f64 + 0.5) / SUB as f64) / scale;
                    hits += usize::from(inside(x, y, &poly));
                }
            }
            coverage[row * side + col] = hits as f64 / (SUB * SUB) as f64;
        }
    }
    // The shadow: the kite's coverage moved down and blurred.
    let shift = (SHADOW_OFFSET * scale).round() as usize;
    let mut moved = vec![0.0; side * side];
    for row in shift..side {
        for col in 0..side {
            moved[row * side + col] = coverage[(row - shift) * side + col];
        }
    }
    let shadow = blur(&moved, side, (SHADOW_BLUR * scale / 2.0).round().max(1.0) as usize);
    let mut pixels = vec![0_u8; side * side * 4];
    let mut mask = vec![false; side * side];
    for row in 0..side {
        for col in 0..side {
            let i = row * side + col;
            let kite = coverage[i];
            let rgb = fill((col as f64 + 0.5) / scale, (row as f64 + 0.5) / scale);
            let under = shadow[i] * SHADOW_ALPHA;
            // The kite over its shadow, premultiplied.
            let alpha = kite + under * (1.0 - kite);
            let color: [f64; 3] =
                std::array::from_fn(|c| rgb[c] * kite + SHADOW_RGB[c] * under * (1.0 - kite));
            let byte = |v: f64| (v.clamp(0.0, 1.0) * 255.0).round() as u8;
            pixels[i * 4..i * 4 + 4].copy_from_slice(&[
                byte(color[2]),
                byte(color[1]),
                byte(color[0]),
                byte(alpha),
            ]);
            mask[i] = kite >= 0.5;
        }
    }
    (pixels, side, mask)
}

#[cfg(test)]
#[path = "cursor_kite_tests.rs"]
mod tests;
