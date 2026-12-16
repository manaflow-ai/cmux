use serde_json::json;

use super::super::call;

fn ok(op: &str, args: serde_json::Value) -> serde_json::Value {
    let reply = call(json!({"op": op, "args": args}).to_string().as_bytes());
    reply.get("ok").cloned().unwrap_or_else(|| panic!("{op}: {reply}"))
}

#[test]
fn offered_keeps_other_apps_titled_normal_windows_in_order() {
    let candidates = json!([
        {"id": 1, "layer": 0, "onScreen": true, "title": "Untitled", "pid": 500, "bundle": "com.apple.TextEdit", "app": "TextEdit", "width": 640.0, "height": 400.0},
        {"id": 2, "layer": 25, "onScreen": true, "title": "Menu", "pid": 501, "width": 100.0, "height": 20.0},
        {"id": 3, "layer": 0, "onScreen": true, "title": "cmux", "pid": 42, "bundle": "com.cmuxterm.app.next", "width": 900.0, "height": 700.0},
        {"id": 4, "layer": 0, "onScreen": true, "title": "Doom (Freedoom)", "pid": 600, "app": "Doom", "width": 640.0, "height": 400.0},
        {"id": 5, "layer": 0, "onScreen": true, "title": "", "pid": 700, "width": 640.0, "height": 400.0},
        {"id": 6, "layer": 0, "onScreen": true, "title": "Tiny", "pid": 800, "width": 1.0, "height": 1.0}
    ]);
    let got = ok("appPane.offered", json!({"candidates": candidates, "ownPids": [42]}));
    let ids: Vec<u64> = got.as_array().unwrap().iter().map(|w| w["id"].as_u64().unwrap()).collect();
    assert_eq!(ids, vec![1, 4]);
    assert_eq!(got[0]["app"], "TextEdit");
    assert_eq!(got[0]["width"], 640);
    assert!(got[1].get("bundle").is_none());
}

#[test]
fn resolve_answers_an_id_or_a_keyed_failure() {
    let windows = json!([
        {"id": 1, "app": "TextEdit", "bundle": "com.apple.TextEdit", "title": "Untitled", "width": 640, "height": 400},
        {"id": 4, "app": "Doom", "title": "Doom (Freedoom)", "width": 640, "height": 400}
    ]);
    assert_eq!(
        ok("appPane.resolve", json!({"windows": windows, "app": "textedit"})),
        json!({"id": 1})
    );
    assert_eq!(ok("appPane.resolve", json!({"windows": windows, "app": "doom"})), json!({"id": 4}));
    assert_eq!(
        ok("appPane.resolve", json!({"windows": windows, "window": 4, "app": "textedit"})),
        json!({"id": 4})
    );
    assert_eq!(
        ok("appPane.resolve", json!({"windows": windows, "app": "Preview"})),
        json!({"failure": {"key": "appPane.error.noMatch", "value": "Preview"}})
    );
    assert_eq!(
        ok("appPane.resolve", json!({"windows": windows})),
        json!({"failure": {"key": "appPane.error.nothingNamed", "value": ""}})
    );
    assert_eq!(
        ok("appPane.resolve", json!({"windows": [], "app": "x"})),
        json!({"failure": {"key": "appPane.error.noWindows", "value": ""}})
    );
}
