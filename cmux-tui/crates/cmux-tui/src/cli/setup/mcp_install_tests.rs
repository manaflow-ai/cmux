//! `cmux mcp install | uninstall | status | verify` over a scratch home: the agents' own config
//! files as they end up on disk, the diff shown before, the copy kept, and the entries cmux must
//! leave alone.

use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};

use serde_json::{Value, json};

use super::{Agent, Env, status, verify, write};

/// A fake `cmux` that answers MCP on stdio (`initialize`, `tools/list`) and `--json app ping`
/// with `ping_status`.
fn fake_cmux(dir: &Path, ping_status: i32) -> PathBuf {
    let bin = dir.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let path = bin.join("cmux");
    let script = format!(
        r#"#!/bin/sh
if [ "$1" = "--json" ]; then exit {ping_status}; fi
while IFS= read -r line; do
  case "$line" in
    *'"id":1'*) echo '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":"2025-06-18","capabilities":{{}},"serverInfo":{{"name":"cmux","version":"t"}}}}}}';;
    *'"id":2'*) echo '{{"jsonrpc":"2.0","id":2,"result":{{"tools":[{{"name":"cmux_docs"}},{{"name":"cmux_exec"}}]}}}}';;
  esac
done
"#
    );
    std::fs::write(&path, script).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

/// An executable named `name` on the scratch PATH (an agent's CLI).
fn agent_cli(dir: &Path, name: &str) {
    let path = dir.join("bin").join(name);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(&path, "#!/bin/sh\nexit 0\n").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

fn scratch_env(dir: &Path, cli: &Path) -> Env {
    Env {
        home: dir.join("home"),
        path: Some(dir.join("bin").into_os_string()),
        claude_config_dir: None,
        codex_home: None,
        xdg_config_home: None,
        gemini_home: None,
        cli: cli.to_string_lossy().into_owned(),
    }
}

fn state(report: &Value, id: &str) -> String {
    report["agents"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["id"] == id)
        .map(|a| a["state"].as_str().unwrap().to_owned())
        .unwrap_or_default()
}

#[test]
fn no_agents_found_installs_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let cli = fake_cmux(dir.path(), 0);
    let env = scratch_env(dir.path(), &cli);
    std::fs::create_dir_all(&env.home).unwrap();
    let report = status(&env);
    for agent in Agent::ALL {
        assert_eq!(state(&report, agent.id()), "notInstalled", "{}", agent.id());
    }
    let wrote = write(&env, &[], true, false);
    assert_eq!(wrote["agents"], json!([]));
    assert_eq!(wrote["errors"], json!([]));
}

/// Codex: the dry run shows the TOML that would be added and writes nothing; the install writes
/// exactly that, keeps the person's comments and a copy of the file; uninstall takes it out.
#[test]
fn codex_preview_install_uninstall_round_trip() {
    let dir = tempfile::tempdir().unwrap();
    let cli = fake_cmux(dir.path(), 0);
    let env = scratch_env(dir.path(), &cli);
    let codex = env.home.join(".codex");
    std::fs::create_dir_all(&codex).unwrap();
    let config = codex.join("config.toml");
    let original = "# my settings\nmodel = \"gpt-5\"\n";
    std::fs::write(&config, original).unwrap();

    assert_eq!(state(&status(&env), "codex"), "absent");
    let plan = write(&env, &[Agent::Codex], true, true);
    let diff = plan["agents"][0]["preview"]["diff"].as_str().unwrap().to_owned();
    assert!(diff.contains("+[mcp_servers.cmux]"), "{diff}");
    assert!(diff.contains("+args = [\"mcp\", \"serve\"]"), "{diff}");
    assert_eq!(std::fs::read_to_string(&config).unwrap(), original, "a dry run writes nothing");

    let done = write(&env, &[Agent::Codex], true, false);
    assert_eq!(done["errors"], json!([]), "{done}");
    assert_eq!(done["agents"][0]["changed"], json!(true));
    assert_eq!(done["agents"][0]["state"], "connected");
    let text = std::fs::read_to_string(&config).unwrap();
    assert!(text.starts_with("# my settings\nmodel = \"gpt-5\"\n"), "{text}");
    assert!(text.contains(&format!("command = \"{}\"", cli.display())), "{text}");
    let backup = codex.join("config.toml.cmux-backup");
    assert_eq!(std::fs::read_to_string(&backup).unwrap(), original);

    // Installing again changes nothing.
    let again = write(&env, &[Agent::Codex], true, false);
    assert_eq!(again["agents"][0]["changed"], json!(false));

    let removed = write(&env, &[Agent::Codex], false, false);
    assert_eq!(removed["errors"], json!([]), "{removed}");
    assert_eq!(state(&status(&env), "codex"), "absent");
    let text = std::fs::read_to_string(&config).unwrap();
    assert!(!text.contains("mcp_servers.cmux"), "{text}");
    assert!(text.contains("# my settings"), "{text}");
}

/// OpenCode, Gemini CLI, Cursor and Qwen Code: each file in its own shape, the person's other
/// servers kept; with no agent named, install reaches every agent found.
#[test]
fn json_agents_get_their_own_shape() {
    let dir = tempfile::tempdir().unwrap();
    let cli = fake_cmux(dir.path(), 0);
    let env = scratch_env(dir.path(), &cli);
    for name in ["opencode", "gemini", "cursor-agent", "qwen"] {
        agent_cli(dir.path(), name);
    }
    let gemini = env.home.join(".gemini/settings.json");
    std::fs::create_dir_all(gemini.parent().unwrap()).unwrap();
    std::fs::write(&gemini, r#"{"theme": "dark", "mcpServers": {"other": {"command": "x"}}}"#)
        .unwrap();

    let done = write(&env, &[], true, false);
    assert_eq!(done["errors"], json!([]), "{done}");
    let ids: Vec<&str> =
        done["agents"].as_array().unwrap().iter().map(|a| a["id"].as_str().unwrap()).collect();
    assert_eq!(ids, ["opencode", "gemini", "cursor", "qwen"]);

    let read = |path: PathBuf| -> Value {
        serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
    };
    let opencode = read(env.home.join(".config/opencode/opencode.json"));
    assert_eq!(
        opencode["mcp"]["cmux"],
        json!({"type": "local", "command": [cli.to_string_lossy(), "mcp", "serve"], "enabled": true})
    );
    let gemini_doc = read(gemini);
    assert_eq!(gemini_doc["theme"], "dark");
    assert_eq!(gemini_doc["mcpServers"]["other"], json!({"command": "x"}));
    assert_eq!(
        gemini_doc["mcpServers"]["cmux"],
        json!({"command": cli.to_string_lossy(), "args": ["mcp", "serve"]})
    );
    let cursor = read(env.home.join(".cursor/mcp.json"));
    assert_eq!(cursor["mcpServers"]["cmux"]["args"], json!(["mcp", "serve"]));
    let report = status(&env);
    for id in ["opencode", "gemini", "cursor", "qwen"] {
        assert_eq!(state(&report, id), "connected", "{id}");
    }
}

/// A `cmux` entry cmux did not write stays as it is, named; an older guest entry (`cmux acp
/// desktop link`) and one for another cmux binary are offered as updates and replaced.
#[test]
fn foreign_entries_are_left_alone_and_old_ones_updated() {
    let dir = tempfile::tempdir().unwrap();
    let cli = fake_cmux(dir.path(), 0);
    let env = scratch_env(dir.path(), &cli);
    let cursor = env.home.join(".cursor/mcp.json");
    std::fs::create_dir_all(cursor.parent().unwrap()).unwrap();
    let foreign = r#"{"mcpServers": {"cmux": {"command": "/usr/bin/something-else"}}}"#;
    std::fs::write(&cursor, foreign).unwrap();
    let qwen = env.home.join(".qwen/settings.json");
    std::fs::create_dir_all(qwen.parent().unwrap()).unwrap();
    std::fs::write(
        &qwen,
        r#"{"mcpServers": {"cmux": {"command": "/old/cmux", "args": ["acp", "acpmux-mcp"], "env": {"ACPMUX_MCP_GUEST": "qwen"}}}}"#,
    )
    .unwrap();
    let gemini = env.home.join(".gemini/settings.json");
    std::fs::create_dir_all(gemini.parent().unwrap()).unwrap();
    std::fs::write(&gemini, r#"{"mcpServers": {"cmux": {"command": "/Applications/Old.app/Contents/Resources/bin/cmux", "args": ["mcp", "serve"]}}}"#).unwrap();
    // A token cmux could not put back: never replaced.
    let opencode = env.home.join(".config/opencode/opencode.json");
    std::fs::create_dir_all(opencode.parent().unwrap()).unwrap();
    std::fs::write(&opencode, r#"{"mcp": {"cmux": {"type": "local", "command": ["cmux", "mcp", "serve"], "environment": {"API_TOKEN": "s3cret"}}}}"#).unwrap();

    let report = status(&env);
    assert_eq!(state(&report, "cursor"), "foreign");
    assert_eq!(state(&report, "qwen"), "outdated");
    assert_eq!(state(&report, "gemini"), "outdated");
    assert_eq!(state(&report, "opencode"), "foreign");

    let done =
        write(&env, &[Agent::Cursor, Agent::Qwen, Agent::Gemini, Agent::OpenCode], true, false);
    let errors = done["errors"].as_array().unwrap();
    assert_eq!(errors.len(), 2, "{done}");
    assert!(errors[0].as_str().unwrap().starts_with("cursor: "), "{done}");
    assert_eq!(std::fs::read_to_string(&cursor).unwrap(), foreign);
    assert!(std::fs::read_to_string(&opencode).unwrap().contains("s3cret"));
    let report = status(&env);
    assert_eq!(state(&report, "qwen"), "connected");
    assert_eq!(state(&report, "gemini"), "connected");
    // Uninstall never removes the foreign entry either.
    let removed = write(&env, &[Agent::Cursor], false, false);
    assert_eq!(removed["errors"].as_array().unwrap().len(), 1);
    assert_eq!(std::fs::read_to_string(&cursor).unwrap(), foreign);
}

/// Malformed JSON is reported as unreadable and never rewritten.
#[test]
fn unreadable_config_is_never_rewritten() {
    let dir = tempfile::tempdir().unwrap();
    let cli = fake_cmux(dir.path(), 0);
    let env = scratch_env(dir.path(), &cli);
    let gemini = env.home.join(".gemini/settings.json");
    std::fs::create_dir_all(gemini.parent().unwrap()).unwrap();
    std::fs::write(&gemini, "{ half").unwrap();
    assert_eq!(state(&status(&env), "gemini"), "unreadable");
    let done = write(&env, &[Agent::Gemini], true, false);
    assert_eq!(done["errors"].as_array().unwrap().len(), 1);
    assert_eq!(std::fs::read_to_string(&gemini).unwrap(), "{ half");
}

/// verify starts the server as the config holds it, lists its tools and pings the app; with the
/// app not answering it says so.
#[test]
fn verify_speaks_mcp_and_pings_the_app() {
    let dir = tempfile::tempdir().unwrap();
    let cli = fake_cmux(dir.path(), 0);
    let env = scratch_env(dir.path(), &cli);
    agent_cli(dir.path(), "gemini");
    assert_eq!(write(&env, &[Agent::Gemini], true, false)["errors"], json!([]));
    let report = verify::verify(&env, Agent::Gemini);
    assert_eq!(report["ok"], json!(true), "{report}");
    assert_eq!(report["tools"], json!(2));
    assert_eq!(report["app"], json!(true));

    let down = tempfile::tempdir().unwrap();
    let cli = fake_cmux(down.path(), 1);
    let env = scratch_env(down.path(), &cli);
    agent_cli(down.path(), "gemini");
    assert_eq!(write(&env, &[Agent::Gemini], true, false)["errors"], json!([]));
    let report = verify::verify(&env, Agent::Gemini);
    assert_eq!(report["ok"], json!(false));
    assert_eq!(report["tools"], json!(2));
    assert!(report["error"].as_str().unwrap().contains("cmux is not running"), "{report}");

    // Not connected yet: verify says how to connect it.
    let report = verify::verify(&env, Agent::Codex);
    assert_eq!(report["ok"], json!(false));
}

/// An entry that runs cmux's server but holds what cmux would drop or could not put back (a
/// secret env key, a token argument, `--all-tools`, an agent setting, a server turned off) is
/// the person's: install and uninstall leave it as it is.
#[test]
fn entries_with_the_persons_settings_are_never_replaced() {
    let dir = tempfile::tempdir().unwrap();
    let cli = fake_cmux(dir.path(), 0);
    let env = scratch_env(dir.path(), &cli);
    let c = cli.to_string_lossy();
    let cases: Vec<(Agent, &str, String)> = vec![
        (
            Agent::Gemini,
            ".gemini/settings.json",
            format!(
                r#"{{"mcpServers": {{"cmux": {{"command": "{c}", "args": ["mcp", "serve"], "env": {{"CMUX_SOCKET_PASSWORD": "pw"}}}}}}}}"#
            ),
        ),
        (
            Agent::Cursor,
            ".cursor/mcp.json",
            format!(
                r#"{{"mcpServers": {{"cmux": {{"command": "{c}", "args": ["mcp", "serve", "--token=abc"]}}}}}}"#
            ),
        ),
        (
            Agent::Qwen,
            ".qwen/settings.json",
            format!(
                r#"{{"mcpServers": {{"cmux": {{"command": "{c}", "args": ["mcp", "serve"], "trust": true}}}}}}"#
            ),
        ),
        (
            Agent::OpenCode,
            ".config/opencode/opencode.json",
            format!(
                r#"{{"mcp": {{"cmux": {{"type": "local", "command": ["/old/cmux", "mcp", "serve"], "enabled": false}}}}}}"#
            ),
        ),
    ];
    for (agent, rel, text) in &cases {
        let path = env.home.join(rel);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, text).unwrap();
        assert_eq!(state(&status(&env), agent.id()), "foreign", "{}", agent.id());
        let done = write(&env, &[*agent], true, false);
        assert_eq!(done["errors"].as_array().unwrap().len(), 1, "{done}");
        let removed = write(&env, &[*agent], false, false);
        assert_eq!(removed["errors"].as_array().unwrap().len(), 1, "{removed}");
        assert_eq!(&std::fs::read_to_string(&path).unwrap(), text, "{}", agent.id());
    }
    // Codex: a per-server setting of the person's keeps the entry theirs.
    let codex = env.home.join(".codex/config.toml");
    std::fs::create_dir_all(codex.parent().unwrap()).unwrap();
    let text = format!(
        "[mcp_servers.cmux]\ncommand = \"{c}\"\nargs = [\"mcp\", \"serve\"]\nstartup_timeout_sec = 30\n"
    );
    std::fs::write(&codex, &text).unwrap();
    assert_eq!(state(&status(&env), "codex"), "foreign");
    assert_eq!(write(&env, &[Agent::Codex], false, false)["errors"].as_array().unwrap().len(), 1);
    assert_eq!(std::fs::read_to_string(&codex).unwrap(), text);
    // verify starts no server it did not write.
    assert!(verify::verify(&env, Agent::Codex)["error"].as_str().unwrap().contains("left alone"));
}

/// The backup is the file as it was before cmux first changed it: a later change keeps it.
#[test]
fn the_first_backup_stays() {
    let dir = tempfile::tempdir().unwrap();
    let cli = fake_cmux(dir.path(), 0);
    let env = scratch_env(dir.path(), &cli);
    let gemini = env.home.join(".gemini/settings.json");
    std::fs::create_dir_all(gemini.parent().unwrap()).unwrap();
    std::fs::write(&gemini, "{\"theme\": \"dark\"}\n").unwrap();
    assert_eq!(write(&env, &[Agent::Gemini], true, false)["errors"], json!([]));
    assert_eq!(write(&env, &[Agent::Gemini], false, false)["errors"], json!([]));
    let backup = env.home.join(".gemini/settings.json.cmux-backup");
    assert_eq!(std::fs::read_to_string(backup).unwrap(), "{\"theme\": \"dark\"}\n");
}

/// A server whose child keeps its stdout open (a launcher that starts the real server) and never
/// answers is a bounded failure, not a hang: verify ends the whole process group.
#[test]
fn verify_ends_a_server_that_never_answers() {
    let dir = tempfile::tempdir().unwrap();
    let cli = fake_cmux(dir.path(), 0);
    let env = scratch_env(dir.path(), &cli);
    let silent = dir.path().join("bin/cmux-silent");
    std::fs::write(&silent, "#!/bin/sh\nsleep 600 &\nwait\n").unwrap();
    std::fs::set_permissions(&silent, std::fs::Permissions::from_mode(0o755)).unwrap();
    let gemini = env.home.join(".gemini/settings.json");
    std::fs::create_dir_all(gemini.parent().unwrap()).unwrap();
    // Named cmux-* so it reads as cmux's server; another binary than this one: outdated.
    let renamed = dir.path().join("bin/cmux-next");
    std::fs::rename(&silent, &renamed).unwrap();
    std::fs::write(
        &gemini,
        format!(
            r#"{{"mcpServers": {{"cmux": {{"command": "{}", "args": ["mcp", "serve"]}}}}}}"#,
            renamed.display()
        ),
    )
    .unwrap();
    assert_eq!(state(&status(&env), "gemini"), "outdated");
    let started = std::time::Instant::now();
    let report = verify::verify(&env, Agent::Gemini);
    assert_eq!(report["ok"], json!(false));
    assert!(started.elapsed() < std::time::Duration::from_secs(40), "{report}");
}
