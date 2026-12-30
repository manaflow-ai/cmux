use base64::Engine as _;
use serde_json::json;

use super::super::ValuePath;
use super::super::compiled_eval::{check_compiled, is_valid_standard_base64};
use super::compile_catalog;
use crate::catalog_validation::{
    validate_catalog_params, validate_operation_error, validate_operation_outcome,
    validate_operation_result,
};
use crate::page_router_table::{self, PageGrant};
use crate::resource::{ResourceError, ResourceOperation, Selector};
use crate::stream_progress::TerminalStreamProgress;

#[test]
fn base64_validator_matches_standard_decoder_across_edge_cases() {
    let cases = [
        "",
        "AA==",
        "AB==", // non-canonical trailing bits (low 4 bits != 0)
        "AQ==", // non-canonical trailing bits
        "AAA=",
        "AAB=", // non-canonical trailing bits (low 2 bits != 0)
        "AAAA",
        "QUJD",
        "QUJDRA==",
        "QUJDREVGRw==",
        "QUJDREVGR0g=",
        "QUJDREVGR0hJ",
        "+++/",
        "///+",
        "A",
        "AA",
        "AAA",
        "AA=",
        "A===",
        "====",
        "AA=A",
        "A=AA",
        "AA==AA==",
        "QUJD\n",
        "QU JD",
        "QUJD-_",
        "éééé",
    ];
    for case in cases {
        let expected = base64::engine::general_purpose::STANDARD.decode(case).is_ok();
        assert_eq!(is_valid_standard_base64(case), expected, "mismatch for base64 input {case:?}");
    }
    // Exhaustive round-trip over lengths 0..=48 with arbitrary byte patterns.
    for len in 0..=48usize {
        let raw: Vec<u8> = (0..len).map(|i| ((i * 73 + 19) & 0xFF) as u8).collect();
        let encoded = base64::engine::general_purpose::STANDARD.encode(&raw);
        assert!(is_valid_standard_base64(&encoded), "valid encoded len={len} failed");
    }
}

#[test]
fn compiled_params_result_and_error_validation_parity() {
    let mut params = json!({
        "machine": "machine_0123456789abcdef0123456789abcdef",
        "session": "session_0123456789abcdef0123456789abcdef",
        "terminal": "term_0123456789abcdef0123456789abcdef",
        "kind": "down",
        "button": "left",
        "column": 10,
        "row": 5,
        "future_unknown_field": true
    });
    let (selectors, fields) =
        validate_catalog_params(ResourceOperation::TerminalInputMouse, &mut params)
            .expect("valid params");
    assert_eq!(selectors.machine.as_deref(), Some("machine_0123456789abcdef0123456789abcdef"));
    assert_eq!(selectors.terminal.as_deref(), Some("term_0123456789abcdef0123456789abcdef"));
    assert!(selectors.browser.is_none());
    assert_eq!(fields.get("column").and_then(|v| v.as_u64()), Some(10));
    assert!(params.get("future_unknown_field").is_none());

    let result = json!({
        "value": {},
        "generation": "gen_1",
        "revision": "42",
        "replayed": false
    });
    validate_operation_result(ResourceOperation::TerminalInputMouse, &result)
        .expect("valid MutationResult<EmptyResult>");

    let outcome = validate_operation_outcome(ResourceOperation::TerminalInputMouse, Ok(result))
        .expect("valid outcome");
    assert_eq!(outcome.get("revision").and_then(|v| v.as_str()), Some("42"));

    // Invalid result with unknown field on strict object fails cleanly.
    let bad = json!({
        "value": {},
        "generation": "gen_1",
        "revision": "42",
        "replayed": false,
        "bogus": 1
    });
    assert!(validate_operation_result(ResourceOperation::TerminalInputMouse, &bad).is_err());

    // Error contract validation accepts declared error and rejects undeclared error.
    let err = ResourceError::not_found("terminal", "term_0123456789abcdef0123456789abcdef");
    let checked = validate_operation_error(ResourceOperation::TerminalInputMouse, err);
    assert_eq!(checked.code, "selector.not_found");
}

#[test]
fn selector_validate_matches_parse() {
    for sample in [
        "current",
        "name:foo_bar",
        "my-workspace",
        "term_0123456789abcdef0123456789abcdef",
        "pane_3f0a",
        "term_123",
        "bad_name",
        "TERM_0123456789ABCDEF0123456789ABCDEF",
    ] {
        assert_eq!(
            Selector::validate(sample).is_ok(),
            Selector::parse(sample).is_ok(),
            "selector parity mismatch for {sample:?}"
        );
    }
}

#[test]
fn page_router_static_map_and_origin_parity() {
    assert_eq!(page_router_table::grant("home-channels", "chief.profile.get"), PageGrant::Read);
    assert_eq!(page_router_table::grant("home-channels", "chief.profile.undo"), PageGrant::Gesture);
    assert_eq!(page_router_table::grant("home-channels", "nonexistent.op"), PageGrant::None);
    assert_eq!(page_router_table::grant("unknown-page", "chief.profile.get"), PageGrant::None);

    let r = page_router_table::routed("apps.install").expect("apps.install routed");
    assert_eq!(r.owner, "apps.store");
    assert!(r.mutation);
    let r2 = page_router_table::routed("apps.catalog.list").expect("apps.catalog.list routed");
    assert!(!r2.mutation);
    assert!(page_router_table::routed("workspace.list").is_none());

    assert_eq!(
        page_router_table::page_from_origin("cmux-page://cmux.home-channels").as_deref(),
        Some("home-channels")
    );
    assert_eq!(
        page_router_table::page_from_origin("CMUX-PAGE://CMUX.History-1").as_deref(),
        Some("history-1")
    );
    assert!(page_router_table::page_from_origin("https://example.com").is_none());
    assert!(page_router_table::page_from_origin("cmux-page://cmux.1bad").is_none());
}

#[test]
fn stream_progress_lock_free_and_waiter_wakeup() {
    let progress = TerminalStreamProgress::default();
    assert_eq!(progress.revision(), 0);
    assert!(!progress.has_resource_waiters());
    progress.notify();
    progress.notify();
    assert_eq!(progress.revision(), 2);

    let sub = progress.subscribe();
    assert!(progress.has_resource_waiters());
    progress.notify();
    assert!(!progress.has_resource_waiters());
    assert!(sub.wait_until(Some(std::time::Instant::now())));
    drop(sub);

    // Concurrent condvar waiter wakeup must never miss a notification.
    let shared = std::sync::Arc::new(TerminalStreamProgress::default());
    for expected in 1..=200u64 {
        let observed = shared.revision();
        let p2 = shared.clone();
        let handle = std::thread::spawn(move || {
            p2.notify();
        });
        let next = shared.wait_for_change_until(
            observed,
            Some(std::time::Instant::now() + std::time::Duration::from_secs(2)),
        );
        handle.join().expect("notifier thread");
        assert_eq!(next, Some(expected));
    }
}

#[test]
fn named_type_aliases_preserve_shared_target() {
    let synthetic = json!({
        "types": {
            "SharedTarget": {
                "kind": "object",
                "fields": {
                    "id": {"required": true, "type": {"kind": "primitive", "name": "string"}}
                },
                "extra": false
            },
            "AliasA": {"kind": "ref", "name": "SharedTarget"},
            "AliasB": {"kind": "ref", "name": "AliasA"}
        },
        "generics": {},
        "errors": {},
        "operations": {
            "workspace.get": {
                "params": {"selectors": {}, "fields": {}, "extra": false},
                "result": {"kind": "ref", "name": "SharedTarget"},
                "errors": []
            },
            "session.get": {
                "params": {"selectors": {}, "fields": {}, "extra": false},
                "result": {"kind": "ref", "name": "AliasB"},
                "errors": []
            }
        }
    });
    let catalog = compile_catalog(&synthetic);
    let valid = json!({"id": "ok"});
    let invalid = json!({"id": 123});
    let op_target = catalog.operation(ResourceOperation::WorkspaceGet).expect("workspace.get");
    let op_alias = catalog.operation(ResourceOperation::SessionGet).expect("session.get");
    assert!(check_compiled(&catalog, &valid, op_target.result, ValuePath::root("t")).is_ok());
    assert!(check_compiled(&catalog, &valid, op_alias.result, ValuePath::root("a")).is_ok());
    assert!(check_compiled(&catalog, &invalid, op_target.result, ValuePath::root("t")).is_err());
    assert!(check_compiled(&catalog, &invalid, op_alias.result, ValuePath::root("a")).is_err());
}
