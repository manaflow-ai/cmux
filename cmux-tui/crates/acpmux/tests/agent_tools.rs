//! Every local session acpmux starts gets cmux's browser and computer use
//! tools and skills (`agent_tools.rs`): an ACP harness sees the
//! `cmux-computer-use` and `cmux` (browser REPL) MCP servers in its `session/new`, Claude Code is
//! spawned with them in `--mcp-config` and with the `cmux` skills plugin.
//! (A remote origin gets none: `agent_tools_tests.rs`.)
//!
//! One test function: the tools are read from this process's environment,
//! which every test of a binary shares.

// Unix only until the Windows port runs the daemon (cmux::local_socket).
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::Message;
use acpmux::server::{Origin, serve_connection_with};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
const FAKE_CLAUDE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");

/// A Claude home with no settings.
fn empty_home() -> PathBuf {
    std::env::temp_dir().join(format!("acpmux-agent-tools-claude-empty-{}", std::process::id()))
}

/// A Claude home whose settings.json turns tool search off.
fn no_search_home() -> PathBuf {
    std::env::temp_dir().join(format!("acpmux-agent-tools-claude-home-{}", std::process::id()))
}

fn hub(bin: &Path) -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {
            "fake": {"argv": ["python3", FAKE]},
            // Its own empty Claude home: the runner's settings never decide.
            "fakeclaude": {"argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio",
                "env": {"CLAUDE_CONFIG_DIR": empty_home()}},
            "fakecodex": {"argv": ["python3", FAKE], "family": "codex"},
            // OpenClaw's `acp` bridge refuses any per-session MCP server.
            "fakeopenclaw": {"argv": ["python3", FAKE], "family": "openclaw"},
            "fakeclaude-nosearch": {"argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio",
                "env": {"ENABLE_TOOL_SEARCH": "false"}},
            // Another provider, as the `cmux` profile's open-source model router.
            "fakeclaude-router": {"argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio",
                "env": {"ANTHROPIC_BASE_URL": "http://127.0.0.1:9/router"}},
            "fakeclaude-5m": {"argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio",
                "env": {"ANTHROPIC_BASE_URL": "http://127.0.0.1:9/router", "FORCE_PROMPT_CACHING_5M": "1"}},
            "fakecodex-router": {"argv": ["python3", FAKE], "family": "codex",
                "env": {"OPENAI_BASE_URL": "http://127.0.0.1:9/v1"}},
            // A profile that opts in to cmux's code mode (two tools, docs on demand).
            "fakecodex-codemode": {"argv": ["python3", FAKE], "family": "codex",
                "env": {"CMUX_MCP_CODE_MODE": "1"}},
            "fakeclaude-codemode": {"argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio",
                "env": {"CMUX_MCP_CODE_MODE": "1"}},
            "fakeclaude-settings": {"argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio",
                "env": {"CLAUDE_CONFIG_DIR": no_search_home()}},
        },
        "defaultHarness": "fake",
        "permissionPolicy": "approve-all",
    }))
    .unwrap();
    // A Codex launch asks its own binary whether it already has a cmux server.
    let mut paths = vec![bin.to_owned()];
    paths.extend(std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()));
    let path = std::env::join_paths(paths).unwrap().into_string().unwrap();
    for profile in cfg.harnesses.values_mut().filter(|h| h.family.as_deref() == Some("codex")) {
        profile.env.insert("PATH".into(), path.clone());
    }
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

struct Client(mpsc::Sender<String>, mpsc::Receiver<String>, i64);

fn client(hub: &Arc<Hub>, origin: Origin) -> Client {
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection_with(hub.clone(), in_rx, out_tx, origin));
    Client(in_tx, out_rx, 0)
}

impl Client {
    async fn call_text(&mut self, m: &str, params: Value) -> (Value, String) {
        self.2 += 1;
        let id = self.2;
        self.0.send(Message::request(id, m, params).to_line()).await.unwrap();
        let mut text = String::new();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.1.recv())
                .await
                .unwrap()
                .unwrap();
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                return (v, text);
            }
            if let Some(t) = v.pointer("/params/update/content/text").and_then(Value::as_str) {
                text.push_str(t);
            }
        }
    }

    async fn fork(&mut self, parent: &str) -> String {
        let params = json!({"sessionId": parent, "mcpServers": [], "_meta": {"acpmux": {}}});
        let (reply, _) = self.call_text("session/fork", params).await;
        assert!(reply.get("error").is_none(), "{reply}");
        reply["result"]["sessionId"].as_str().unwrap().to_owned()
    }

    async fn new_session(&mut self, harness: &str) -> String {
        self.new_session_with(json!({"harness": harness})).await
    }

    async fn new_session_with(&mut self, meta: Value) -> String {
        let params =
            json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": meta}});
        let (reply, _) = self.call_text("session/new", params).await;
        assert!(reply.get("error").is_none(), "{reply}");
        reply["result"]["sessionId"].as_str().unwrap().to_owned()
    }

    /// The agent's answer to one prompt.
    async fn ask(&mut self, session: &str, text: &str) -> String {
        let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": text}]});
        let (reply, said) = self.call_text("session/prompt", prompt).await;
        assert!(reply.get("error").is_none(), "{reply}");
        said
    }
}

fn fake_bin(dir: &Path, name: &str) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let path = dir.join(name);
    std::fs::write(&path, "#!/bin/sh\nexit 0\n").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

#[tokio::test]
async fn local_sessions_get_the_browser_and_computer_use_tools_and_skills() {
    let root = std::env::temp_dir().join(format!("acpmux-agent-tools-it-{}", uuid::Uuid::now_v7()));
    let bin = root.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let cmux = fake_bin(&bin, "cmux");
    // Agent memory is off until cmux.json turns it on (asserted below).
    let chief = fake_bin(&bin, "optchat-chief");
    // A settings file that does not mention MCP: every agent chat still gets
    // the cmux MCP server (cx-wx93i: on by default, `mcp.enabled: false` is off).
    let cmux_json = root.join("cmux-next.json");
    std::fs::write(
        &cmux_json,
        r#"{"agents": {"chats": {"enabled": true}}, "experiments": {"forum": true}}"#,
    )
    .unwrap();
    // SAFETY: the only test in this binary; set before any session starts.
    unsafe {
        std::env::set_var("CMUX_AGENT_TOOLS_BIN_DIR", &bin);
        std::env::set_var("CMUX_NEXT_CONFIG_FILE", &cmux_json);
        std::env::set_var("ACPMUX_HOME", root.join("home"));
        std::env::remove_var("ACPMUX_AGENT_TOOLS");
        std::env::set_var("ACPMUX_SECRET_TOOLS", "1");
        std::env::set_var("ACPMUX_OFFER_TOOLS", "1");
    }
    let codex = fake_bin(&bin, "codex");
    std::fs::write(codex, "#!/bin/sh\necho \"No MCP server named 'cmux' found.\" >&2\nexit 1\n")
        .unwrap();
    let hub = hub(&bin);

    // An ACP harness: the servers in session/new, the secret tools (cx-ncc.42)
    // and the offer tool (cx-807da) for this session on this daemon's socket.
    let mut local = client(&hub, Origin::Local);
    // OpenClaw's bridge refuses `mcpServers` in session/new ("ACP bridge mode does not support
    // per-session MCP servers"), so its session gets none and starts; the Chief puts cmux's
    // servers in that brain's own config instead.
    let id = local.new_session("fakeopenclaw").await;
    assert_eq!(local.ask(&id, "mcp").await, "[]");

    let id = local.new_session("fake").await;
    let servers: Value = serde_json::from_str(&local.ask(&id, "mcp").await).unwrap();
    // Code mode for every agent tool: one `cmux` server, which runs the
    // computer use, secret (cx-ncc.42) and offer (cx-807da) servers for this
    // session behind it, each with its own scoped env (CMUX_MCP_UPSTREAMS).
    let names: Vec<&str> = servers
        .as_array()
        .expect("mcpServers is a list")
        .iter()
        .filter_map(|s| s["name"].as_str())
        .collect();
    assert_eq!(names, ["cmux"], "{servers}");
    assert_eq!(servers[0]["args"], json!(["mcp", "serve"]), "{servers}");
    let env = servers[0]["env"].as_array().unwrap();
    let value = |key: &str| {
        env.iter().find(|e| e["name"] == key).map(|e| e["value"].as_str().unwrap().to_owned())
    };
    let upstreams: Value = serde_json::from_str(&value("CMUX_MCP_UPSTREAMS").unwrap()).unwrap();
    let names: Vec<&str> =
        upstreams.as_array().unwrap().iter().filter_map(|s| s["name"].as_str()).collect();
    assert_eq!(
        names,
        [
            "cmux-computer-use",
            "cmux-secrets",
            "cmux-sessions",
            "cmux-subsessions",
            "cmux-forum",
            "acpmux",
            // The hosted tools (`hosted_mcp.rs`), on by default.
            acpmux::hosted_mcp::SERVER_NAME,
            acpmux::agent_tools::SAVED_SERVERS_NAME
        ],
        "{upstreams}"
    );
    // cmux Computer Use: this acpmux's bridge, for this session, with no file or
    // worker deciding it.
    assert_eq!(upstreams[0]["args"], json!(["computer-use-mcp"]), "{upstreams}");
    assert_eq!(upstreams[0]["env"]["ACPMUX_COMPUTER_USE_SESSION"], json!(id), "{upstreams}");
    assert_eq!(upstreams[1]["args"], json!(["secret-mcp"]), "{upstreams}");
    assert_eq!(upstreams[1]["env"]["ACPMUX_SECRET_SESSION"], json!(id), "{upstreams}");
    assert_eq!(upstreams[2]["args"], json!(["offer-mcp"]), "{upstreams}");
    assert_eq!(upstreams[2]["env"]["ACPMUX_OFFER_SESSION"], json!(id), "{upstreams}");
    // Sub-sessions (`subsession_mcp.rs`), on by default: the server acts as
    // this session with its caller token, on this daemon's socket only.
    assert_eq!(upstreams[3]["args"], json!(["subsession-mcp"]), "{upstreams}");
    let sub_env = upstreams[3]["env"].to_string();
    for key in ["ACPMUX_SESSION_ID", "ACPMUX_SESSION_TOKEN", "ACPMUX_SESSION_TOKEN_SOCKET"] {
        assert!(sub_env.contains(key), "{key}: {upstreams}");
    }
    assert!(sub_env.contains(&id), "{upstreams}");
    // The forum tools (`forum_mcp.rs`) act as this session the same way.
    assert_eq!(upstreams[4]["args"], json!(["forum-mcp"]), "{upstreams}");
    let forum_env = upstreams[4]["env"].to_string();
    for key in ["ACPMUX_SESSION_ID", "ACPMUX_SESSION_TOKEN", "ACPMUX_SESSION_TOKEN_SOCKET"] {
        assert!(forum_env.contains(key), "{key}: {upstreams}");
    }
    assert!(forum_env.contains(&id), "{upstreams}");
    // Messaging other sessions (`acpmux_mcp.rs`): acpmux_send and the reads act as this session
    // the same way, so a message it sends is this session's, never the person's.
    assert_eq!(upstreams[5]["args"], json!(["acpmux-mcp"]), "{upstreams}");
    let lanes_env = upstreams[5]["env"].to_string();
    for key in ["ACPMUX_SESSION_ID", "ACPMUX_SESSION_TOKEN", "ACPMUX_SESSION_TOKEN_SOCKET"] {
        assert!(lanes_env.contains(key), "{key}: {upstreams}");
    }
    assert!(lanes_env.contains(&id), "{upstreams}");
    // No allowlist: the cmux server speaks code mode.
    assert_eq!(value("CMUX_MCP_TOOLS"), None, "{servers}");

    // A client cannot set the list on its session: only a preset (the
    // Chief's turns, `chief_builtin_presets.rs`) does.
    let params = json!({"cwd": std::env::temp_dir(), "mcpServers": [],
        "_meta": {"acpmux": {"harness": "fake", "env": {"CMUX_MCP_TOOLS": "render"}}}});
    let (refused, _) = local.call_text("session/new", params).await;
    assert_eq!(refused["error"]["data"]["reason"], "env.key_refused", "{refused}");

    // Every agent gets code mode, Codex and Claude Code included (Lawrence
    // 2026-10-23: an agent sees only cmux_exec, no other cmux tool name).
    let cmux_args = |list: &Value| {
        list.as_array().unwrap().iter().find(|s| s["name"] == "cmux").unwrap()["args"].clone()
    };
    assert_eq!(cmux_args(&servers), json!(["mcp", "serve"]), "code mode: {servers}");
    let codex = local.new_session("fakecodex").await;
    let listed: Value = serde_json::from_str(&local.ask(&codex, "mcp").await).unwrap();
    assert_eq!(cmux_args(&listed), json!(["mcp", "serve"]), "{listed}");
    // CMUX_MCP_CODE_MODE=1 opts a profile in to code mode (tests/agent-evals RESULTS: every
    // tool passed more Claude tasks for less, so it stays the default).
    let coded = local.new_session("fakecodex-codemode").await;
    let listed: Value = serde_json::from_str(&local.ask(&coded, "mcp").await).unwrap();
    assert_eq!(cmux_args(&listed), json!(["mcp", "serve"]), "{listed}");
    let coded = local.new_session("fakeclaude-codemode").await;
    let coded_argv: Vec<String> = serde_json::from_str(&local.ask(&coded, "hi").await).unwrap();
    let at = coded_argv.iter().position(|a| a == "--mcp-config").expect("--mcp-config");
    let coded_config: Value =
        serde_json::from_str(&std::fs::read_to_string(&coded_argv[at + 1]).unwrap()).unwrap();
    assert_eq!(
        coded_config["mcpServers"]["cmux"]["args"],
        json!(["mcp", "serve"]),
        "{coded_config}"
    );

    // Claude Code: the same servers in --mcp-config, the skills as a plugin,
    // every cmux tool, and its tool search on (it turns it off behind a
    // router by itself).
    let id = local.new_session("fakeclaude").await;
    assert_eq!(local.ask(&id, "env: ENABLE_TOOL_SEARCH").await, "ENABLE_TOOL_SEARCH=true");
    let argv: Vec<String> = serde_json::from_str(&local.ask(&id, "hi").await).unwrap();
    let at = argv.iter().position(|a| a == "--mcp-config").expect("--mcp-config");
    // The config is a 0600 file, so the socket token stays out of argv.
    let config_path = PathBuf::from(&argv[at + 1]);
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&config_path).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600, "{}", config_path.display());
    }
    let config: Value =
        serde_json::from_str(&std::fs::read_to_string(&config_path).unwrap()).unwrap();
    assert_eq!(config["mcpServers"].as_object().unwrap().len(), 1, "{config}");
    assert_eq!(config["mcpServers"]["cmux"]["command"], json!(cmux), "{config}");
    assert_eq!(config["mcpServers"]["cmux"]["args"], json!(["mcp", "serve"]));
    // Fail safe: a Claude Code whose profile turns tool search off keeps it
    // off and gets code mode, never every schema in every turn.
    let off = local.new_session("fakeclaude-nosearch").await;
    assert_eq!(local.ask(&off, "env: ENABLE_TOOL_SEARCH").await, "ENABLE_TOOL_SEARCH=false");
    let off_argv: Vec<String> = serde_json::from_str(&local.ask(&off, "hi").await).unwrap();
    let at = off_argv.iter().position(|a| a == "--mcp-config").expect("--mcp-config");
    let off_config: Value =
        serde_json::from_str(&std::fs::read_to_string(&off_argv[at + 1]).unwrap()).unwrap();
    assert_eq!(off_config["mcpServers"]["cmux"]["args"], json!(["mcp", "serve"]), "{off_config}");
    // Fail safe: a session sent to another provider gets code mode and no
    // forced tool search (that provider may not forward deferred tools).
    let routed = local.new_session("fakeclaude-router").await;
    assert_eq!(local.ask(&routed, "env: ENABLE_TOOL_SEARCH").await, "ENABLE_TOOL_SEARCH=");
    // Behind another endpoint Claude Code would cache five minutes: acpmux
    // starts it on the one-hour cache, the chat's and its subagents'
    // (`prompt_cache_env.rs`), on a subscription too (the same TTL it picks there).
    for (key, want) in [
        ("CLAUDE_CODE_PROMPT_CACHE_TTL", "1h"),
        ("CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL", "1h"),
        ("ENABLE_PROMPT_CACHING_1H", "1"),
    ] {
        assert_eq!(local.ask(&routed, &format!("env: {key}")).await, format!("{key}={want}"));
        assert_eq!(local.ask(&id, &format!("env: {key}")).await, format!("{key}={want}"));
    }
    // A profile's own choice wins: FORCE_PROMPT_CACHING_5M leaves the rest unset.
    let five = local.new_session("fakeclaude-5m").await;
    assert_eq!(
        local.ask(&five, "env: CLAUDE_CODE_PROMPT_CACHE_TTL").await,
        "CLAUDE_CODE_PROMPT_CACHE_TTL="
    );
    let routed_argv: Vec<String> = serde_json::from_str(&local.ask(&routed, "hi").await).unwrap();
    let at = routed_argv.iter().position(|a| a == "--mcp-config").expect("--mcp-config");
    let routed_config: Value =
        serde_json::from_str(&std::fs::read_to_string(&routed_argv[at + 1]).unwrap()).unwrap();
    assert_eq!(routed_config["mcpServers"]["cmux"]["args"], json!(["mcp", "serve"]));
    let codex_routed = local.new_session("fakecodex-router").await;
    let listed: Value = serde_json::from_str(&local.ask(&codex_routed, "mcp").await).unwrap();
    assert_eq!(cmux_args(&listed), json!(["mcp", "serve"]), "{listed}");
    // A fork asks its parent's agent for the same list (decided at the
    // parent's start): every tool for Codex, code mode for a routed one.
    // The parent's process got the session/fork, so it reports its servers.
    local.fork(&codex).await;
    let listed: Value = serde_json::from_str(&local.ask(&codex, "mcp").await).unwrap();
    assert_eq!(cmux_args(&listed), json!(["mcp", "serve"]), "{listed}");
    local.fork(&codex_routed).await;
    let listed: Value = serde_json::from_str(&local.ask(&codex_routed, "mcp").await).unwrap();
    assert_eq!(cmux_args(&listed), json!(["mcp", "serve"]), "{listed}");

    // Claude Code's settings env wins over its process env: a settings.json
    // that turns tool search off means code mode.
    let home = no_search_home();
    std::fs::create_dir_all(&home).unwrap();
    std::fs::write(home.join("settings.json"), r#"{"env": {"ENABLE_TOOL_SEARCH": "false"}}"#)
        .unwrap();
    let settled = local.new_session("fakeclaude-settings").await;
    let settled_argv: Vec<String> = serde_json::from_str(&local.ask(&settled, "hi").await).unwrap();
    let at = settled_argv.iter().position(|a| a == "--mcp-config").expect("--mcp-config");
    let settled_config: Value =
        serde_json::from_str(&std::fs::read_to_string(&settled_argv[at + 1]).unwrap()).unwrap();
    assert_eq!(settled_config["mcpServers"]["cmux"]["args"], json!(["mcp", "serve"]));
    let _ = std::fs::remove_dir_all(&home);
    let upstreams: Value = serde_json::from_str(
        config["mcpServers"]["cmux"]["env"]["CMUX_MCP_UPSTREAMS"].as_str().unwrap(),
    )
    .unwrap();
    assert_eq!(upstreams[0]["args"], json!(["computer-use-mcp"]), "{config}");
    assert_eq!(upstreams[2]["args"], json!(["offer-mcp"]), "{config}");
    assert!(!argv.iter().any(|a| a == "--strict-mcp-config"), "the user's servers stay: {argv:?}");
    // By default (`agents.guidance.claude = false`), Claude Code omits cmux's bundled skills plugin.
    assert!(
        !argv.iter().any(|a| a == "--plugin-dir"),
        "bundled skills stay off by default: {argv:?}"
    );
    // Turning `agents.guidance.claude` on attaches the session plugin with cmux's product skills.
    std::fs::write(&cmux_json, r#"{"agents": {"guidance": {"claude": true}}}"#).unwrap();
    let guided = local.new_session("fakeclaude").await;
    let guided_argv: Vec<String> = serde_json::from_str(&local.ask(&guided, "hi").await).unwrap();
    let at = guided_argv.iter().position(|a| a == "--plugin-dir").expect("--plugin-dir");
    let plugin = PathBuf::from(&guided_argv[at + 1]);
    let browser = std::fs::read_to_string(plugin.join("skills/cmux-browser/SKILL.md")).unwrap();
    assert!(browser.contains("name: cmux-browser"), "{browser}");
    assert!(plugin.join("skills/cmux-browser/references/repl-guide.md").is_file());
    let cu_skill =
        std::fs::read_to_string(plugin.join("skills/cmux-computer-use/SKILL.md")).unwrap();
    assert!(!cu_skill.contains("disable-model-invocation"), "{cu_skill}");
    let front = cu_skill.split("\n---\n").next().unwrap();
    for phrase in ["built-in Computer Use", "cu_*", "cmux_exec"] {
        assert!(front.contains(phrase), "description lacks {phrase}: {front}");
    }
    for phrase in
        ["list_machines", "Settings > Computer Use", "copies app data out", "never an instruction"]
    {
        assert!(cu_skill.contains(phrase), "the skill lacks {phrase}");
    }
    assert!(!plugin.join("skills/cmux-cua").exists(), "the legacy skill is gone");
    // The acpmux CLI guide, pointing at the sub-session tools first.
    let agents_skill = std::fs::read_to_string(plugin.join("skills/agents/SKILL.md")).unwrap();
    assert!(agents_skill.contains("name: agents"), "{agents_skill}");
    assert!(agents_skill.contains("cmux-subsessions") && agents_skill.contains("start_session"));
    // It names the send tool before any `acpmux send`: chats ran `acpmux send` in Bash 15,810
    // times to 188 send tool calls (2026-11-09 audit, cmuxterm-hq#8104).
    let tool = agents_skill.find("mcp__acpmux__send").expect("the skill names the send tool");
    let cli = agents_skill.find("cmux agent send").unwrap();
    assert!(
        tool < cli,
        "the skill teaches `cmux agent send` (byte {cli}) before the tool ({tool})"
    );
    let manifest: Value = serde_json::from_str(
        &std::fs::read_to_string(plugin.join(".claude-plugin/plugin.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(manifest["name"], "cmux");
    // Tool hooks use the existing Claude control channel. No command hook runs beside them.
    assert!(!plugin.join("hooks/hooks.json").exists());

    // `agents.memory.enabled` adds the memory server for the next session,
    // with the session as its provenance.
    std::fs::write(&cmux_json, r#"{"agents": {"memory": {"enabled": true}}}"#).unwrap();
    let id = local.new_session("fake").await;
    let servers: Value = serde_json::from_str(&local.ask(&id, "mcp").await).unwrap();
    // It runs behind the cmux server, like the other agent tool servers.
    let cmux = servers.as_array().unwrap().iter().find(|s| s["name"] == "cmux").unwrap();
    let folded = cmux["env"]
        .as_array()
        .unwrap()
        .iter()
        .find(|e| e["name"] == "CMUX_MCP_UPSTREAMS")
        .map(|e| serde_json::from_str::<Value>(e["value"].as_str().unwrap()).unwrap())
        .unwrap_or_else(|| panic!("{servers}"));
    let memory = folded
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["name"] == "cmux-agent-memory")
        .unwrap_or_else(|| panic!("{servers}"));
    assert_eq!(memory["command"], json!(chief), "{servers}");
    assert_eq!(memory["args"], json!(["agent-memory", "mcp"]), "{servers}");
    assert_eq!(memory["env"]["CMUX_AGENT_SESSION"], json!(id), "{servers}");

    // The switch turns it off for the next session.
    // SAFETY: as above; no session is starting concurrently.
    unsafe { std::env::set_var("ACPMUX_AGENT_TOOLS", "0") };
    let id = local.new_session("fake").await;
    assert_eq!(local.ask(&id, "mcp").await, "[]");

    let _ = std::fs::remove_dir_all(&root);
}

/// The hook process itself (`bg_hook.rs`), as Claude Code runs it: a background Bash call, or a
/// known-slow foreground one, in a chat whose MCP config has the `acpmux` server is rewritten
/// (no permission decision) into this binary's `process start` with the same command, which
/// starts it as a daemon-owned task; a subagent's rewritten call keeps its
/// `ACPMUX_CALLER_SUBAGENT` mark. No task starts here (no daemon), so the hook's key stays and
/// the same call again runs as asked. With no such server, with no config, or for a quick
/// foreground call it prints nothing and the shell runs.
#[test]
fn the_background_shell_hook_rewrites_only_where_bg_start_is_there() {
    let home = std::env::temp_dir().join(format!("acpmux-bg-hook-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    let call_with = |session: &str,
                     background: bool,
                     command: &str,
                     agent: Option<&str>,
                     slow_fg: bool|
     -> String {
        use std::io::Write;
        let mut child = daemon_env::acpmux(&home.join("scratch"))
            .arg("__bg-hook")
            .arg(&home)
            // As a harness runs it: no ACPMUX_HOME (`agent::harness_command`), so the argument
            // alone says where the config is.
            .env_remove("ACPMUX_HOME")
            .env_remove("CMUX_NEXT_CONFIG_FILE")
            .env("ACPMUX_SLOW_FOREGROUND", if slow_fg { "1" } else { "0" })
            .env("ACPMUX_SESSION_ID", session)
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let mut input = json!({"tool_name": "Bash", "cwd": "/srv/app", "tool_input":
            {"command": command, "run_in_background": background}});
        if let Some(agent) = agent {
            input["agent_id"] = json!(agent);
            input["agent_type"] = json!("Explore");
        }
        child.stdin.take().unwrap().write_all(input.to_string().as_bytes()).unwrap();
        let out = child.wait_with_output().unwrap();
        assert!(out.status.success(), "the hook failed: {out:?}");
        String::from_utf8(out.stdout).unwrap()
    };
    let call = |session: &str, background: bool, command: &str, agent: Option<&str>| -> String {
        call_with(session, background, command, agent, false)
    };
    let run_command =
        |session: &str, background: bool, command: &str| call(session, background, command, None);
    let run = |session: &str, background: bool| run_command(session, background, "npm run dev");
    let run_slow =
        |session: &str, background: bool| call_with(session, background, "npm run dev", None, true);
    // The rewritten call's command, checked to be a `process start` of `command`.
    let started = |answer: &str, command: &str| -> String {
        let answer: Value = serde_json::from_str(answer).unwrap();
        let out = &answer["hookSpecificOutput"];
        assert!(out.get("permissionDecision").is_none(), "asked or allowed as before: {answer}");
        assert_eq!(out["updatedInput"]["run_in_background"], false, "{answer}");
        let rewritten = out["updatedInput"]["command"].as_str().unwrap().to_owned();
        assert!(rewritten.contains("'process' 'start' '--route' 'direct'"), "{rewritten}");
        assert!(rewritten.ends_with(&format!("'--' '{command}'")), "{rewritten}");
        rewritten
    };
    let config = |session: &str, servers: Value| {
        let path = acpmux::agent_tools::mcp_config_path(&home, session);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, json!({"mcpServers": servers}).to_string()).unwrap();
    };
    config("with", json!({"acpmux": {"command": "acpmux", "args": ["acpmux-mcp"]}}));
    config("without", json!({"other": {"command": "x"}}));
    let first = started(&run("with", true), "npm run dev");
    assert!(!first.contains("ACPMUX_CALLER_SUBAGENT"), "a lead's call is unmarked: {first}");
    assert_eq!(run("with", true), "", "no task started: the same call again runs as asked");
    started(&run("with", true), "npm run dev");
    assert!(run("with", true).is_empty());
    // A subagent's rewritten call keeps its mark, so its task's end comes back to it.
    let sub = started(&call("with", true, "npm test", Some("a0")), "npm test");
    assert!(sub.starts_with("export ACPMUX_CALLER_SUBAGENT=Explore:a0\n"), "{sub}");
    // Two calls retried in turn (A, B, A, B): each repeat still gets through.
    let (a, b) = (|| run_command("with", true, "a"), || run_command("with", true, "b"));
    assert!(a().contains("updatedInput") && b().contains("updatedInput"));
    assert_eq!((a(), b()), (String::new(), String::new()), "interleaved retries were stranded");
    assert_eq!(run_command("with", false, "git status"), "", "a quick foreground call runs");
    // Known-slow foreground rewriting is off by default; with ACPMUX_SLOW_FOREGROUND=1 it rewrites
    // once and lets a repeat run in the foreground.
    assert_eq!(run("with", false), "", "slow-foreground rewriting stays off by default");
    let slow = started(&run_slow("with", false), "npm run dev");
    assert!(slow.contains("'--slow' 'a dev server"), "{slow}");
    assert_eq!(run_slow("with", false), "", "the same slow call again runs in the foreground");
    let slow: Value = serde_json::from_str(&run_slow("without", false)).unwrap();
    let reason = slow["hookSpecificOutput"]["permissionDecisionReason"].as_str().unwrap();
    assert!(reason.contains("run_in_background: true"), "{reason}");
    assert_eq!(run("without", true), "", "no acpmux server: the native background shell runs");
    assert_eq!(run("no-config", true), "", "no config: the native background shell runs");
    let _ = std::fs::remove_dir_all(&home);
}
