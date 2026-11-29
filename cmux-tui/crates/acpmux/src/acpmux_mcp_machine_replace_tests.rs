use super::*;

#[test]
fn replaced_is_a_result_and_a_refusal_an_error() {
    let ok = result_for(
        &json!({"ok": true, "outcome": "replaced", "message": "vm_2 is up", "old_machine": "vm_1", "machine": "vm_2"}),
    );
    assert_eq!(ok["isError"], false);
    assert_eq!(ok["content"][0]["text"], "replaced: vm_2 is up");
    assert_eq!(ok["structuredContent"]["machine"], "vm_2");
    let no = result_for(&json!({"ok": false, "error": {"code": "auth.refused", "message": "no"}}));
    assert_eq!(no["isError"], true);
}

#[tokio::test]
async fn a_bad_ask_never_reaches_the_socket() {
    assert_eq!(call(&json!({})).await["isError"], true);
}
