//! Version skew on replies (compat rules: readers keep what they know and
//! degrade on what they do not). A newer backend widens a one-value field
//! (`action: "allow"` gains `"log"`, a key type gains a curve) and adds fields.
//! The reply must still decode, the new value must round-trip verbatim, and a
//! known field of the wrong shape must still fail.
//!
//! Count (N+1 fixtures below): refused before this change 4 of 5, after 0 of 5.

use cmux_cloud_wire::{FirewallListResult, PublicJwk, PublicJwkCrv};
use serde_json::{Value, json};

fn firewall(action: &str, extra: Value) -> Value {
    let mut rule = json!({"id": "fw_1", "action": action, "source": {"cidr": "10.0.0.0/8"}, "destination": {"cidr": "0.0.0.0/0"}});
    if let (Some(rule), Some(extra)) = (rule.as_object_mut(), extra.as_object()) {
        rule.extend(extra.clone());
    }
    json!({"rules": [rule]})
}

fn n_plus_one() -> Vec<(&'static str, Value)> {
    vec![
        ("jwk with a new curve", json!({"kty": "EC", "crv": "P-384", "x": "a", "y": "b"})),
        (
            "jwk with a new key type and a new field",
            json!({"kty": "OKP", "crv": "Ed25519", "x": "a", "y": "b", "use": "sig"}),
        ),
        ("firewall action widened", firewall("log", json!({}))),
        (
            "firewall action widened and a new field",
            firewall("log", json!({"priority": 7, "labels": ["a"]})),
        ),
        ("firewall known action, only a new field", firewall("allow", json!({"priority": 7}))),
    ]
}

fn decode(name: &str, wire: &Value) -> Result<Value, serde_json::Error> {
    if name.starts_with("jwk") {
        serde_json::from_value::<PublicJwk>(wire.clone()).and_then(serde_json::to_value)
    } else {
        serde_json::from_value::<FirewallListResult>(wire.clone()).and_then(serde_json::to_value)
    }
}

#[test]
fn every_n_plus_one_reply_decodes() {
    let mut refused = 0;
    for (name, wire) in n_plus_one() {
        match decode(name, &wire) {
            Ok(back) => {
                // What the build does not know goes back out unchanged.
                if name.contains("action") {
                    assert_eq!(back["rules"][0]["action"], wire["rules"][0]["action"], "{name}");
                } else {
                    assert_eq!(back["crv"], wire["crv"], "{name}");
                }
            }
            Err(e) => {
                refused += 1;
                eprintln!("refused {name}: {e}");
            }
        }
    }
    eprintln!("N+1 replies refused: {refused} of {}", n_plus_one().len());
    assert_eq!(refused, 0);
}

#[test]
fn a_new_value_is_kept_not_collapsed() {
    let jwk: PublicJwk =
        serde_json::from_value(json!({"kty": "EC", "crv": "P-384", "x": "a", "y": "b"})).unwrap();
    assert_eq!(jwk.crv, PublicJwkCrv::Unknown("P-384".to_owned()));
}

#[test]
fn a_known_field_of_the_wrong_shape_still_fails() {
    assert!(
        serde_json::from_value::<PublicJwk>(json!({"kty": "EC", "crv": 5, "x": "a", "y": "b"}))
            .is_err()
    );
    assert!(
        serde_json::from_value::<PublicJwk>(json!({"kty": "EC", "crv": "P-256", "x": "a"}))
            .is_err()
    );
}
