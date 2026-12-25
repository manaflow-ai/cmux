//! The selection blob (gooey-tabs.md "The blob"): the selected tab's body,
//! rounded on top and running down into the card, with a concave fillet of
//! `feet_radius` at each bottom corner, tangent to the body's side and to the
//! card's top (none on the leading side when `skips_leading`). At rest it is
//! `TabCell.folderPath` exactly (lines and quarter arcs; a quarter arc's
//! cubic is off by under 0.03% of its radius).
//!
//! Smooth unions (`neck`) are real SDF math: the polynomial smooth-min of the
//! blob's and a rounded rect's signed distance fields, its zero contour
//! marched along each of the rest outline's anchor normals (the fixed
//! parameterization), and the displacements Catmull-Rom fitted onto the rest
//! cubics, so the count never changes and a far neighbour leaves the rest
//! outline untouched.

use std::f64::consts::FRAC_1_SQRT_2;

/// Cubic Bezier handle scale for an eighth-circle arc: `4/3 * tan(pi / 16)`.
const EIGHTH_ARC_K: f64 = 0.265_216_489_839_543_93;

use super::{GOO_OUTLINE_POINTS, Outline, Point, finite_or, length_or_zero};

/// `GOO_OUTLINE_POINTS - 1`: the previous anchor, cyclically.
const PREV: usize = 23;
/// The next anchor but one.
const NEXT2: usize = 2;

/// The blob's geometry in the strip's layer coordinates (flipped: `baseline`
/// is the card's top, `top` < `baseline`).
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Blob {
    pub left: f64,
    pub right: f64,
    pub top: f64,
    pub baseline: f64,
    pub corner_radius: f64,
    pub feet_radius: f64,
    /// No leading fillet: the tab sits on the card's own leading edge.
    pub skips_leading: bool,
}

/// A rounded rect (a neighbour, or a dragged tab) in the same coordinates.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct RoundedRect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
    pub radius: f64,
}

/// A blob's resolved shape: finite, ordered, radii clamped the way
/// `folderPath` clamps them, and a fillet radius per side.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub(crate) struct Shape {
    pub left: f64,
    pub right: f64,
    pub top: f64,
    pub baseline: f64,
    pub corner: f64,
    pub feet_leading: f64,
    pub feet_trailing: f64,
}

impl Blob {
    pub(crate) fn shape(&self) -> Shape {
        Shape::new(
            self.left,
            self.right,
            self.top,
            self.baseline,
            self.corner_radius,
            if self.skips_leading { 0. } else { self.feet_radius },
            self.feet_radius,
        )
    }

    pub fn width(&self) -> f64 {
        let s = self.shape();
        s.right - s.left
    }
}

impl Shape {
    pub(crate) fn new(
        left: f64,
        right: f64,
        top: f64,
        baseline: f64,
        corner: f64,
        feet_leading: f64,
        feet_trailing: f64,
    ) -> Self {
        let mut l = finite_or(left, 0.);
        let mut r = finite_or(right, l);
        if r < l {
            let mid = (l + r) * 0.5;
            (l, r) = (mid, mid);
        }
        let baseline = finite_or(baseline, 0.);
        let top = finite_or(top, baseline).min(baseline);
        let (w, h) = (r - l, baseline - top);
        // `folderPath`: min(cornerRadius, width / 2, height / 2).
        let corner = length_or_zero(corner).min(w * 0.5).min(h * 0.5);
        let room = (h - corner).max(0.);
        Self {
            left: l,
            right: r,
            top,
            baseline,
            corner,
            feet_leading: length_or_zero(feet_leading).min(room),
            feet_trailing: length_or_zero(feet_trailing).min(room),
        }
    }

    /// The outline, its top sheared by `lean` points toward +x (0 at the
    /// baseline, `lean` at the top).
    pub(crate) fn outline(&self, lean: f64) -> Outline {
        let Shape {
            left: l,
            right: r,
            top: t,
            baseline: b,
            corner: c,
            feet_leading: fl,
            feet_trailing: ft,
        } = *self;
        let s = FRAC_1_SQRT_2;
        let mut pen = Pen::new(Point::new(l - fl, b));
        // Leading fillet: center (l - fl, b - fl), pi/2 -> 0 (CCW, dir = -1).
        pen.quarter_arc(Point::new(l - fl, b - fl), fl, (0., 1.), (s, s), (1., 0.), -1.);
        pen.line(Point::new(l, t + c), 3);
        // Top-left corner: pi -> 3*pi/2 (CW, dir = +1).
        pen.quarter_arc(Point::new(l + c, t + c), c, (-1., 0.), (-s, -s), (0., -1.), 1.);
        pen.line(Point::new(r - c, t), 6);
        // Top-right corner: 3*pi/2 -> 2*pi (CW, dir = +1).
        pen.quarter_arc(Point::new(r - c, t + c), c, (0., -1.), (s, -s), (1., 0.), 1.);
        pen.line(Point::new(r, b - ft), 3);
        // Trailing fillet: center (r + ft, b - ft), pi -> pi/2 (CCW, dir = -1).
        pen.quarter_arc(Point::new(r + ft, b - ft), ft, (-1., 0.), (-s, s), (0., 1.), -1.);
        pen.line(Point::new(l - fl, b), 4);
        let mut out = pen.out;
        let h = b - t;
        if lean != 0. && lean.is_finite() && h > 0. {
            let inv_h = lean / h;
            for p in &mut out.p {
                p.x += (b - p.y) * inv_h;
            }
        }
        out
    }

    /// Precomputed signed-distance evaluator for the rest shape: the body's
    /// rounded-top box, unioned with each fillet. 1-Lipschitz, exact on the boundary.
    fn sdf(&self) -> ShapeSdf {
        let Shape {
            left: l,
            right: r,
            top: t,
            baseline: b,
            corner: c,
            feet_leading: fl,
            feet_trailing: ft,
        } = *self;
        ShapeSdf {
            body: BoxSdf::new(l, t, r, b, c, 0.),
            lead: (fl > 0.).then(|| {
                (BoxSdf::new(l - fl, b - fl, l, b, 0., 0.), Point::new(l - fl, b - fl), fl)
            }),
            trail: (ft > 0.).then(|| {
                (BoxSdf::new(r, b - ft, r + ft, b, 0., 0.), Point::new(r + ft, b - ft), ft)
            }),
        }
    }
}

impl RoundedRect {
    pub const fn new(x: f64, y: f64, w: f64, h: f64, radius: f64) -> Self {
        Self { x, y, w, h, radius }
    }

    /// Finite, non-negative size, radius at most half the short side.
    pub(crate) fn sanitized(&self) -> Self {
        let x = finite_or(self.x, 0.);
        let y = finite_or(self.y, 0.);
        let w = length_or_zero(self.w);
        let h = length_or_zero(self.h);
        Self { x, y, w, h, radius: length_or_zero(self.radius).min(w * 0.5).min(h * 0.5) }
    }

    fn sdf(&self) -> BoxSdf {
        BoxSdf::new(self.x, self.y, self.x + self.w, self.y + self.h, self.radius, self.radius)
    }

    /// Edge-to-edge distance to the box `l..r` x `t..b` (0 when they touch).
    pub(crate) fn gap_to(&self, l: f64, t: f64, r: f64, b: f64) -> f64 {
        let dx = (self.x - r).max(l - (self.x + self.w)).max(0.);
        let dy = (self.y - b).max(t - (self.y + self.h)).max(0.);
        (dx * dx + dy * dy).sqrt()
    }
}

/// Precomputed signed-distance parameters for a rounded box.
#[derive(Clone, Copy)]
struct BoxSdf {
    cx: f64,
    cy: f64,
    hw: f64,
    hh: f64,
    top_r: f64,
    bottom_r: f64,
}

impl BoxSdf {
    #[inline]
    fn new(x0: f64, y0: f64, x1: f64, y1: f64, top_r: f64, bottom_r: f64) -> Self {
        Self {
            cx: (x0 + x1) * 0.5,
            cy: (y0 + y1) * 0.5,
            hw: (x1 - x0) * 0.5,
            hh: (y1 - y0) * 0.5,
            top_r,
            bottom_r,
        }
    }

    #[inline]
    fn sd(&self, p: Point) -> f64 {
        let rr = if p.y < self.cy { self.top_r } else { self.bottom_r };
        let qx = (p.x - self.cx).abs() - self.hw + rr;
        let qy = (p.y - self.cy).abs() - self.hh + rr;
        let ox = qx.max(0.);
        let oy = qy.max(0.);
        (ox * ox + oy * oy).sqrt() + qx.max(qy).min(0.) - rr
    }
}

/// Precomputed signed-distance parameters for a [`Shape`].
#[derive(Clone, Copy)]
struct ShapeSdf {
    body: BoxSdf,
    lead: Option<(BoxSdf, Point, f64)>,
    trail: Option<(BoxSdf, Point, f64)>,
}

impl ShapeSdf {
    #[inline]
    fn sd(&self, p: Point) -> f64 {
        let mut d = self.body.sd(p);
        if let Some((sq, center, fl)) = self.lead {
            let square = sq.sd(p);
            let dx = p.x - center.x;
            let dy = p.y - center.y;
            d = d.min(square.max(fl - (dx * dx + dy * dy).sqrt()));
        }
        if let Some((sq, center, ft)) = self.trail {
            let square = sq.sd(p);
            let dx = p.x - center.x;
            let dy = p.y - center.y;
            d = d.min(square.max(ft - (dx * dx + dy * dy).sqrt()));
        }
        d
    }
}

/// The polynomial smooth minimum: `min(a, b)`, rounded by up to `k / 4`
/// where the two are within `k` of each other (a plain min for `k` <= 0).
pub fn smooth_min(a: f64, b: f64, k: f64) -> f64 {
    if k.is_nan() || k <= 0. {
        return a.min(b);
    }
    let h = (k - (a - b).abs()).max(0.) / k;
    a.min(b) - h * h * k * 0.25
}

/// Writes an outline cubic by cubic; never past its end.
struct Pen {
    out: Outline,
    at: usize,
    last: Point,
}

impl Pen {
    fn new(start: Point) -> Self {
        let mut pen = Self { out: Outline::default(), at: 0, last: start };
        pen.push(start);
        pen
    }

    fn push(&mut self, p: Point) {
        if let Some(slot) = self.out.p.get_mut(self.at) {
            *slot = p;
        }
        self.at = self.at.saturating_add(1);
        self.last = p;
    }

    fn cubic(&mut self, c1: Point, c2: Point, p: Point) {
        self.push(c1);
        self.push(c2);
        self.push(p);
    }

    /// `n` straight cubics to `to`.
    fn line(&mut self, to: Point, n: u32) {
        let from = self.last;
        let nf = f64::from(n.max(1));
        for i in 0..n.max(1) {
            let a = from.lerp(to, f64::from(i) / nf);
            // The last piece ends exactly on `to` (the path closes on its start).
            let b = if i.saturating_add(1) >= n.max(1) {
                to
            } else {
                from.lerp(to, (f64::from(i) + 1.) / nf)
            };
            self.cubic(a.lerp(b, 1. / 3.), a.lerp(b, 2. / 3.), b);
        }
    }

    /// Two eighth-circle cubics along `center`, `radius` through unit
    /// `(cos, sin)` triples `u0 -> um -> u1` (`dir`: `+1.` CW, `-1.` CCW),
    /// eliminating all runtime `sin`/`cos`/`tan` calls from outline generation.
    fn quarter_arc(
        &mut self,
        center: Point,
        radius: f64,
        (c0, s0): (f64, f64),
        (cm, sm): (f64, f64),
        (c1, s1): (f64, f64),
        dir: f64,
    ) {
        let k = dir * EIGHTH_ARC_K * radius;
        let p0 = Point::new(center.x + radius * c0, center.y + radius * s0);
        let pm = Point::new(center.x + radius * cm, center.y + radius * sm);
        let p1 = Point::new(center.x + radius * c1, center.y + radius * s1);
        let a_c1 = Point::new(p0.x - s0 * k, p0.y + c0 * k);
        let a_c2 = Point::new(pm.x + sm * k, pm.y - cm * k);
        self.cubic(a_c1, a_c2, pm);
        let b_c1 = Point::new(pm.x - sm * k, pm.y + cm * k);
        let b_c2 = Point::new(p1.x + s1 * k, p1.y - c1 * k);
        self.cubic(b_c1, b_c2, p1);
    }
}

/// The blob's outline with its top corners leaning `lean` points toward +x
/// (0: the rest outline, `TabCell.folderPath` to the pixel).
pub fn blob(b: &Blob, lean: f64) -> Outline {
    b.shape().outline(lean)
}

/// The rest outline.
pub fn rest_outline(b: &Blob) -> Outline {
    blob(b, 0.)
}

/// The smooth union of `b` with `other` at goo threshold `k`: `b`'s rest
/// outline when `other` is more than `k` away, else the zero contour of
/// `smooth_min(sd_blob, sd_other, k)` on the rest outline's parameterization.
pub fn neck(b: &Blob, other: &RoundedRect, k: f64) -> Outline {
    let shape = b.shape();
    let other = other.sanitized();
    let k = if k.is_finite() { k.clamp(0., 2000.) } else { 0. };
    let rest = shape.outline(0.);
    if other.w <= 0. || other.h <= 0. {
        return rest;
    }
    let gap = other.gap_to(shape.left, shape.top, shape.right, shape.baseline);
    if gap > k {
        return rest;
    }
    merge(&rest, &shape, &other, k)
}

/// Marches every anchor of `rest` out along its normal to the union's zero
/// contour (stopping half a point inside `other`, which draws itself), then
/// adds the displacements, Catmull-Rom fitted, to the rest cubics.
pub(crate) fn merge(rest: &Outline, shape: &Shape, other: &RoundedRect, k: f64) -> Outline {
    let shape_sdf = shape.sdf();
    let other_sdf = other.sdf();
    let far = Point::new(other_sdf.cx, other_sdf.cy);
    let reach = (other.w * other.w + other.h * other.h).sqrt() + k;
    let mut anchors = [Point::default(); GOO_OUTLINE_POINTS];
    let mut c1s = [Point::default(); GOO_OUTLINE_POINTS];
    let mut c2s = [Point::default(); GOO_OUTLINE_POINTS];
    for (slot, p) in anchors.iter_mut().zip(rest.p.iter().step_by(3)) {
        *slot = *p;
    }
    for (slot, p) in c1s.iter_mut().zip(rest.p.iter().skip(1).step_by(3)) {
        *slot = *p;
    }
    for (slot, p) in c2s.iter_mut().zip(rest.p.iter().skip(2).step_by(3)) {
        *slot = *p;
    }
    let mut d = [Point::default(); GOO_OUTLINE_POINTS];
    let mut pinned = [true; GOO_OUTLINE_POINTS];
    for (i, (slot, pin)) in d.iter_mut().zip(pinned.iter_mut()).enumerate() {
        let a = at(&anchors, i, 0);
        let c_in = at(&c2s, i, PREV);
        let Some(n) = normal(c_in, a, at(&c1s, i, 0), at(&anchors, i, PREV), at(&anchors, i, 1))
        else {
            continue;
        };
        // The card's top stays put.
        if n.y > 0.7 && (a.y - shape.baseline).abs() < 0.5 {
            continue;
        }
        *pin = false;
        let max_len = (a.sub(far).len() + reach).min(4000.);
        let t = march(a, n, &shape_sdf, &other_sdf, k, max_len);
        if t > 0.01 {
            *slot = n.scale(t);
        }
    }
    let mut out = *rest;
    let mut w = 0usize;
    let mut put = |p: Point| {
        if let Some(slot) = out.p.get_mut(w) {
            *slot = p;
        }
        w = w.saturating_add(1);
    };
    put(at(&anchors, 0, 0).add(at(&d, 0, 0)));
    for i in 0..GOO_OUTLINE_POINTS {
        let (dm, d0, d1, d2) = (at(&d, i, PREV), at(&d, i, 0), at(&d, i, 1), at(&d, i, NEXT2));
        // Catmull-Rom tangents of the displacement, none at a pinned anchor.
        let free =
            |j: usize| pinned.get(j.checked_rem(GOO_OUTLINE_POINTS).unwrap_or(0)) == Some(&false);
        let t0 = if free(i) { d1.sub(dm).scale(1. / 6.) } else { Point::default() };
        let t1 = if free(i.wrapping_add(1)) { d2.sub(d0).scale(1. / 6.) } else { Point::default() };
        put(at(&c1s, i, 0).add(d0).add(t0));
        put(at(&c2s, i, 0).add(d1).sub(t1));
        put(at(&anchors, i, 1).add(d1));
    }
    out
}

/// `arr[(i + off) % N]`.
fn at(arr: &[Point; GOO_OUTLINE_POINTS], i: usize, off: usize) -> Point {
    let j = i.wrapping_add(off).checked_rem(GOO_OUTLINE_POINTS).unwrap_or(0);
    arr.get(j).copied().unwrap_or_default()
}

/// The outward unit normal at anchor `a` (incoming control `c_in`, outgoing
/// `c_out`, neighbouring anchors `prev`, `next`); None where it is undefined.
fn normal(c_in: Point, a: Point, c_out: Point, prev: Point, next: Point) -> Option<Point> {
    let unit = |v: Point| {
        let l = v.len();
        if l > 1e-9 { v.scale(1. / l) } else { Point::default() }
    };
    let mut t = unit(a.sub(c_in)).add(unit(c_out.sub(a)));
    if t.len() < 1e-6 {
        t = next.sub(prev);
    }
    let l = t.len();
    if l.is_nan() || l <= 1e-6 {
        return None;
    }
    // The path runs clockwise on screen (y down): outward is (ty, -tx).
    Some(Point::new(t.y / l, -t.x / l))
}

/// Distance along `n` from `o` to the first exit of the smooth-union zero
/// contour, or to half a point inside `other_sdf`, whichever comes first.
/// Evaluates `other_sdf.sd(p)` once per march step (shared by stop + smooth_min).
fn march(
    o: Point,
    n: Point,
    shape_sdf: &ShapeSdf,
    other_sdf: &BoxSdf,
    k: f64,
    max_len: f64,
) -> f64 {
    let mut prev = 0.;
    let mut t = 0.;
    for _ in 0..256 {
        let p = Point::new(o.x + n.x * t, o.y + n.y * t);
        let od = other_sdf.sd(p);
        if od <= -0.5 {
            return t;
        }
        let f = smooth_min(shape_sdf.sd(p), od, k);
        if !f.is_finite() {
            return prev;
        }
        if f > 0. {
            let (mut lo, mut hi) = (prev, t);
            for _ in 0..24 {
                let mid = (lo + hi) * 0.5;
                let mp = Point::new(o.x + n.x * mid, o.y + n.y * mid);
                if smooth_min(shape_sdf.sd(mp), other_sdf.sd(mp), k) > 0. {
                    hi = mid;
                } else {
                    lo = mid;
                }
            }
            return lo;
        }
        prev = t;
        // 1-Lipschitz field: a step of |f| never skips an exit.
        t += (-f).clamp(0.25, 16.);
        if t > max_len {
            return prev;
        }
    }
    prev
}

#[cfg(test)]
#[path = "blob_tests.rs"]
mod tests;
