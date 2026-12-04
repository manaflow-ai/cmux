use super::*;
use cmux_compute_contract::Grant;

const NOW: u64 = 1_000;

fn grant() -> Grant {
    Grant {
        grant_id: "g1".into(),
        principal: "p1".into(),
        tenant: "t1".into(),
        repos: vec!["acme/app".into()],
        workspace: "w1".into(),
        epoch: 1,
        budget: 100,
        expires_at_ms: 10_000,
        revoked: false,
    }
}

fn server() -> (ComputeMcp<FakeExecutor>, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    (ComputeMcp::fake(&dir.path().join("ledger"), grant()).unwrap(), dir)
}

fn ok(v: &Value) -> &Value {
    assert!(v.get("isError").is_none(), "{v}");
    &v["structuredContent"]
}

fn err_text(v: &Value) -> String {
    assert_eq!(v["isError"], json!(true), "{v}");
    v["content"][0]["text"].as_str().unwrap().to_owned()
}

#[test]
fn lists_the_five_tools() {
    let names: Vec<_> = ComputeMcp::<FakeExecutor>::tools()
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["name"].as_str().unwrap().to_owned())
        .collect();
    assert_eq!(
        names,
        ["compute_create", "compute_list", "compute_exec", "compute_destroy", "compute_status"]
    );
}

#[test]
fn create_exec_list_status_destroy_through_the_grant() {
    let (s, _d) = server();
    let made = s.call_at(
        "compute_create",
        &json!({"repo": "acme/app", "vcpu": 2, "minutes": 10, "idempotency_key": "a"}),
        NOW,
    );
    let compute = ok(&made)["compute"].as_str().unwrap().to_owned();
    // A retry with the same key is the same computer.
    let again = s.call_at(
        "compute_create",
        &json!({"repo": "acme/app", "vcpu": 2, "minutes": 10, "idempotency_key": "a"}),
        NOW,
    );
    assert_eq!(ok(&again)["compute"], json!(compute));

    let job = s.call_at(
        "compute_exec",
        &json!({"compute": compute, "argv": ["ls"], "idempotency_key": "b"}),
        NOW,
    );
    assert!(ok(&job)["job"].is_string());

    let list = s.call_at("compute_list", &json!({}), NOW);
    assert_eq!(ok(&list)["computers"].as_array().unwrap().len(), 1);
    assert_eq!(ok(&list)["budget_left"], json!(80));
    let status = s.call_at("compute_status", &json!({"compute": compute}), NOW);
    assert_eq!(ok(&status)["jobs"].as_array().unwrap().len(), 1);

    let gone =
        s.call_at("compute_destroy", &json!({"compute": compute, "idempotency_key": "c"}), NOW);
    assert_eq!(ok(&gone)["released"], json!(true));
}

#[test]
fn grant_checks_hold_behind_the_tools() {
    let (s, _d) = server();
    let out_of_scope = s.call_at(
        "compute_create",
        &json!({"repo": "evil/other", "vcpu": 1, "minutes": 1, "idempotency_key": "a"}),
        NOW,
    );
    assert!(err_text(&out_of_scope).starts_with("grant.repo_out_of_scope"));
    let over = s.call_at(
        "compute_create",
        &json!({"repo": "acme/app", "vcpu": 64, "minutes": 64, "idempotency_key": "b"}),
        NOW,
    );
    assert!(err_text(&over).starts_with("budget.exceeded"));
    let no_key =
        s.call_at("compute_create", &json!({"repo": "acme/app", "vcpu": 1, "minutes": 1}), NOW);
    assert!(err_text(&no_key).starts_with("call.needs_idempotency_key"));
    let expired = s.call_at("compute_list", &json!({}), 10_000);
    assert!(err_text(&expired).starts_with("grant.expired"));
}

#[test]
fn credentials_in_arguments_are_refused() {
    let (s, _d) = server();
    let leaked = s.call_at(
        "compute_exec",
        &json!({"compute": "x", "argv": ["curl", "-H", "Bearer abc"], "idempotency_key": "a"}),
        NOW,
    );
    assert!(err_text(&leaked).starts_with("call.credential_in_arguments"));
    let named = s.call_at(
        "compute_create",
        &json!({"repo": "acme/app", "vcpu": 1, "minutes": 1, "api_key": "k", "idempotency_key": "a"}),
        NOW,
    );
    assert!(err_text(&named).starts_with("call.credential_in_arguments"));
    // An argument that tries to pick the operation or the grant is not a field.
    let forged = s.call_at("compute_list", &json!({"grant_id": "g2"}), NOW);
    assert!(forged.get("isError").is_none(), "list ignores arguments, the caller is fixed");
}

#[test]
fn expiry_tears_down_disposable_computers() {
    let (s, _d) = server();
    let made = s.call_at(
        "compute_create",
        &json!({"repo": "acme/app", "vcpu": 1, "minutes": 1, "idempotency_key": "a"}),
        NOW,
    );
    let compute = ok(&made)["compute"].as_str().unwrap().to_owned();
    assert_eq!(s.sweep(NOW), Vec::<String>::new());
    assert_eq!(s.sweep(10_000), vec![compute]);
}

#[test]
fn unknown_tool_is_an_error_result() {
    let (s, _d) = server();
    assert!(
        err_text(&s.call_at("compute_nuke", &json!({}), NOW)).starts_with("call.bad_arguments")
    );
}
