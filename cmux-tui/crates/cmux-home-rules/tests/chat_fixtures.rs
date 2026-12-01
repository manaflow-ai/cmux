//! schemas/home-chat/fixtures.json through the `chat` ops, as the Mac (`cmux_home_call`) and the
//! phones (cmux-mobile-ffi `home_json`) ask them. CmuxHomeCore's Swift replays the same cases.

use cmux_home_rules::call;
use serde_json::{Value, json};

fn fixtures() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../../schemas/home-chat/fixtures.json");
    serde_json::from_str(&std::fs::read_to_string(path).expect("the fixtures")).expect("JSON")
}

#[test]
fn thought_headlines() {
    let cases = fixtures()["thoughtHeadline"].as_array().expect("cases").clone();
    assert!(cases.len() > 20);
    for case in cases {
        let reply = call("chat.thoughtHeadline", &json!({ "text": case["text"] })).expect("reply");
        assert_eq!(reply["headline"], case["headline"], "{}", case["name"]);
    }
}

#[test]
fn chief_responders() {
    let cases = fixtures()["chiefResponders"].as_array().expect("cases").clone();
    assert!(cases.len() > 10);
    for case in cases {
        let reply = call("chat.chiefResponders", &case["request"]).expect("reply");
        assert_eq!(reply["responders"], case["responders"], "{}", case["name"]);
    }
}

#[test]
fn a_newer_peers_extra_keys_are_ignored() {
    let reply =
        call("chat.thoughtHeadline", &json!({ "text": "Done.", "extra": 1 })).expect("reply");
    assert_eq!(reply["headline"], "Done");
    assert!(
        call("chat.chiefResponders", &json!({ "author": "me" })).is_err(),
        "participants are required"
    );
}
