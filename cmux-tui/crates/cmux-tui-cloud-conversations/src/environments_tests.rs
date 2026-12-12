use super::*;

/// A save answered with `status` and `body`.
fn save_refused(status: u16, body: Value) -> CloudError {
    refused(&HttpReply { status, body }).expect_err("a refused save fails")
}

#[test]
fn a_vault_code_reaches_the_sheet_and_an_upstream_message_never_does() {
    for status in [400, 503] {
        let error = save_refused(
            status,
            json!({"_tag": "MachineBadRequest", "code": "vault.secret_without_host",
                   "message": "TOKEN=hunter2 has no host"}),
        );
        let CloudError::Rejected { code, message, retryable } = &error else {
            panic!("{status}: {error:?}");
        };
        assert_eq!(code, "vault.secret_without_host");
        assert_eq!(*retryable, status >= 500);
        assert!(!message.contains("hunter2"), "{message}");
    }
}

#[test]
fn a_code_outside_the_sheets_prefixes_is_not_forwarded_nor_its_message() {
    for (status, body) in [
        (400, json!({"code": "other.thing", "message": "hunter2"})),
        (400, json!({"error": {"code": "other.thing", "message": "hunter2"}})),
        (400, json!({"code": "vault.has space", "message": "hunter2"})),
        (400, json!({"code": format!("vault.{}", "a".repeat(128)), "message": "hunter2"})),
        (503, json!({"code": "other.thing", "message": "hunter2"})),
    ] {
        let error = save_refused(status, body);
        let text = format!("{error:?}");
        assert!(!text.contains("other.thing") && !text.contains("vault."), "{text}");
        assert!(!text.contains("hunter2"), "{text}");
        match error {
            CloudError::Rejected { code, .. } => assert_eq!(code, format!("http_{status}")),
            CloudError::Unavailable(_) => assert_eq!(status, 503),
            other => panic!("{other:?}"),
        }
    }
}

#[test]
fn redact_keeps_only_a_secrets_name_dates_hosts_and_header_name_and_format() {
    let mut environment = json!({
        "id": "env_a",
        "secrets": [{
            "name": "TOKEN",
            "updated_at": 3,
            "value": "hunter2",
            "sealed": "v2.abc",
            "hosts": ["api.example.com", {"value": "hunter2"}],
            "header": {
                "name": "authorization",
                "format": "Bearer {value}",
                "value": "hunter2",
                "nested": {"value": "hunter2"},
            },
        }, "hunter2"],
    });
    redact(&mut environment);
    assert_eq!(
        environment,
        json!({
            "id": "env_a",
            "secrets": [{
                "name": "TOKEN",
                "updated_at": 3,
                "hosts": ["api.example.com"],
                "header": {"name": "authorization", "format": "Bearer {value}"},
            }],
        })
    );
    assert!(!environment.to_string().contains("hunter2"));
}

#[test]
fn redact_drops_a_partial_header_or_hosts_that_is_not_the_expected_shape() {
    let mut environment = json!({
        "secrets": [
            {"name": "TOKEN", "header": "Bearer hunter2", "hosts": "hunter2"},
            {"name": "PARTIAL", "header": {"name": "authorization"}},
            {"name": "NOT_TEXT", "header": {"name": "authorization", "format": 7}},
        ],
    });
    redact(&mut environment);
    assert_eq!(
        environment,
        json!({"secrets": [{"name": "TOKEN"}, {"name": "PARTIAL"}, {"name": "NOT_TEXT"}]})
    );
}

#[test]
fn cloud_v2_switch_and_setting_match_acpmux_rules() {
    assert!(!v2::cloud_v2_on(None, None));
    assert!(!v2::cloud_v2_on(None, Some("v1")));
    assert!(v2::cloud_v2_on(None, Some("v2")));
    assert!(v2::cloud_v2_on(Some("1"), Some("v1")));
    assert!(!v2::cloud_v2_on(Some("0"), Some("v2")));
}

#[test]
fn v2_create_and_update_translate_env_vars_and_secrets_to_cloud_v2() {
    let created = v2::v2_create_body(
        json!({
            "name": "API",
            "repo": "manaflow-ai/cmux",
            "ref": "main",
            "setup_script": "bun install",
            "env_vars": [{"name": "NODE_ENV", "value": "production"}],
            "secrets": [{"name": "OPENAI_API_KEY", "value": "sk-test"}],
        })
        .as_object()
        .unwrap(),
    );
    assert_eq!(
        created,
        json!({
            "name": "API",
            "repo": {"owner": "manaflow-ai", "name": "cmux", "ref": "main"},
            "setup": "bun install",
            "env": {"NODE_ENV": "production", "OPENAI_API_KEY": "sk-test"},
        })
    );

    let updated = v2::v2_update_body(
        json!({
            "setup_script": "bun test",
            "env_vars": [{"name": "PORT", "value": "3000"}],
            "set_secrets": [{"name": "TOKEN", "value": "secret-1"}],
            "remove_secrets": ["OLD_KEY"],
        })
        .as_object()
        .unwrap(),
    );
    assert_eq!(
        updated,
        json!({
            "setup": "bun test",
            "setEnv": {"PORT": "3000", "TOKEN": "secret-1"},
            "removeEnv": ["OLD_KEY"],
        })
    );
}

#[test]
fn v2_to_ui_maps_cloud_v2_environment_without_leaking_values() {
    let ui = v2::v2_to_ui(&json!({
        "id": "env_123",
        "name": "Backend",
        "teamId": "team_abc",
        "repo": {"url": "https://github.com/manaflow-ai/cmux", "owner": "manaflow-ai", "name": "cmux", "ref": "main"},
        "setup": "bun install",
        "envKeys": ["DATABASE_URL", "OPENAI_API_KEY"],
        "status": "ready",
        "createdAt": 100,
        "updatedAt": 200,
    }));
    assert_eq!(
        ui,
        json!({
            "id": "env_123",
            "name": "Backend",
            "scope": "team",
            "repo": "manaflow-ai/cmux",
            "ref": "main",
            "setup_script": "bun install",
            "env_vars": [],
            "secrets": [
                {"name": "DATABASE_URL", "updated_at": 200},
                {"name": "OPENAI_API_KEY", "updated_at": 200},
            ],
            "status": "ready",
            "created_at": 100,
            "updated_at": 200,
            "backend": "v2",
        })
    );
}
