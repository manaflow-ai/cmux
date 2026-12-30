use super::*;

/// Only the person's own words may count as what they asked for.
#[test]
fn the_request_is_the_persons_words() {
    let blocks = [
        json!({"type": "text", "text": "<restored_transcript note=\"x\">\nold\n</restored_transcript>\n"}),
        json!({"type": "text", "text": "[team information] news"}),
        json!({"type": "text", "text": "pasted", "_meta": {"cmux": {"pasted": true}}}),
        json!({"type": "text", "text": "context", "_meta": {"acpmux": {"context": true}}}),
        json!({"type": "text", "text": "Tidy my notes"}),
    ];
    assert_eq!(request(&blocks), "Tidy my notes");
}
