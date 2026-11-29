use super::*;

fn tiny() -> Contract {
    Contract::from_value(json!({
        "contract": CONTRACT, "version": 1,
        "methods": [
            {"name": "daemon/ping", "service": "daemon", "kind": "request",
             "params": {"type": "object", "properties": {"n": {"type": "integer"},
                        "mode": {"$ref": "#/types/daemon.Mode"}},
                        "required": ["n"], "additionalProperties": false},
             "result": {"type": "object", "properties": {}}},
            {"name": "link/version", "service": "version", "kind": "request", "params": true,
             "capability": "x"}
        ],
        "types": {"daemon.Mode": {"enum": ["a", "b"]}, "daemon.Unused": {"type": "string"}}
    }))
}

#[test]
fn strict_requests() {
    let c = tiny();
    assert!(c.check_request("daemon/ping", &json!({"id": 1, "cmd": "ping", "n": 3, "mode": "a"})).is_empty());
    assert_eq!(
        c.check_request("daemon/ping", &json!({"n": 3, "extra": true})),
        vec!["/extra: unknown field"]
    );
    assert_eq!(c.check_request("daemon/ping", &json!({})), vec!["/n: required"]);
    assert_eq!(c.check_request("daemon/ping", &json!({"n": 1, "mode": "z"})).len(), 1);
    assert!(c.check_request("link/version", &json!({"anything": 1})).is_empty());
    assert!(c.check_request("daemon/unlisted", &json!({"anything": 1})).is_empty());
}

#[test]
fn describe_carries_reached_types_only() {
    let c = tiny();
    let d = c.describe("daemon/ping").unwrap();
    assert!(d["types"].get("daemon.Mode").is_some());
    assert!(d["types"].get("daemon.Unused").is_none());
    assert!(c.describe("nope").is_none());
}

#[test]
fn list_filters_and_digest_is_stable() {
    let c = tiny();
    let all = c.list(|_| true);
    assert_eq!(all["methods"].as_array().unwrap().len(), 2);
    let some = c.list(|m| m.get("capability").is_none());
    assert_eq!(some["methods"].as_array().unwrap().len(), 1);
    assert_eq!(c.digest(), tiny().digest());
    assert!(c.llms_txt(|_| true).contains("daemon/ping (request)"));
}

#[test]
fn discovery_without_api_is_unknown() {
    let old = Discovery::legacy(["chief-v1".to_owned()]);
    assert_eq!(old.supports("daemon/ping"), Support::Unknown);
    assert!(old.has_capability("chief-v1"));
    let new = Discovery::from_list(&json!({"methods": [{"name": "daemon/ping"}], "digest": "d"}), []);
    assert_eq!(new.supports("daemon/ping"), Support::Yes);
    assert_eq!(new.supports("daemon/pong"), Support::No);
    assert_eq!(new.digest(), Some("d"));
}

#[test]
fn embedded_contract_parses() {
    let c = contract();
    assert_eq!(c.document()["contract"], CONTRACT);
    assert!(c.method("link/version").is_some());
}
