//! `ChiefControlClient`, `ChiefControlError` and `HomeChiefEngineError` parity
//! (ChiefEngineClassifierWireTests, HomeChiefComputerPickTests and the error mapping the
//! engine bar reads).

use cmux_home_rules::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("chief_brain.{name}"), &request).unwrap_or_else(|e| panic!("{name}: {e:?}"))
}

fn control(request: Value) -> Value {
    op("control_error", request)
}

fn engine(error: Value) -> Value {
    op("control_engine_error", json!({ "error": error }))
}

#[test]
fn engine_set_keeps_known_fields_and_names_the_chief() {
    let r = op(
        "engine_set_params",
        json!({"fields": {"classifier_model": "claude-haiku-5-5", "reactions_can_wake": "false",
                          "classifier_prompt": "default", "bogus": "x"}, "chief": "chief_b"}),
    );
    assert_eq!(
        r["params"],
        json!({"classifier_model": "claude-haiku-5-5", "reactions_can_wake": "false",
               "classifier_prompt": "default", "chief": "chief_b"})
    );
}

#[test]
fn engine_set_keeps_the_computer_and_drops_unknown_keys() {
    let r =
        op("engine_set_params", json!({"fields": {"computer": "machine:vm-1", "unknown": "x"}}));
    assert_eq!(r["params"], json!({"computer": "machine:vm-1"}));
}

#[test]
fn an_empty_chief_name_is_the_default_chief() {
    let r = op("engine_set_params", json!({"fields": {"model": "m"}, "chief": ""}));
    assert_eq!(r["params"], json!({"model": "m"}));
}

#[test]
fn the_named_chief_wins_over_a_chief_field() {
    // `chief` is no engine field, so it never reaches the params from `fields`.
    let r = op(
        "engine_set_params",
        json!({"fields": {"chief": "x", "harness": "codex"}, "chief": "y"}),
    );
    assert_eq!(r["params"], json!({"harness": "codex", "chief": "y"}));
}

#[test]
fn the_key_list_is_the_engine_fields() {
    let keys = op("engine_set_keys", json!({}))["keys"].clone();
    let mut keys: Vec<String> = serde_json::from_value(keys).unwrap();
    keys.sort();
    assert_eq!(
        keys,
        [
            "classifier_harness",
            "classifier_model",
            "classifier_prompt",
            "compactor_harness",
            "compactor_model",
            "compactor_speed",
            "computer",
            "effort",
            "harness",
            "model",
            "reactions_can_wake",
            "speed",
        ]
    );
}

#[test]
fn a_lost_connection_is_unreachable() {
    assert_eq!(control(json!({"transport": true})), json!({"kind": "unreachable"}));
}

#[test]
fn daemon_codes_map_to_their_kinds() {
    for (code, kind) in [("origin.forbidden", "forbidden"), ("validation.invalid", "unsupported")] {
        let r = control(json!({"command": true, "code": code, "message": "no"}));
        assert_eq!(r, json!({"kind": kind}), "{code}");
    }
}

#[test]
fn a_failed_op_maps_by_its_reason() {
    let base = json!({"command": true, "code": "operation.failed", "message": "top"});
    let with = |reason: &str| {
        let mut v = base.clone();
        v["reason"] = json!(reason);
        v
    };
    assert_eq!(control(with("not_configured")), json!({"kind": "notConfigured"}));
    assert_eq!(control(with("unavailable")), json!({"kind": "unreachable"}));
    assert_eq!(
        control(with("busy")),
        json!({"kind": "refused", "reason": "busy", "message": "top"})
    );
    let mut extra = with("busy");
    extra["extraMessage"] = json!("brain says");
    assert_eq!(
        control(extra),
        json!({"kind": "refused", "reason": "busy", "message": "brain says"})
    );
    // No reason at all is a refusal with an empty reason.
    assert_eq!(control(base), json!({"kind": "refused", "reason": "", "message": "top"}));
}

#[test]
fn an_unknown_code_is_other_with_the_message() {
    let r = control(json!({"command": true, "code": "x.y", "message": "boom"}));
    assert_eq!(r, json!({"kind": "other", "message": "boom"}));
}

#[test]
fn a_non_daemon_error_is_other_with_its_description() {
    let r = control(json!({"describe": "URLError"}));
    assert_eq!(r, json!({"kind": "other", "message": "URLError"}));
}

#[test]
fn agents_off_is_its_own_engine_error() {
    let r = engine(json!({"kind": "refused", "reason": "agent_launch_disabled", "message": "off"}));
    assert_eq!(r, json!({"kind": "agentsDisabled"}));
}

#[test]
fn the_other_kinds_pass_through_to_the_engine_error() {
    for kind in ["unreachable", "forbidden", "notConfigured", "unsupported"] {
        assert_eq!(engine(json!({"kind": kind})), json!({"kind": kind}));
    }
    assert_eq!(
        engine(json!({"kind": "refused", "reason": "busy", "message": "m"})),
        json!({"kind": "refused", "reason": "busy", "message": "m"})
    );
    assert_eq!(
        engine(json!({"kind": "other", "message": "t"})),
        json!({"kind": "other", "message": "t"})
    );
}

#[test]
fn the_ops_are_listed() {
    let ops: Vec<String> = serde_json::from_value(call("ops.list", &json!({})).unwrap()).unwrap();
    for name in ["control_error", "control_engine_error", "engine_set_params", "engine_set_keys"] {
        assert!(ops.contains(&format!("chief_brain.{name}")), "{name}");
    }
}

#[test]
fn a_named_chief_can_change_just_the_memory_model_and_return_to_automatic() {
    for (harness, model) in [("pi", "morph-ultra/morph-kimik31"), ("default", "default")] {
        let fields = json!({"compactor_harness":harness,"compactor_model":model,"compactor_speed":"default"});
        let r = op("engine_set_params", json!({"fields":fields,"chief":"chief_b"}));
        let mut expected = fields;
        expected["chief"] = json!("chief_b");
        assert_eq!(r["params"], expected);
    }
}
