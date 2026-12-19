use std::collections::HashMap;

use serde_json::{Map, Value};

pub const SCHEMA: &str = "cmux.layout/1";
const FRAME_KEYS: &[&str] = &["width", "height", "minWidth", "maxWidth", "minHeight", "maxHeight"];
const POSITION_KEYS: &[&str] = &["x", "y", "unit"];

pub fn normalize_prop(key: &str, value: &Value) -> Option<Result<Value, String>> {
    Some(match key {
        "frame" => normalize_frame(value),
        "position" => normalize_position(value),
        _ => return None,
    })
}

pub fn sanitize_scene_ops(ops: &mut Value) -> Vec<String> {
    let mut refused = Vec::new();
    let Some(list) = ops.as_array_mut() else { return refused };

    for op in list.iter_mut() {
        let id = op.get("id").and_then(Value::as_str).unwrap_or("?").to_string();
        let Some(props) = op.get_mut("props").and_then(Value::as_object_mut) else { continue };
        for (key, value) in props.iter_mut() {
            if value.is_null() {
                continue;
            }
            match normalize_prop(key, value) {
                None => {}
                Some(Ok(canonical)) => *value = canonical,
                Some(Err(error)) => {
                    refused.push(format!("node {id}: {key} refused ({SCHEMA}): {error}"));
                    *value = Value::Null;
                }
            }
        }
    }

    validate_layering(list, &mut refused);
    refused
}

fn normalize_frame(value: &Value) -> Result<Value, String> {
    let fields = value.as_object().ok_or("frame is an object")?;
    only_keys(fields, FRAME_KEYS)?;

    let mut dimensions = HashMap::new();
    for (key, value) in fields {
        dimensions.insert(key.as_str(), dimension(value, key)?);
    }
    for (axis, min_key, max_key) in
        [("width", "minWidth", "maxWidth"), ("height", "minHeight", "maxHeight")]
    {
        if let (Some(min), Some(max)) = (dimensions.get(min_key), dimensions.get(max_key)) {
            if min > max {
                return Err(format!("{axis} minimum {min_key} exceeds {max_key}"));
            }
        }
    }
    Ok(value.clone())
}

#[derive(Clone, Copy, Debug, PartialEq, PartialOrd)]
enum Dimension {
    Finite(f64),
    Infinity,
}

fn dimension(value: &Value, key: &str) -> Result<Dimension, String> {
    let expected = if key.starts_with("min") {
        "a finite nonnegative number"
    } else {
        "a finite nonnegative number or \"infinity\""
    };
    match value {
        Value::String(value) if value == "infinity" && !key.starts_with("min") => {
            Ok(Dimension::Infinity)
        }
        Value::Number(value) => {
            let number = value.as_f64().ok_or_else(|| format!("{key} is {expected}"))?;
            if !number.is_finite() || number < 0.0 {
                return Err(format!("{key} is {expected}"));
            }
            Ok(Dimension::Finite(number))
        }
        _ => Err(format!("{key} is {expected}")),
    }
}

fn normalize_position(value: &Value) -> Result<Value, String> {
    let fields = value.as_object().ok_or("position is an object")?;
    only_keys(fields, POSITION_KEYS)?;
    let unit = match fields.get("unit") {
        None | Some(Value::Null) => "points",
        Some(Value::String(unit)) if unit == "points" || unit == "fraction" => unit.as_str(),
        Some(_) => return Err("position.unit is \"points\" or \"fraction\"".into()),
    };
    for axis in ["x", "y"] {
        let Some(value) = fields.get(axis) else { continue };
        let number = value.as_f64().ok_or_else(|| format!("position.{axis} is a finite number"))?;
        if !number.is_finite() {
            return Err(format!("position.{axis} is a finite number"));
        }
        if unit == "fraction" && !(0.0..=1.0).contains(&number) {
            return Err(format!("position.{axis} must be from 0 to 1 for fraction coordinates"));
        }
    }
    Ok(value.clone())
}

fn only_keys(map: &Map<String, Value>, allowed: &[&str]) -> Result<(), String> {
    match map.keys().find(|key| !allowed.contains(&key.as_str())) {
        Some(key) => Err(format!("unknown key {key:?} (allowed: {})", allowed.join(" "))),
        None => Ok(()),
    }
}

#[derive(Clone, Debug, Default)]
struct NodeState {
    kind: String,
    props: Map<String, Value>,
    children: Vec<String>,
}

fn validate_layering(list: &mut [Value], refused: &mut Vec<String>) {
    let mut nodes: HashMap<String, NodeState> = HashMap::new();
    for op in list.iter() {
        let Some(id) = op.get("id").and_then(Value::as_str) else { continue };
        match op.get("op").and_then(Value::as_str) {
            Some("create") => {
                let Some(kind) = op.get("type").and_then(Value::as_str) else { continue };
                let props = op.get("props").and_then(Value::as_object).cloned().unwrap_or_default();
                nodes.insert(
                    id.to_string(),
                    NodeState { kind: kind.to_string(), props, children: Vec::new() },
                );
            }
            Some("update") => {
                if let Some(node) = nodes.get_mut(id) {
                    if let Some(props) = op.get("props").and_then(Value::as_object) {
                        for (key, value) in props {
                            if value.is_null() {
                                node.props.remove(key);
                            } else {
                                node.props.insert(key.clone(), value.clone());
                            }
                        }
                    }
                }
            }
            Some("children") => {
                if let Some(node) = nodes.get_mut(id) {
                    node.children = op
                        .get("children")
                        .and_then(Value::as_array)
                        .map(|children| {
                            children.iter().filter_map(Value::as_str).map(str::to_string).collect()
                        })
                        .unwrap_or_default();
                }
            }
            Some("remove") => {
                nodes.remove(id);
            }
            _ => {}
        }
    }

    let mut parent = HashMap::<String, String>::new();
    for (id, node) in &nodes {
        for child in &node.children {
            if nodes.contains_key(child) {
                parent.insert(child.clone(), id.clone());
            }
        }
    }

    let layout_parent = |id: &str| {
        let mut current = id;
        let mut seen = 0;
        while let Some(up) = parent.get(current) {
            let Some(node) = nodes.get(up) else { break };
            if node.kind != "Group" && node.kind != "ForEach" {
                return Some(up.as_str());
            }
            current = up;
            seen += 1;
            if seen > nodes.len() {
                break;
            }
        }
        None
    };

    let positioned: Vec<String> = nodes
        .iter()
        .filter(|(_, node)| node.props.get("position").is_some())
        .map(|(id, _)| id.clone())
        .collect();
    for id in positioned {
        let Some(up) = layout_parent(&id) else { continue };
        let Some(parent_node) = nodes.get(up) else { continue };
        if parent_node.kind != "ZStack" {
            refuse_position(
                list,
                &id,
                refused,
                format!(
                    "position is only valid on a direct child of ZStack (parent is {})",
                    parent_node.kind
                ),
            );
        } else if let Some(node) = nodes.get(&id) {
            if node.kind == "Particles" && !node.props.contains_key("frame") {
                refuse_position(
                    list,
                    &id,
                    refused,
                    "an unframed Particles backdrop fills its ZStack and cannot be positioned"
                        .into(),
                );
            }
        }
    }

    for (id, node) in &nodes {
        if node.kind != "ZStack" {
            continue;
        }
        let children = flattened_children(id, &nodes);
        let has_sizing_child = children.iter().any(|child| {
            let Some(child) = nodes.get(child) else { return false };
            !is_backdrop(child) && !child.props.contains_key("position")
        });
        if !has_sizing_child && !has_explicit_frame(node) && !children.is_empty() {
            refused.push(format!(
                "node {id}: ZStack has no sizing child ({SCHEMA}); positioned children do not size the stack, add frame width/height or leave one child unpositioned"
            ));
        }

        let backdrop_positions: Vec<usize> = children
            .iter()
            .enumerate()
            .filter_map(|(index, child)| {
                nodes.get(child).filter(|node| is_backdrop(node)).map(|_| index)
            })
            .collect();
        if backdrop_positions.iter().any(|index| *index != 0) {
            refused.push(format!(
                "node {id}: unframed Particles must be the first ZStack child ({SCHEMA}) so it stays behind the other layers"
            ));
        }
    }
}

fn is_backdrop(node: &NodeState) -> bool {
    node.kind == "Particles" && !node.props.contains_key("frame")
}

fn has_explicit_frame(node: &NodeState) -> bool {
    node.props.get("frame").and_then(Value::as_object).is_some_and(|frame| !frame.is_empty())
}

fn flattened_children(id: &str, nodes: &HashMap<String, NodeState>) -> Vec<String> {
    let mut out = Vec::new();
    let Some(node) = nodes.get(id) else { return out };
    for child in &node.children {
        let Some(child_node) = nodes.get(child) else { continue };
        if child_node.kind == "Group" || child_node.kind == "ForEach" {
            out.extend(flattened_children(child, nodes));
        } else {
            out.push(child.clone());
        }
    }
    out
}

fn refuse_position(list: &mut [Value], id: &str, refused: &mut Vec<String>, reason: String) {
    refused.push(format!("node {id}: position refused ({SCHEMA}): {reason}"));
    for op in list.iter_mut() {
        if op.get("id").and_then(Value::as_str) != Some(id) {
            continue;
        }
        if let Some(props) = op.get_mut("props").and_then(Value::as_object_mut) {
            if props.contains_key("position") {
                props.insert("position".into(), Value::Null);
            }
        }
    }
}

#[cfg(test)]
#[path = "layout_tests.rs"]
mod tests;
