use super::*;

#[test]
fn kept_is_a_result() {
    let ok =
        result_for(&json!({"ok": true, "outcome": "kept", "message": "awake", "machine": "vm_1"}));
    assert_eq!(ok["isError"], false);
    assert_eq!(ok["content"][0]["text"], "kept: awake");
}

#[tokio::test]
async fn a_bad_ask_never_reaches_the_socket() {
    assert_eq!(call(&json!({"hours": 30, "for": "x"})).await["isError"], true);
    assert_eq!(call(&json!({"hours": 2})).await["isError"], true);
}
