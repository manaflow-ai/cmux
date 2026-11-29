//! Motion+Scale.swift: the panel and popup scales and a uniform scale about a pivot.

use super::super::scene::{Transform, concat, scaling, translation};
use super::super::tokens::OTHER_TUNABLES;
use crate::ops::{OpResult, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// The `MotionTunables` scales (Motion+Scale.swift:7-15), by name: `panelOpenScale`,
/// `panelCloseScale`, `popupOpenScale` (kept for settings; entrances are immediate) and
/// `popupCloseScale`.
pub const SCALES: [&str; 4] =
    ["panelOpenScale", "panelCloseScale", "popupOpenScale", "popupCloseScale"];

/// A `MotionTunables` scalar's default (`tokens::OTHER_TUNABLES`).
pub fn tunable(name: &str) -> f64 {
    OTHER_TUNABLES.iter().find(|(k, _)| *k == name).map_or(f64::NAN, |(_, v)| *v)
}

/// `Motion.popupCloseScale`.
pub fn popup_close_scale() -> f64 {
    tunable("popupCloseScale")
}

/// A point.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

/// The parts of a `CALayer` the scale reads: its bounds' size and its anchor point (AppKit
/// gives a view's backing layer (0, 0)).
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct LayerGeometry {
    pub width: f64,
    pub height: f64,
    pub anchor_point: Point,
}

/// `Motion.scale(_:about:in:)` (Motion+Scale.swift:22-29): `scale` about `pivot` in the
/// layer's bounds coordinates, for its `transform` or `sublayerTransform`.
pub fn scale_about(scale: f64, pivot: Point, layer: LayerGeometry) -> Transform {
    let anchor =
        Point { x: layer.anchor_point.x * layer.width, y: layer.anchor_point.y * layer.height };
    let dx = pivot.x - anchor.x;
    let dy = pivot.y - anchor.y;
    // CATransform3DScale(t, s, s, 1) is scaling then t; CATransform3DTranslate(t, x, y, 0) is
    // that translation then t.
    let t = translation(dx, dy, 0.);
    let t = concat(&scaling(scale, scale, 1.), &t);
    concat(&translation(-dx, -dy, 0.), &t)
}

/// The four tunable scales, by their `MotionTunables` names.
pub fn scales() -> Value {
    Value::Object(SCALES.iter().map(|&name| (name.into(), json!(tunable(name)))).collect())
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ScaleRequest {
    scale: Option<f64>,
    #[serde(default)]
    pivot: Point,
    #[serde(default)]
    layer: LayerGeometry,
}

/// `motion.scale`: `{scale?, pivot, layer: {width, height, anchorPoint}}` to
/// `{transform?, scales}`.
pub fn op(request: &Value) -> OpResult {
    let r: ScaleRequest = parse(request)?;
    let transform = r.scale.map(|s| scale_about(s, r.pivot, r.layer));
    reply(&json!({"transform": transform, "scales": scales()}))
}
