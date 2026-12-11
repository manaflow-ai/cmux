//! `StaticStatusGlyph`'s logic (StaticStatusGlyph.swift, StaticStatusGlyph.generated.swift): a
//! state's glyph, the Dots and Pictograms variants, its plan, and its path in a rect. The art
//! itself is `static_glyph_table.rs`, read from schemas/status-glyphs/static-status.json (the
//! source scripts/cmux-next/gen-status-glyphs.py writes the Swift and TypeScript copies from).

use super::BlockedKind;
use super::State;
use super::mark::StatusMark;
use super::plan::{Glyph, Plan};
pub use super::static_glyph_table::StaticStatusGlyph;
use crate::ops::{OpError, OpResult, parse, reply};
use crate::tokens::plus_button::Rect;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::f64::consts::PI;

/// One op of a glyph's art on its y-down grid, as the JSON writes it: `Curve` is
/// (control 1, control 2, end); `Arc` is (cx, cy, r, start degrees, end degrees).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", content = "args", rename_all = "camelCase")]
pub enum Op {
    Move(f64, f64),
    Line(f64, f64),
    Curve(f64, f64, f64, f64, f64, f64),
    Close,
    Rect(f64, f64, f64, f64),
    Circle(f64, f64, f64),
    Arc(f64, f64, f64, f64, f64),
}

/// A CGPath element, as the Swift calls build it (angles in radians, CG's `clockwise`).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
pub enum PathOp {
    Move { x: f64, y: f64 },
    Line { x: f64, y: f64 },
    Curve { c1x: f64, c1y: f64, c2x: f64, c2y: f64, x: f64, y: f64 },
    Quad { cx: f64, cy: f64, x: f64, y: f64 },
    Close,
    Rect { x: f64, y: f64, width: f64, height: f64 },
    Ellipse { x: f64, y: f64, width: f64, height: f64 },
    RoundedRect { x: f64, y: f64, width: f64, height: f64, radius: f64 },
    Arc { cx: f64, cy: f64, radius: f64, start: f64, end: f64, clockwise: bool },
}

/// A CGAffineTransform.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Transform {
    pub a: f64,
    pub b: f64,
    pub c: f64,
    pub d: f64,
    pub tx: f64,
    pub ty: f64,
}

impl Transform {
    pub fn apply(&self, x: f64, y: f64) -> (f64, f64) {
        (self.a * x + self.c * y + self.tx, self.b * x + self.d * y + self.ty)
    }
}

/// A glyph's path in a rect: grid-space ops and the transform placing them (y-up), filled
/// even-odd.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GlyphPath {
    pub hinted: bool,
    pub grid: f64,
    pub transform: Transform,
    pub ops: Vec<PathOp>,
}

impl GlyphPath {
    /// `boundingBoxOfPath` for the glyphs' circles and rects (the on-curve extremes); arcs and
    /// curves count their end points.
    pub fn bounding_box(&self) -> Rect {
        let mut points = Vec::new();
        for op in &self.ops {
            match *op {
                PathOp::Move { x, y } | PathOp::Line { x, y } => points.push((x, y)),
                PathOp::Curve { x, y, .. } | PathOp::Quad { x, y, .. } => points.push((x, y)),
                PathOp::Rect { x, y, width, height }
                | PathOp::Ellipse { x, y, width, height }
                | PathOp::RoundedRect { x, y, width, height, .. } => {
                    points.push((x, y));
                    points.push((x + width, y + height));
                }
                PathOp::Arc { cx, cy, radius, start, end, .. } => {
                    points.push((cx + radius * start.cos(), cy + radius * start.sin()));
                    points.push((cx + radius * end.cos(), cy + radius * end.sin()));
                }
                PathOp::Close => {}
            }
        }
        let placed: Vec<(f64, f64)> =
            points.into_iter().map(|(x, y)| self.transform.apply(x, y)).collect();
        if placed.is_empty() {
            return Rect::NULL;
        }
        let min_x = placed.iter().map(|p| p.0).fold(f64::INFINITY, f64::min);
        let max_x = placed.iter().map(|p| p.0).fold(f64::NEG_INFINITY, f64::max);
        let min_y = placed.iter().map(|p| p.1).fold(f64::INFINITY, f64::min);
        let max_y = placed.iter().map(|p| p.1).fold(f64::NEG_INFINITY, f64::max);
        Rect::new(min_x, min_y, max_x - min_x, max_y - min_y)
    }
}

/// The generator's `num`: three decimals at most (`"%.3f"`).
fn num(value: f64) -> f64 {
    if value == value.trunc() {
        return value;
    }
    format!("{value:.3}").parse().unwrap_or(value)
}

/// The generator's `angle`: degrees as the Swift writes them, `±.pi * num(|deg| / 180)`.
pub fn swift_angle(degrees: f64) -> f64 {
    if degrees == 0.0 {
        return 0.0;
    }
    let share = degrees.abs() / 180.0;
    let turn = if share == 1.0 { PI } else { PI * num(share) };
    if degrees < 0.0 { -turn } else { turn }
}

impl StaticStatusGlyph {
    /// `init?(_ state:)` (StaticStatusGlyph.swift lines 7-16): busy and paused have none.
    pub fn from_state(state: State) -> Option<StaticStatusGlyph> {
        Some(match state {
            State::Idle => StaticStatusGlyph::Idle,
            State::Working { .. } => StaticStatusGlyph::Working,
            State::Waiting { kind } => match kind {
                Some(BlockedKind::Permission) | Some(BlockedKind::Auth) => {
                    StaticStatusGlyph::Permission
                }
                _ => StaticStatusGlyph::Waiting,
            },
            State::Success => StaticStatusGlyph::Done,
            State::Error => StaticStatusGlyph::Error,
            State::Busy { .. } | State::Paused { .. } => return None,
        })
    }

    /// `plan` (line 19): the glyph as a still mark in its tint.
    pub fn plan(self) -> Plan {
        Plan::new(Glyph::mark(StatusMark::vector(self)), None, self.tint())
    }

    /// `dots` (lines 27-37): the Static Dots set's glyph for the same state.
    pub fn dots(self) -> StaticStatusGlyph {
        match self {
            StaticStatusGlyph::Idle => StaticStatusGlyph::DotsIdle,
            StaticStatusGlyph::Working => StaticStatusGlyph::DotsWorking,
            StaticStatusGlyph::Waiting => StaticStatusGlyph::DotsWaiting,
            StaticStatusGlyph::Permission => StaticStatusGlyph::DotsPermission,
            StaticStatusGlyph::Done => StaticStatusGlyph::DotsDone,
            StaticStatusGlyph::Error => StaticStatusGlyph::DotsError,
            other => other,
        }
    }

    /// `pictograms` (lines 40-50): the Static Pictograms set's glyph for the same state.
    pub fn pictograms(self) -> StaticStatusGlyph {
        match self {
            StaticStatusGlyph::Idle => StaticStatusGlyph::PictogramsIdle,
            StaticStatusGlyph::Working => StaticStatusGlyph::PictogramsWorking,
            StaticStatusGlyph::Waiting => StaticStatusGlyph::PictogramsWaiting,
            StaticStatusGlyph::Permission => StaticStatusGlyph::PictogramsPermission,
            StaticStatusGlyph::Done => StaticStatusGlyph::PictogramsDone,
            StaticStatusGlyph::Error => StaticStatusGlyph::PictogramsError,
            other => other,
        }
    }

    /// `init?(rawValue:)`.
    pub fn from_raw(raw: &str) -> Option<StaticStatusGlyph> {
        StaticStatusGlyph::ALL.into_iter().find(|g| g.raw() == raw)
    }

    /// `usesHinting(pixels:)`: only exactly 10 pixels takes the 1x art.
    pub fn uses_hinting(pixels: f64) -> bool {
        pixels == 10.0
    }

    /// The art a square of `pixels` draws.
    pub fn ops(self, pixels: f64) -> &'static [Op] {
        let (master, x1) = self.art();
        if Self::uses_hinting(pixels) { x1 } else { master }
    }

    /// `path(in:)`: the glyph filling `rect` (y-up), as CG path elements on the grid plus the
    /// transform placing them.
    pub fn path(self, rect: Rect) -> GlyphPath {
        let hinted = Self::uses_hinting(rect.width);
        let grid = if hinted { 10.0 } else { 20.0 };
        let ops = self.ops(rect.width).iter().map(|op| path_op(*op)).collect();
        GlyphPath {
            hinted,
            grid,
            transform: Transform {
                a: rect.width / grid,
                b: 0.0,
                c: 0.0,
                d: -rect.height / grid,
                tx: rect.min_x(),
                ty: rect.max_y(),
            },
            ops,
        }
    }
}

/// An art op as the generated Swift draws it.
fn path_op(op: Op) -> PathOp {
    match op {
        Op::Move(x, y) => PathOp::Move { x, y },
        Op::Line(x, y) => PathOp::Line { x, y },
        Op::Curve(c1x, c1y, c2x, c2y, x, y) => PathOp::Curve { c1x, c1y, c2x, c2y, x, y },
        Op::Close => PathOp::Close,
        Op::Rect(x, y, width, height) => PathOp::Rect { x, y, width, height },
        Op::Circle(cx, cy, r) => PathOp::Ellipse {
            x: num(cx - r),
            y: num(cy - r),
            width: num(2.0 * r),
            height: num(2.0 * r),
        },
        Op::Arc(cx, cy, radius, start, end) => PathOp::Arc {
            cx,
            cy,
            radius,
            start: swift_angle(start),
            end: swift_angle(end),
            clockwise: end < start,
        },
    }
}

/// The ops the table has for a glyph: master and x1 counts (for parity with the
/// Swift `path(in:)` cases).
pub fn op_counts(glyph: StaticStatusGlyph) -> (usize, usize) {
    let (master, x1) = glyph.art();
    (master.len(), x1.len())
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GlyphRequest {
    #[serde(default)]
    glyph: Option<StaticStatusGlyph>,
    #[serde(default)]
    state: Option<State>,
    #[serde(default)]
    set: Option<super::icon_set::IconSet>,
    #[serde(default)]
    rect: Option<Rect>,
}

/// `status.static_glyph`: a glyph (by id, or a state in a set, the Static set by default) with
/// its tint, set, plan, Dots and Pictograms variants and, with a `rect`, its path.
/// No glyph and no state lists every glyph.
pub(super) fn op(request: &Value) -> OpResult {
    let r: GlyphRequest = parse(request)?;
    let glyph = match (r.glyph, r.state) {
        (Some(glyph), _) => Some(glyph),
        (None, Some(state)) => r.set.unwrap_or(super::icon_set::IconSet::Still).static_glyph(state),
        (None, None) => {
            let all: Vec<Value> = StaticStatusGlyph::ALL
                .into_iter()
                .map(|g| json!({"glyph": g, "tint": g.tint(), "set": g.set()}))
                .collect();
            return reply(&json!({ "glyphs": all }));
        }
    };
    let Some(glyph) = glyph else {
        return reply(&json!({ "glyph": null }));
    };
    let mut out = match json!({
        "glyph": glyph,
        "tint": glyph.tint(),
        "set": glyph.set(),
        "plan": glyph.plan(),
        "dots": glyph.dots(),
        "pictograms": glyph.pictograms(),
        "opCounts": op_counts(glyph),
    }) {
        Value::Object(map) => map,
        _ => serde_json::Map::new(),
    };
    if let Some(rect) = r.rect {
        if !(rect.width.is_finite() && rect.height.is_finite()) {
            return Err(OpError::Invalid("rect must be finite".into()));
        }
        let hinting = StaticStatusGlyph::uses_hinting(rect.width);
        out.insert("usesHinting".into(), json!(hinting));
        out.insert("path".into(), json!(glyph.path(rect)));
    }
    reply(&out)
}
