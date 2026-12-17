use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use crate::agent_tools::{
    CMUX_SERVER, Inputs, MEMORY_SERVER_NAME, SAVED_SERVERS_NAME, UPSTREAMS_ENV, acp_servers_with,
    harness_family, resolve,
};

fn test_inputs(bin: &Path, cmux_mcp: &str) -> Inputs {
    Inputs {
        enabled: true,
        bin_dir: Some(bin.to_owned()),
        cmux_json: Some(format!(
            r#"{{"agents":{{"cmuxMcp":"{cmux_mcp}","memory":{{"enabled":true}}}}}}"#
        )),
        state_dir: bin.join("state"),
        acpmux: Some(crate::self_command::SelfCommand::new(
            PathBuf::from("/usr/local/bin/acpmux"),
            vec![],
        )),
        secrets: true,
        offers: true,
        subsessions: true,
        forum: true,
        displays: None,
        hosted: true,
        hosted_cloud: false,
        github: false,
        desktop_lease: None,
    }
}

/// Antigravity (`agy acp`) has native `invoke_subagent`, `send_message`, and `run_workflow`
/// tools: `cmux-subsessions` and `cmux-sessions` (`offer_session`, `suggest_tasks`) are trimmed
/// before folding (so they stay out of both standalone `mcpServers` and `cmux`'s
/// `CMUX_MCP_UPSTREAMS`), while cmux-unique servers (`cmux`, `acpmux`, `cmux-computer-use`,
/// `cmux-secrets`, `cmux-hosted`, `cmux-agent-memory`, `cmux-mcp`, `cmux-forum`) stay. Other
/// harness families keep the full set.
#[test]
fn antigravity_trims_overlapping_subsession_and_offer_servers_standalone_and_folded()
-> anyhow::Result<()> {
    let root = tempfile::tempdir()?;
    for name in ["cmux", "optchat-chief"] {
        crate::test_exec::write_executable(root.path().join(name), "#!/bin/sh\nexit 0\n");
    }
    let env = BTreeMap::new();
    let expected_kept = [
        crate::computer_use::mcp::SERVER_NAME,
        crate::secret_mcp::SERVER_NAME,
        crate::forum_mcp::SERVER_NAME,
        crate::acpmux_mcp_names::SERVER_NAME,
        crate::hosted_mcp::SERVER_NAME,
        MEMORY_SERVER_NAME,
        SAVED_SERVERS_NAME,
    ];
    let trimmed = [crate::subsession_mcp::SERVER_NAME, crate::offer_mcp::SERVER_NAME];

    // Folded (`cmux` on): trimmed servers must stay out of `CMUX_MCP_UPSTREAMS`.
    let folded_upstreams = |family: Option<&str>| -> anyhow::Result<Vec<String>> {
        let tools = resolve(&test_inputs(root.path(), "on"));
        let servers = acp_servers_with(tools, &env, "s-agy", false, None, family);
        let list = servers.as_array().ok_or_else(|| anyhow::anyhow!("expected array"))?;
        assert_eq!(list.len(), 1, "folded into cmux: {servers}");
        let cmux = list.first().ok_or_else(|| anyhow::anyhow!("missing cmux server"))?;
        assert_eq!(cmux.get("name").and_then(serde_json::Value::as_str), Some(CMUX_SERVER));
        let upstreams_str = cmux
            .get("env")
            .and_then(serde_json::Value::as_array)
            .into_iter()
            .flatten()
            .find(|e| e.get("name").and_then(serde_json::Value::as_str) == Some(UPSTREAMS_ENV))
            .and_then(|e| e.get("value").and_then(serde_json::Value::as_str))
            .ok_or_else(|| anyhow::anyhow!("missing CMUX_MCP_UPSTREAMS"))?;
        let specs: Vec<serde_json::Value> = serde_json::from_str(upstreams_str)?;
        Ok(specs
            .iter()
            .filter_map(|s| s.get("name").and_then(serde_json::Value::as_str).map(str::to_owned))
            .collect())
    };
    let agy_folded = folded_upstreams(Some("antigravity"))?;
    for name in trimmed {
        assert!(!agy_folded.iter().any(|n| n == name), "trimmed {name} leaked: {agy_folded:?}");
    }
    for name in expected_kept {
        assert!(agy_folded.iter().any(|n| n == name), "missing kept {name}: {agy_folded:?}");
    }
    for other_family in [None, Some("codex"), Some("opencode")] {
        let other = folded_upstreams(other_family)?;
        for name in trimmed {
            assert!(
                other.iter().any(|n| n == name),
                "family {other_family:?} should keep {name}: {other:?}"
            );
        }
    }

    // Standalone (`cmux` off): trimmed servers must stay out of `mcpServers`.
    let standalone_names = |family: Option<&str>| -> anyhow::Result<Vec<String>> {
        let tools = resolve(&test_inputs(root.path(), "off"));
        let servers = acp_servers_with(tools, &env, "s-agy", false, None, family);
        let list = servers.as_array().ok_or_else(|| anyhow::anyhow!("expected array"))?;
        Ok(list
            .iter()
            .filter_map(|s| s.get("name").and_then(serde_json::Value::as_str).map(str::to_owned))
            .collect())
    };
    let agy_standalone = standalone_names(Some("antigravity"))?;
    for name in trimmed {
        assert!(
            !agy_standalone.iter().any(|n| n == name),
            "trimmed {name} leaked standalone: {agy_standalone:?}"
        );
    }
    for name in expected_kept {
        assert!(
            agy_standalone.iter().any(|n| n == name),
            "missing kept {name} standalone: {agy_standalone:?}"
        );
    }
    let other_standalone = standalone_names(Some("opencode"))?;
    for name in trimmed {
        assert!(
            other_standalone.iter().any(|n| n == name),
            "opencode should keep {name} standalone: {other_standalone:?}"
        );
    }
    Ok(())
}

#[test]
fn harness_family_resolves_antigravity_from_meta_or_profile() -> anyhow::Result<()> {
    let mut meta: crate::store::SessionMeta = serde_json::from_value(serde_json::json!({
        "schema": crate::store::META_SCHEMA,
        "id": "s-1",
        "name": "antigravity",
        "harness": "antigravity",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
    }))?;
    let profile: crate::config::HarnessProfile =
        serde_json::from_value(serde_json::json!({"argv": ["agy", "acp"]}))?;
    assert_eq!(harness_family(&meta, Some(&profile)).as_deref(), Some("antigravity"));

    // Custom profile name declaring `family: "antigravity"`.
    meta.harness = "my-agy".to_owned();
    let custom: crate::config::HarnessProfile = serde_json::from_value(
        serde_json::json!({"argv": ["agy", "acp"], "family": "antigravity"}),
    )?;
    assert_eq!(harness_family(&meta, Some(&custom)).as_deref(), Some("antigravity"));

    // Recorded `meta.family` wins even when the profile is absent.
    meta.family = Some("antigravity".to_owned());
    assert_eq!(harness_family(&meta, None).as_deref(), Some("antigravity"));
    Ok(())
}
