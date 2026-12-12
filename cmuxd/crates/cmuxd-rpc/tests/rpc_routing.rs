use cmuxd_proto::{ClientId, MethodSpec};
use cmuxd_rpc::{RpcClient, RpcContext, RpcRouter, WireMode, serve_connection};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::sync::Arc;

#[derive(Deserialize)]
struct AddParams {
    a: i64,
    b: i64,
}

#[derive(Serialize, Deserialize, Debug, PartialEq)]
struct AddResult {
    sum: i64,
}

fn build_test_router() -> Arc<RpcRouter> {
    let mut router = RpcRouter::new();
    router.register_typed(
        "math.add",
        MethodSpec::new(
            "math.add",
            "math",
            "Add two integers",
            json!({ "type": "object", "required": ["a", "b"] }),
        ),
        |_ctx, p: AddParams| async move { Ok(AddResult { sum: p.a + p.b }) },
    );
    router.register_alias("add", "math.add", "Alias for math.add");
    router.register_typed(
        "echo.peer",
        MethodSpec::new("echo.peer", "system", "Return caller peer", json!({})),
        |ctx, _: serde_json::Value| async move { Ok(json!({ "peer": ctx.peer })) },
    );
    Arc::new(router)
}

#[tokio::test]
async fn json_line_duplex_routing_and_error_handling() {
    let router = build_test_router();
    let (client_io, server_io) = tokio::io::duplex(8192);
    let ctx = RpcContext::new(ClientId::from_counter(1), "duplex-test");

    let srv = tokio::spawn(serve_connection(
        server_io,
        Arc::clone(&router),
        ctx,
        WireMode::JsonLine,
    ));

    let mut client = RpcClient::json_lines(client_io);

    let res: AddResult = client
        .call("math.add", &json!({ "a": 19, "b": 23 }))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(res, AddResult { sum: 42 });

    // Alias dispatch works identically
    let alias_res: AddResult = client
        .call("add", &json!({ "a": 5, "b": 7 }))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(alias_res, AddResult { sum: 12 });

    // Unknown method returns clean error envelope
    let err = client
        .call::<_, serde_json::Value>("no.such.method", &json!({}))
        .await
        .unwrap()
        .unwrap_err();
    assert_eq!(err.code, "method_not_found");

    // Bad params returns invalid_params
    let bad = client
        .call::<_, AddResult>("math.add", &json!({ "a": "not_a_number" }))
        .await
        .unwrap()
        .unwrap_err();
    assert_eq!(bad.code, "invalid_params");

    drop(client);
    srv.await.unwrap().unwrap();
}

#[tokio::test]
async fn binary_frame_duplex_routing() {
    let router = build_test_router();
    let (client_io, server_io) = tokio::io::duplex(8192);
    let ctx = RpcContext::new(ClientId::from_counter(2), "binary-peer");

    let srv = tokio::spawn(serve_connection(
        server_io,
        Arc::clone(&router),
        ctx,
        WireMode::Binary,
    ));

    let mut client = RpcClient::binary(client_io);
    let peer: serde_json::Value = client.call("echo.peer", &json!({})).await.unwrap().unwrap();
    assert_eq!(peer["peer"], "binary-peer");

    assert_eq!(
        router
            .catalog()
            .methods
            .iter()
            .map(|m| m.name.as_str())
            .collect::<Vec<_>>(),
        vec!["add", "echo.peer", "math.add"]
    );

    drop(client);
    srv.await.unwrap().unwrap();
}
