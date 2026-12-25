use crate::ops::call;
use serde_json::{Value, json};

fn rects(answer: Value) -> Value {
    let request = json!({"width": 20, "height": 10, "answer": answer});
    call("browser_rules_page_still_rects", request).unwrap()
}

#[test]
fn clears_the_right_quarter_and_clips_a_margin_to_the_viewport() {
    assert_eq!(rects(json!([0.75, 0, 0.25, 1])), json!([[[15, 0], [5, 10]]]));
    assert_eq!(rects(json!([0.75, -0.25, 0.5, 0.75])), json!([[[15, 5], [5, 5]]]));
}

#[test]
fn flips_rows_and_rounds_outwards_for_each_visible_box() {
    assert_eq!(
        rects(json!([-0.1, 0.125, 0.22, 0.125, 1.5, 0, 0.25, 1, 0.9, 0.5, 0.1, 1])),
        json!([[[0, 7], [3, 2]], [[18, 0], [2, 5]]])
    );
}

#[test]
fn ignores_missing_malformed_and_empty_boxes() {
    for answer in [
        Value::Null,
        json!([]),
        json!([0.1, 0.2, 0.3]),
        json!([0, 0, 1, 1, 0]),
        json!(["a", 0, 1, 1]),
        json!([true, 0, 1, 1]),
        json!([1.5, 0, 0.25, 1]),
        json!([0.125, 0, 0, 1, 0, 0.5, 1, -0.25]),
    ] {
        assert_eq!(rects(answer), json!([]));
    }
}
