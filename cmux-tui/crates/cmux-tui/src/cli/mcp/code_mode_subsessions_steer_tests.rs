use super::*;

/// A chat with `cmux-subsessions` folded in is told in `cmux_exec`'s description how to fan out
/// parallel helper sub-sessions and rely on automatic completion reports without polling.
#[test]
fn the_exec_description_names_parallel_subsessions_only_where_present() {
    let with = descriptors(&[json!({"name": SUBSESSIONS_START})], false);
    let text = with[0]["description"].as_str().unwrap();
    assert!(text.contains("cmux.subsessions_start_session"), "{text}");
    assert!(text.contains("Promise.all"), "{text}");
    assert!(text.contains("automatically reports back"), "{text}");
    assert!(text.contains("native subagents"), "{text}");
    let without = descriptors(&[json!({"name": "pane_split"})], false);
    assert!(!without[0]["description"].as_str().unwrap().contains("subsessions_start_session"));
}
