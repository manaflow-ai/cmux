use super::*;

#[test]
fn only_a_steer_the_turn_took_counts_as_in_it() {
    let err = |m: &str| Err(RpcError::internal(m.to_owned()));
    assert!(steer_entered_turn(&Ok(json!({}))));
    assert!(steer_entered_turn(&err("agent process closed")));
    assert!(!steer_entered_turn(&err(crate::claude_stdio::STEER_NO_TURN)));
    assert!(!steer_entered_turn(&err(crate::claude_stdio::STEER_WITHDRAWN)));
}

/// One list says which agents steer without `_meta.steering.supported`: Antigravity and OpenCode
/// do, Gemini CLI (which aborts the running prompt) and an unknown agent do not, and any agent
/// that says so does.
#[test]
fn agents_that_steer_without_saying_so_are_known_by_name() {
    let init = |name: &str| json!({"agentInfo": {"name": name, "version": "1"}});
    assert!(init_supports_steering(&init("Antigravity ACP Server")));
    assert!(init_supports_steering(&init("OpenCode")));
    assert!(!init_supports_steering(&init("gemini-cli")));
    assert!(!init_supports_steering(&init("some-agent")));
    assert!(!init_supports_steering(&json!({})));
    let says =
        json!({"agentInfo": {"name": "codex-acp"}, "_meta": {"steering": {"supported": true}}});
    assert!(init_supports_steering(&says));
    assert!(steers_unadvertised(Some(&json!({"name": "OpenCode"}))));
    assert!(!steers_unadvertised(None));
    // Only agy's early answer is a handoff; OpenCode answers both prompts at the turn's end.
    assert!(answers_earlier_prompt_early(Some(&json!({"name": "Antigravity ACP Server"}))));
    assert!(!answers_earlier_prompt_early(Some(&json!({"name": "OpenCode"}))));
}

#[test]
fn only_external_codex_with_host_owned_fallback_uses_the_extension() {
    let init = |name: &str, version: &str| {
        json!({"agentInfo": {"name": name, "version": version},
               "_meta": {"steering": {"supported": true}}})
    };
    let name = "@agentclientprotocol/codex-acp";
    for version in ["", "unknown", "1.10.0", "2.3.99", "2.4.0-beta.1"] {
        assert!(!init_supports_steering(&init(name, version)));
    }
    for version in ["2.4.0", "2.10.0", "3.0.0"] {
        let external = init(name, version);
        assert!(init_supports_steering(&external));
        assert_eq!(steer_wire(external.get("agentInfo")), SteerWire::Extension);
        assert!(!init_supports_steering(&json!({"agentInfo": external["agentInfo"]})));
    }
    for name in ["cmux-codex-acp", "Claude Code", "pi"] {
        let other = init(name, "1.0.0");
        assert!(init_supports_steering(&other));
        assert_eq!(steer_wire(other.get("agentInfo")), SteerWire::Prompt);
    }
    assert!(!init_supports_steering(&json!({"agentInfo": {"name": "pi"}})));
    assert!(extension_result(json!({"outcome": "startedNewTurn"})).is_err());
    assert!(!steer_entered_turn(&extension_result(json!({"outcome": "failed"}))));
}

#[test]
fn opencode_uses_its_advertised_steering_extension_on_v2() {
    let old = json!({"agentInfo": {"name":"OpenCode","version":"1.19.6"}});
    assert!(init_supports_steering(&old));
    assert_eq!(steer_wire(old.get("agentInfo")), SteerWire::Prompt);
    let mut current = json!({"agentInfo": {"name":"OpenCode","version":"2.4.3"}});
    assert!(!init_supports_steering(&current));
    current["_meta"] = json!({"steering":{"supported":true}});
    assert!(init_supports_steering(&current));
    assert_eq!(steer_wire(current.get("agentInfo")), SteerWire::Extension);
}
