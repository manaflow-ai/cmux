//! `sidebar_region_sections` through the C ABI: each rule answers, a bad request is refused.

use cmux_layout_reducer_ffi::{ERR_INVALID, OK, cmux_layout_reducer_json};
use serde_json::{Value, json};

fn call(request: &Value) -> (i32, Option<Value>) {
    let request = request.to_string();
    let op = c"sidebar_region_sections";
    let mut output = vec![0u8; 1 << 16];
    let mut len = 0usize;
    let code = unsafe {
        cmux_layout_reducer_json(
            request.as_ptr(),
            request.len(),
            op.as_ptr(),
            output.as_mut_ptr(),
            output.len(),
            &mut len,
        )
    };
    let body =
        (code == OK).then(|| serde_json::from_slice(&output[..len]).expect("answer is JSON"));
    (code, body)
}

fn sections() -> Value {
    json!([
        {"id": "sec_a", "region": "top", "look": "list", "content": "items", "items": [
            {"id": "itm_1", "ref": {"kind": "workspace", "value": "s:1"}},
            {"id": "itm_2", "ref": {"kind": "app", "value": "x"}}
        ]},
        {"id": "sec_ws", "region": "middle", "look": "list", "content": "workspaces"},
        {"id": "sec_x", "region": "bottom", "look": "list", "content": "app", "contribution": "x#feed"}
    ])
}

fn layout() -> Value {
    let frame = |y: f64| json!({"x": 0, "y": y, "width": 100, "height": 20});
    json!({"rows": [
        {"kind": "header", "section": "sec_a", "frame": frame(0.0)},
        {"kind": "item", "item": "itm_1", "section": "sec_a", "frame": frame(20.0)},
        {"kind": "item", "item": "itm_2", "section": "sec_a", "frame": frame(40.0)}
    ], "cards": [], "tiled_cards": [], "card_sections": [], "separators": [],
       "separator_keys": [], "section_frames": [], "section_ids": [], "height": 60, "capped_height": 60})
}

fn ids(list: &Value) -> Vec<&str> {
    list.as_array().expect("list").iter().map(|v| v["id"].as_str().expect("id")).collect()
}

#[test]
fn bands_and_app_sections_answer() {
    let (code, body) = call(&json!({"rule": "bands", "sections": sections()}));
    assert_eq!(code, OK);
    let body = body.expect("reply");
    assert_eq!(ids(&body["sections"]), ["sec_a"]);
    assert_eq!(ids(&body["below"]), ["sec_x"]);
    let (_, body) =
        call(&json!({"rule": "app_sections", "sections": sections(), "region": "bottom"}));
    assert_eq!(ids(&body.expect("reply")["sections"]), ["sec_x"]);
}

#[test]
fn presenting_hides_items_and_apps() {
    let (_, body) = call(&json!({"rule": "presenting", "sections": sections(),
                                 "hidden": ["itm_1"], "apps": ["x"]}));
    let body = body.expect("reply");
    assert_eq!(ids(&body["sections"]), ["sec_a", "sec_ws"]);
    assert_eq!(body["sections"][0]["items"], json!([]));
}

#[test]
fn move_and_frame_answer() {
    let (_, body) = call(&json!({"rule": "move", "subject": {"item": "itm_1"}, "x": 50, "y": 45,
                                 "layout": layout(), "sections": sections()}));
    assert_eq!(ids(&body.expect("reply")["sections"][0]["items"]), ["itm_2", "itm_1"]);
    let (_, body) = call(&json!({"rule": "move", "subject": {"item": "itm_1"}, "x": 50, "y": 25,
                                 "layout": layout(), "sections": sections()}));
    assert_eq!(body.expect("reply"), json!({}));
    let (_, body) = call(&json!({"rule": "frame", "section": "sec_a", "layout": layout()}));
    assert_eq!(body.expect("reply")["frame"]["height"].as_f64(), Some(60.0));
}

#[test]
fn an_unknown_rule_is_refused() {
    assert_eq!(call(&json!({"rule": "nope"})).0, ERR_INVALID);
}
