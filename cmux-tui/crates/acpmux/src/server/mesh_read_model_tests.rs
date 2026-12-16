use super::*;

#[test]
fn model_mesh_body_keeps_only_a_validated_inference_route() {
    let params = json!({
        "modelId": "particle-ai/particle-1",
        "sessionId": "ignored",
        "_meta": {
            "traceparent": "ignored",
            "acpmux": {"inferenceMode": "free_zdr", "harness": "cmux"}
        }
    });
    let body: Value = serde_json::from_str(&body(method::SESSION_SET_MODEL, &params)).unwrap();
    assert_eq!(body["version"], 2);
    assert_eq!(body["params"]["modelId"], "particle-ai/particle-1");
    assert_eq!(body["params"]["_meta"], json!({"acpmux": {"inferenceMode": "free_zdr"}}));
    assert!(body["params"].get("sessionId").is_none());
}

#[test]
fn ordinary_model_mesh_body_stays_on_version_one() {
    let params = json!({"modelId": "particle-ai/particle-1"});
    let body: Value = serde_json::from_str(&body(method::SESSION_SET_MODEL, &params)).unwrap();
    assert_eq!(body["version"], 1);
}

#[test]
fn model_mesh_body_rejects_an_untyped_inference_route() {
    for mode in [json!(null), json!("paid"), json!("free\nheader: injected")] {
        let params = json!({
            "modelId": "particle-ai/particle-1",
            "_meta": {"acpmux": {"inferenceMode": mode}}
        });
        assert!(body_checked(method::SESSION_SET_MODEL, &params).is_err());
    }
}

/// `session/set_model` and `session/set_config_option` reach a session only the hub reaches,
/// with the same control authorization as the other idempotent session changes.
#[tokio::test]
async fn model_and_config_option_reach_a_session_only_the_hub_reaches() {
    let dir = tempfile::tempdir().unwrap();
    let calls = dir.path().join("calls.jsonl");
    let b = machine_b_with_env(json!({
        "FAKE_PICKER": "1",
        "FAKE_CALLS": calls.to_str().unwrap(),
    }));
    let made = call(
        &b,
        "session/new",
        json!({
            "cwd": std::env::temp_dir(),
            "mcpServers": [],
            "_meta": {"acpmux": {"harness": "fake", "name": "picker-e2e"}}
        }),
    )
    .await;
    let session = made["sessionId"].as_str().unwrap().to_owned();
    let a = machine_b();
    let mesh: Arc<dyn MeshHub> = Arc::new(Loopback::new(&b, dir.path(), "person-1"));
    let _ = a.mesh.set(mesh);
    a.set_mesh_book(
        std::collections::BTreeMap::from([(String::from("machine-b"), 1)]),
        vec![crate::mesh::BookSession {
            name: "picker-e2e".into(),
            session_id: session.clone(),
            host: "machine-b".into(),
            daemon_id: "inst_b".into(),
            harness: "fake".into(),
            state: "idle".into(),
            last_seen_at: 1,
            ..Default::default()
        }],
    );
    let by_id = format!("machine-b/{session}");

    // A non-cmux harness cannot switch to a cmux route. Dropping the nested metadata
    // at either end would turn this refusal into a successful call to the fake harness.
    let changed = call_error(
        &a,
        method::SESSION_SET_MODEL,
        json!({
            "sessionId": by_id,
            "modelId": "claude-opus-5-5",
            "_meta": {"acpmux": {"inferenceMode": "free_zdr"}}
        }),
    )
    .await;
    assert!(
        changed.to_string().contains("Start a new chat to change the inference mode"),
        "{changed}"
    );

    // The receiver must also validate a malformed request that bypassed the sender.
    let invalid = json!({
        "version": 1,
        "method": method::SESSION_SET_MODEL,
        "params": {"modelId": "claude-opus-5-5", "_meta": {"acpmux": {"inferenceMode": "paid"}}}
    });
    let target = Target { session_id: Some(session.clone()), ..Default::default() };
    let error =
        run_read(&b, &target, &invalid.to_string(), true, MAX_READ_RESULT_BYTES).await.unwrap_err();
    assert!(error.contains("invalid cmux inference mode"), "{error}");

    let downgraded = json!({
        "version": 1,
        "method": method::SESSION_SET_MODEL,
        "params": {
            "modelId": "claude-opus-5-5",
            "_meta": {"acpmux": {"inferenceMode": "free_zdr"}}
        }
    });
    let error = run_read(&b, &target, &downgraded.to_string(), true, MAX_READ_RESULT_BYTES)
        .await
        .unwrap_err();
    assert!(error.contains("inference metadata requires read body version 2"), "{error}");

    let missing = json!({
        "version": 2,
        "method": method::SESSION_SET_MODEL,
        "params": {"modelId": "claude-opus-5-5"}
    });
    let error =
        run_read(&b, &target, &missing.to_string(), true, MAX_READ_RESULT_BYTES).await.unwrap_err();
    assert!(error.contains("version 2 requires an explicit inference mode"), "{error}");

    let wrong_method = json!({
        "version": 2,
        "method": method::SESSION_SET_CONFIG_OPTION,
        "params": {"configId": "effort", "value": "medium"}
    });
    let error = run_read(&b, &target, &wrong_method.to_string(), true, MAX_READ_RESULT_BYTES)
        .await
        .unwrap_err();
    assert!(error.contains("unsupported read body version"), "{error}");

    let model = call(
        &a,
        method::SESSION_SET_MODEL,
        json!({"sessionId": by_id, "modelId": "claude-opus-5-5"}),
    )
    .await;
    assert_eq!(model["via"], "hub", "{model}");
    let effort = call(
        &a,
        method::SESSION_SET_CONFIG_OPTION,
        json!({"sessionId": format!("machine-b/{session}"), "configId": "effort", "value": "medium"}),
    )
    .await;
    assert_eq!(effort["via"], "hub", "{effort}");

    let records: Vec<Value> = std::fs::read_to_string(calls)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(
        records.iter().map(|record| record["method"].as_str().unwrap()).collect::<Vec<_>>(),
        [method::SESSION_SET_MODEL, method::SESSION_SET_CONFIG_OPTION]
    );
    assert_eq!(records[0]["params"]["modelId"], "claude-opus-5-5");
    assert_eq!(records[1]["params"]["configId"], "effort");
    assert_eq!(records[1]["params"]["value"], "medium");
}
