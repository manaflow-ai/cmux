use super::*;
use serde_json::json;

/// `to_line` writes from borrowed fields the bytes `to_value` wrote, keys in
/// the same order, so readers that compare lines byte for byte
/// (`server/list_reply.rs`) see no change.
#[test]
fn a_line_is_the_bytes_of_the_value() {
    let error =
        RpcError { code: -32000, message: "no".into(), data: Some(json!({"b": 1, "a": 2})) };
    for message in [
        Message::request(1, "session/prompt", json!({"z": 1, "a": [1, 2]})),
        Message::notification("_acpmux/event", json!({"kind": "x"})),
        Message::Request { id: json!(5), method: "session/cancel".into(), params: None },
        Message::Notification { method: "_acpmux/ping".into(), params: None },
        Message::Response { id: json!(6), result: None, error: None },
        Message::ok(json!("id"), json!({"ok": true})),
        Message::ok(json!(2), Value::Null),
        Message::err(json!(3), error),
        Message::err(json!(4), RpcError::new(-1, "bare")),
    ] {
        assert_eq!(message.to_line(), format!("{}\n", message.to_value()), "{message:?}");
    }
}

#[test]
fn streaming_parse_matches_from_value_across_edge_cases() {
    let raw_cases = [
        // Standard JSON-RPC 2.0 shapes.
        r#"{"jsonrpc":"2.0","id":1,"method":"session/prompt","params":{"a":1}}"#,
        r#"{"jsonrpc":"2.0","method":"_acpmux/event","params":{"text":"hi"}}"#,
        r#"{"jsonrpc":"2.0","id":"r1","result":{"ok":true}}"#,
        r#"{"jsonrpc":"2.0","id":2,"error":{"code":-32602,"message":"bad","data":{"k":1}}}"#,
        r#"{"jsonrpc":"2.0","id":3,"error":{"code":-1,"message":"m","data":null}}"#,
        r#"{"jsonrpc":"2.0","id":30,"error":{"code":-1,"message":"m","extra":true}}"#,
        r#"{"jsonrpc":"2.0","id":4,"error":"plain string error"}"#,
        r#"{"jsonrpc":"2.0","id":5,"error":{"code":1.5,"message":"float code"}}"#,
        r#"{"jsonrpc":"2.0","id":50,"error":{"code":18446744073709551615,"message":"u64 max"}}"#,
        r#"{"jsonrpc":"2.0","id":51,"error":{"code":-32602}}"#,
        r#"{"jsonrpc":"2.0","id":52,"error":{"code":-32602,"message":123}}"#,
        r#"{"jsonrpc":"2.0","id":6,"error":null,"result":null}"#,
        r#"{"jsonrpc":"2.0","id":null,"method":"notify"}"#,
        // Non-string method values of every JSON kind.
        r#"{"jsonrpc":"2.0","id":7,"method":123,"result":true}"#,
        r#"{"jsonrpc":"2.0","id":70,"method":true,"result":1}"#,
        r#"{"jsonrpc":"2.0","id":71,"method":1.5,"result":1}"#,
        r#"{"jsonrpc":"2.0","id":72,"method":[1,"x"],"result":1}"#,
        r#"{"jsonrpc":"2.0","id":73,"method":{"nested":[1,2]},"result":1}"#,
        // Duplicate keys (last-write-wins, matching serde_json::Map).
        r#"{"jsonrpc":"2.0","id":8,"method":"first","method":null,"result":1}"#,
        r#"{"jsonrpc":"2.0","id":80,"method":null,"method":"second","params":1}"#,
        r#"{"jsonrpc":"2.0","id":81,"method":"first","method":"second"}"#,
        r#"{"jsonrpc":"2.0","id":9,"id":null,"method":"still_notify"}"#,
        r#"{"jsonrpc":"2.0","id":null,"id":"final","method":"req"}"#,
        r#"{"jsonrpc":"2.0","id":90,"method":"m","params":1,"params":2}"#,
        r#"{"jsonrpc":"2.0","id":91,"result":1,"result":2,"error":"bad","error":null}"#,
        // \uXXXX-escaped keys (matched via FieldVisitor::visit_str with zero key allocation).
        r#"{"\u0069\u0064":10,"\u006dethod":"escaped","\u0070arams":{"k":1},"\u006asonrpc":"2.0"}"#,
        r#"{"\u0069d":11,"\u0072esult":"ok","\u0065rror":null,"\u0075nknown":[1,2,3]}"#,
        r#"{"\u0069d":12,"\u0065rror":{"code":-32000,"message":"boom"}}"#,
        // Multi-byte UTF-8 and valid UTF-16 surrogate pairs in keys, method, params, and error.
        r#"{"jsonrpc":"2.0","id":"id-日本語-🚀","method":"session/日本語/\uD83D\uDE00","params":{"clé":"café-\uD83D\uDE80"},"\uD83D\uDE00":"ignored"}"#,
        r#"{"jsonrpc":"2.0","id":13,"error":{"code":-32001,"message":"erreur: 日本語 \uD83D\uDE00"}}"#,
        // Lone UTF-16 surrogates in retained fields and top-level strings must fail with -32700.
        r#"{"id":14,"method":"bad\uD800"}"#,
        r#"{"id":"bad\uDC00","method":"m"}"#,
        r#"{"id":15,"method":"m","params":"\uD800"}"#,
        r#"{"id":16,"result":"\uD800"}"#,
        r#"{"id":17,"error":{"code":-1,"message":"\uD800"}}"#,
        r#""\uD800""#,
        // Out-of-range floats in retained fields and top-level numbers must fail with -32700.
        r#"{"id":1e500,"method":"m"}"#,
        r#"{"id":18,"method":"m","params":1e500}"#,
        r#"{"id":19,"result":1e500}"#,
        r#"1e500"#,
        // Missing method and id / non-object JSON values (-32600).
        r#"{}"#,
        r#"{"jsonrpc":"2.0"}"#,
        r#"{"id":null,"method":123}"#,
        r#"[]"#,
        r#"[1, 2, 3]"#,
        r#"null"#,
        r#"true"#,
        r#"false"#,
        r#"42"#,
        r#"-7"#,
        r#"3.5"#,
        r#""bare string""#,
        // Malformed JSON (-32700).
        r#""#,
        r#"not json"#,
        r#"[1, invalid"#,
        r#"{"id": 1"#,
        r#"{"id":1} trailing"#,
        r#"{"extra": [1, invalid], "id": 1}"#,
        r#"{"\u0069": 1}"#,
        r#"{"\u006": 1}"#,
        r#"{id: 1}"#,
    ];
    for raw in raw_cases {
        let streamed = Message::parse(raw);
        let via_value = serde_json::from_str::<Value>(raw)
            .map_err(|e| RpcError::new(-32700, format!("Parse error: {e}")))
            .and_then(Message::from_value);
        match (streamed, via_value) {
            (Ok(a), Ok(b)) => assert_eq!(a, b, "mismatch for {raw}"),
            (Err(a), Err(b)) => {
                assert_eq!(a.code, b.code, "error code mismatch for {raw}: {a:?} vs {b:?}")
            }
            (a, b) => panic!("result kind mismatch for {raw}: {a:?} vs {b:?}"),
        }
    }
}

#[test]
fn streaming_parse_documents_ignored_any_relaxation_and_still_rejects_bad_syntax() {
    // Unknown top-level fields skip via IgnoredAny: out-of-range floats and lone surrogates inside
    // discarded values are tolerated, while malformed JSON grammar is still rejected with -32700.
    let parsed = Message::parse(r#"{"id":1,"method":"ping","extra":1e500,"bad_surr":"\uD800"}"#)
        .expect("discarded fields skip via IgnoredAny");
    assert_eq!(parsed, Message::Request { id: json!(1), method: "ping".into(), params: None });

    let malformed = Message::parse(r#"{"id":1,"method":"ping","extra":1e}"#)
        .expect_err("malformed number syntax inside discarded field must still fail");
    assert_eq!(malformed.code, -32700);
}
