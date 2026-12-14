use super::*;

#[test]
fn initialize_advertises_form_elicitation() {
    let init = super::super::pool::initialize_params();
    assert_eq!(init.pointer("/clientCapabilities/elicitation/form"), Some(&json!({})));
}

#[test]
fn antigravity_single_select_with_other_merges_into_one_item() {
    let params = json!({
        "sessionId": "s1",
        "mode": "form",
        "message": "The agent has a question.",
        "requestedSchema": {
            "type": "object",
            "properties": {
                "q1": {
                    "type": "string",
                    "title": "Which approach?",
                    "oneOf": [
                        {"const": "opt_a", "title": "Alpha, fast"},
                        {"const": "opt_b", "title": "Beta"}
                    ]
                },
                "q1_other": {
                    "type": "string",
                    "title": "Other",
                    "description": "Optional free-form answer to: Which approach?"
                }
            }
        }
    });
    let (form, items) = parse_form(&params).unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0]["id"], "q1");
    assert_eq!(items[0]["prompt"], "Which approach?");
    assert_eq!(items[0]["multiSelect"], false);
    assert_eq!(items[0]["allowsOther"], true);
    assert_eq!(items[0]["options"][0]["label"], "Alpha, fast");

    let picked = reply(
        &form,
        &json!({
            "outcome": {"outcome": "selected", "optionId": ANSWER},
            "_meta": {"updatedInput": {"answers": {"q1": {"answers": ["Alpha, fast"]}}}}
        }),
    );
    assert_eq!(picked, json!({"action": "accept", "content": {"q1": "opt_a"}}));

    let write_in = reply(
        &form,
        &json!({
            "outcome": {"outcome": "selected", "optionId": ANSWER},
            "_meta": {"updatedInput": {"answers": {"q1": {"answers": ["Use gamma instead"]}}}}
        }),
    );
    assert_eq!(write_in, json!({"action": "accept", "content": {"q1_other": "Use gamma instead"}}));
}

#[test]
fn antigravity_multi_select_supports_options_and_write_in_together() {
    let params = json!({
        "mode": "form",
        "message": "The agent has a question.",
        "requestedSchema": {
            "type": "object",
            "properties": {
                "q1": {
                    "type": "array",
                    "title": "Select targets",
                    "items": {
                        "anyOf": [
                            {"const": "mac", "title": "macOS"},
                            {"const": "ios", "title": "iOS"}
                        ]
                    }
                },
                "q1_other": {
                    "type": "string",
                    "title": "Other",
                    "description": "Optional free-form answer to: Select targets"
                }
            }
        }
    });
    let (form, items) = parse_form(&params).unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0]["multiSelect"], true);
    assert_eq!(items[0]["allowsOther"], true);

    let both = reply(
        &form,
        &json!({
            "outcome": {"outcome": "selected", "optionId": ANSWER},
            "_meta": {"updatedInput": {"answers": {"q1": {"answers": ["macOS", "Linux"]}}}}
        }),
    );
    assert_eq!(both, json!({"action": "accept", "content": {"q1": ["mac"], "q1_other": "Linux"}}));
}

#[test]
fn numbered_questions_sort_numerically_not_lexicographically() {
    let mut props = Map::new();
    for i in [1, 2, 10] {
        props.insert(
            format!("q{i}"),
            json!({
                "type": "string",
                "title": format!("Question {i}"),
                "enum": ["yes", "no"]
            }),
        );
    }
    let params = json!({
        "mode": "form",
        "message": "The agent has 3 questions.",
        "requestedSchema": {"type": "object", "properties": props, "required": ["q1", "q2", "q10"]}
    });
    let (_, items) = parse_form(&params).unwrap();
    let ids: Vec<&str> = items.iter().map(|i| i["id"].as_str().unwrap()).collect();
    assert_eq!(ids, vec!["q1", "q2", "q10"]);
}

#[test]
fn standalone_write_in_strips_prefix_and_returns_typed_text() {
    let params = json!({
        "mode": "form",
        "message": "The agent has a question.",
        "requestedSchema": {
            "type": "object",
            "properties": {
                "q1_other": {
                    "type": "string",
                    "title": "Other",
                    "description": "Optional free-form answer to: What branch name?"
                }
            }
        }
    });
    let (form, items) = parse_form(&params).unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0]["prompt"], "What branch name?");
    assert_eq!(items[0]["allowsOther"], true);
    assert_eq!(items[0]["options"], json!([]));

    let res = reply(
        &form,
        &json!({
            "outcome": {"outcome": "selected", "optionId": ANSWER},
            "_meta": {"updatedInput": {"answers": {"q1_other": {"answers": ["feat/elicitation"]}}}}
        }),
    );
    assert_eq!(res, json!({"action": "accept", "content": {"q1_other": "feat/elicitation"}}));
}

#[test]
fn generic_form_types_and_decline_cancel_round_trip() {
    let params = json!({
        "mode": "form",
        "message": "Configure run",
        "requestedSchema": {
            "type": "object",
            "properties": {
                "confirm": {"type": "boolean", "title": "Proceed?"},
                "retries": {"type": "integer", "title": "Retries"},
                "ratio": {"type": "number", "title": "Ratio"}
            },
            "required": ["confirm", "retries"]
        }
    });
    let (form, items) = parse_form(&params).unwrap();
    assert_eq!(items.len(), 3);

    let accepted = reply(
        &form,
        &json!({
            "outcome": {"outcome": "selected", "optionId": ANSWER},
            "_meta": {"updatedInput": {"answers": {
                "confirm": {"answers": ["Yes"]},
                "retries": {"answers": ["3"]},
                "ratio": {"answers": ["No answer"]}
            }}}
        }),
    );
    assert_eq!(accepted, json!({"action": "accept", "content": {"confirm": true, "retries": 3}}));

    let declined = reply(&form, &json!({"outcome": {"outcome": "selected", "optionId": DECLINE}}));
    assert_eq!(declined, json!({"action": "decline"}));

    let cancelled = reply(&form, &json!({"outcome": {"outcome": "cancelled"}}));
    assert_eq!(cancelled, json!({"action": "cancel"}));
}

#[test]
fn url_mode_is_rejected() {
    let params = json!({
        "mode": "url",
        "url": "https://example.com/auth",
        "message": "Sign in"
    });
    assert!(parse_form(&params).is_err());
}

#[test]
fn nullable_schema_enum_and_one_of_fields_follow_acp_v1() {
    let params = json!({
        "mode": "form",
        "message": "Details",
        "requestedSchema": {
            "type": "object",
            "properties": {
                "name": {"type": "string", "title": "Name", "enum": null, "oneOf": null},
                "color": {"type": "string", "title": "Color", "oneOf": null, "enum": ["red", "blue"]},
                "tags": {
                    "type": "array",
                    "title": "Tags",
                    "items": {"type": "string", "anyOf": null, "oneOf": null, "enum": ["a", "b"]}
                }
            },
            "required": ["name", "color", "tags"]
        }
    });
    let (form, items) = parse_form(&params).unwrap();
    assert_eq!(items.len(), 3);
    let accepted = reply(
        &form,
        &json!({
            "outcome": {"outcome": "selected", "optionId": ANSWER},
            "_meta": {"updatedInput": {"answers": {
                "name": {"answers": ["cmux"]},
                "color": {"answers": ["blue"]},
                "tags": {"answers": ["a", "b"]}
            }}}
        }),
    );
    assert_eq!(
        accepted,
        json!({"action": "accept", "content": {"name": "cmux", "color": "blue", "tags": ["a", "b"]}})
    );
}

#[test]
fn empty_or_colliding_property_keys_are_rejected() {
    let blank = json!({
        "mode": "form",
        "requestedSchema": {"type": "object", "properties": {"  ": {"type": "boolean"}}}
    });
    assert!(parse_form(&blank).is_err());

    let colliding = json!({
        "mode": "form",
        "requestedSchema": {
            "type": "object",
            "properties": {"a": {"type": "boolean"}, " a ": {"type": "boolean"}}
        }
    });
    assert!(parse_form(&colliding).is_err());
}

#[test]
fn required_choice_does_not_pair_with_optional_other_sibling() {
    let params = json!({
        "mode": "form",
        "requestedSchema": {
            "type": "object",
            "properties": {
                "q1": {"type": "string", "title": "Pick", "enum": ["a", "b"]},
                "q1_other": {"type": "string", "title": "Other"}
            },
            "required": ["q1"]
        }
    });
    // q1 is required so it stays unpaired; q1_other stays a standalone
    // numbered write-in field instead of allowing q1 to be omitted.
    let (_, items) = parse_form(&params).unwrap();
    assert_eq!(items.len(), 2);
    assert_eq!(items[0]["allowsOther"], false);
}

#[test]
fn empty_confirmation_form_requires_accept_label() {
    let params = json!({
        "mode": "form",
        "message": "Continue?",
        "requestedSchema": {"type": "object", "properties": {}}
    });
    let (form, items) = parse_form(&params).unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0]["id"], "confirm");

    let ok = reply(
        &form,
        &json!({
            "outcome": {"outcome": "selected", "optionId": ANSWER},
            "_meta": {"updatedInput": {"answers": {"confirm": {"answers": ["Accept"]}}}}
        }),
    );
    assert_eq!(ok, json!({"action": "accept", "content": {}}));

    let bogus = reply(
        &form,
        &json!({
            "outcome": {"outcome": "selected", "optionId": ANSWER},
            "_meta": {"updatedInput": {"answers": {"confirm": {"answers": ["No"]}}}}
        }),
    );
    assert_eq!(bogus, json!({"action": "cancel"}));
}

#[test]
fn numeric_string_and_array_schema_constraints_are_enforced() {
    let params = json!({
        "mode": "form",
        "message": "Constrained",
        "requestedSchema": {
            "type": "object",
            "properties": {
                "count": {"type": "integer", "title": "Count", "minimum": 1, "maximum": 5},
                "ratio": {"type": "number", "title": "Ratio", "minimum": 0.5, "maximum": 1.5},
                "slug": {"type": "string", "title": "Slug", "minLength": 2, "maxLength": 6, "pattern": "^[a-z]+$"},
                "tags": {
                    "type": "array",
                    "title": "Tags",
                    "minItems": 1,
                    "maxItems": 2,
                    "items": {"type": "string", "enum": ["a", "b", "c"]}
                }
            },
            "required": ["count", "ratio", "slug", "tags"]
        }
    });
    let (form, _) = parse_form(&params).unwrap();

    let ok = reply(
        &form,
        &json!({
            "outcome": {"outcome": "selected", "optionId": ANSWER},
            "_meta": {"updatedInput": {"answers": {
                "count": {"answers": ["3"]},
                "ratio": {"answers": ["1.25"]},
                "slug": {"answers": ["cmux"]},
                "tags": {"answers": ["a", "b"]}
            }}}
        }),
    );
    assert_eq!(
        ok,
        json!({"action": "accept", "content": {"count": 3, "ratio": 1.25, "slug": "cmux", "tags": ["a", "b"]}})
    );

    // Out-of-bounds integer cancels instead of returning invalid content.
    let bad_int = reply(
        &form,
        &json!({
            "outcome": {"outcome": "selected", "optionId": ANSWER},
            "_meta": {"updatedInput": {"answers": {
                "count": {"answers": ["99"]},
                "ratio": {"answers": ["1.0"]},
                "slug": {"answers": ["cmux"]},
                "tags": {"answers": ["a"]}
            }}}
        }),
    );
    assert_eq!(bad_int, json!({"action": "cancel"}));

    // Pattern mismatch and too many array items cancel.
    let bad_slug = reply(
        &form,
        &json!({
            "outcome": {"outcome": "selected", "optionId": ANSWER},
            "_meta": {"updatedInput": {"answers": {
                "count": {"answers": ["3"]},
                "ratio": {"answers": ["1.0"]},
                "slug": {"answers": ["BAD123"]},
                "tags": {"answers": ["a"]}
            }}}
        }),
    );
    assert_eq!(bad_slug, json!({"action": "cancel"}));

    let bad_tags = reply(
        &form,
        &json!({
            "outcome": {"outcome": "selected", "optionId": ANSWER},
            "_meta": {"updatedInput": {"answers": {
                "count": {"answers": ["3"]},
                "ratio": {"answers": ["1.0"]},
                "slug": {"answers": ["cmux"]},
                "tags": {"answers": ["a", "b", "c"]}
            }}}
        }),
    );
    assert_eq!(bad_tags, json!({"action": "cancel"}));

    // Unvalidated string formats and inverted bounds are rejected up front.
    assert!(
        parse_form(&json!({
            "mode": "form",
            "requestedSchema": {
                "type": "object",
                "properties": {"email": {"type": "string", "format": "email"}},
                "required": ["email"]
            }
        }))
        .is_err()
    );
    assert!(
        parse_form(&json!({
            "mode": "form",
            "requestedSchema": {
                "type": "object",
                "properties": {"n": {"type": "integer", "minimum": 10, "maximum": 5}},
                "required": ["n"]
            }
        }))
        .is_err()
    );
}

#[test]
fn journal_decided_and_withdrawn_outcomes_translate_through_permission_answer() {
    let params = json!({
        "mode": "form",
        "message": "The agent has a question.",
        "requestedSchema": {
            "type": "object",
            "properties": {
                "q1": {
                    "type": "string",
                    "title": "Pick one",
                    "oneOf": [{"const": "opt_a", "title": "Option A"}]
                },
                "q1_other": {"type": "string", "title": "Other"}
            }
        }
    });
    let (form, _) = parse_form(&params).unwrap();

    // A saved decision in the host journal stores `_meta` inside `outcome`.
    let saved_answer = json!({
        "outcome": "selected",
        "optionId": ANSWER,
        "_meta": {"updatedInput": {"answers": {"q1": {"answers": ["Option A"]}}}}
    });
    assert_eq!(
        reply(&form, &super::super::hosts::permission_answer(saved_answer)),
        json!({"action": "accept", "content": {"q1": "opt_a"}})
    );

    // A withdrawal logged after `permission_request` records `{"outcome": "cancelled"}`.
    let withdrawn = json!({"outcome": "cancelled"});
    assert_eq!(
        reply(&form, &super::super::hosts::permission_answer(withdrawn)),
        json!({"action": "cancel"})
    );
}
