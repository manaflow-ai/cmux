//! The compact load beside the menu bar icon (`app.menuBarLoad`): two whole percents from the
//! numbers the app samples, through the same op the app calls.

use cmux_action_catalog::ffi::call;
use cmux_action_catalog::status_menus::{Strings, cpu_percent, load_title, memory_percent};
use serde_json::{Value, json};

#[test]
fn cpu_and_memory_as_whole_percents() {
    let title =
        load_title(&json!({ "load1": 4.2, "cores": 10, "availableRAM": 0.29 }), &Strings::new(""));
    assert_eq!(title.as_deref(), Some("42% CPU · 71% Mem"));
    // Work waiting for a core passes 100; the width stays bounded.
    assert_eq!(cpu_percent(15.0, 10.0), Some(150));
    assert_eq!(cpu_percent(1e9, 1.0), Some(999));
    assert_eq!(cpu_percent(1.0, 0.0), None);
    assert_eq!(memory_percent(1.5), None);
    assert_eq!(memory_percent(0.0), Some(100));
}

#[test]
fn a_missing_number_leaves_its_part_out() {
    let strings = Strings::new("");
    assert_eq!(load_title(&json!({ "availableRAM": 0.5 }), &strings).as_deref(), Some("50% Mem"));
    assert_eq!(
        load_title(&json!({ "load1": 1.0, "cores": 4 }), &strings).as_deref(),
        Some("25% CPU")
    );
    assert_eq!(load_title(&json!({}), &strings), None);
}

#[test]
fn the_op_answers_in_the_app_language() {
    let reply = |request: Value| {
        serde_json::from_str::<Value>(&call(request.to_string().as_bytes())).unwrap()
    };
    let sample = json!({ "load1": 2.0, "cores": 8, "availableRAM": 0.4 });
    assert_eq!(
        reply(json!({ "op": "menu_bar_load_title", "sample": sample })),
        json!({ "title": "25% CPU · 60% Mem" })
    );
    assert_eq!(
        reply(json!({ "op": "menu_bar_load_title", "sample": sample, "locale": "ja" })),
        json!({ "title": "CPU 25% · メモリ 60%" })
    );
    assert_eq!(reply(json!({ "op": "menu_bar_load_title", "sample": {} })), json!({}));
}
