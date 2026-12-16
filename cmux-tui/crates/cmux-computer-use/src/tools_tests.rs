use super::*;

/// A client lists these tools under its own prefix (Claude Code: `mcp__<server>__batch`), so a
/// bare name in the instructions was copied into the first call and refused as no such tool:
/// 24 and 30 of 60 trials in two suite runs (2026-11-26/27) spent a model turn on it. The
/// instructions may name tools only while they say the names are short.
#[test]
fn instructions_that_name_tools_say_the_names_are_short() {
    let named = TOOLS.iter().filter(|t| INSTRUCTIONS.contains(t.name)).count();
    assert!(named > 0, "the instructions name no tool; drop this test's premise");
    assert!(
        INSTRUCTIONS
            .contains("Tool names here are short: call the listed tool ending in that name."),
        "{INSTRUCTIONS}"
    );
}

#[test]
fn every_tool_has_an_object_schema_with_machine() {
    for t in TOOLS {
        let s = t.schema();
        assert_eq!(s["type"], "object", "{}", t.name);
        assert!(s["properties"]["machine"].is_object(), "{}", t.name);
        assert_eq!(
            s["properties"]["observe"].is_object(),
            OBSERVES.contains(&t.name),
            "{}",
            t.name
        );
    }
    let names: std::collections::HashSet<_> = TOOLS.iter().map(|t| t.name).collect();
    assert_eq!(names.len(), TOOLS.len(), "duplicate tool names");
}

/// An acting tool takes an optional `cursor_tag`; a look-only one does not.
#[test]
fn acting_tools_take_a_cursor_tag_and_it_is_kept_short_and_on_one_line() {
    for t in TOOLS {
        let s = t.schema();
        assert_eq!(s["properties"][CURSOR_TAG_ARG].is_object(), t.acts(), "{}", t.name);
        let required = s["required"].as_array().cloned().unwrap_or_default();
        assert!(!required.contains(&serde_json::json!(CURSOR_TAG_ARG)), "{}", t.name);
    }
    assert_eq!(safe_tag("Fix\nthe\tbuild").as_deref(), Some("Fix the build"));
    assert_eq!(safe_tag(" \u{7} "), None);
    assert_eq!(safe_tag(&"y".repeat(61)).map(|t| t.chars().count()), Some(60));
}

/// `record` is listed only where the desktop can encode H.264 (macOS);
/// every other tool is listed everywhere, and `find` reaches them all.
#[test]
fn record_is_listed_only_on_macos() {
    let list = mcp_list();
    let names: Vec<&str> =
        list["tools"].as_array().unwrap().iter().filter_map(|t| t["name"].as_str()).collect();
    assert_eq!(names.contains(&"record"), cfg!(target_os = "macos"), "{names:?}");
    assert_eq!(names.len(), TOOLS.iter().filter(|t| t.listed()).count());
    assert!(TOOLS.iter().filter(|t| t.name != "record").all(Tool::listed));
    assert!(find("record").is_some());
}

/// The batch schema names every step field an agent can use.
#[test]
fn the_batch_schema_lists_its_step_fields() {
    let s = find("batch").unwrap().schema();
    let step = &s["properties"]["actions"]["items"]["properties"];
    assert_eq!(s["properties"]["actions"]["maxItems"], crate::engine::BATCH_MAX);
    for key in
        ["action", "require", "target", "until", "value_equals", "value_contains", "timeout_ms"]
    {
        assert!(step[key].is_object(), "{key}");
    }
    let actions = step["action"]["enum"].as_array().unwrap();
    assert!(actions.contains(&json!("wait_for")));
    assert_eq!(step["require"]["enum"], json!(["confirmed", "not_no_effect", "no_error"]));
    assert_eq!(step["target"]["additionalProperties"], false);
    assert_eq!(step["ms"]["maximum"], 100000);
    assert_eq!(step["duration"]["maximum"], 100);
}

/// The batch catalog must expose the payload fields of its constituent
/// actions. A schema-driven client should never need to guess an argument.
#[test]
fn batch_schema_includes_standalone_action_payloads() {
    let batch = find("batch").unwrap().schema();
    let fields = &batch["properties"]["actions"]["items"]["properties"];
    for (name, keys) in [
        ("click", &["x", "y", "button", "count", "modifiers", "menu_item", "delivery"][..]),
        ("type_text", &["text"][..]),
        ("press_key", &["keys"][..]),
        ("scroll", &["dx", "dy"][..]),
        ("drag", &["from_x", "from_y", "to_x", "to_y"][..]),
        ("set_value", &["value"][..]),
    ] {
        let standalone = find(name).unwrap().schema();
        for key in keys {
            assert!(fields[*key].is_object(), "{name}.{key} is missing from batch");
            assert_eq!(fields[*key], standalone["properties"][*key], "{name}.{key}");
        }
    }
    assert_eq!(fields["settle"], batch["properties"]["settle"]);
    assert!(fields["duration"].is_object());
    // A step cannot choose a different window or machine, or change the
    // session's cursor tag: those belong to the enclosing call.
    for key in ["window_id", "machine", CURSOR_TAG_ARG, "observe", "full", "format", "force"] {
        assert!(fields.get(key).is_none(), "{key}");
    }
}
