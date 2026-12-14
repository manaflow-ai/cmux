//! Parity with `HomeRecipientField.arrange(width:)` and `HomeRecipientSuggestionsView.preferredHeight`
//! (CmuxNextHome/NewMessage), through the op table as the app calls it.

use cmux_home_rules::call;
use serde_json::{Value, json};

fn arrange(request: Value) -> Value {
    call("compose.field.arrange", &request).expect("compose.field.arrange")
}

fn rect(value: &Value) -> (f64, f64, f64, f64) {
    let get = |k: &str| value[k].as_f64().expect(k);
    (get("x"), get("y"), get("width"), get("height"))
}

#[test]
fn no_tokens_puts_the_text_after_the_label_on_one_line() {
    // width 400: right = 400 - 14 - 24 - 4 = 358; start = 14 + 20 + 6 = 40.
    let out =
        arrange(json!({"width": 400.0, "labelWidth": 19.2, "chipWidths": [], "textHeight": 16.4}));
    assert_eq!(out["chips"], json!([]));
    assert_eq!(rect(&out["text"]), (40.0, 7.5, 318.0, 17.0));
    assert_eq!(out["height"], json!(42.0));
}

#[test]
fn chips_run_left_to_right_then_wrap_before_the_plus_button() {
    let out = arrange(
        json!({"width": 400.0, "labelWidth": 20.0, "chipWidths": [100.0, 150.0, 90.0], "textHeight": 16.0}),
    );
    let chips: Vec<_> = out["chips"].as_array().unwrap().iter().map(rect).collect();
    // 40..140, 144..294; 298 + 90 = 388 > 358 wraps to the next line.
    assert_eq!(
        chips,
        vec![(40.0, 5.0, 100.0, 22.0), (144.0, 5.0, 150.0, 22.0), (40.0, 37.0, 90.0, 22.0)]
    );
    // After the third chip x = 134; 358 - 134 = 224 >= 120: the text stays beside it.
    assert_eq!(rect(&out["text"]), (134.0, 40.0, 224.0, 16.0));
    assert_eq!(out["height"], json!(74.0));
}

#[test]
fn the_text_takes_its_own_line_when_under_120_points_are_left() {
    let out = arrange(
        json!({"width": 400.0, "labelWidth": 20.0, "chipWidths": [200.0], "textHeight": 16.0}),
    );
    // x after the chip = 244; 358 - 244 = 114 < 120.
    assert_eq!(rect(&out["text"]), (40.0, 40.0, 318.0, 16.0));
    assert_eq!(out["height"], json!(74.0));
}

#[test]
fn a_chip_wider_than_the_line_is_cut_to_it_and_never_wraps_first() {
    let out = arrange(
        json!({"width": 300.0, "labelWidth": 20.0, "chipWidths": [900.0], "textHeight": 16.0}),
    );
    // right = 258; widest = 258 - 14 - 20 - 6 = 218; the first chip sits at the start even though it crosses.
    assert_eq!(rect(&out["chips"][0]), (40.0, 5.0, 218.0, 22.0));
    assert_eq!(rect(&out["text"]), (40.0, 40.0, 218.0, 16.0));
}

#[test]
fn a_narrow_field_gives_the_text_no_negative_width() {
    let out =
        arrange(json!({"width": 40.0, "labelWidth": 20.0, "chipWidths": [], "textHeight": 16.0}));
    assert_eq!(out["text"]["width"], json!(0.0));
}

fn height(list: Value) -> f64 {
    call("compose.list.preferredHeight", &json!({"list": list}))
        .expect("preferredHeight")
        .as_f64()
        .unwrap()
}

#[test]
fn list_height_sums_rows_and_headers_plus_padding() {
    let rows = json!([
        {"kind": "header", "section": "chiefs"},
        {"kind": "newChief"},
        {"kind": "header", "section": "team"},
        {"kind": "invite"}
    ]);
    assert_eq!(height(json!({"rows": rows})), 26.0 + 44.0 + 26.0 + 44.0 + 8.0);
}

#[test]
fn list_height_stops_at_nine_rows() {
    let rows: Vec<Value> = (0..20).map(|_| json!({"kind": "newChief"})).collect();
    assert_eq!(height(json!({"rows": rows})), 9.0 * 44.0 + 8.0);
}

#[test]
fn the_empty_line_is_one_row_tall_and_an_empty_list_is_padding() {
    assert_eq!(height(json!({"rows": [], "showsEmptyText": true})), 44.0);
    assert_eq!(height(json!({"rows": []})), 8.0);
}
