//! The Chief's acpmux presets are built in (P0 after cx-1l61): a Chief
//! started outside the cmux app (the always-on brain, `cmux chief -p`)
//! installs them without the person key, because the client names a built-in
//! preset and sends no env. acpmux fills the env itself: fixed flags, cache
//! keys from the name, codex paths from its own Chief home and bundle, and a
//! subagent's cmux sockets and PATH from its own process environment. Any env
//! a client sends is still the person's to set. The real daemon binary, over
//! its unix socket.
#![cfg(unix)]

use crate::daemon_env;
// This process runs stand-in agents (the fake agents under tests/).

use serde_json::{Value, json};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt};

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
const REASON: &str = "permission.person_required";

struct Rpc {
    lines: tokio::io::Lines<tokio::io::BufReader<tokio::net::unix::OwnedReadHalf>>,
    wr: tokio::net::unix::OwnedWriteHalf,
    next: i64,
}

impl Rpc {
    async fn connect(path: &Path) -> Self {
        let s = tokio::net::UnixStream::connect(path).await.expect("connect to daemon socket");
        let (rd, wr) = s.into_split();
        Self { lines: tokio::io::BufReader::new(rd).lines(), wr, next: 0 }
    }

    /// The agent text session `session` streams for `text`.
    async fn prompt_text(&mut self, session: &str, text: &str) -> String {
        self.next += 1;
        let id = self.next;
        let params = json!({"sessionId": session, "prompt": [{"type": "text", "text": text}]});
        let line =
            json!({"jsonrpc": "2.0", "id": id, "method": "session/prompt", "params": params});
        self.wr.write_all(format!("{line}\n").as_bytes()).await.unwrap();
        let mut got = String::new();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.lines.next_line())
                .await
                .expect("daemon answered in time")
                .unwrap()
                .expect("daemon closed the socket");
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                assert!(v.get("error").is_none(), "{text}: {v}");
                return got;
            }
            if let Some(t) = v.pointer("/params/update/content/text").and_then(Value::as_str) {
                got.push_str(t);
            }
        }
    }

    async fn call(&mut self, method: &str, params: Value) -> Value {
        self.next += 1;
        let id = self.next;
        let line = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        self.wr.write_all(format!("{line}\n").as_bytes()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.lines.next_line())
                .await
                .expect("daemon answered in time")
                .unwrap()
                .expect("daemon closed the socket");
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                return v;
            }
        }
    }
}

struct Daemon {
    child: std::process::Child,
    socket: PathBuf,
    dir: PathBuf,
}

impl Daemon {
    /// The real daemon, started the way the brain's LaunchAgent starts it:
    /// its Chief home and the cmux sockets in its own environment.
    fn start(tag: &str) -> Self {
        Self::start_with(tag, &[])
    }

    /// [`Daemon::start`] with `extra` in the daemon's own environment, set
    /// relative to its directory (the starter's leftovers).
    fn start_with(tag: &str, extra: &[(&str, &str)]) -> Self {
        Self::start_env(tag, extra, &[])
    }

    /// [`Daemon::start_with`], and `plain` in the daemon's own environment as given.
    fn start_env(tag: &str, extra: &[(&str, &str)], plain: &[(&str, &str)]) -> Self {
        Self::start_with_flags(tag, extra, plain, &[])
    }

    fn start_with_flags(
        tag: &str,
        extra: &[(&str, &str)],
        plain: &[(&str, &str)],
        flags: &[&str],
    ) -> Self {
        let dir = std::env::temp_dir().join(format!("acb-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("mux")).unwrap();
        let dir = std::fs::canonicalize(&dir).unwrap();
        std::fs::write(
            dir.join("config.json"),
            json!({
                "harnesses": {
                    "fclaude": {"argv": ["python3", FAKE], "family": "claude"},
                    "fcodex": {"argv": ["python3", FAKE], "family": "codex"},
                    "fgemini": {"argv": ["python3", FAKE], "family": "gemini"},
                    "fopencode": {"argv": ["python3", FAKE], "family": "opencode"},
                    "fhermes": {"argv": ["python3", FAKE], "family": "hermes"},
                },
                "defaultHarness": "fclaude",
                "permissionPolicy": "ask",
            })
            .to_string(),
        )
        .unwrap();
        let socket = dir.join("s.sock");
        // Stand-in agents (fclaude, fcodex) only; PATH stays the bare GUI one below.
        let mut child = daemon_env::command(&dir, daemon_env::Agents::StandIn, &[])
            .args(flags)
            .args(["daemon", "run", "--memory", "--ready-fd", "1", "--log", "warn"])
            .env("ACPMUX_HOME", &dir)
            .env("ACPMUX_SOCKET", &socket)
            .env("ACPMUX_CHIEF_MUX_HOME", dir.join("mux"))
            .env("CMUX_TUI_SOCKET", "/tmp/brain-daemon.sock")
            .env("CMUX_MUX_SOCKET", "/tmp/brain-daemon.sock")
            .env("CMUX_CHIEF_OWNER_SOCKET", "/tmp/brain-owner.sock")
            .env("PATH", "/usr/bin:/bin")
            .env("ACPMUX_LOGIN_ENV", "0")
            .envs(extra.iter().map(|(k, v)| (*k, dir.join(v))))
            .envs(plain.iter().copied())
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let stdout = child.stdout.take().unwrap();
        let ready = BufReader::new(stdout)
            .lines()
            .map_while(Result::ok)
            .any(|line| serde_json::from_str::<Value>(&line).is_ok_and(|v| v["ready"] == true));
        assert!(ready, "the daemon exited before its ready line");
        Daemon { child, socket, dir }
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        // SAFETY: the pid of the child this test spawned and still owns.
        unsafe { libc::kill(self.child.id() as i32, libc::SIGTERM) };
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn reason(v: &Value) -> &str {
    v["error"]["data"]["reason"].as_str().unwrap_or_default()
}

/// The env of preset `name` as the daemon stored it.
async fn stored_env(c: &mut Rpc, name: &str) -> Value {
    let r = c.call("_acpmux/presets", json!({"name": name})).await;
    assert!(r.get("error").is_none(), "{name}: {r}");
    r["result"]["env"].clone()
}

#[tokio::test]
async fn a_daemon_started_from_chief_does_not_disable_suggestions_in_other_chats() {
    use std::os::unix::fs::PermissionsExt;
    let key = "CODEX_ACP_PROMPT_SUGGESTIONS";
    let dir = tempfile::tempdir().unwrap();
    let shell = dir.path().join("loginsh");
    std::fs::write(
        &shell,
        "#!/bin/sh\nfor a; do last=$a; done\nexport CODEX_ACP_PROMPT_SUGGESTIONS=false\neval \"$last\"\n",
    )
    .unwrap();
    std::fs::set_permissions(&shell, std::fs::Permissions::from_mode(0o755)).unwrap();
    for (tag, cache, expected) in [
        ("nested", "optchat-12345678-turn", ""),
        ("custom", "personal", "false"),
        ("plain", "", "false"),
        ("login", "optchat-12345678-compact", "false"),
    ] {
        let mut vars = vec![(key, "false")];
        if tag == "login" {
            // Drop the turn's setting before it can mask the user's login export.
            vars.extend([("ACPMUX_LOGIN_ENV", "1"), ("SHELL", shell.to_str().unwrap())]);
        }
        if !cache.is_empty() {
            vars.push(("CODEX_PROMPT_CACHE_KEY", cache));
        }
        let d = Daemon::start_with_flags(tag, &[], &vars, &["--json"]);
        let mut client = Rpc::connect(&d.socket).await;
        let r = client
            .call(
                "session/new",
                json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"harness": "fcodex"}}}),
            )
            .await;
        let session = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}"));
        assert_eq!(
            client.prompt_text(session, &format!("env: {key}")).await,
            format!("{key}={expected}"),
            "{tag}"
        );
    }
}

#[tokio::test]
async fn only_chief_codex_sessions_disable_the_adapters_prompt_suggestions() {
    let d = Daemon::start("suggestions");
    let id = home_id(&d.dir.join("mux"));
    let mut chief = Rpc::connect(&d.socket).await;
    let key = "CODEX_ACP_PROMPT_SUGGESTIONS";
    for (harness, preset, expected) in [
        ("fcodex", None, ""),
        ("fcodex", Some(format!("optchat-chief-codex-{id}")), "false"),
        ("fcodex", Some(format!("optchat-compact-{id}-slot-0")), "false"),
        ("fcodex", Some(format!("optchat-sub-{id}-codex")), "false"),
        // Reusing the same slot on another family must clear the Codex flag.
        ("fgemini", Some(format!("optchat-compact-{id}-slot-0")), ""),
    ] {
        let mut meta = json!({"harness": harness});
        if let Some(name) = &preset {
            let r = chief
                .call("_acpmux/presets", json!({"name": name, "set": {"harness": harness}}))
                .await;
            assert!(r.get("error").is_none(), "{r}");
            meta["preset"] = json!(name);
        }
        let r = chief
            .call(
                "session/new",
                json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": meta}}),
            )
            .await;
        let session = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}"));
        assert_eq!(
            chief.prompt_text(session, &format!("env: {key}")).await,
            format!("{key}={expected}"),
            "{harness} {preset:?}"
        );
    }
}

#[tokio::test]
async fn a_chief_outside_the_app_installs_its_built_in_presets_without_env() {
    let d = Daemon::start("install");
    // The default Chief: the id of the daemon's own Chief home.
    let id = home_id(&d.dir.join("mux"));
    // A plain socket client: the brain's Chief host, not the person.
    let mut chief = Rpc::connect(&d.socket).await;
    let compact = &format!("optchat-compact-{id}-slot-3");
    let r = chief
        .call(
            "_acpmux/presets",
            json!({"name": compact, "set": {"harness": "fclaude", "description": "compactor slot"}}),
        )
        .await;
    assert!(r.get("error").is_none(), "{r}");
    assert_eq!(
        stored_env(&mut chief, compact).await,
        json!({
            "ACPMUX_AGENT_TOOLS": "0",
            "CLAUDE_CODE_AUTO_MODE_SERVER": "0",
            "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1",
            "CLAUDE_CODE_DISABLE_BUNDLED_SKILLS": "1",
            "CLAUDE_CODE_DISABLE_CLAUDE_MDS": "1",
            "CLAUDE_CODE_DISABLE_REFUSAL_FALLBACK": "1",
            "DISABLE_AUTOUPDATER": "1",
            "SUBROUTER_SESSION_HEADER": "1",
            "SUBROUTER_SESSION_KEY": format!("optchat-{id}-compact"),
        })
    );
    // A later change of another field keeps the built-in env.
    let r = chief
        .call("_acpmux/presets", json!({"name": compact, "set": {"description": "node 7"}}))
        .await;
    assert!(r.get("error").is_none(), "{r}");
    assert_eq!(
        stored_env(&mut chief, compact).await["SUBROUTER_SESSION_KEY"],
        format!("optchat-{id}-compact")
    );

    // Codex: the paths come from the daemon's own Chief home, never the client.
    let turn = &format!("optchat-chief-codex-{id}");
    let r =
        chief.call("_acpmux/presets", json!({"name": turn, "set": {"harness": "fcodex"}})).await;
    assert!(r.get("error").is_none(), "{r}");
    let env = stored_env(&mut chief, turn).await;
    let mux = d.dir.join("mux");
    assert_eq!(env["CODEX_HOME"], mux.join("optchat/turn-codex").display().to_string(), "{env}");
    assert_eq!(env["CODEX_PROMPT_CACHE_KEY"], format!("optchat-{id}-turn"), "{env}");
    // Claude Code's auto mode is a Claude switch: none for codex.
    assert!(env.get("CLAUDE_CODE_AUTO_MODE_SERVER").is_none(), "{env}");
    // A Claude turn judges auto mode with Claude Code's local classifier: the
    // server-side check left calls with no verdict and denied them all
    // (https://github.com/manaflow-ai/cmux/issues/37356).
    let claude_turn = &format!("optchat-chief-{id}");
    let r = chief
        .call("_acpmux/presets", json!({"name": claude_turn, "set": {"harness": "fclaude"}}))
        .await;
    assert!(r.get("error").is_none(), "{r}");
    let env = stored_env(&mut chief, claude_turn).await;
    assert_eq!(env["CLAUDE_CODE_AUTO_MODE_SERVER"], "0", "{env}");
    let slot = &format!("optchat-compact-{id}-slot-0");
    let r =
        chief.call("_acpmux/presets", json!({"name": slot, "set": {"harness": "fcodex"}})).await;
    assert!(r.get("error").is_none(), "{r}");
    let env = stored_env(&mut chief, slot).await;
    assert_eq!(
        env["CODEX_HOME"],
        mux.join("optchat/compactor-codex/slot-0").display().to_string(),
        "{env}"
    );
    assert_eq!(
        env["HOME"],
        mux.join("optchat/compactor-codex/home").display().to_string(),
        "{env}"
    );

    // A subagent: the daemon's own cmux sockets and its bundle first on PATH.
    let sub = &format!("optchat-sub-{id}");
    let r =
        chief.call("_acpmux/presets", json!({"name": sub, "set": {"harness": "fclaude"}})).await;
    assert!(r.get("error").is_none(), "{r}");
    let env = stored_env(&mut chief, sub).await;
    assert_eq!(env["CMUX_TUI_SOCKET"], "/tmp/brain-daemon.sock", "{env}");
    assert_eq!(env["CMUX_MUX_SOCKET"], "/tmp/brain-daemon.sock", "{env}");
    assert_eq!(env["CMUX_CHIEF_OWNER_SOCKET"], "/tmp/brain-owner.sock", "{env}");
    assert_eq!(env["OPTCHAT_SUBAGENT"], "1", "{env}");
    assert_eq!(env["CLAUDE_CODE_AUTO_MODE_SERVER"], "0", "{env}");
    // The daemon's own directory first: compared resolved, since its
    // `current_exe` resolves a symlinked target directory on Linux (the
    // Testbox's warm target disk) and keeps it on macOS.
    let path = env["PATH"].as_str().unwrap();
    let (first, rest) = path.split_once(':').unwrap();
    let exe = std::fs::canonicalize(daemon_env::bin()).unwrap();
    assert_eq!(std::fs::canonicalize(first).unwrap(), exe.parent().unwrap(), "{env}");
    assert_eq!(rest, "/usr/bin:/bin", "{env}");
}

#[tokio::test]
async fn any_env_a_client_sends_stays_the_persons_to_set() {
    let d = Daemon::start("refuse");
    let mut chief = Rpc::connect(&d.socket).await;
    for (name, env) in [
        // A built-in name with a changed value, an added key, or a PATH.
        ("optchat-compact-1a2b3c4d-slot-3", json!({"SUBROUTER_SESSION_KEY": "other"})),
        ("optchat-chief-1a2b3c4d", json!({"NODE_OPTIONS": "--require /tmp/x.js"})),
        ("optchat-sub-1a2b3c4d", json!({"PATH": "/tmp/evil:/usr/bin"})),
        ("optchat-chief-codex-1a2b3c4d", json!({"CODEX_HOME": "/tmp/attacker"})),
        // A name outside the built-in grammar.
        ("optchat-compact-1a2b3c4d-slot-x", json!({"ACPMUX_AGENT_TOOLS": "0"})),
        ("my-preset", json!({"CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1"})),
    ] {
        let r = chief
            .call(
                "_acpmux/presets",
                json!({"name": name, "set": {"harness": "fclaude", "env": env}}),
            )
            .await;
        assert_eq!(reason(&r), REASON, "{name} {env}: {r}");
    }
}

/// optchat-chief `paths::home_id`: FNV-1a (32 bit) of the path's bytes.
fn home_id(home: &Path) -> String {
    let mut hash: u32 = 0x811c_9dc5;
    for b in home.as_os_str().as_encoded_bytes() {
        hash ^= u32::from(*b);
        hash = hash.wrapping_mul(0x0100_0193);
    }
    format!("{hash:08x}")
}

#[path = "chief_captures.rs"]
mod captures;

/// A neutral launcher replaces the daemon mid-turn. Only the first daemon gets the
/// Chief home in its environment. Neither client supplies a path.
async fn restarted_codex(tag: &str, nightly: bool, direct: bool) {
    use std::os::unix::fs::PermissionsExt;
    let dir = cmux_unix_socket::short_test_dir(tag);
    let user = std::fs::canonicalize(dir.path()).unwrap();
    let mux = if nightly { user.join(".cmux/chief/default") } else { user.join("chief") };
    let home = if nightly { user.join(".acpmux") } else { mux.join("acpmux") };
    let socket = home.join("acpmux.sock");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir_all(mux.join("optchat")).unwrap();
    std::fs::set_permissions(&mux, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::set_permissions(mux.join("optchat"), std::fs::Permissions::from_mode(0o700)).unwrap();
    let profile_bin = user.join("profile-tools");
    let foreign_bin = user.join("unrelated-bin");
    let tool_bin = user.join("agent-tools");
    for bin in [&tool_bin, &foreign_bin, &profile_bin] {
        std::fs::create_dir_all(bin).unwrap();
        let path = bin.join("cmux");
        std::fs::write(&path, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    std::fs::write(
        home.join("config.json"),
        json!({"harnesses":{"fcodex":{"argv":["python3",FAKE],"family":"codex"},"fother":{"argv":["python3",FAKE],"family":"gemini","env":{"PATH":profile_bin}}}}).to_string(),
    )
    .unwrap();
    // Unlike the launcher's or the global settings' account, a
    // hand-written cloud-v2 profile owns its endpoint and credentials.
    let custom = !direct;
    if custom {
        let path = home.join("config.json");
        let mut config: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        config["harnesses"]["cloud-v2"] = json!({"argv":["python3",FAKE],"family":"cloud-v2","env":{
            "CMUX_CLOUD_V2_URL":"https://explicit.invalid/cloud",
            "CMUX_CLOUD_V2_TOKEN":"fixture-personal-token",
            "CMUX_CLOUD_V2_TEAM":"explicit-team"
        }});
        config["harnesses"]["work-bridge"] = config["harnesses"]["cloud-v2"].clone();
        config["harnesses"]["work-bridge"]["env"]["CMUX_BUILD_SPACE"] = json!("dev:personal");
        config["harnesses"]["command-bridge"] = json!({"argv":["python3",FAKE],"family":"cloud-v2","env":{
            "CMUX_CLOUD_V2_TOKEN_COMMAND":r#"["token-provider"]"#,
            "CMUX_BUILD_SPACE":"dev:personal"
        }});
        config["harnesses"]["mobile-bridge"] = config["harnesses"]["cloud-v2"].clone();
        config["harnesses"]["mobile-bridge"]["env"]["CMUX_MOBILE_BUILD_SPACE"] = json!("dev:phone");
        std::fs::write(&path, config.to_string()).unwrap();
    }
    let settings = user.join("test-settings.json");
    // A restart can be requested in a different build's terminal.
    // The only correct destinations are the original app's own links.
    let state = mux.join("state");
    std::fs::create_dir_all(&state).unwrap();
    let control = state.join("app.sock");
    let daemon = state.join("app-daemon.sock");
    // A discovered bridge beside the daemon has no profile file.
    // Its account must survive a restart without the launcher's token.
    let bundled = !nightly && direct;
    let binary = user.join("acpmux-under-test");
    if bundled {
        std::fs::hard_link(daemon_env::bin(), &binary)
            .or_else(|_| std::fs::copy(daemon_env::bin(), &binary).map(|_| ()))
            .unwrap();
        let bridge = user.join("cmux-cloud-v2-bridge");
        std::fs::write(
            &bridge,
            format!("#!/bin/sh\nexec python3 {}\n", daemon_env::sh_quote(FAKE)),
        )
        .unwrap();
        std::fs::set_permissions(&bridge, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::create_dir_all(mux.join("tui")).unwrap();
        std::fs::write(mux.join("tui/build-space"), "dev:desk").unwrap();
    }
    let listeners = [user.join("cc"), user.join("cd")].map(|path| {
        let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        (path, listener)
    });
    std::os::unix::fs::symlink(&listeners[0].0, &control).unwrap();
    std::os::unix::fs::symlink(&listeners[1].0, &daemon).unwrap();
    let id = home_id(&mux);
    let name = format!("optchat-chief-codex-{id}");
    let legacy = tag == "old";
    for (explicit, end_agents, allowed) in
        [(true, false, true), (false, true, true), (false, false, false)]
    {
        if legacy && !explicit && allowed {
            let file = home.join("chief-handoff.v1");
            let mut bytes = std::fs::read(&file).unwrap();
            bytes.truncate(32);
            std::fs::write(file, bytes).unwrap();
            std::fs::remove_file(&control).unwrap();
            std::fs::remove_file(&daemon).unwrap();
        }
        // An older installation may lack MUX_HOME. A replacement
        // may only reconstruct its value from the verified owner.
        if !explicit && allowed && tag == "acn" {
            ownership::drop_home(&home, &name);
        }
        let mut cmd = daemon_env::command_at(
            if bundled { &binary } else { daemon_env::bin() },
            &user,
            daemon_env::Agents::StandIn,
            &[],
        );
        if bundled {
            cmd.env("CMUX_CLOUD_V2_TOKEN_COMMAND", r#"["wrong-account"]"#)
                .env("CMUX_CLOUD_V2_TEAM", "wrong-team")
                .env("CMUX_CLOUD_ACCESS_TOKEN", "wrong-secret")
                .env("CMUX_TOKEN", "wrong-secret")
                .env("CMUX_VM_API_KEY", "wrong-secret")
                .env("CMUX_VM_CONFIG", "wrong-launcher")
                .env("CMUX_VM_DEFAULT_CONFIG", "wrong-launcher")
                .env("CMUX_VM_BASE_URL", "wrong-launcher")
                .env("CMUX_VM_TEAM_ID", "wrong-launcher")
                .env("CMUX_PLATFORM_ORIGIN", "wrong-launcher")
                .env("CMUX_CLOUD_API_URL", "https://wrong.invalid")
                .env("CMUX_CLOUD_TEAM", "wrong-team")
                .env("CMUX_CLOUD_V2_URL", "https://other.invalid")
                .env("CMUX_BUILD_SPACE", "dev:other");
            if !explicit {
                cmd.env("CMUX_CLOUD_V2_TOKEN", "wrong-secret");
            }
        }
        cmd.args(["daemon", "run", "--memory", "--ready-fd", "1", "--log", "warn"])
            .env("HOME", &user)
            .env("ACPMUX_HOME", &home)
            .env("ACPMUX_SOCKET", &socket)
            .env("CMUX_NEXT_CONFIG_FILE", &settings)
            .env("ACPMUX_XCRUN", "/usr/bin/false")
            .env("CMUX_AGENT_TOOLS_BIN_DIR", &tool_bin)
            .env("ACPMUX_AGENT_TOOLS", "1")
            .env_remove("ACPMUX_CHIEF_MUX_HOME")
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null());
        if explicit {
            // The app itself can start acpmux with a direct control
            // socket before its first Chief or MCP gateway is launched.
            cmd.env("ACPMUX_CHIEF_MUX_HOME", &mux)
                .env_remove("CMUX_APP_DAEMON_SOCKET")
                .env_remove("CMUX_MUX_SOCKET")
                .env_remove("CMUX_TUI_SOCKET")
                .env_remove("CMUX_CHIEF_OWNER_SOCKET");
            if direct {
                cmd.env("CMUX_SOCKET_PATH", user.join("direct.sock"));
            } else {
                // cmux chief starts the daemon with a cleared env.
                cmd.env_remove("CMUX_SOCKET_PATH");
            }
        } else {
            cmd.env("CMUX_TUI_SOCKET", user.join("unrelated.sock"))
                .env("CMUX_BROWSER_HOST_SOCKET", user.join("bh-nightly/browser-host.sock"))
                .env("CMUX_BUNDLE_ID", "com.cmuxterm.app.debug.unrelated")
                .env("CMUX_TAG", "unrelated")
                .env("CMUX_BUNDLED_CLI_PATH", foreign_bin.join("cmux"))
                .env("XDG_RUNTIME_DIR", user.join("wrong-runtime"))
                .env("CMUX_CHIEF_OWNER_SOCKET", user.join("unrelated-owner.sock"));
        }
        let mut child = tokio::process::Command::from(cmd).kill_on_drop(true).spawn().unwrap();
        let mut stdout = tokio::io::BufReader::new(child.stdout.take().unwrap()).lines();
        tokio::time::timeout(Duration::from_secs(30), async {
            while let Some(line) = stdout.next_line().await.unwrap() {
                if serde_json::from_str::<Value>(&line).is_ok_and(|v| v["ready"] == true) {
                    return;
                }
            }
            panic!("the daemon exited before its ready line");
        })
        .await
        .unwrap();
        let mut chief = Rpc::connect(&socket).await;
        if !explicit && allowed && tag == "ach" {
            ownership::private_compactor(&mut chief, &user, &id).await;
        }
        if !allowed && tag == "acn" {
            ownership::refresh_unbound(&mut chief, &user, &id).await;
        }
        if !explicit && (tag == "acn" || !allowed) {
            ownership::check_saved(&mut chief, &user, &name, &mux, &daemon, allowed).await;
        }
        let set =
            chief.call("_acpmux/presets", json!({"name": name,"set":{"harness":"fcodex"}})).await;
        let get = chief.call("_acpmux/presets", json!({"name": name})).await;
        if allowed {
            let other = format!("optchat-chief-other-{id}");
            let install = chief
                .call("_acpmux/presets", json!({"name":other,"set":{"harness":"fother"}}))
                .await;
            assert!(install.get("error").is_none(), "{install}");
            let sub = format!("optchat-sub-{id}-other");
            let install =
                chief.call("_acpmux/presets", json!({"name":sub,"set":{"harness":"fother"}})).await;
            assert!(install.get("error").is_none(), "{install}");
            let bridge_request = json!({"cwd":user,"mcpServers":[],"_meta":{"acpmux":{"harness":"cloud-v2","preset":other}}});
            if legacy && !explicit {
                ownership::offline(&mut chief, &user, &other).await;
                std::os::unix::fs::symlink(&listeners[0].0, &control).unwrap();
                std::os::unix::fs::symlink(&listeners[1].0, &daemon).unwrap();
            }
            if custom {
                for harness in ["cloud-v2", "work-bridge", "mobile-bridge", "command-bridge"] {
                    let mut request = bridge_request.clone();
                    request["_meta"]["acpmux"]["harness"] = json!(harness);
                    let made = chief.call("session/new", request).await;
                    let session =
                        made["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{made}"));
                    for (key, value) in [
                        (
                            "CMUX_BUILD_SPACE",
                            if matches!(harness, "work-bridge" | "command-bridge") {
                                "dev:personal"
                            } else {
                                ""
                            },
                        ),
                        (
                            "CMUX_MOBILE_BUILD_SPACE",
                            if harness == "mobile-bridge" { "dev:phone" } else { "" },
                        ),
                    ] {
                        assert_eq!(
                            chief.prompt_text(session, &format!("env: {key}")).await,
                            format!("{key}={value}"),
                            "personal {harness} inherited the owner's space"
                        );
                    }
                    if harness == "command-bridge" {
                        assert_eq!(
                            chief.prompt_text(session, "env: CMUX_CLOUD_V2_TOKEN_COMMAND").await,
                            r#"CMUX_CLOUD_V2_TOKEN_COMMAND=["token-provider"]"#
                        );
                        for suffix in ["URL", "TOKEN", "TEAM"] {
                            let key = format!("CMUX_CLOUD_V2_{suffix}");
                            assert_eq!(
                                chief.prompt_text(session, &format!("env: {key}")).await,
                                format!("{key}=")
                            );
                        }
                        continue;
                    }
                    for (name, value) in [
                        ("URL", "https://explicit.invalid/cloud"),
                        ("TOKEN", "fixture-personal-token"),
                        ("TEAM", "explicit-team"),
                    ] {
                        let key = format!("CMUX_CLOUD_V2_{name}");
                        assert_eq!(
                            chief.prompt_text(session, &format!("env: {key}")).await,
                            format!("{key}={value}")
                        );
                    }
                }
            }
            if bundled {
                let cli = tool_bin.join("cmux");
                std::fs::write(&cli, "#!/bin/sh\ntest \"$1 $2\" = 'help mcp'\n").unwrap();
                let cold = chief.call("session/new", bridge_request.clone()).await;
                assert!(
                    cold["error"]["message"].as_str().is_some_and(|s| s.contains("Cloud bridge")),
                    "cold bridge started without its owner: {cold}"
                );
                std::fs::write(&cli,format!(r#"#!/bin/sh
test "$1 $2" = "help mcp" && exit 0
test "$1" = --app-socket && test "$2" = {} && test "$3 $4 $5" = "--json auth token" || exit 1
printf '%s\n' '{{"access_token":"short-lived-fixture","api_origin":"https://owner.invalid/","expires_in":525}}'
"#,daemon_env::sh_quote(control.to_str().unwrap()))).unwrap();
                std::fs::write(
                    &settings,
                    json!({"agents":{"envExclude":["CMUX_BUILD_SPACE"]}}).to_string(),
                )
                .unwrap();
                let excluded = chief.call("session/new", bridge_request.clone()).await;
                assert!(
                    excluded["error"]["message"]
                        .as_str()
                        .is_some_and(|s| s.contains("CMUX_BUILD_SPACE")),
                    "excluded scope was ignored: {excluded}"
                );
                // A shell can invoke cmux directly. It needs the same
                // owner and build-space fence even without the bridge.
                for key in ["CMUX_CHIEF_*", "CMUX_SOCKET_PATH", "CMUX_BUILD_SPACE", "PATH"] {
                    std::fs::write(&settings, json!({"agents":{"envExclude":[key]}}).to_string())
                        .unwrap();
                    let shell = chief
                        .call(
                            "session/new",
                            json!({"cwd":user,"mcpServers":[],"_meta":{"acpmux":{"harness":"fother","preset":other}}}),
                        )
                        .await;
                    assert!(
                        shell["error"]["message"]
                            .as_str()
                            .is_some_and(|s| s.contains("agents.envExclude")
                                && s.contains(key.trim_end_matches('*'))),
                        "an incomplete owner route was allowed for {key}: {shell}"
                    );
                }
                std::fs::write(&settings,json!({"agents":{"env":{"CMUX_CLOUD_V2_URL":"https://settings.invalid","CMUX_CLOUD_V2_TOKEN_SEED":"wrong-seed"}}}).to_string()).unwrap();
                let made = chief.call("session/new", bridge_request).await;
                let session =
                    made["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{made}"));
                let command = json!([
                    tool_bin.join("cmux"),
                    "--app-socket",
                    control,
                    "--json",
                    "auth",
                    "token",
                    "--expect-api-origin=https://owner.invalid"
                ]);
                assert_eq!(
                    chief.prompt_text(session, "env: CMUX_CLOUD_V2_TOKEN_COMMAND").await,
                    format!("CMUX_CLOUD_V2_TOKEN_COMMAND={command}")
                );
                assert_eq!(
                    chief.prompt_text(session, "env: CMUX_CLOUD_V2_URL").await,
                    "CMUX_CLOUD_V2_URL=https://owner.invalid/v1/cloud/v2"
                );
                for key in [
                    "CMUX_CLOUD_V2_TOKEN",
                    "CMUX_CLOUD_V2_TEAM",
                    "CMUX_CLOUD_V2_TOKEN_SEED",
                    "CMUX_CLOUD_ACCESS_TOKEN",
                    "CMUX_TOKEN",
                    "CMUX_VM_API_KEY",
                    "CMUX_VM_CONFIG",
                    "CMUX_VM_DEFAULT_CONFIG",
                    "CMUX_VM_BASE_URL",
                    "CMUX_VM_TEAM_ID",
                    "CMUX_PLATFORM_ORIGIN",
                    "CMUX_CLOUD_API_URL",
                    "CMUX_CLOUD_TEAM",
                ] {
                    assert_eq!(
                        chief.prompt_text(session, &format!("env: {key}")).await,
                        format!("{key}=")
                    );
                }
                assert_eq!(
                    chief.prompt_text(session, "env: CMUX_BUILD_SPACE").await,
                    "CMUX_BUILD_SPACE=dev:desk"
                );
            }
            if !explicit && custom {
                captures::check(&mut chief, &user, &sub, &listeners[1].0, &control).await;
            }
            for (profile, preset) in [
                ("fother", Some(&sub)),
                ("fother", Some(&other)),
                ("fother", None),
                ("fother", Some(&sub)),
                ("fother", Some(&other)),
            ] {
                if explicit && preset.is_none() {
                    break;
                }
                if preset.is_none() {
                    // The app is restarting. Only its owner is a valid fallback.
                    std::fs::remove_file(&daemon).unwrap();
                    std::fs::remove_file(&control).unwrap();
                }
                let mut meta = json!({"harness":profile});
                if let Some(preset) = preset {
                    meta["preset"] = json!(preset);
                }
                let made = chief
                    .call(
                        "session/new",
                        json!({"cwd":user,"mcpServers":[],"_meta":{"acpmux":meta}}),
                    )
                    .await;
                let session =
                    made["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{made}"));
                let expected =
                    if preset.is_some() { daemon.clone() } else { user.join("unrelated.sock") };
                assert_eq!(
                    chief.prompt_text(session, "env: CMUX_TUI_SOCKET").await,
                    format!("CMUX_TUI_SOCKET={}", expected.display())
                );
                if preset.is_some() {
                    let path = chief.prompt_text(session, "env: PATH").await;
                    let dirs: Vec<_> =
                        std::env::split_paths(path.strip_prefix("PATH=").unwrap()).collect();
                    assert_eq!(dirs.first(), Some(&tool_bin), "{dirs:?}");
                    assert!(dirs.contains(&profile_bin), "{dirs:?}");
                    let servers: Value =
                        serde_json::from_str(&chief.prompt_text(session, "mcp").await).unwrap();
                    let mcp = servers
                        .as_array()
                        .unwrap()
                        .iter()
                        .find(|s| s["name"] == "cmux")
                        .expect("Chief's cmux server");
                    assert_eq!(mcp["command"], json!(tool_bin.join("cmux")));
                    assert_eq!(mcp["args"][0], "--app-socket");
                    assert_eq!(mcp["args"][1], json!(control));
                    let route = mcp["env"].as_array().unwrap();
                    if preset == Some(&sub) {
                        let upstreams = route
                            .iter()
                            .find(|e| e["name"] == "CMUX_MCP_UPSTREAMS")
                            .expect("subagent upstreams");
                        let list: Value =
                            serde_json::from_str(upstreams["value"].as_str().unwrap()).unwrap();
                        let computer = list
                            .as_array()
                            .unwrap()
                            .iter()
                            .find(|s| s["name"] == "cmux-computer-use")
                            .expect("Computer Use");
                        assert_eq!(
                            computer["env"]["CMUX_TUI_SOCKET"],
                            json!(daemon),
                            "nested MCP socket"
                        );
                    }
                    for (k, v) in [
                        (
                            "CMUX_CHIEF_OWNER_SOCKET",
                            mux.join("optchat/owner.sock").display().to_string(),
                        ),
                        ("CMUX_BUNDLED_CLI_PATH", tool_bin.join("cmux").display().to_string()),
                        ("CMUX_CHIEF_HOME", mux.display().to_string()),
                        ("CMUX_SOCKET_PATH", control.display().to_string()),
                        ("CMUX_APP_DAEMON_SOCKET", daemon.display().to_string()),
                        ("CMUX_BROWSER_HOST_SOCKET", String::new()),
                        ("CMUX_TAG", String::new()),
                        ("CMUX_BUNDLE_ID", String::new()),
                    ] {
                        assert_eq!(
                            chief.prompt_text(session, &format!("env: {k}")).await,
                            format!("{k}={v}")
                        );
                        let value =
                            route.iter().find(|e| e["name"] == k).and_then(|e| e["value"].as_str());
                        let expected = if k == "CMUX_BROWSER_HOST_SOCKET" {
                            use cmux_tui_platform::browser_host_socket as host;
                            host::for_daemon(&host::daemon_target(&daemon)).display().to_string()
                        } else {
                            v
                        };
                        assert_eq!(value, Some(expected.as_str()), "MCP {k}");
                    }
                }
            }
        }
        let stop = chief.call("_acpmux/shutdown", json!({"endAgents": end_agents})).await;
        assert!(stop.get("error").is_none(), "{stop}");
        let exit =
            tokio::time::timeout(Duration::from_secs(30), child.wait()).await.unwrap().unwrap();
        assert!(exit.success(), "{exit}");
        if !allowed {
            assert!(
                set["error"]["message"]
                    .as_str()
                    .is_some_and(|s| s.contains("ACPMUX_CHIEF_MUX_HOME")),
                "{set}"
            );
            continue;
        }
        assert!(set.get("error").is_none(), "explicit={explicit} {set}");
        assert_eq!(
            get["result"]["env"]["CODEX_HOME"],
            mux.join("optchat/turn-codex").display().to_string()
        );
    }
}

#[path = "chief_ownership.rs"]
mod ownership;

#[tokio::test]
async fn a_restart_keeps_the_private_chiefs_codex_home() {
    restarted_codex("ach", false, true).await;
}

#[tokio::test]
async fn a_restart_keeps_the_nightly_chiefs_codex_home() {
    restarted_codex("acn", true, true).await;
}

#[tokio::test]
async fn a_restart_keeps_the_cli_started_chiefs_owner_and_app_links() {
    restarted_codex("aco", true, false).await;
}

/// One acpmux per Chief home (hq-6d 2026-10-14): the Chiefs the daemon's
/// supervisor starts live in `<Chief home>/c/<id tail>` and share the Chief
/// home's acpmux. A built-in codex preset of such a Chief gets that Chief's
/// own codex homes, never the default Chief's (two Chiefs never share a
/// codex history); the default Chief's id keeps the Chief home.
#[tokio::test]
async fn each_chief_of_the_chief_home_gets_its_own_codex_homes() {
    let d = Daemon::start("shared");
    let mux = d.dir.join("mux");
    let scout = mux.join("c").join("aaaa1111");
    std::fs::create_dir_all(&scout).unwrap();
    let mut chief = Rpc::connect(&d.socket).await;
    for (home, root) in [(&scout, &scout), (&mux, &mux)] {
        let id = home_id(home);
        let turn = format!("optchat-chief-codex-{id}");
        let r = chief
            .call("_acpmux/presets", json!({"name": turn, "set": {"harness": "fcodex"}}))
            .await;
        assert!(r.get("error").is_none(), "{r}");
        let env = stored_env(&mut chief, &turn).await;
        assert_eq!(
            env["CODEX_HOME"],
            root.join("optchat/turn-codex").display().to_string(),
            "{turn}: {env}"
        );
        // Its turns and subagents act as that Chief, whoever started the daemon.
        assert_eq!(env["MUX_HOME"], home.display().to_string(), "{turn}: {env}");
        let sub = format!("optchat-sub-{id}");
        let r = chief
            .call("_acpmux/presets", json!({"name": sub, "set": {"harness": "fclaude"}}))
            .await;
        assert!(r.get("error").is_none(), "{r}");
        assert_eq!(
            stored_env(&mut chief, &sub).await["MUX_HOME"],
            home.display().to_string(),
            "{sub}"
        );
        let slot = format!("optchat-compact-{id}-slot-1");
        let r = chief
            .call("_acpmux/presets", json!({"name": slot, "set": {"harness": "fcodex"}}))
            .await;
        assert!(r.get("error").is_none(), "{r}");
        let env = stored_env(&mut chief, &slot).await;
        assert_eq!(
            env["CODEX_HOME"],
            root.join("optchat/compactor-codex/slot-1").display().to_string(),
            "{slot}: {env}"
        );
    }
}

/// The Chief credential of whoever started the Chief home's acpmux (the
/// default Chief's host starts it with its own `MUX_AGENT_TOKEN_FILE` and
/// participant) reaches no session: another Chief's turn or subagent, and the
/// person's own chat, cannot bind as the default Chief (`agent_mux`). Each
/// Chief's sessions get only their own Chief's home.
#[tokio::test]
async fn no_session_gets_the_credential_of_the_chief_that_started_the_daemon() {
    let d = Daemon::start_with(
        "cred",
        &[("MUX_AGENT_TOKEN_FILE", "mux/agent-token"), ("OPTCHAT_CHIEF_PARTICIPANT", "agent_mux")],
    );
    let scout = d.dir.join("mux").join("c").join("bbbb2222");
    std::fs::create_dir_all(&scout).unwrap();
    let id = home_id(&scout);
    let mut chief = Rpc::connect(&d.socket).await;
    for preset in [Some(format!("optchat-chief-{id}")), Some(format!("optchat-sub-{id}")), None] {
        let mut params = json!({"cwd": std::env::temp_dir(), "mcpServers": []});
        if let Some(name) = &preset {
            let r = chief
                .call("_acpmux/presets", json!({"name": name, "set": {"harness": "fclaude"}}))
                .await;
            assert!(r.get("error").is_none(), "{r}");
            params["_meta"] = json!({"acpmux": {"preset": name}});
        }
        let r = chief.call("session/new", params).await;
        assert!(r.get("error").is_none(), "{preset:?}: {r}");
        let session = r["result"]["sessionId"].as_str().unwrap().to_owned();
        for key in ["MUX_AGENT_TOKEN_FILE", "OPTCHAT_CHIEF_PARTICIPANT"] {
            assert_eq!(
                chief.prompt_text(&session, &format!("env: {key}")).await,
                format!("{key}="),
                "{preset:?}: the session got the starting Chief's {key}"
            );
        }
        if preset.is_some() {
            assert_eq!(
                chief.prompt_text(&session, "env: MUX_HOME").await,
                format!("MUX_HOME={}", scout.display()),
                "{preset:?}: the session acts as its own Chief"
            );
        }
    }
}

/// A built-in preset whose home id names no Chief of the daemon's Chief
/// home (neither the Chief home nor one of its `c/<id>` Chiefs) is refused,
/// for every role and family: it never falls back to the default Chief's
/// homes (hq-6d 2026-10-14, fail closed).
#[tokio::test]
async fn a_built_in_preset_of_an_unknown_chief_is_refused() {
    let d = Daemon::start("unknown");
    std::fs::create_dir_all(d.dir.join("mux").join("c").join("aaaa1111")).unwrap();
    let mut chief = Rpc::connect(&d.socket).await;
    for (name, harness) in [
        ("optchat-chief-0badc0de", "fclaude"),
        ("optchat-chief-codex-0badc0de", "fcodex"),
        ("optchat-chief-other-0badc0de", "fgemini"),
        ("optchat-compact-0badc0de-slot-1", "fclaude"),
        ("optchat-compact-0badc0de-slot-2", "fcodex"),
        ("optchat-sub-0badc0de", "fclaude"),
        ("optchat-sub-0badc0de-codex", "fcodex"),
        ("optchat-sub-0badc0de-other", "fgemini"),
    ] {
        let r =
            chief.call("_acpmux/presets", json!({"name": name, "set": {"harness": harness}})).await;
        let message = r["error"]["message"].as_str().unwrap_or_default();
        assert!(message.contains("0badc0de is not a Chief"), "{name}: {r}");
        let r = chief.call("_acpmux/presets", json!({"name": name})).await;
        assert!(r.get("error").is_some(), "{name} was stored: {r}");
    }
}

/// A Chief turn gets cmux with its folded acpmux coordinator tools:
/// the computer use, secret and session offer servers stay out of its
/// session. In the app their tool names and
/// instructions came after the turn's cache mark, 2,905 uncached tokens per
/// turn and about 70% read from the cache; a turn reaches that work through
/// subagents, which keep every server.
#[tokio::test]
async fn a_chief_turn_gets_cmux_and_folded_acpmux_tools() {
    let d = Daemon::start_env(
        "tools",
        &[("CMUX_AGENT_TOOLS_BIN_DIR", "tools")],
        // Every server a subagent can get, each switched on: secrets, session offers, the forum
        // (since #59718 only in a team or forum chat) and hosted MCP (on by default since #71548).
        &[
            ("ACPMUX_SECRET_TOOLS", "1"),
            ("ACPMUX_OFFER_TOOLS", "1"),
            ("ACPMUX_FORUM_TOOLS", "1"),
            ("CMUX_HOSTED_MCP", "1"),
        ],
    );
    let tools = d.dir.join("tools");
    std::fs::create_dir_all(&tools).unwrap();
    // The Chief's own codex (`<Chief home>/optchat/codex/bin/codex`), which its codex turn preset
    // names as CODEX_PATH. It answers `codex mcp get cmux --json` as Codex does for a CODEX_HOME
    // with no `cmux` server. Without it the turn's answer came from whatever codex the host had
    // in /opt/homebrew/bin or /usr/local/bin, so the codex row passed only on such a Mac.
    let chief_codex = d.dir.join("mux/optchat/codex/bin");
    std::fs::create_dir_all(&chief_codex).unwrap();
    {
        use std::os::unix::fs::PermissionsExt;
        let path = tools.join("cmux");
        std::fs::write(&path, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        let path = chief_codex.join("codex");
        std::fs::write(
            &path,
            "#!/bin/sh\ncase \"$*\" in *\"mcp get cmux\"*) \
             echo \"Error: No MCP server named 'cmux' found.\" >&2; exit 1;; esac\nexit 0\n",
        )
        .unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let id = home_id(&d.dir.join("mux"));
    let mut chief = Rpc::connect(&d.socket).await;
    let servers = |text: String| -> Vec<String> {
        // The servers, then (with a "+") those the cmux server runs behind
        // its code mode (CMUX_MCP_UPSTREAMS).
        let list: Value = serde_json::from_str(&text).unwrap();
        let list = list.as_array().unwrap_or_else(|| panic!("mcpServers is a list: {text}"));
        let mut names: Vec<String> =
            list.iter().filter_map(|s| s["name"].as_str().map(str::to_owned)).collect();
        for server in list {
            let env = server["env"].as_array().cloned().unwrap_or_default();
            let Some(upstreams) = env.iter().find(|e| e["name"] == "CMUX_MCP_UPSTREAMS") else {
                continue;
            };
            let upstreams: Value =
                serde_json::from_str(upstreams["value"].as_str().unwrap()).unwrap();
            for upstream in upstreams.as_array().unwrap() {
                names.push(format!("+{}", upstream["name"].as_str().unwrap()));
            }
        }
        names
    };
    for (preset, want) in [
        (Some(format!("optchat-chief-{id}")), vec!["cmux", "+acpmux"]),
        (Some(format!("optchat-chief-codex-{id}")), vec!["cmux", "+acpmux"]),
        (
            Some(format!("optchat-sub-{id}")),
            vec![
                "cmux",
                "+cmux-computer-use",
                "+cmux-secrets",
                "+cmux-sessions",
                "+cmux-subsessions",
                "+cmux-forum",
                "+acpmux",
                "+cmux-hosted",
            ],
        ),
        (
            None,
            vec![
                "cmux",
                "+cmux-computer-use",
                "+cmux-secrets",
                "+cmux-sessions",
                "+cmux-subsessions",
                "+cmux-forum",
                "+acpmux",
                "+cmux-hosted",
            ],
        ),
    ] {
        let mut params = json!({"cwd": std::env::temp_dir(), "mcpServers": []});
        if let Some(name) = &preset {
            let harness = if name.contains("-codex-") { "fcodex" } else { "fclaude" };
            let r = chief
                .call("_acpmux/presets", json!({"name": name, "set": {"harness": harness}}))
                .await;
            assert!(r.get("error").is_none(), "{r}");
            params["_meta"] = json!({"acpmux": {"preset": name}});
        }
        let r = chief.call("session/new", params).await;
        assert!(r.get("error").is_none(), "{preset:?}: {r}");
        let session = r["result"]["sessionId"].as_str().unwrap().to_owned();
        let text = chief.prompt_text(&session, "mcp").await;
        assert_eq!(servers(text.clone()), want, "{preset:?}");
        // A Chief turn's cmux server gets the Chief's tool list (it lists
        // only those and refuses `cmux_exec`); a subagent or plain session
        // gets code mode.
        let list: Value = serde_json::from_str(&text).unwrap();
        let cmux = list.as_array().unwrap().iter().find(|s| s["name"] == "cmux").unwrap();
        let scoped = cmux["env"].to_string().contains("agents_wait,render");
        let turn = preset.as_deref().is_some_and(|name| name.starts_with("optchat-chief-"));
        assert_eq!(scoped, turn, "{preset:?}: {cmux}");
        if turn {
            let allowed = cmux["env"]
                .as_array()
                .unwrap()
                .iter()
                .find(|entry| entry["name"] == "CMUX_MCP_TOOLS")
                .unwrap();
            let names: Vec<_> = allowed["value"].as_str().unwrap().split(',').collect();
            assert_eq!(names, acpmux::agent_tools::CHIEF_TURN_TOOLS.split(',').collect::<Vec<_>>());
            for tool in [
                "send",
                "send_status",
                "ls",
                "last",
                "info",
                "inbox_read",
                "inbox_reply",
                "watch_add",
                "watch_ls",
                "watch_rm",
            ] {
                assert!(names.contains(&format!("acpmux_{tool}").as_str()), "{names:?}");
            }
            assert!(!names.iter().any(|name| name.starts_with("acpmux_bg_")));
        }
    }
}

/// An open-source brain (Hermes, OpenClaw: chief-cohesion OSS-LOCAL-BRAINS.md) runs a Chief turn
/// from the Chief's own home for it (`HERMES_HOME` = `<Chief home>/optchat/brains/hermes`), never
/// the person's `~/.hermes`, and gets no Claude Code settings. A daemon says it defines these
/// presets in `initialize`, so a Chief never puts a turn on a brain through an older daemon.
#[tokio::test]
async fn a_brain_turn_runs_from_the_chiefs_own_brain_home() {
    let d = Daemon::start("brain");
    let mux = d.dir.join("mux");
    let mut chief = Rpc::connect(&d.socket).await;
    let init = chief.call("initialize", json!({"protocolVersion": 1})).await;
    let features = init.pointer("/result/_meta/acpmux/features").cloned().unwrap_or_default();
    assert!(
        features.as_array().is_some_and(|f| f.iter().any(|v| v == "chiefBrainPresets")),
        "{init}"
    );
    let turn = format!("optchat-chief-hermes-{}", home_id(&mux));
    let r =
        chief.call("_acpmux/presets", json!({"name": turn, "set": {"harness": "fhermes"}})).await;
    assert!(r.get("error").is_none(), "{r}");
    let env = stored_env(&mut chief, &turn).await;
    assert_eq!(
        env["HERMES_HOME"],
        mux.join("optchat/brains/hermes").display().to_string(),
        "{env}"
    );
    assert_eq!(env["MUX_HOME"], mux.display().to_string(), "{env}");
    // Its own gateway rendezvous, never the user's own Hermes gateway (optchat-chief runs the
    // gateway on the same dir).
    assert_eq!(
        env["HERMES_GATEWAY_LOCK_DIR"],
        mux.join("optchat/brains/hermes/gateway-locks").display().to_string(),
        "{env}"
    );
    assert!(env.get("CLAUDE_CODE_DISABLE_CLAUDE_MDS").is_none(), "{env}");
    // No key of the person's reaches the brain: its models go through the Chief's gateway.
    assert_eq!(env["OPENROUTER_API_KEY"], "", "{env}");
    assert_eq!(env["ANTHROPIC_API_KEY"], "", "{env}");
    assert!(env.get("CODEX_HOME").is_none(), "{env}");
    // The subagent preset of a Chief whose subagents run on Hermes gets the same home.
    let sub = format!("optchat-sub-{}", home_id(&mux));
    let r =
        chief.call("_acpmux/presets", json!({"name": sub, "set": {"harness": "fhermes"}})).await;
    assert!(r.get("error").is_none(), "{r}");
    assert_eq!(
        stored_env(&mut chief, &sub).await["HERMES_HOME"],
        mux.join("optchat/brains/hermes").display().to_string()
    );
}

/// Non-Claude, non-Codex harnesses (Gemini, OpenCode, Antigravity, Pi, ...)
/// get `optchat-chief-other-<id>` for turns and `optchat-sub-<id>-other` for
/// subagents: their Chief's `MUX_HOME` and scoped Chief tools, with no
/// Claude-only, Codex-only, or open-source-brain env vars, and no blanked
/// provider API keys.
#[tokio::test]
async fn non_claude_non_codex_built_in_presets_work_for_turns_and_subagents() {
    let d = Daemon::start("other");
    let mux = d.dir.join("mux");
    let id = home_id(&mux);
    let mut chief = Rpc::connect(&d.socket).await;

    let turn = format!("optchat-chief-other-{id}");
    let r =
        chief.call("_acpmux/presets", json!({"name": turn, "set": {"harness": "fgemini"}})).await;
    assert!(r.get("error").is_none(), "{r}");
    let env = stored_env(&mut chief, &turn).await;
    assert_eq!(env["MUX_HOME"], mux.display().to_string(), "{env}");
    assert_eq!(env["ACPMUX_AGENT_TOOL_SERVERS"], "cmux,acpmux", "{env}");
    assert_eq!(env["CMUX_MCP_TOOLS"], acpmux::agent_tools::CHIEF_TURN_TOOLS, "{env}");
    for absent in [
        "CLAUDE_CODE_DISABLE_AUTO_MEMORY",
        "CLAUDE_CODE_DISABLE_CLAUDE_MDS",
        "CLAUDE_CODE_AUTO_MODE_SERVER",
        "DISABLE_AUTOUPDATER",
        "SUBROUTER_SESSION_KEY",
        "SUBROUTER_SESSION_HEADER",
        "CODEX_HOME",
        "CODEX_PROMPT_CACHE_KEY",
        "HERMES_HOME",
        "GEMINI_API_KEY",
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
    ] {
        assert!(env.get(absent).is_none(), "{absent} must not be set on {turn}: {env}");
    }

    // Both Gemini and another non-Claude harness (OpenCode) can start turns on the preset.
    for harness in ["fgemini", "fopencode"] {
        let r = chief
            .call(
                "session/new",
                json!({
                    "cwd": std::env::temp_dir(),
                    "mcpServers": [],
                    "_meta": {"acpmux": {"harness": harness, "preset": turn}},
                }),
            )
            .await;
        assert!(r.get("error").is_none(), "{harness}: {r}");
        let session = r["result"]["sessionId"].as_str().unwrap().to_owned();
        assert_eq!(
            chief.prompt_text(&session, "env: MUX_HOME").await,
            format!("MUX_HOME={}", mux.display()),
            "{harness}"
        );
    }

    // Subagent preset for other families carries pinned cmux env and OPTCHAT_SUBAGENT,
    // without Claude-only or Codex-only env.
    let sub = format!("optchat-sub-{id}-other");
    let r =
        chief.call("_acpmux/presets", json!({"name": sub, "set": {"harness": "fgemini"}})).await;
    assert!(r.get("error").is_none(), "{r}");
    let env = stored_env(&mut chief, &sub).await;
    assert_eq!(env["MUX_HOME"], mux.display().to_string(), "{env}");
    assert_eq!(env["OPTCHAT_SUBAGENT"], "1", "{env}");
    assert_eq!(env["CMUX_TUI_SOCKET"], "/tmp/brain-daemon.sock", "{env}");
    assert!(env.get("CLAUDE_CODE_AUTO_MODE_SERVER").is_none(), "{env}");
    assert!(env.get("SUBROUTER_SESSION_KEY").is_none(), "{env}");
    assert!(env.get("CODEX_PROMPT_CACHE_KEY").is_none(), "{env}");
    assert!(
        acpmux::config::chief_builtins::parse(&sub).is_some_and(|b| b.is_subagent()),
        "{sub} must be recognized as a subagent preset"
    );
}

/// A harness still carries the authorization and URL of the daemon
/// that registered it. On upgrade the replacement may have only the
/// static CLI next to it. Exercise the real HTTP gateway, not just the
/// environment assembled for a freshly started chat.
#[tokio::test]
async fn a_chief_gateway_upgrades_a_kept_launch_with_a_static_replacement_cli() {
    use acpmux::mcp_gateway::{self, Launch};
    use std::os::unix::fs::PermissionsExt;
    use tokio::io::AsyncReadExt;
    let dir = cmux_unix_socket::short_test_dir("agw");
    let user = dir.path().canonicalize().unwrap();
    let mux = user.join("chief");
    let home = mux.join("acpmux");
    let socket = home.join("acpmux.sock");
    let tools = user.join("replacement");
    for folder in [&home, &tools, &mux.join("optchat"), &mux.join("state")] {
        std::fs::create_dir_all(folder).unwrap();
        std::fs::set_permissions(folder, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let cli = user.join("cmux");
    let sibling = tools.join("cmux");
    std::fs::write(&sibling, "#!/bin/sh\nexit 2\n").unwrap();
    std::fs::write(&cli,r#"#!/usr/bin/env python3
import json, os, sys
if sys.argv[1:]==["help","mcp"]: sys.exit(0)
args=sys.argv[1:]
control=None
if args[:1]==["--app-socket"]:
    control=args[1]
    args=args[2:]
if args!=["mcp","serve"]: sys.exit(2)
# The older CLI substitutes its bundle's control socket for a
# missing Chief app link unless an explicit --app-socket was given.
resolved=control or (os.environ["CMUX_SOCKET_PATH"] if os.path.exists(os.environ["CMUX_SOCKET_PATH"]) else "/other/nightly.sock")
import pathlib, threading, time
root=pathlib.Path(sys.argv[0]).parent
def slow(m, marker):
    (root/marker).touch()
    for _ in range(1500):
        if (root/"resume").exists():
            print(json.dumps({"jsonrpc":"2.0","id":m["id"],"result":{"content":[{"type":"text","text":marker}]}}),flush=True)
            return
        time.sleep(0.01)
for line in sys.stdin:
    m=json.loads(line)
    marker=m.get("params",{}).get("arguments",{}).get("hold")
    if marker:
        threading.Thread(target=slow,args=(m,marker),daemon=True).start()
        continue
    if "id" not in m: continue
    if m["method"]=="initialize":
        out={"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"kept","version":"0"}}
    else:
        values={k:os.getenv(k) for k in ["CMUX_TUI_SOCKET","CMUX_SOCKET_PATH","ACPMUX_SOCKET","CMUX_CHIEF_OWNER_SOCKET","CMUX_MCP_TOOLS","CMUX_BIN"]}
        values["resolved"]=resolved
        values["browser"]=os.getenv("CMUX_BROWSER_HOST_SOCKET") or "/other/browser-host.sock"
        out={"content":[{"type":"text","text":json.dumps(values)}]}
    print(json.dumps({"jsonrpc":"2.0","id":m["id"],"result":out}),flush=True)
"#).unwrap();
    for p in [&cli, &sibling] {
        std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let cfg = json!({"harnesses":{"fcodex":{"argv":["python3",FAKE],"family":"codex"}},"defaultHarness":"fcodex","store":{"mode":"local"}});
    std::fs::write(home.join("config.json"), cfg.to_string()).unwrap();
    let config: acpmux::config::Config = serde_json::from_value(cfg).unwrap();
    let session = "chat-pre-upgrade";
    let meta: acpmux::store::SessionMeta = serde_json::from_value(json!({
        "schema":acpmux::store::META_SCHEMA,"id":session,"name":session,"harness":"fcodex",
        "cwd":user,"status":"idle","createdAt":1,"updatedAt":1,
        "preset":format!("optchat-chief-codex-{}",home_id(&mux)),"sessionEnv":{"MUX_HOME":mux}
    }))
    .unwrap();
    acpmux::store::open(&config.store, &home).unwrap().save(&meta).unwrap();
    acpmux::store::catch_up_journal(&config.store, &home).unwrap();
    // Write the old daemon's launch and its own test-only listener
    // record. Binding an in-process gateway would retain a duplicate
    // handover fd in this test process for the life of the test.
    let launch = Launch {
        command: cli.clone(),
        args: vec!["mcp".into(), "serve".into()],
        cwd: Some(user.clone()),
        env: vec![
            ("CMUX_MCP_TOOLS".into(), "pr_state".into()),
            ("CMUX_TUI_SOCKET".into(), "/other/daemon".into()),
        ],
    };
    let file = mcp_gateway::launch_path(&home, session);
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    std::fs::write(file, json!({"launch":launch}).to_string()).unwrap();
    let port = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap().local_addr().unwrap().port();
    let mut key = [0u8; 32];
    getrandom::fill(&mut key).unwrap();
    let hex = |bytes: &[u8]| bytes.iter().map(|v| format!("{v:02x}")).collect::<String>();
    std::fs::write(
        home.join("run/mcp-gateway.json"),
        json!({"key":hex(&key),"port":port,"earlier":[]}).to_string(),
    )
    .unwrap();
    let mac = ring::hmac::Key::new(ring::hmac::HMAC_SHA256, &key);
    let authorization =
        format!("Bearer {}", hex(ring::hmac::sign(&mac, session.as_bytes()).as_ref()));
    let mut cmd = daemon_env::command(&user, daemon_env::Agents::StandIn, &[]);
    cmd.args(["daemon", "run", "--ready-fd", "1", "--log", "warn"])
        .env("HOME", &user)
        .env("ACPMUX_HOME", &home)
        .env("ACPMUX_SOCKET", &socket)
        .env("ACPMUX_CHIEF_MUX_HOME", &mux)
        .env("CMUX_AGENT_TOOLS_BIN_DIR", &tools)
        .env("CMUX_SOCKET_PATH", user.join("direct.sock"))
        .env_remove("CMUX_APP_DAEMON_SOCKET")
        .env_remove("CMUX_CHIEF_OWNER_SOCKET")
        .env_remove("CMUX_TUI_SOCKET")
        .env_remove("CMUX_MUX_SOCKET")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::inherit());
    let mut child = tokio::process::Command::from(cmd).kill_on_drop(true).spawn().unwrap();
    let mut stdout = tokio::io::BufReader::new(child.stdout.take().unwrap()).lines();
    tokio::time::timeout(Duration::from_secs(30), async {
        while let Some(line) = stdout.next_line().await.unwrap() {
            if serde_json::from_str::<Value>(&line).is_ok_and(|v| v["ready"] == true) {
                return;
            }
        }
        panic!("no gateway daemon")
    })
    .await
    .unwrap();
    let mut pending = vec![];
    for (id, method, params) in [
        (
            1,
            "initialize",
            json!({"protocolVersion":"2025-06-18","clientInfo":{"name":"old","version":"0"},"capabilities":{}}),
        ),
        (2, "tools/call", json!({"name":"pr_state","arguments":{}})),
        (3, "tools/call", json!({"name":"pr_state","arguments":{}})),
    ] {
        if id == 3 {
            // Two calls are accepted but neither has an answer yet.
            // The next request needs the new route. The two old ones
            // must still get their own replies, for JSON and SSE.
            for (n, marker, accept) in
                [(4, "json", "application/json"), (5, "events", "text/event-stream")]
            {
                let mut stream = tokio::net::TcpStream::connect(("127.0.0.1", port)).await.unwrap();
                let body = json!({"id":n,"jsonrpc":"2.0","method":"tools/call","params":{"name":"pr_state","arguments":{"hold":marker},"_meta":{"progressToken":marker}}}).to_string();
                stream.write_all(format!("POST /mcp/{session} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: {}\r\nContent-Type: application/json\r\nAccept: {accept}\r\nContent-Length: {}\r\n\r\n{body}",authorization,body.len()).as_bytes()).await.unwrap();
                tokio::time::timeout(Duration::from_secs(5), async {
                    while !user.join(marker).exists() {
                        tokio::time::sleep(Duration::from_millis(20)).await;
                    }
                })
                .await
                .unwrap();
                pending.push((n, marker, stream));
            }
            std::os::unix::fs::symlink(
                user.join("reopened.sock"),
                mux.join("state/app-daemon.sock"),
            )
            .unwrap();
        }
        let mut stream = tokio::net::TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        let body = json!({"id":id,"jsonrpc":"2.0","method":method,"params":params}).to_string();
        stream.write_all(format!("POST /mcp/{session} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",authorization,body.len()).as_bytes()).await.unwrap();
        let mut response = String::new();
        tokio::time::timeout(Duration::from_secs(15), stream.read_to_string(&mut response))
            .await
            .unwrap()
            .unwrap();
        let (status, body) = response.split_once("\r\n\r\n").unwrap();
        assert!(status.starts_with("HTTP/1.1 200"), "{response}");
        let result: Value = serde_json::from_str(body).unwrap();
        assert!(result.get("error").is_none(), "{result}");
        if id == 1 {
            assert_eq!(result["result"]["serverInfo"]["name"], "kept");
            continue;
        }
        let env: Value =
            serde_json::from_str(result["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
        assert_eq!(env["CMUX_MCP_TOOLS"], "pr_state");
        assert_eq!(env["CMUX_CHIEF_OWNER_SOCKET"], json!(mux.join("optchat/owner.sock")));
        assert_eq!(env["CMUX_SOCKET_PATH"], json!(mux.join("state/app.sock")));
        assert_eq!(env["resolved"], json!(mux.join("state/app.sock")));
        assert_eq!(
            env["browser"],
            json!(cmux_tui_platform::browser_host_socket::for_daemon(&if id == 3 {
                user.join("reopened.sock")
            } else {
                mux.join("state/app-daemon.sock")
            }))
        );
        assert_eq!(env["CMUX_TUI_SOCKET"], json!(mux.join("state/app-daemon.sock")));
        assert_eq!(env["ACPMUX_SOCKET"], json!(socket));
        assert_eq!(env["CMUX_BIN"], json!(cli));
    }
    std::fs::write(user.join("resume"), "ok").unwrap();
    for (id, marker, mut stream) in pending {
        let mut response = String::new();
        tokio::time::timeout(Duration::from_secs(5), stream.read_to_string(&mut response))
            .await
            .unwrap()
            .unwrap();
        let (_, body) = response.split_once("\r\n\r\n").unwrap();
        let json = if marker == "events" {
            body.lines()
                .find_map(|l| l.strip_prefix("data: "))
                .unwrap_or_else(|| panic!("{response}"))
        } else {
            body
        };
        let result: Value = serde_json::from_str(json).unwrap();
        assert_eq!(result["id"], id);
        assert_eq!(result["result"]["content"][0]["text"], marker, "lost in-flight call: {result}");
    }
    let mut client = Rpc::connect(&socket).await;
    client.call("_acpmux/shutdown", json!({"endAgents":true})).await;
    assert!(
        tokio::time::timeout(Duration::from_secs(20), child.wait())
            .await
            .unwrap()
            .unwrap()
            .success()
    );
}
