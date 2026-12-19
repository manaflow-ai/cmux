use super::*;
use serde_json::json;

fn layout(key: &str, value: Value) -> Result<Value, String> {
    normalize_prop(key, &value).expect("layout prop")
}

#[test]
fn frame_rejects_bad_dimensions_and_contradictions() {
    assert_eq!(
        layout("frame", json!({"width": 120, "maxHeight": "infinity"})),
        Ok(json!({"width": 120, "maxHeight": "infinity"}))
    );
    assert!(layout("frame", json!({"width": -1})).is_err());
    assert!(layout("frame", json!({"minWidth": 200, "maxWidth": 100})).is_err());
    assert!(layout("frame", json!({"minWidth": "infinity"})).is_err());
    assert!(layout("frame", json!({"width": 100, "depth": 1})).is_err());
    assert!(layout("frame", json!({"height": "fill"})).is_err());
}

#[test]
fn position_checks_unit_and_fraction_bounds() {
    assert_eq!(
        layout("position", json!({"x": 0.5, "y": 1, "unit": "fraction"})),
        Ok(json!({"x": 0.5, "y": 1, "unit": "fraction"}))
    );
    assert!(layout("position", json!({"x": 1.1, "unit": "fraction"})).is_err());
    assert!(layout("position", json!({"x": 1, "unit": "pixels"})).is_err());
    assert!(layout("position", json!({"x": "middle"})).is_err());
    assert!(layout("position", json!({"x": 12, "z": 3})).is_err());
}

#[test]
fn invalid_props_are_nulled_and_valid_props_survive() {
    let mut ops = json!([
        {"op": "create", "id": "good", "type": "Text", "props": {
            "frame": {"width": 100, "height": 40}, "position": {"x": 4}}},
        {"op": "update", "id": "bad", "props": {
            "frame": {"minHeight": 200, "maxHeight": 100}, "position": {"x": 0.5, "unit": "fraction"}}}
    ]);
    let refused = sanitize_scene_ops(&mut ops);
    assert_eq!(ops[0]["props"]["frame"], json!({"width": 100, "height": 40}));
    assert_eq!(ops[0]["props"]["position"], json!({"x": 4}));
    assert_eq!(ops[1]["props"]["frame"], Value::Null);
    assert_eq!(ops[1]["props"]["position"], json!({"x": 0.5, "unit": "fraction"}));
    assert_eq!(refused.len(), 1);
    assert!(refused[0].contains("minHeight"));
}

#[test]
fn positioned_child_must_be_in_zstack_and_positioned_only_stack_is_reported() {
    let mut ops = json!([
        {"op": "create", "id": "stack", "type": "VStack", "props": {}},
        {"op": "create", "id": "child", "type": "Text", "props": {"position": {"x": 10}}},
        {"op": "children", "id": "stack", "children": ["child"]}
    ]);
    let refused = sanitize_scene_ops(&mut ops);
    assert_eq!(ops[1]["props"]["position"], Value::Null);
    assert!(
        refused.iter().any(|message| message.contains("only valid on a direct child of ZStack"))
    );

    let mut positioned = json!([
        {"op": "create", "id": "stack", "type": "ZStack", "props": {}},
        {"op": "create", "id": "child", "type": "Text", "props": {"position": {"x": 10}}},
        {"op": "children", "id": "stack", "children": ["child"]}
    ]);
    let refused = sanitize_scene_ops(&mut positioned);
    assert!(refused.iter().any(|message| message.contains("no sizing child")));
}

#[test]
fn zstack_backdrop_is_first_and_unframed_particle_cannot_be_positioned() {
    let mut ops = json!([
        {"op": "create", "id": "stack", "type": "ZStack", "props": {"frame": {"width": 300, "height": 200}}},
        {"op": "create", "id": "shape", "type": "Rectangle", "props": {}},
        {"op": "create", "id": "backdrop", "type": "Particles", "props": {"position": {"x": 0}}},
        {"op": "children", "id": "stack", "children": ["shape", "backdrop"]}
    ]);
    let refused = sanitize_scene_ops(&mut ops);
    assert_eq!(ops[2]["props"]["position"], Value::Null);
    assert!(refused.iter().any(|message| message.contains("must be the first ZStack child")));
}
