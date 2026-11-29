//! `StatusMarkArt` (StatusMarkArt.swift): a `StatusMark` as drawing commands in an unflipped
//! (bottom-left) rect, opaque where the mark is. The host replays them into an alpha mask with
//! round caps and joins; text and SF Symbols come back as commands the host lays out, with the
//! Swift's centering math here.

use super::mark::{Container, Figure, StatusMark};
use super::static_glyph::PathOp;
use crate::ops::{OpError, OpResult, parse, reply};
use crate::tokens::plus_button::{Point, Rect};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::f64::consts::PI;

/// The fill rule a fill uses.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum FillRule {
    Winding,
    EvenOdd,
}

/// The blend a command draws with: `clear` cuts the figure out of what is under it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Blend {
    Normal,
    Clear,
}

/// One drawing step, in the order the Swift draws.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "draw", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Draw {
    /// Fills `path` (a `glyph` path carries its transform in `transform`).
    Fill {
        path: Vec<PathOp>,
        rule: FillRule,
        blend: Blend,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        transform: Option<super::static_glyph::Transform>,
    },
    /// Strokes `path` at `width`.
    Stroke { path: Vec<PathOp>, width: f64, blend: Blend },
    /// A letter in the heavy system font at `font_size`, its image bounds centered on `center`
    /// (`letter_position`).
    Letter { letter: String, font_size: f64, center: Point, blend: Blend },
    /// An SF Symbol at `point_size`, semibold, fitted to `rect` (`symbol_size`,
    /// `symbol_target`).
    Symbol { name: String, point_size: f64, rect: Rect },
}

fn point(b: Rect, x: f64, y: f64) -> (f64, f64) {
    (b.min_x() + x * b.width, b.min_y() + y * b.height)
}

fn mv((x, y): (f64, f64)) -> PathOp {
    PathOp::Move { x, y }
}

fn ln((x, y): (f64, f64)) -> PathOp {
    PathOp::Line { x, y }
}

/// `addLines(between:)`: a move to the first point, lines to the rest.
fn lines(points: &[(f64, f64)]) -> Vec<PathOp> {
    points.iter().enumerate().map(|(i, p)| if i == 0 { mv(*p) } else { ln(*p) }).collect()
}

fn ellipse(r: Rect) -> PathOp {
    PathOp::Ellipse { x: r.x, y: r.y, width: r.width, height: r.height }
}

fn rounded(r: Rect, radius: f64) -> PathOp {
    PathOp::RoundedRect { x: r.x, y: r.y, width: r.width, height: r.height, radius }
}

/// `containerPath` (lines 57-79).
pub fn container_path(container: Container, rect: Rect) -> Vec<PathOp> {
    let w = rect.width;
    match container {
        Container::Circle => vec![ellipse(rect.inset_by(w * 0.04, w * 0.04))],
        Container::RoundedSquare => vec![rounded(rect.inset_by(w * 0.06, w * 0.06), w * 0.22)],
        Container::Triangle => {
            let mut path =
                lines(&[point(rect, 0.5, 0.92), point(rect, 0.06, 0.12), point(rect, 0.94, 0.12)]);
            path.push(PathOp::Close);
            path
        }
        Container::Octagon => {
            let (cx, cy) = (rect.mid_x(), rect.mid_y());
            let radius = w * 0.47;
            let mut path: Vec<PathOp> = (0..8)
                .map(|index| {
                    let angle = PI / 8.0 + f64::from(index) * PI / 4.0;
                    let p = (cx + radius * angle.cos(), cy + radius * angle.sin());
                    if index == 0 { mv(p) } else { ln(p) }
                })
                .collect();
            path.push(PathOp::Close);
            path
        }
    }
}

/// `fillContainer` (lines 81-91): a triangle is stroked wide too, rounding its corners.
fn fill_container(container: Container, rect: Rect, out: &mut Vec<Draw>) {
    let path = container_path(container, rect);
    out.push(Draw::Fill {
        path: path.clone(),
        rule: FillRule::Winding,
        blend: Blend::Normal,
        transform: None,
    });
    if container == Container::Triangle {
        out.push(Draw::Stroke { path, width: rect.width * 0.1, blend: Blend::Normal });
    }
}

/// `strokeContainer` (lines 93-98).
fn stroke_container(container: Container, rect: Rect, out: &mut Vec<Draw>) {
    let line = (rect.width * 0.1).max(1.0);
    let path = container_path(container, rect.inset_by(line / 2.0, line / 2.0));
    out.push(Draw::Stroke { path, width: line, blend: Blend::Normal });
}

/// `innerBox` (lines 101-107): the figure's box inside a container.
pub fn inner_box(container: Container, rect: Rect) -> Rect {
    match container {
        Container::Circle | Container::Octagon => {
            rect.inset_by(rect.width * 0.26, rect.height * 0.26)
        }
        Container::RoundedSquare => rect.inset_by(rect.width * 0.25, rect.height * 0.25),
        Container::Triangle => Rect::new(
            rect.min_x() + rect.width * 0.3,
            rect.min_y() + rect.height * 0.2,
            rect.width * 0.4,
            rect.height * 0.46,
        ),
    }
}

/// `StatusGlyphGeometry.checkPath`.
pub fn check_path(rect: Rect) -> Vec<PathOp> {
    vec![
        mv((rect.min_x(), rect.min_y() + rect.height * 0.5)),
        ln((rect.min_x() + rect.width * 0.38, rect.min_y() + rect.height * 0.12)),
        ln((rect.max_x(), rect.max_y())),
    ]
}

/// `drawFigure` (lines 115-226). `large` figures fill the slot alone (thinner strokes).
pub fn figure_draws(figure: Figure, b: Rect, large: bool, blend: Blend) -> Vec<Draw> {
    let w = b.width.min(b.height);
    let line = (w * if large { 0.14 } else { 0.18 }).max(1.0);
    let fill =
        |path: Vec<PathOp>| Draw::Fill { path, rule: FillRule::Winding, blend, transform: None };
    let stroke = |path: Vec<PathOp>, width: f64| Draw::Stroke { path, width, blend };
    let dot = |x: f64, y: f64, r: f64| {
        let (cx, cy) = point(b, x, y);
        fill(vec![ellipse(Rect::new(cx - r * w, cy - r * w, 2.0 * r * w, 2.0 * r * w))])
    };
    match figure {
        Figure::Exclamation => vec![
            stroke(vec![mv(point(b, 0.5, 0.92)), ln(point(b, 0.5, 0.42))], (w * 0.2).max(1.0)),
            dot(0.5, 0.1, 0.11),
        ],
        Figure::Question => {
            let (cx, cy) = point(b, 0.5, 0.7);
            let arc = PathOp::Arc {
                cx,
                cy,
                radius: w * 0.24,
                start: PI * 0.95,
                end: -PI * 0.25,
                clockwise: true,
            };
            vec![
                stroke(vec![arc, ln(point(b, 0.5, 0.36))], (w * 0.17).max(1.0)),
                dot(0.5, 0.1, 0.1),
            ]
        }
        Figure::Key => {
            let (hx, hy) = point(b, 0.3, 0.5);
            let r = w * 0.2;
            let width = (w * 0.14).max(1.0);
            vec![
                stroke(vec![ellipse(Rect::new(hx - r, hy - r, 2.0 * r, 2.0 * r))], width),
                stroke(
                    vec![
                        mv(point(b, 0.5, 0.5)),
                        ln(point(b, 0.95, 0.5)),
                        mv(point(b, 0.8, 0.5)),
                        ln(point(b, 0.8, 0.3)),
                        mv(point(b, 0.93, 0.5)),
                        ln(point(b, 0.93, 0.34)),
                    ],
                    width,
                ),
            ]
        }
        Figure::Check => vec![stroke(check_path(b.inset_by(w * 0.08, w * 0.14)), line)],
        Figure::Cross => vec![stroke(
            vec![
                mv(point(b, 0.18, 0.18)),
                ln(point(b, 0.82, 0.82)),
                mv(point(b, 0.82, 0.18)),
                ln(point(b, 0.18, 0.82)),
            ],
            line,
        )],
        Figure::Hand => {
            let palm = Rect::new(b.min_x() + w * 0.2, b.min_y() + w * 0.04, w * 0.6, w * 0.52);
            let mut fingers = Vec::new();
            for (x, top) in [(0.28, 0.78), (0.42, 0.92), (0.57, 0.9), (0.71, 0.76)] {
                fingers.push(mv(point(b, x, 0.4)));
                fingers.push(ln(point(b, x, top)));
            }
            fingers.push(mv(point(b, 0.26, 0.24)));
            fingers.push(ln(point(b, 0.08, 0.5)));
            vec![fill(vec![rounded(palm, w * 0.2)]), stroke(fingers, w * 0.13)]
        }
        Figure::Shield => {
            let curve = |to: (f64, f64), c1: (f64, f64), c2: (f64, f64)| PathOp::Curve {
                c1x: c1.0,
                c1y: c1.1,
                c2x: c2.0,
                c2y: c2.1,
                x: to.0,
                y: to.1,
            };
            vec![fill(vec![
                mv(point(b, 0.5, 0.96)),
                ln(point(b, 0.88, 0.82)),
                curve(point(b, 0.5, 0.02), point(b, 0.88, 0.4), point(b, 0.72, 0.16)),
                curve(point(b, 0.12, 0.82), point(b, 0.28, 0.16), point(b, 0.12, 0.4)),
                PathOp::Close,
            ])]
        }
        Figure::Bubble | Figure::BubbleQuestion => {
            let body = Rect::new(b.min_x(), b.min_y() + w * 0.22, w, w * 0.74);
            let mut path = vec![rounded(body, w * 0.26)];
            path.extend(lines(&[point(b, 0.22, 0.3), point(b, 0.14, 0.0), point(b, 0.5, 0.3)]));
            let mut out = vec![fill(path)];
            if figure == Figure::BubbleQuestion {
                let inner = body.inset_by(body.width * 0.28, body.height * 0.16);
                out.extend(figure_draws(Figure::Question, inner, false, Blend::Clear));
            }
            out
        }
        Figure::Sparkle => {
            let (cx, cy) = point(b, 0.5, 0.5);
            let tips =
                [point(b, 0.5, 1.0), point(b, 1.0, 0.5), point(b, 0.5, 0.0), point(b, 0.0, 0.5)];
            let mut path = vec![mv(tips[0])];
            for index in 1..=4 {
                let tip = tips[index % 4];
                let previous = tips[index - 1];
                path.push(PathOp::Quad {
                    cx: cx + (previous.0 + tip.0 - 2.0 * cx) * 0.12,
                    cy: cy + (previous.1 + tip.1 - 2.0 * cy) * 0.12,
                    x: tip.0,
                    y: tip.1,
                });
            }
            path.push(PathOp::Close);
            vec![fill(path)]
        }
        Figure::Dot => vec![dot(0.5, 0.5, 0.26)],
        Figure::Pip => vec![dot(0.5, 0.5, 0.17)],
        Figure::HollowPip => {
            let r = w * 0.17;
            let (cx, cy) = point(b, 0.5, 0.5);
            vec![stroke(
                vec![ellipse(Rect::new(cx - r, cy - r, 2.0 * r, 2.0 * r))],
                (w * 0.09).max(1.0),
            )]
        }
        Figure::Diamond => {
            let s = 0.2;
            let mut path = lines(&[
                point(b, 0.5, 0.5 + s),
                point(b, 0.5 + s, 0.5),
                point(b, 0.5, 0.5 - s),
                point(b, 0.5 - s, 0.5),
            ]);
            path.push(PathOp::Close);
            vec![fill(path)]
        }
    }
}

/// `draw(_:in:rect:)` (lines 21-53): every step drawing `mark` opaque into `rect`.
pub fn draws(mark: &StatusMark, rect: Rect) -> Vec<Draw> {
    let mut out = Vec::new();
    match mark {
        StatusMark::Glyph { figure } => out.extend(figure_draws(
            *figure,
            rect.inset_by(rect.width * 0.06, rect.height * 0.06),
            true,
            Blend::Normal,
        )),
        StatusMark::Badge { container, figure } => {
            fill_container(*container, rect, &mut out);
            if let Some(figure) = figure {
                out.extend(figure_draws(*figure, inner_box(*container, rect), false, Blend::Clear));
            }
        }
        StatusMark::Outline { container, figure } => {
            stroke_container(*container, rect, &mut out);
            if let Some(figure) = figure {
                out.extend(figure_draws(
                    *figure,
                    inner_box(*container, rect),
                    false,
                    Blend::Normal,
                ));
            }
        }
        StatusMark::Letter { letter } => {
            fill_container(Container::RoundedSquare, rect, &mut out);
            out.push(Draw::Letter {
                letter: letter.clone(),
                font_size: rect.height * 0.62,
                center: Point { x: rect.mid_x(), y: rect.mid_y() },
                blend: Blend::Clear,
            });
        }
        StatusMark::Symbol { name } => {
            out.push(Draw::Symbol { name: name.clone(), point_size: rect.height * 0.8, rect });
        }
        StatusMark::Vector { glyph } => {
            let path = glyph.path(rect);
            out.push(Draw::Fill {
                path: path.ops,
                rule: FillRule::EvenOdd,
                blend: Blend::Normal,
                transform: Some(path.transform),
            });
        }
    }
    out
}

/// `drawLetter`'s text position: the line's image bounds centered on the rect's middle.
pub fn letter_position(center: Point, bounds: Rect) -> Point {
    Point {
        x: center.x - bounds.width / 2.0 - bounds.min_x(),
        y: center.y - bounds.height / 2.0 - bounds.min_y(),
    }
}

/// `drawSymbol`'s whole-pixel size: the symbol image fitted into `rect`.
pub fn symbol_size(rect: Rect, image_width: f64, image_height: f64) -> (f64, f64) {
    let fit = (rect.width / image_width).min(rect.height / image_height);
    ((image_width * fit).round(), (image_height * fit).round())
}

/// `drawSymbol`'s target: across, the box centered; up, the ink's middle (`ink` in the
/// rendered image's pixels, scaled to `size`) on the rect's middle; whole pixels.
pub fn symbol_target(rect: Rect, size: (f64, f64), pixels: (usize, usize), ink: Rect) -> Rect {
    let sy = size.1 / pixels.1.max(1) as f64;
    let ink_mid_y = (ink.min_y() + ink.height / 2.0) * sy;
    Rect::new(
        (rect.mid_x() - size.0 / 2.0).round(),
        (rect.mid_y() - ink_mid_y).round(),
        size.0,
        size.1,
    )
}

/// `inkBounds` (lines 254-277): the box of the pixels more than half covered, bottom-left
/// origin; `alpha` runs top row first. Nil when none are.
pub fn ink_bounds(alpha: &[u8], width: usize, height: usize) -> Option<Rect> {
    let (mut min_x, mut min_row, mut max_x, mut max_row) =
        (width as i64, height as i64, -1i64, -1i64);
    for (index, &value) in alpha.iter().enumerate().take(width * height) {
        if value > 127 {
            let (x, row) = ((index % width) as i64, (index / width) as i64);
            min_x = min_x.min(x);
            max_x = max_x.max(x);
            min_row = min_row.min(row);
            max_row = max_row.max(row);
        }
    }
    if max_x < 0 {
        return None;
    }
    Some(Rect::new(
        min_x as f64,
        (height as i64 - 1 - max_row) as f64,
        (max_x - min_x + 1) as f64,
        (max_row - min_row + 1) as f64,
    ))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ArtRequest {
    mark: StatusMark,
    #[serde(default)]
    rect: Option<Rect>,
    /// A square of this many pixels at the origin (`mask(_:pixels:)`), when no `rect`.
    #[serde(default)]
    pixels: Option<f64>,
}

/// `status.mark_art`: `{"mark":{..},"rect":{..}}` (or `"pixels":N`) gives the mark's drawing
/// steps.
pub(super) fn op(request: &Value) -> OpResult {
    let r: ArtRequest = parse(request)?;
    let rect = match (r.rect, r.pixels) {
        (Some(rect), _) => rect,
        (None, Some(pixels)) if pixels > 0.0 => Rect::new(0.0, 0.0, pixels, pixels),
        (None, Some(_)) => return reply(&json!({ "draws": null })),
        (None, None) => return Err(OpError::Invalid("mark_art needs rect or pixels".into())),
    };
    reply(&json!({ "draws": draws(&r.mark, rect) }))
}
