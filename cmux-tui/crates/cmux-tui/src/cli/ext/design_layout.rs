//! Check the final, reachable scene during the design walk. Match AppSceneZStackNSView:
//! inline groups disappear, positioned layers and unframed particles do not size the stack.

use serde_json::Value;

use super::{Findings, Node, number};

const AXES: [(&str, &str, &str); 2] =
    [("width", "minWidth", "maxWidth"), ("height", "minHeight", "maxHeight")];

fn frame_problem(frame: &Value) -> Option<String> {
    let Some(fields) = frame.as_object() else { return Some("frame must be an object".into()) };
    for (key, value) in fields {
        // Existing SDK helpers include an alignment alongside their dimensions.
        if key == "alignment" {
            continue;
        }
        if !AXES.iter().any(|&(fixed, low, high)| [fixed, low, high].contains(&key.as_str())) {
            return Some(format!("unknown frame dimension {key:?}"));
        }
        if value == "infinity" && !key.starts_with("min") {
            continue;
        }
        if number(Some(value)).is_none_or(|v| v < 0.0) {
            return Some(format!("invalid frame.{key}"));
        }
    }
    for (axis, low, high) in AXES {
        let min = number(fields.get(low)).unwrap_or(0.0);
        let max = number(fields.get(high)).unwrap_or(f64::INFINITY);
        if min > max {
            return Some(format!("frame.{low} exceeds {high}"));
        }
        if number(fields.get(axis)).is_some_and(|v| v < min || v > max) {
            return Some(format!("frame.{axis} is outside {low} and {high}"));
        }
    }
    None
}

fn position_problem(position: &Value) -> Option<String> {
    let Some(fields) = position.as_object() else {
        return Some("position must be an object".into());
    };
    if let Some(key) = fields.keys().find(|key| !matches!(key.as_str(), "x" | "y" | "unit")) {
        return Some(format!("unknown position key {key:?}"));
    }
    let fraction = match fields.get("unit") {
        None => false,
        Some(unit) if unit == "points" => false,
        Some(unit) if unit == "fraction" => true,
        _ => return Some("unknown position unit".into()),
    };
    if !fields.contains_key("x") && !fields.contains_key("y") {
        return Some("position has no coordinates".into());
    }
    for axis in ["x", "y"] {
        let Some(value) = fields.get(axis) else { continue };
        let Some(point) = number(Some(value)) else {
            return Some(format!("position.{axis} must be a number"));
        };
        if fraction && !(0.0..=1.0).contains(&point) {
            return Some(format!("position.{axis} is outside the stack's 0 to 1 range"));
        }
    }
    None
}

pub(super) struct Layers<'a> {
    node: &'a Node,
    has_child: bool,
    has_sizer: bool,
}

impl Layers<'_> {
    pub(super) fn check_size(self, findings: &mut Findings) {
        if !self.has_child || self.has_sizer {
            return;
        }
        let frame = self.node.props.get("frame").and_then(Value::as_object);
        // A maximum alone only caps the natural size, which starts at zero.
        let sized = AXES.iter().all(|&(axis, low, _)| {
            let value = |key: &str| number(frame.and_then(|f| f.get(key)));
            value(axis).or_else(|| value(low)).is_some_and(|v| v > 0.0)
        });
        if !sized {
            findings.add(
                "layer-size",
                Some(self.node),
                "positioned layers and unframed Particles give this ZStack no natural size".into(),
                "leave a sizing child unpositioned or set both dimensions, e.g. .frame({ width: 240, height: 160 })".into(),
            );
        }
    }
}

/// Return the enclosing ZStack index for the node's children. Carry it through inline
/// wrappers only, using the outline walk's cycle guard and declaration order.
pub(super) fn visit<'a>(
    node: &'a Node,
    parent: Option<usize>,
    fills_tile: bool,
    layers: &mut Vec<Layers<'a>>,
    findings: &mut Findings,
) -> Option<usize> {
    let inline = matches!(node.kind.as_str(), "Group" | "ForEach");
    let prop = |name: &str| node.props.get(name).filter(|value| !value.is_null());
    let frame = prop("frame");
    if let Some(problem) = frame.and_then(frame_problem) {
        findings.add(
            "frame",
            Some(node),
            problem,
            "use nonnegative width and height within their min and max bounds, with \"infinity\" only for a fill dimension or maximum".into(),
        );
    }
    // AppSceneShapeNSView has no intrinsic height without a side or frame.
    // Line is different: its stroke supplies the height.
    if matches!(node.kind.as_str(), "Circle" | "Capsule" | "Rectangle" | "RoundedRectangle") {
        let side = number(prop("size"));
        let height = |key: &str| number(frame.and_then(|f| f.get(key)));
        let invalid_side = prop("size").is_some() && side.is_none_or(|v| v <= 0.0);
        let no_height = height("height").unwrap_or_else(|| {
            side.unwrap_or_default().max(height("minHeight").unwrap_or_default())
        }) <= 0.0;
        if invalid_side || (no_height && !fills_tile) {
            findings.add(
                "shape-size",
                Some(node),
                format!("{} needs a positive size or frame height to draw", node.kind),
                "set .size(24) for a square or .frame({ width: 80, height: 24 }) for a rectangle"
                    .into(),
            );
        }
    }
    let backdrop = node.kind == "Particles" && frame.is_none();
    let position = prop("position");
    if let Some(pos) = position {
        let problem = if parent.is_none() || inline {
            Some("position only places a child of ZStack".into())
        } else if backdrop {
            Some("an unframed Particles layer fills its ZStack and ignores position".into())
        } else {
            position_problem(pos)
        };
        if let Some(problem) = problem {
            findings.add(
                "position",
                Some(node),
                problem,
                "remove position to center a layer, or position a sized ZStack child by its center in points or fractions from 0 to 1".into(),
            );
        }
    }
    if inline {
        return parent;
    }
    if let Some(stack) = parent.and_then(|index| layers.get_mut(index)) {
        if backdrop && stack.has_child {
            findings.add(
                "layer-order",
                Some(node),
                "unframed Particles draw over earlier layers".into(),
                "put the backdrop first in ZStack, then add foreground layers in order".into(),
            );
        }
        let placed =
            position.is_some_and(|p| number(p.get("x")).or_else(|| number(p.get("y"))).is_some());
        stack.has_child = true;
        stack.has_sizer |= !placed && !backdrop;
    }
    if node.kind != "ZStack" {
        return None;
    }
    if prop("alignment").is_some_and(|alignment| alignment != "center") {
        findings.add(
            "layer-alignment",
            Some(node),
            "ZStack centers its layers and ignores other alignments".into(),
            "remove alignment and place each off-center layer with .position({ x: 0.25, unit: \"fraction\" })".into(),
        );
    }
    let index = layers.len();
    layers.push(Layers { node, has_child: false, has_sizer: fills_tile });
    Some(index)
}
