use super::*;

#[test]
fn a_page_is_measured_by_its_records() {
    let page = json!({"events": [{"seq": 1, "text": "hello"}, {"seq": 2}], "lastSeq": 2});
    let (records, bytes) = measured(&page);
    assert_eq!(records, 2);
    assert_eq!(bytes, r#"{"seq":1,"text":"hello"}"#.len() + r#"{"seq":2}"#.len());
    assert_eq!(measured(&json!({"held": true})), (0, 0), "a hold attach reads no page");
}
