use super::*;
use serde_json::json;

#[test]
fn echo_returns_the_request() {
    let request = json!({"a": 1});
    assert_eq!(call("core.echo", &request), Ok(request));
}

#[test]
fn unknown_ops_and_areas_are_unknown() {
    for op in ["", "core", "core.nope", "nope.echo", ".echo"] {
        assert_eq!(call(op, &json!({})), Err(OpError::Unknown), "{op}");
    }
}
