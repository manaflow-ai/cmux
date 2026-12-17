use super::*;

/// Every separate-launch control the daemon accepts must be available to MCP callers.
#[test]
fn start_session_exposes_each_separate_launch_option() {
    let tools = tools();
    let start = tools
        .as_array()
        .and_then(|tools| tools.iter().find(|tool| tool["name"] == "start_session"))
        .expect("start_session");
    let required = start["inputSchema"]["required"].as_array().expect("required fields");
    for (field, kind) in [
        ("harness", "string"),
        ("model", "string"),
        ("effort", "string"),
        ("cwd", "string"),
        ("worktree", "boolean"),
    ] {
        assert_eq!(start["inputSchema"]["properties"][field]["type"], kind, "{field}");
        assert!(!required.contains(&json!(field)), "{field} must remain optional");
    }
}

/// What the tools promise about where the user sees a sub-session:
/// listed under the parent chat in the chat list, and its own chat only once
/// it is opened, so the text names how to open it.
#[test]
fn the_tools_say_where_the_user_sees_a_sub_session() {
    let tools = tools();
    let start = tools
        .as_array()
        .and_then(|t| t.iter().find(|t| t["name"] == "start_session"))
        .and_then(|t| t["description"].as_str())
        .expect("start_session")
        .to_owned();
    assert!(!start.contains("sees under yours in the sidebar"), "{start}");
    assert!(start.contains("under your chat in the chat list"), "{start}");
    assert!(start.contains(CMUX_APP_TOOL), "{start}");
    let rules = instructions();
    assert!(rules.contains(&format!("cmux.{CMUX_APP_TOOL}(")), "{rules}");
    assert!(rules.contains(&format!("cmux.{CMUX_APP_TAB_TOOL}(")), "{rules}");
    assert!(!rules.contains("agent_report"), "agent.report needs a terminal: {rules}");
}

/// `retry_session` takes the contract's `{session, subagent?}` and sends `_acpmux/subsession/retry`'s
/// `{sessionId, subagentId?}`.
#[test]
fn retry_session_names_the_session_and_maps_its_arguments() {
    let tools = tools();
    let retry = tools
        .as_array()
        .and_then(|t| t.iter().find(|t| t["name"] == "retry_session"))
        .expect("retry_session")
        .clone();
    assert_eq!(retry["inputSchema"]["required"], json!(["session"]), "{retry}");
    assert!(retry["inputSchema"]["properties"]["subagent"].is_object(), "{retry}");
    assert_eq!(
        retry_params(&json!({"session": "s1", "subagent": "a1"})),
        json!({"sessionId": "s1", "subagentId": "a1"})
    );
    assert_eq!(retry_params(&json!({"sessionId": "s2"})), json!({"sessionId": "s2"}));
    let text = retried_text(&json!({"promptId": "p~resume-1", "turnId": "t2", "kind": "turn"}));
    assert!(text.starts_with("Retrying: prompt p~resume-1 started turn t2."), "{text}");
}

/// `host` documents `auto` and `auto-build`, and a placed start says why
/// in `new --host auto`'s words.
#[test]
fn start_session_documents_host_auto_and_says_where_it_was_placed() {
    let tools = tools();
    let host = tools
        .as_array()
        .and_then(|t| t.iter().find(|t| t["name"] == "start_session"))
        .and_then(|t| t["inputSchema"]["properties"]["host"]["description"].as_str())
        .expect("start_session host")
        .to_owned();
    assert!(host.contains("\"auto\"") && host.contains("\"auto-build\""), "{host}");
    assert!(
        host.contains("cmux agent new --machine auto") && host.contains("placed on "),
        "{host}"
    );
    let placed = "placed on box: 40 GB RAM free, room for 4";
    let r = json!({"shortName": "t", "sessionId": "s", "depth": 1, "placed": placed});
    let text = started_text(&r);
    assert!(
        text.starts_with("Started sub-session t") && text.ends_with(&format!("\n{placed}")),
        "{text}"
    );
    let r = json!({"shortName": "t", "sessionId": "s", "depth": 1});
    assert!(!started_text(&r).contains("placed on"));
}

fn assert_gemini_compatible_schema(schema: &Value, path: &str) {
    if let Some(obj) = schema.as_object() {
        if let Some(ty) = obj.get("type") {
            assert!(
                ty.is_string(),
                "{path}: JSON schema `type` must be a single string for Gemini compatibility, got {ty}"
            );
        }
        if let Some(ap) = obj.get("additionalProperties") {
            assert!(
                ap.is_boolean(),
                "{path}: `additionalProperties` must not be a complex union schema for Gemini compatibility, got {ap}"
            );
        }
        for (key, value) in obj {
            assert_gemini_compatible_schema(value, &format!("{path}.{key}"));
        }
    } else if let Some(arr) = schema.as_array() {
        for (i, value) in arr.iter().enumerate() {
            assert_gemini_compatible_schema(value, &format!("{path}[{i}]"));
        }
    }
}

/// Every tool in `cmux-subsessions` must use single-string JSON Schema `type` values and avoid
/// `additionalProperties` unions that Gemini's FunctionDeclaration schema converter rejects.
#[test]
fn all_subsession_tool_schemas_are_gemini_compatible() {
    let list = tools();
    for tool in list.as_array().expect("tool array") {
        let name = tool["name"].as_str().unwrap_or("?");
        assert_gemini_compatible_schema(&tool["inputSchema"], name);
    }
}

/// `start_session` defaults `reportToParent` to `true` for reactive parent wakeups and honors
/// an explicit `false`.
#[test]
fn start_session_defaults_report_to_parent_true() {
    let default_params = start_params(json!({"prompt": "check tests"}));
    assert_eq!(default_params["reportToParent"], json!(true));
    let opt_out = start_params(json!({"prompt": "check tests", "reportToParent": false}));
    assert_eq!(opt_out["reportToParent"], json!(false));
    let tools = tools();
    let start = tools
        .as_array()
        .and_then(|list| list.iter().find(|t| t["name"] == "start_session"))
        .expect("start_session");
    assert_eq!(start["inputSchema"]["properties"]["reportToParent"]["type"], "boolean");
}
