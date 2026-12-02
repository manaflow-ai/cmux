use super::*;
use serde_json::json;

#[test]
fn shown_text_is_truncated_only_by_the_json_boolean_true() {
    for (value, truncated) in
        [(json!(true), true), (json!(1), false), (json!("true"), false), (json!(false), false)]
    {
        let action = json!({"tool": "execute", "summary": "Run", "truncated": value});
        assert_eq!(ShownText::of_action(&action).truncated, truncated, "{value}");
    }
    let action = json!({"tool": "execute"});
    assert!(!ShownText::of_action(&action).truncated);
}

#[test]
fn shown_text_canonical_counts_utf8_bytes_and_sorts_inputs() {
    let action =
        json!({"tool": "t", "summary": "é", "command": "", "input": {"b": "2", "a": "1", "n": 3}});
    assert_eq!(
        ShownText::of_action(&action).canonical(),
        "cmux-feed-shown-v2\ntool:1:t\nsummary:2:é\ncommand:0:\ninput:1:a:1:1\ninput:1:b:1:2\ntruncated:0\n"
    );
}

#[test]
fn base64_url_pads_and_swaps() {
    assert_eq!(base64_url("-_8").unwrap(), vec![0xfb, 0xff]);
    assert_eq!(base64_url("YQ").unwrap(), b"a");
    assert_eq!(base64_url("Y"), None);
}
