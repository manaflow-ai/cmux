use super::*;

fn words(s: &str) -> Vec<String> {
    s.split(' ').map(str::to_owned).collect()
}

#[test]
fn parses_for() {
    let ask = parse(&words("--for docker")).unwrap();
    assert_eq!(Value::Object(ask.0), json!({"for": "docker"}));
    let ask = parse(&words("--for=wedged")).unwrap();
    assert_eq!(ask.0["for"], "wedged");
}

#[test]
fn needs_for() {
    assert!(parse(&[]).unwrap_err().contains("--for"));
    assert!(parse(&words("--for")).is_err());
    assert!(parse(&words("--vcpu 4 --for x")).is_err());
}

#[test]
fn prints_and_exits_by_outcome() {
    let reply = json!({"ok": true, "outcome": "replaced", "message": "vm_2 is up", "old_machine": "vm_1", "machine": "vm_2"});
    let mut out = Vec::new();
    assert_eq!(print(&reply, OutputMode::Human, &mut out), 0);
    assert_eq!(String::from_utf8(out).unwrap(), "replaced: vm_2 is up\n");
    let mut out = Vec::new();
    assert_eq!(print(&reply, OutputMode::Json, &mut out), 0);
    let printed: Value = serde_json::from_slice(&out).unwrap();
    assert!(printed.get("ok").is_none());
    assert_eq!(printed["machine"], "vm_2");
    let refused = json!({"ok": true, "outcome": "refused", "message": "no snapshot"});
    assert_eq!(print(&refused, OutputMode::Quiet, &mut Vec::new()), 3);
}
