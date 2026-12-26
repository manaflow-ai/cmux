use super::*;
use crate::hub::Hub;
use crate::mesh::Target;
use crate::rpc::method;
use crate::server::mesh_relay::read::{body_checked, run_read};
use serde_json::{Value, json};
use std::sync::Arc;

fn body(m: &str, params: &Value) -> String {
    body_checked(m, params).unwrap()
}

fn test_hub() -> Arc<Hub> {
    let mut config: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", crate::manifest_path("/tests/fake_agent.py")]}},
        "defaultHarness": "fake",
        "permissionPolicy": "approve-all"
    }))
    .unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(config, store)
}

async fn local_call(hub: &Arc<Hub>, m: &str, params: Value) -> Value {
    let (tx, in_rx) = tokio::sync::mpsc::channel(16);
    let (out_tx, mut rx) = tokio::sync::mpsc::channel(1024);
    tokio::spawn(crate::server::serve_connection_with(
        hub.clone(),
        in_rx,
        out_tx,
        crate::server::Origin::Local,
    ));
    let init = json!({"protocolVersion": 1, "clientCapabilities": {}});
    let _ = crate::server::mesh_relay::rpc_call(&tx, &mut rx, 1, method::INITIALIZE, init)
        .await
        .ok()
        .unwrap();
    crate::server::mesh_relay::rpc_call(&tx, &mut rx, 2, m, params).await.ok().unwrap()
}

#[test]
fn mux_info_crosses_only_row_wait_logs_and_omit_time_breakdown() {
    let sent: Value = serde_json::from_str(&body(
        method::MUX_INFO,
        &json!({
            "sessionId": "x",
            "host": "y",
            "row": true,
            "waitLogs": false,
            "omitTimeBreakdown": true,
            "_meshFit": true,
            "includeLiveTree": true,
            "x": 1,
        }),
    ))
    .unwrap();
    assert_eq!(sent["params"], json!({"row": true, "waitLogs": false, "omitTimeBreakdown": true}));
}

#[tokio::test]
async fn mesh_read_reuses_persistent_relay_connection_and_honors_info_row() {
    let hub = test_hub();
    let meta = json!({"acpmux": {"harness": "fake", "name": "mesh-reuse"}});
    let made = local_call(
        &hub,
        "session/new",
        json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": meta}),
    )
    .await;
    let session = made["sessionId"].as_str().unwrap().to_owned();
    let commands: Vec<Value> = (0..1200)
        .map(|i| json!({"name": format!("cmd-{i}"), "description": "d".repeat(100)}))
        .collect();
    hub.resolve(&session).unwrap().set_available_commands_for_test(json!(commands));
    let full = local_call(&hub, method::MUX_INFO, json!({"sessionId": session})).await;
    assert!(full.to_string().len() > 100 * 1024, "full detail is {}", full.to_string().len());

    let to = Target { name: Some("mesh-reuse".into()), ..Target::default() };
    let row_body = body(method::MUX_INFO, &json!({"row": true}));
    let row_text =
        run_read(&hub, &to, &row_body, false, crate::mesh::MAX_READ_RESULT_BYTES).await.unwrap();
    let row: Value = serde_json::from_str(&row_text).unwrap();
    assert_eq!(row["row"], json!(true));
    assert_eq!(row["sessionId"].as_str(), Some(session.as_str()));
    assert!(row.get("availableCommands").is_none(), "row must not carry detail commands");
    assert!(row_text.len() < 8 * 1024, "compact row should be small, got {} bytes", row_text.len());

    let empty_body = body(method::MUX_INFO, &json!({}));
    let events_body = body(method::MUX_EVENTS, &json!({"limit": 10}));
    let omit_tb_body = body(method::MUX_INFO, &json!({"omitTimeBreakdown": true}));
    let (r1, r2, r3, r4) = tokio::join!(
        run_read(&hub, &to, &row_body, false, crate::mesh::MAX_READ_RESULT_BYTES),
        run_read(&hub, &to, &empty_body, false, crate::mesh::MAX_READ_RESULT_BYTES),
        run_read(&hub, &to, &events_body, false, crate::mesh::MAX_READ_RESULT_BYTES),
        run_read(&hub, &to, &omit_tb_body, false, crate::mesh::MAX_READ_RESULT_BYTES),
    );
    let r1: Value = serde_json::from_str(&r1.unwrap()).unwrap();
    let r2_text = r2.unwrap();
    let _r3 = r3.unwrap();
    let r4: Value = serde_json::from_str(&r4.unwrap()).unwrap();
    assert_eq!(r1["row"], json!(true));
    assert!(r2_text.len() <= HUB_INFO_BYTES + 256, "fitted detail is {} bytes", r2_text.len());
    assert!(r4.get("timeBreakdown").is_none());
    assert_eq!(
        hub.mesh_read_flights.relay_init_count(),
        1,
        "all 5 stateless reads must share one initialized relay connection"
    );

    // `MUX_ATTACH` still uses an ephemeral connection without breaking the shared one.
    let attach_body = body(method::MUX_ATTACH, &json!({"limit": 5}));
    let attached_text = run_read(&hub, &to, &attach_body, false, 1 << 20).await.unwrap();
    let attached: Value = serde_json::from_str(&attached_text).unwrap();
    assert_eq!(attached["session"]["sessionId"].as_str(), Some(session.as_str()));
    let after_text =
        run_read(&hub, &to, &row_body, false, crate::mesh::MAX_READ_RESULT_BYTES).await.unwrap();
    let after: Value = serde_json::from_str(&after_text).unwrap();
    assert_eq!(after["row"], json!(true));
    assert_eq!(hub.mesh_read_flights.relay_init_count(), 1);
    hub.shutdown_all().await;
}
