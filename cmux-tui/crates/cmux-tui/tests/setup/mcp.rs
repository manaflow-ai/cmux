//! `cmux setup mcp`'s report as the app reads it: the fixture CmuxNext's tests read too, and every
//! agent of the harness registry, each with its own outside-cmux line.

use std::path::Path;

use serde_json::{Value, json};

use super::{World, shell_words};

/// The report the app reads (the fixture CmuxNext's tests read too): each installed agent and
/// whether it gets cmux's server in cmux.
#[test]
fn cmux_setup_mcp_report_matches_the_apps_fixture() {
    let world = World::new("mcpfixture").with_fake_mcp_clients();
    let own = world.home.join(".config/cmux/cmux-next-tagged.json");
    std::fs::create_dir_all(own.parent().unwrap()).unwrap();
    std::fs::write(&own, json!({"agents": {"cmuxMcp": "on"}}).to_string()).unwrap();
    let output =
        world.command(&["setup", "mcp"]).env("CMUX_NEXT_CONFIG_FILE", &own).output().unwrap();
    let report: Value = serde_json::from_slice(&output.stdout).unwrap();
    let project = |client: &Value| {
        json!({
            "id": client["id"],
            "name": client["name"],
            "installed": client["installed"],
            "in_cmux": client["in_cmux"],
            "state": client["state"],
            "user_action": client["user_action"].as_object().map(|a| json!({"kind": a["kind"]})),
        })
    };
    let projected = json!({
        "scope": report["scope"],
        "state": report["state"],
        "clients": report["clients"].as_array().unwrap().iter().map(project).collect::<Vec<_>>(),
        "manual": {"commands": report["manual"]["commands"].as_array().unwrap().len()},
    });
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join(
        "../../../Packages/macOS/CmuxNext/Tests/Fixtures/agent-tools/setup-mcp-terminals.json",
    );
    let expected: Value =
        serde_json::from_str(&std::fs::read_to_string(&fixture).unwrap()).unwrap();
    assert_eq!(projected, expected, "the app's fixture no longer matches the CLI: {report}");
}

/// `cmux setup mcp` lists every agent cmux knows by name, from the one registry harness
/// discovery reads (`acpmux::config::known_harnesses::KNOWN_HARNESSES`), so a harness added there shows in Settings:
/// each with its own `mcp add` line or why it has none, and where cmux's tools reach it. `--remove`
/// takes only an agent whose config cmux reads.
#[test]
fn cmux_setup_mcp_lists_every_known_agent_from_the_harness_registry() {
    let world = World::new("mcpregistry").with_fake_mcp_clients();
    World::executable(&world.bin.join("gemini"), "#!/bin/sh\nexit 0\n");
    let report = world.json(&["setup", "mcp"]);
    let clients = report["clients"].as_array().unwrap();
    let ids: Vec<&str> = clients.iter().map(|c| c["id"].as_str().unwrap()).collect();
    let registry: Vec<&str> = acpmux::config::known_harnesses::KNOWN_HARNESSES
        .iter()
        .filter(|harness| harness.listed())
        .map(|harness| harness.id)
        .collect();
    assert_eq!(ids, registry, "{report}");
    let cli = world.cli();
    for client in clients {
        let harness =
            acpmux::config::known_harnesses::known_harness(client["id"].as_str().unwrap()).unwrap();
        assert_eq!(client["name"], harness.name, "{client}");
        match harness.mcp_add_args("cmux", &cli, &["mcp", "serve"]) {
            Some(args) => {
                let line = shell_words(client["manual"].as_str().unwrap());
                assert_eq!(line[0], harness.cli, "{client}");
                assert_eq!(line[1..], args[..], "{client}");
                assert_eq!(client["manual_note"], Value::Null, "{client}");
            }
            None => {
                assert_eq!(client["manual"], Value::Null, "{client}");
                assert!(client["manual_note"].as_str().is_some_and(|n| !n.is_empty()), "{client}");
            }
        }
    }
    let row = |id: &str| clients.iter().find(|c| c["id"] == id).unwrap();
    let gemini = row("gemini");
    assert_eq!((&gemini["installed"], &gemini["state"]), (&json!(true), &json!("terminals")));
    assert_eq!(gemini["in_cmux"], "chats", "{gemini}");
    assert_eq!(row("claude")["in_cmux"], "terminals_and_chats");
    assert_eq!(row("pi")["state"], "not_applicable");
    assert_eq!(row("pi")["manual"], Value::Null);
    // The installed agents' lines, in the registry's order.
    let commands: Vec<String> = report["manual"]["commands"]
        .as_array()
        .unwrap()
        .iter()
        .map(|line| shell_words(line.as_str().unwrap())[0].clone())
        .collect();
    assert_eq!(commands, ["claude", "codex", "gemini"], "{report}");
    assert_eq!(world.json(&["setup", "mcp", "gemini"])["clients"].as_array().unwrap().len(), 1);
    let refused = world.run(&["setup", "mcp", "--remove", "gemini", "--confirm"]);
    assert_eq!(refused.status.code(), Some(2), "{refused:?}");
    assert!(world.take_mcp_calls().is_empty(), "setup ran an agent's CLI");
}
