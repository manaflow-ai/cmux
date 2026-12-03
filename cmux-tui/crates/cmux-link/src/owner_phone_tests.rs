use super::*;

fn fields(line: &str) -> Map<String, Value> {
    let mut map: Map<String, Value> = serde_json::from_str(line).unwrap();
    map.remove("cmd");
    map.remove("id");
    map
}

#[test]
fn a_stamp_round_trips_and_anything_else_is_malformed() {
    assert_eq!(parse(&fields(&line("install-1"))).as_deref(), Some("install-1"));
    assert_eq!(parse(&fields(&line(""))), None);
    assert_eq!(parse(&fields(&line(&"x".repeat(MAX_DEVICE_BYTES + 1)))), None);
    let mut extra = fields(&line("install-1"));
    extra.insert("fullAccess".into(), json!(true));
    assert_eq!(parse(&extra), None);
    assert_eq!(parse(&fields(r#"{"device":7}"#)), None);
}
