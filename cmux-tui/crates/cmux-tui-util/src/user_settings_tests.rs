use super::NewWorkspacePlacement as Placement;
use super::resume_agents_from_config_text as resume_agents;

#[test]
fn agents_resume_after_restart_unless_the_file_says_no() {
    assert!(resume_agents(""));
    assert!(resume_agents("{}"));
    assert!(resume_agents(r#"{"sessions": {"resumeAgents": true}}"#));
    assert!(!resume_agents("{\n  // off\n  \"sessions\": {\"resumeAgents\": false,},\n}"));
    assert!(!resume_agents(r#"{"sessions": {"resumeAgents": "yes"}}"#), "not a boolean");
    assert!(!resume_agents("{not json"), "an unreadable file never runs a resume");
}

#[test]
fn the_resume_offer_asks_unless_the_person_said_never() {
    use super::agent_resume_ask_from_config_text as asks;
    assert!(asks("", "antigravity"), "no file: ask");
    assert!(asks("{}", "antigravity"));
    assert!(asks(r#"{"sessions": {"askAgentResume": true}}"#, "antigravity"));
    // "Don't ask for any agent".
    assert!(!asks(r#"{"sessions": {"askAgentResume": false}}"#, "antigravity"));
    assert!(!asks(r#"{"sessions.askAgentResume": false}"#, "gemini"), "flat key");
    // "Never for Antigravity": only that agent.
    let never = r#"{"sessions": {"agentResumeNeverAsk": ["antigravity"]}}"#;
    assert!(!asks(never, "antigravity"));
    assert!(asks(never, "gemini"));
    assert!(!asks(r#"{"sessions.agentResumeNeverAsk": ["kimi"]}"#, "kimi"), "flat key");
    // An unreadable choice asks nothing.
    assert!(!asks("{not json", "antigravity"));
    assert!(!asks(r#"{"sessions": {"askAgentResume": "yes"}}"#, "antigravity"));
    assert!(!asks(r#"{"sessions": {"agentResumeNeverAsk": "antigravity"}}"#, "antigravity"));
    // Both forms in one file (a hand edit beside the Settings switch): a `false` in either wins,
    // and Never in either holds.
    let both = r#"{"sessions.askAgentResume": true, "sessions": {"askAgentResume": false}}"#;
    assert!(!asks(both, "antigravity"));
    let both = r#"{"sessions.agentResumeNeverAsk": ["kimi"], "sessions": {"agentResumeNeverAsk": ["antigravity"]}}"#;
    assert!(!asks(both, "kimi") && !asks(both, "antigravity") && asks(both, "gemini"));
}

#[test]
fn agents_cmux_mcp_is_on_unless_the_file_says_off() {
    use super::AgentsCmuxMcp as Choice;
    assert_eq!(Choice::from_config_text(""), Choice::On);
    assert_eq!(Choice::from_config_text("{}"), Choice::On);
    assert_eq!(Choice::from_config_text(r#"{"agents": {"cmuxMcp": "ask"}}"#), Choice::On);
    assert_eq!(Choice::from_config_text(r#"{"agents": {"cmuxMcp": "on"}}"#), Choice::On);
    assert_eq!(Choice::from_config_text(r#"{"agents.cmuxMcp": "off"}"#), Choice::Off);
    assert_eq!(
        Choice::from_config_text("{\n  // no\n  \"agents\": {\"cmuxMcp\": \"off\",},\n}"),
        Choice::Off
    );
    assert_eq!(Choice::from_config_text(r#"{"agents": {"cmuxMcp": true}}"#), Choice::On);
    // Settings writes the nested key; an older flat value never outvotes its `off`.
    assert_eq!(
        Choice::from_config_text(r#"{"agents.cmuxMcp": "ask", "agents": {"cmuxMcp": "off"}}"#),
        Choice::Off
    );
    assert_eq!(
        Choice::from_config_text("\u{feff}{\"agents\": {\"cmuxMcp\": \"off\"}}"),
        Choice::Off,
        "a BOM reads as the settings owner reads it"
    );
    assert_eq!(
        Choice::from_config_text("{not json"),
        Choice::On,
        "only an explicit off turns it off"
    );
    assert!(Choice::On.injects() && !Choice::Off.injects());
    assert_eq!(
        Choice::from_config_file(std::path::Path::new("/nonexistent/cmux-next.json")),
        Choice::On
    );
}

#[test]
fn an_agent_switched_off_gets_no_cmux_tools_under_a_yes() {
    use super::AgentsCmuxMcp as Choice;
    let on = r#"{"agents": {"cmuxMcp": "on"}}"#;
    assert_eq!(Choice::from_config_text_for(on, "claude"), Choice::On, "no switch: on");
    let codex_off = r#"{"agents": {"cmuxMcp": "on", "cmuxMcpCodex": false}}"#;
    assert_eq!(Choice::from_config_text_for(codex_off, "codex"), Choice::Off);
    assert_eq!(Choice::from_config_text_for(codex_off, "claude"), Choice::On);
    let flat = r#"{"agents.cmuxMcp": "on", "agents.cmuxMcpClaude": false}"#;
    assert_eq!(Choice::from_config_text_for(flat, "claude"), Choice::Off, "flat key");
    let kept = r#"{"agents": {"cmuxMcp": "on", "cmuxMcpClaude": true}}"#;
    assert_eq!(Choice::from_config_text_for(kept, "claude"), Choice::On);
    let not_bool = r#"{"agents": {"cmuxMcp": "on", "cmuxMcpClaude": "no"}}"#;
    assert_eq!(Choice::from_config_text_for(not_bool, "claude"), Choice::On, "only false");
    let unset = r#"{"agents": {"cmuxMcpClaude": false}}"#;
    assert_eq!(Choice::from_config_text_for(unset, "claude"), Choice::Off, "on by default");
    assert_eq!(Choice::from_config_text_for(unset, "codex"), Choice::On, "on by default");
    let no = r#"{"agents": {"cmuxMcp": "off", "cmuxMcpClaude": true}}"#;
    assert_eq!(Choice::from_config_text_for(no, "claude"), Choice::Off);
    assert_eq!(Choice::from_config_text_for(codex_off, "gemini"), Choice::On, "no switch");
}

#[test]
fn ultra_is_auto_unless_the_file_says_otherwise() {
    use super::UltraConnection::{Always, Auto, Off};
    use super::ultra_from_config_text as ultra;
    assert_eq!(ultra(""), Auto);
    assert_eq!(ultra("{}"), Auto);
    assert_eq!(ultra(r#"{"remote": {"endSharingOnQuit": true}}"#), Auto);
    assert_eq!(ultra(r#"{"remote": {"ultra": "off"}}"#), Off);
    assert_eq!(ultra(r#"{"remote": {"ultra": "always"}}"#), Always);
    assert_eq!(
        ultra("{\n  // lossy hotel Wi-Fi\n  \"remote\": {\"ultra\": \"always\",},\n}"),
        Always
    );
    assert_eq!(ultra(r#"{"remote": {"ultra": "auto", "ultraMode": true}}"#), Auto);
    assert_eq!(ultra(r#"{"remote": {"ultraMode": true}}"#), Always, "the retired toggle on");
    assert_eq!(ultra(r#"{"remote": {"ultraMode": false}}"#), Auto, "and off: Auto");
    assert_eq!(ultra(r#"{"remote": {"ultra": true}}"#), Auto, "not a choice");
    assert_eq!(ultra("{not json"), Auto);
    assert_eq!(super::ultra(), Auto, "unit tests never read the developer's file");
}

#[test]
fn tailnet_carrier_is_off_unless_the_file_names_direct_only_or_on() {
    use super::TailnetCarrier::{DirectOnly, Off, On};
    use super::tailnet_carrier_from_config_text as carrier;
    assert_eq!(carrier(""), Off, "no file: the default");
    assert_eq!(carrier("{}"), Off, "no key: the default");
    assert_eq!(carrier(r#"{"transport":{"tailnetCarrier":"direct-only"}}"#), DirectOnly);
    assert_eq!(carrier(r#"{"transport.tailnetCarrier":"on"}"#), On, "the flat key");
    assert_eq!(carrier(r#"{"transport":{"tailnetCarrier":"on"}}"#), On);
    assert_eq!(carrier(r#"{"transport":{"tailnetCarrier":"off"}}"#), Off);
    assert_eq!(carrier(r#"{"transport":{"tailnetCarrier":"bogus"}}"#), Off, "not understood");
    assert_eq!(carrier("{not json"), Off);
    assert_eq!(super::tailnet_carrier(), Off, "unit tests never read the developer's file");
}

#[test]
fn invalid_tailnet_setting_types_do_not_enable_the_default() {
    use serde_json::json;
    for value in [json!(false), json!(true), json!(0), json!(1), json!([]), json!({})] {
        for doc in [
            json!({"transport.tailnetCarrier": value}),
            json!({"transport": {"tailnetCarrier": value}}),
        ] {
            assert_eq!(
                super::tailnet_carrier_from_config_text(&doc.to_string()),
                super::TailnetCarrier::Off,
                "{doc}",
            );
        }
    }
}

#[test]
fn agent_share_idle_minutes_is_fifteen_unless_the_file_names_a_value_in_range() {
    use super::agent_share_idle_minutes_from_config_text as minutes;
    assert_eq!(minutes(""), 15);
    assert_eq!(minutes("{}"), 15);
    assert_eq!(minutes(r#"{"remote": {"agentShareIdleMinutes": 5}}"#), 5);
    assert_eq!(minutes("{\n  // short\n  \"remote\": {\"agentShareIdleMinutes\": 240,},\n}"), 240);
    assert_eq!(minutes(r#"{"remote": {"agentShareIdleMinutes": 0}}"#), 15, "below the range");
    assert_eq!(minutes(r#"{"remote": {"agentShareIdleMinutes": 241}}"#), 15, "above it");
    assert_eq!(minutes(r#"{"remote": {"agentShareIdleMinutes": "5"}}"#), 15, "not a number");
    assert_eq!(minutes("{not json"), 15);
    assert_eq!(super::agent_share_idle_minutes(), 15, "unit tests never read the developer's file");
}

#[test]
fn auto_cloud_is_the_files_boolean_flat_or_nested_and_false_wins() {
    use super::auto_cloud_from_config_text as auto_cloud;
    assert_eq!(auto_cloud(""), None);
    assert_eq!(auto_cloud("{}"), None);
    assert_eq!(auto_cloud(r#"{"cloud": {"autoCloud": true}}"#), Some(true));
    assert_eq!(auto_cloud(r#"{"cloud": {"autoCloud": false}}"#), Some(false));
    assert_eq!(
        auto_cloud(r#"{"labs.autoCloud": true, "cloud.autoCloud": true}"#),
        Some(true),
        "flat key"
    );
    assert_eq!(
        auto_cloud(concat!(
            "{\n  // AutoCloud\n  \"labs\": {\"autoCloud\": true},\n",
            "  \"cloud\": {\"autoCloud\": true,},\n}"
        )),
        Some(true)
    );
    assert_eq!(
        auto_cloud("\u{feff}{\"labs.autoCloud\": true, \"cloud\": {\"autoCloud\": true}}"),
        Some(true),
        "a BOM"
    );
    assert_eq!(
        auto_cloud(
            r#"{"labs.autoCloud": true, "cloud.autoCloud": true, "cloud": {"autoCloud": false}}"#
        ),
        Some(false),
        "a false in either form wins"
    );
    assert_eq!(auto_cloud(r#"{"cloud": {"autoCloud": "yes"}}"#), None, "not a boolean");
    assert_eq!(auto_cloud(r#"{"cloud": {"plan": "pro"}}"#), None);
    assert_eq!(auto_cloud("{not json"), None);
    assert_eq!(super::auto_cloud(), None, "unit tests never read the developer's file");
}

#[test]
fn auto_cloud_ignores_the_legacy_labs_flag() {
    use super::auto_cloud_from_config_text as auto_cloud;
    assert_eq!(auto_cloud(r#"{"cloud": {"autoCloud": true}}"#), Some(true), "nested");
    assert_eq!(auto_cloud(r#"{"cloud.autoCloud": true}"#), Some(true), "flat");
    assert_eq!(
        auto_cloud(r#"{"labs.autoCloud": false, "cloud.autoCloud": true}"#),
        Some(true),
        "legacy Labs flag false"
    );
    assert_eq!(
        auto_cloud(r#"{"labs": {"autoCloud": "true"}, "cloud.autoCloud": true}"#),
        Some(true),
        "legacy Labs flag is not a boolean"
    );
    assert!(super::labs_auto_cloud_in(&serde_json::json!({"labs": {"autoCloud": true}})));
    assert!(super::labs_auto_cloud_in(&serde_json::json!({"labs.autoCloud": true})));
    assert!(!super::labs_auto_cloud_in(&serde_json::json!({})));
}

#[test]
fn the_labs_env_says_on_or_off_or_nothing() {
    use super::labs_auto_cloud_env_value as env;
    for on in ["1", "true", "ON", " yes "] {
        assert_eq!(env(Some(on)), Some(true), "{on}");
    }
    for off in ["0", "false", "Off", "no"] {
        assert_eq!(env(Some(off)), Some(false), "{off}");
    }
    assert_eq!(env(Some("")), None);
    assert_eq!(env(Some("maybe")), None);
    assert_eq!(env(None), None);
}

#[test]
fn auto_cloud_reads_the_file_again_at_each_call() {
    use super::auto_cloud_from_config_file as read;
    let path = std::env::temp_dir().join(format!("cmux-auto-cloud-{}.json", std::process::id()));
    std::fs::write(&path, r#"{"labs.autoCloud": true, "cloud": {"autoCloud": true}}"#).unwrap();
    assert_eq!(read(&path), Some(true));
    std::fs::write(&path, r#"{"cloud": {"autoCloud": false}}"#).unwrap();
    assert_eq!(read(&path), Some(false));
    std::fs::remove_file(&path).unwrap();
    assert_eq!(read(&path), None, "no file: no value");
}

#[test]
fn new_placement_reads_cmux_json_with_the_app_default() {
    assert_eq!(Placement::from_config_text(""), Placement::Top);
    assert_eq!(Placement::from_config_text("{}"), Placement::Top);
    assert_eq!(
        Placement::from_config_text(r#"{"workspaces": {"newPlacement": "top"}}"#),
        Placement::Top
    );
    assert_eq!(
        Placement::from_config_text(
            "{\n  // order\n  \"workspaces\": {\"newPlacement\": \"bottom\",},\n}"
        ),
        Placement::Bottom
    );
    assert_eq!(
        Placement::from_config_text(r#"{"workspaces": {"newPlacement": "afterCurrent"}}"#),
        Placement::AfterCurrent
    );
    assert_eq!(
        Placement::from_config_text(r#"{"workspaces": {"newPlacement": "sideways"}}"#),
        Placement::Top
    );
    assert_eq!(Placement::from_config_text("{not json"), Placement::Top);
}

#[test]
fn a_scoped_placement_wins_and_nests() {
    assert_eq!(Placement::current(), Placement::Top);
    let outer = Placement::Bottom.set_for_test();
    Placement::AfterCurrent.scoped(|| assert_eq!(Placement::current(), Placement::AfterCurrent));
    assert_eq!(Placement::current(), Placement::Bottom);
    drop(outer);
    assert_eq!(Placement::current(), Placement::Top);
}

#[test]
fn a_changed_settings_file_is_read_again() {
    let path = std::env::temp_dir().join(format!("cmux-new-placement-{}.json", std::process::id()));
    std::fs::write(&path, r#"{"workspaces": {"newPlacement": "bottom"}}"#).unwrap();
    assert_eq!(Placement::from_config_file(&path), Placement::Bottom);
    std::fs::write(&path, r#"{"workspaces": {"newPlacement": "afterCurrent", "x": 1}}"#).unwrap();
    assert_eq!(Placement::from_config_file(&path), Placement::AfterCurrent);
    std::fs::remove_file(&path).unwrap();
    assert_eq!(Placement::from_config_file(&path), Placement::Top);
    assert_eq!(
        Placement::from_config_file(&std::env::temp_dir()),
        Placement::Top,
        "a directory is not read"
    );
}

#[test]
fn non_object_roots_escaped_keys_and_flat_null_precedence() {
    use super::*;
    // Non-object valid JSON roots behave identically to Value::from_str + get -> None.
    for root in ["[]", "null", "42", "\"text\"", "true"] {
        assert_eq!(NewWorkspacePlacement::from_config_text(root), NewWorkspacePlacement::Top);
        assert!(resume_agents_from_config_text(root));
        assert!(agent_resume_ask_from_config_text(root, "claude"));
        assert_eq!(tailnet_carrier_from_config_text(root), TailnetCarrier::Off);
        assert_eq!(ultra_from_config_text(root), UltraConnection::Auto);
        assert_eq!(
            agent_share_idle_minutes_from_config_text(root),
            AGENT_SHARE_IDLE_MINUTES_DEFAULT
        );
        assert_eq!(auto_cloud_from_config_text(root), None);
        assert_eq!(AgentsCmuxMcp::from_config_text_for(root, "claude"), AgentsCmuxMcp::On);
    }
    // Escaped key names still match via Owned BorrowedKey fallback.
    assert_eq!(
        NewWorkspacePlacement::from_config_text(
            r#"{"\u0077orkspaces": {"newPlacement": "bottom"}}"#
        ),
        NewWorkspacePlacement::Bottom
    );
    // Flat null blocks nested fallback for labs.autoCloud and per-agent cmuxMcpClaude.
    assert_eq!(
        AgentsCmuxMcp::from_config_text_for(
            r#"{"agents.cmuxMcpClaude": null, "agents": {"cmuxMcpClaude": false}}"#,
            "claude"
        ),
        AgentsCmuxMcp::On
    );
    // Nested null blocks flat fallback for tailnetCarrier.
    assert_eq!(
        tailnet_carrier_from_config_text(
            r#"{"transport": {"tailnetCarrier": null}, "transport.tailnetCarrier": "on"}"#
        ),
        TailnetCarrier::Off
    );
}
