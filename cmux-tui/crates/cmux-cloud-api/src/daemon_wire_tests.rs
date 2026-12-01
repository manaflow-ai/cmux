use serde_json::json;

use super::*;

fn input(call: &str) -> Vec<u8> {
    json!({"call": call, "api": "https://cmux.com", "auth": "owner", "credential": "secret-access",
        "refresh": "secret-refresh", "team": "team_1", "args": {"id": "m1"}})
    .to_string()
    .into_bytes()
}

#[test]
fn every_read_is_a_call() {
    for read in READS {
        assert!(CALLS.contains(&read), "{read}");
    }
}

#[test]
fn a_read_goes_with_no_key_and_its_fields_as_params() {
    let sent = envelope(&input("vm.domains")).expect("a request");
    assert_eq!(sent.operation, "cloud.vm.domains");
    assert_eq!(sent.idempotency_key, None);
    assert_eq!(sent.params["access_token"], "secret-access");
    assert_eq!(sent.params["refresh_token"], "secret-refresh");
    assert_eq!(sent.params["team"], "team_1");
    assert_eq!(sent.params["args"], json!({"id": "m1"}));
    assert_eq!(sent.params["session"], "current");
    assert!(sent.params.get("key_base64").is_none());
}

#[test]
fn a_mutation_goes_with_a_fresh_key_each_time() {
    let first = envelope(&input("machine.io")).expect("a request");
    let second = envelope(&input("machine.io")).expect("a request");
    let key = first.idempotency_key.expect("a mutation key");
    assert!(key.starts_with("mutation-"));
    assert_ne!(Some(key), second.idempotency_key);
}

#[test]
fn a_keyed_start_sends_its_tail_as_base64() {
    let mut bytes = input("owner.acpmux_keyed_start");
    bytes.extend_from_slice(b"\nk\n");
    let sent = envelope(&bytes).expect("a request");
    assert_eq!(sent.params["key_base64"], "awo=");
}

#[test]
fn a_request_that_is_not_one_is_refused_with_an_answer_line() {
    let line = envelope(b"{nope").expect_err("refused");
    assert_eq!(serde_json::from_str::<Value>(&line).expect("json")["ok"], false);
    let line = envelope(&input("vm.nothing")).expect_err("refused");
    assert!(line.contains("no cloud api call"));
}

#[test]
fn a_read_answers_its_result_and_a_mutation_its_value() {
    let read = answer(&input("vm.domains"), Ok(json!({"domains": []})));
    assert_eq!(
        serde_json::from_str::<Value>(&read).expect("json"),
        json!({"ok": true, "body": {"domains": []}})
    );
    let mutation = answer(&input("machine.io"), Ok(json!({"revision": 0, "value": {"exit": 0}})));
    assert_eq!(
        serde_json::from_str::<Value>(&mutation).expect("json"),
        json!({"ok": true, "body": {"exit": 0}})
    );
}

#[test]
fn a_refusal_is_the_librarys_failure_with_no_credential() {
    let failure = Failure::Transport("bad secret-access and secret-refresh".into());
    let error = json!({"code": "operation.failed", "message": "x",
        "details": {"reason": "transport", "extra": {"failure": failure.json()}}});
    let line = answer(&input("vm.domains"), Err(error));
    assert!(line.contains("\"kind\":\"transport\""));
    assert!(!line.contains("secret-access") && !line.contains("secret-refresh"), "{line}");
    let plain =
        answer(&input("vm.domains"), Err(json!({"message": "auth is stack, owner or worker"})));
    assert!(plain.contains("auth is stack, owner or worker"));
}

#[test]
fn an_answer_body_carries_its_request_as_base64_bytes() {
    use base64::Engine;
    let input =
        serde_json::json!({"call": "vm.domains", "api": "https://cmux.com", "auth": "owner",
        "credential": "tok", "args": {}})
        .to_string();
    let body = serde_json::json!({
        "input": base64::engine::general_purpose::STANDARD.encode(&input),
        "result": {"domains": []},
    });
    let line: serde_json::Value =
        serde_json::from_str(&answer_body(body.to_string().as_bytes())).expect("json");
    assert_eq!(line, serde_json::json!({"ok": true, "body": {"domains": []}}));
    assert!(answer_body(b"{\"input\":\"%%\"}").contains("\"ok\":false"));
}
