use super::*;

fn words(s: &str) -> Vec<String> {
    s.split_whitespace().map(str::to_owned).collect()
}

#[test]
fn a_size_word_and_flags_become_the_socket_object() {
    let ask = parse(&words("L --for build")).unwrap();
    assert_eq!(Value::Object(ask), json!({"size": "L", "for": "build"}));
    let ask = parse(&words("--vcpu 8 --mem 16GiB --disk=128 --apply pause --for x")).unwrap();
    assert_eq!(
        Value::Object(ask),
        json!({"vcpu": 8, "mem_gib": 16, "disk_gib": 128, "apply": "pause", "for": "x"})
    );
    assert_eq!(parse(&words("S --now --for x")).unwrap()["apply"], "now");
}

#[test]
fn a_bad_ask_is_a_usage_error() {
    assert!(parse(&words("L")).unwrap_err().contains("--for is required"));
    assert!(parse(&words("huge --for x")).unwrap_err().contains("not a Cloud size"));
    assert!(parse(&words("--for x")).unwrap_err().contains("needs size"));
    assert!(parse(&words("L --apply later --for x")).unwrap_err().contains("now or pause"));
    assert!(parse(&words("L --bogus --for x")).unwrap_err().contains("unknown option"));
}

#[test]
fn a_shrink_to_confirm_exits_3_and_a_resize_0() {
    let mut out = Vec::new();
    let resized = json!({"ok": true, "outcome": "resized", "message": "Resized to L."});
    assert_eq!(print(&resized, OutputMode::Human, &mut out), 0);
    assert_eq!(String::from_utf8(out).unwrap(), "resized: Resized to L.\n");
    let confirm = json!({"ok": true, "outcome": "confirm_restart", "message": "restarts"});
    assert_eq!(print(&confirm, OutputMode::Quiet, &mut Vec::new()), 3);
    let mut out = Vec::new();
    assert_eq!(print(&resized, OutputMode::Json, &mut out), 0);
    assert!(!String::from_utf8(out).unwrap().contains("\"ok\""));
}
