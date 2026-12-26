//! The reply shapes in policy.json (src/data.rs, src/reply.rs): a shape
//! that does not parse is kept as an empty filter, never dropped, so its
//! method's replies never reach the page unfiltered. The cases of the filter
//! itself are tests/cases/replies.json (parity.rs `replies`).

use cmux_agent_pane_policy::{ReplyShape, data::policy_json, policy};
use serde_json::Value;
use std::collections::BTreeSet;

/// Every reply shape in policy.json parses.
#[test]
fn every_reply_shape_parses() {
    let raw: Value = serde_json::from_str(&policy_json()).unwrap();
    let methods: BTreeSet<&String> = raw["reply_shapes"].as_object().unwrap().keys().collect();
    let parsed: BTreeSet<&String> = policy().reply_shapes.keys().collect();
    assert_eq!(parsed, methods, "reply shapes that parse vs policy.json reply_shapes");
    for (method, shape) in &policy().reply_shapes {
        assert_ne!(
            *shape,
            ReplyShape::Object(Default::default()),
            "{method}: its shape did not parse"
        );
    }
}

/// A peer's AutoCloud state (RFD 0172) reaches the page's picker badges:
/// enrolled, accepting, owner idle and its capability words, never its
/// owner's policy. The macOS host's own filter kept these (AcpmuxPaneMethods
/// +ReplyShapes.swift) before it read this one.
#[test]
fn status_keeps_a_peers_autocloud_badges_only() {
    let reply = r#"{"jsonrpc":"2.0","id":4,"result":{"peers":[{"name":"mini","url":"ssh://me@mini","health":{"autoCloud":{"enrolled":true,"accepting":false,"ownerIdle":true,"caps":["macos","xcode",3],"team":"t","hours":"9-5"}}}]}}"#;
    let text =
        cmux_agent_pane_policy::ffi::filter_reply("_acpmux/status", reply, "\"p1\"").unwrap();
    let got: Value = serde_json::from_str(&text).unwrap();
    assert_eq!(
        got["result"]["peers"][0]["health"]["autoCloud"],
        serde_json::json!({"enrolled": true, "accepting": false, "ownerIdle": true, "caps": ["macos", "xcode"]})
    );
    assert_eq!(got["id"], "p1");
}

/// Hub-discovered peers carry no URL; they distinguish personal devices (`where: "device"`) from
/// Cloud machines (`where: "cloud"`). Keep `where` so the pane never lists a personal Mac under
/// Cloud machines, while dropping hub routing metadata (`via`, `deviceHub`).
#[test]
fn status_and_reconnect_keep_hub_peer_where_and_drop_hub_metadata() {
    for method in ["_acpmux/status", "_acpmux/peer_reconnect"] {
        let reply = r#"{"jsonrpc":"2.0","id":9,"result":{"peers":[{"name":"macbook-pro-189","connected":true,"state":"connected","via":"hub","where":"device","deviceHub":{"listed":false}},{"name":"cloud-chats-11","connected":true,"state":"connected","via":"hub","where":"cloud"}]}}"#;
        let text = cmux_agent_pane_policy::ffi::filter_reply(method, reply, "\"p2\"").unwrap();
        let got: Value = serde_json::from_str(&text).unwrap();
        let peers = got["result"]["peers"].as_array().unwrap();
        assert_eq!(peers[0]["where"], "device", "{method}");
        assert_eq!(peers[1]["where"], "cloud", "{method}");
        assert!(peers[0].get("via").is_none(), "{method}");
        assert!(peers[0].get("deviceHub").is_none(), "{method}");
    }
}

/// Configured `defaultMachine` reaches the pane for New Tab fallback selection, while unset/null
/// values and non-string payloads are dropped.
#[test]
fn peers_and_status_keep_default_machine_string_only() {
    for method in ["_acpmux/peers", "_acpmux/status"] {
        let with_default = r#"{"jsonrpc":"2.0","id":11,"result":{"defaultMachine":"build-box","peers":[{"name":"build-box","state":"connected"}]}}"#;
        let kept: Value = serde_json::from_str(
            &cmux_agent_pane_policy::ffi::filter_reply(method, with_default, "\"p3\"").unwrap(),
        )
        .unwrap();
        assert_eq!(kept["result"]["defaultMachine"], "build-box", "{method}");

        for (case_name, raw) in [
            (
                "omitted",
                r#"{"jsonrpc":"2.0","id":12,"result":{"peers":[{"name":"build-box","state":"connected"}]}}"#,
            ),
            (
                "null",
                r#"{"jsonrpc":"2.0","id":13,"result":{"defaultMachine":null,"peers":[{"name":"build-box","state":"connected"}]}}"#,
            ),
            (
                "number",
                r#"{"jsonrpc":"2.0","id":14,"result":{"defaultMachine":42,"peers":[{"name":"build-box","state":"connected"}]}}"#,
            ),
            (
                "object",
                r#"{"jsonrpc":"2.0","id":15,"result":{"defaultMachine":{"name":"build-box"},"peers":[{"name":"build-box","state":"connected"}]}}"#,
            ),
            (
                "array",
                r#"{"jsonrpc":"2.0","id":16,"result":{"defaultMachine":["build-box"],"peers":[{"name":"build-box","state":"connected"}]}}"#,
            ),
            (
                "bool",
                r#"{"jsonrpc":"2.0","id":17,"result":{"defaultMachine":true,"peers":[{"name":"build-box","state":"connected"}]}}"#,
            ),
        ] {
            let dropped: Value = serde_json::from_str(
                &cmux_agent_pane_policy::ffi::filter_reply(method, raw, "\"p4\"").unwrap(),
            )
            .unwrap();
            assert!(dropped["result"].get("defaultMachine").is_none(), "{method} ({case_name})");
        }
    }
}
