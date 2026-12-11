use super::*;

fn words(s: &str) -> Vec<String> {
    s.split_whitespace().map(str::to_owned).collect()
}

#[test]
fn parses_hours_and_why() {
    let ask = parse(&words("--hours 4 --for soak")).unwrap();
    assert_eq!(Value::Object(ask.0), json!({"hours": 4.0, "for": "soak"}));
    let ask = parse(&words("--hours=90m --for x")).unwrap();
    assert_eq!(ask.0["hours"], json!(1.5));
    assert_eq!(parse(&words("--hours 1d --for x")).unwrap().0["hours"], json!(24.0));
    assert_eq!(parse(&words("--hours 0 --for done")).unwrap().0["hours"], json!(0.0));
}

#[test]
fn refuses_bad_words() {
    assert!(parse(&words("--for x")).is_err());
    assert!(parse(&words("--hours 4")).is_err());
    assert!(parse(&words("--hours 25 --for x")).is_err());
    assert!(parse(&words("--hours two --for x")).is_err());
    assert!(parse(&words("--hours 2 --for x --size 8")).is_err());
}

#[test]
fn exit_codes() {
    assert_eq!(exit_code(&json!({"ok": true, "outcome": "kept"})), 0);
    assert_eq!(exit_code(&json!({"ok": true, "outcome": "ended"})), 0);
    assert_eq!(exit_code(&json!({"ok": true, "outcome": "refused"})), 3);
    let mut out = Vec::new();
    let code = print(
        &json!({"ok": true, "outcome": "kept", "message": "awake"}),
        OutputMode::Human,
        &mut out,
    );
    assert_eq!((code, String::from_utf8(out).unwrap()), (0, "kept: awake\n".to_owned()));
}
