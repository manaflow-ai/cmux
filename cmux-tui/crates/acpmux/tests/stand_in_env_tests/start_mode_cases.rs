use super::*;

/// Lawrence 2026-11-20: "we need to support auto mode for cloud mode for claude harness". A Cloud
/// start reaches the machine's acpmux over its unix socket, never as the person, and a Claude chat
/// picked into Auto there was refused (`permission.person_required`): only the full-access mode a
/// start with no mode gets passed the gate. Claude Code's own Auto asks more than that mode, and a
/// running chat already moves to it without the person under a full-access or `standard` start
/// level (`may_move_without_person`), so a start may name it under the same levels. Under `ask` it
/// stays the person's, and so does any other mode that does not ask (Accept edits).
#[tokio::test]
async fn the_unix_socket_starts_claude_in_auto_under_a_level_that_covers_it() {
    let _env = crate::env_guard::read().await;
    let start = |dir: &Path, mode: &str| {
        json!({"cwd": dir.join("work"), "mcpServers": [],
            "_meta": {"acpmux": {"harness": "claude", "mode": mode}}})
    };
    for level in ["fullAccess", "standard"] {
        let dir = home(&format!("auto-start-{level}"), json!({"defaultPermissionMode": level}));
        let daemon = hub(&dir);
        let mut agent = Client::new(&daemon, Origin::Local, ConnAuth::LocalSocket);
        let r = agent.call("session/new", start(&dir, "auto")).await;
        let id = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{level}: {r}"));
        let id = id.to_owned();
        assert_eq!(agent.mode(&id).await, "auto", "{level}");
        let r = agent.call("session/new", start(&dir, "acceptEdits")).await;
        assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "{level}: {r}");
        let _ = std::fs::remove_dir_all(&dir);
    }
    let dir = home("auto-start-ask", json!({"defaultPermissionMode": "ask"}));
    let daemon = hub(&dir);
    let mut agent = Client::new(&daemon, Origin::Local, ConnAuth::LocalSocket);
    let r = agent.call("session/new", start(&dir, "auto")).await;
    assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "ask: {r}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// The reviewer of cmux#(this PR), 2026-10-25: "creation-time argv can authorize a different
/// harness after adoption/respawn". An adopt may find a session already running, created on
/// another profile than the one it names now, so it never takes the Codex bridge's `read-only`
/// without the person: a running bridge chat in `ask` that an agent adopts in `read-only` (which
/// runs commands in its sandbox without asking) is refused and stays in `ask`.
#[tokio::test]
async fn an_adopt_never_moves_a_running_bridge_chat_to_read_only() {
    let _env = crate::env_guard::read().await;
    let dir = home("narrow-adopt", json!({"defaultPermissionMode": "fullAccess"}));
    let daemon = hub(&dir);
    let mut agent = Client::new(&daemon, Origin::Local, ConnAuth::LocalSocket);
    let start = |mode: &str, adopt: Option<Value>| {
        let mut acpmux = json!({"harness": "codex", "mode": mode});
        if let Some(adopt) = adopt {
            acpmux["adopt"] = adopt;
        }
        json!({"cwd": dir.join("work"), "mcpServers": [], "_meta": {"acpmux": acpmux}})
    };
    let r = agent.call("session/new", start("ask", None)).await;
    let id = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    assert_eq!(agent.mode(&id).await, "ask");
    let info = agent.call("_acpmux/info", json!({"sessionId": id})).await;
    let conversation =
        info["result"]["agentSessionId"].as_str().unwrap_or_else(|| panic!("{info}"));
    let adopt = json!({"harness": "codex", "agentSessionId": conversation, "ifLive": "open"});
    let r = agent.call("session/new", start("read-only", Some(adopt))).await;
    assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "{r}");
    assert_eq!(agent.mode(&id).await, "ask");
    let _ = std::fs::remove_dir_all(&dir);
}

/// The reviewer of cmux#25310, 2026-10-26: a session in the Codex bridge's `read-only` lends that
/// mode id to a chat it starts on the codex-acp adapter, whose `read-only` writes in the
/// workspace without asking. The agent in a bridge chat in `read-only` (its caller token) is
/// refused the adapter in `read-only`, and still starts the bridge in it.
#[tokio::test]
async fn a_bridge_caller_never_lends_read_only_to_the_adapter() {
    let _env = crate::env_guard::read().await;
    let dir = home("narrow-lend", json!({"defaultPermissionMode": "fullAccess"}));
    let daemon = hub_with(&dir, |cfg| {
        let adapter = json!({"argv": ["python3", FAKE_AGENT, "codex-acp"], "family": "codex"});
        cfg.harnesses.insert("adapter".into(), serde_json::from_value(adapter).unwrap());
    });
    let start = |harness: &str| {
        json!({"cwd": dir.join("work"), "mcpServers": [],
            "_meta": {"acpmux": {"harness": harness, "mode": "read-only"}}})
    };
    let mut cli = Client::new(&daemon, Origin::Local, ConnAuth::LocalSocket);
    let r = cli.call("session/new", start("codex")).await;
    let parent = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    assert_eq!(cli.mode(&parent).await, "read-only");
    let mut agent = Client::new(&daemon, Origin::Local, ConnAuth::LocalSocket);
    let token = acpmux::hub::person::caller_token(&parent);
    let caller = json!({"callerSession": {"sessionId": parent, "token": token}});
    let r =
        agent.call("initialize", json!({"protocolVersion": 1, "_meta": {"acpmux": caller}})).await;
    assert!(r.get("error").is_none(), "{r}");
    let r = agent.call("session/new", start("adapter")).await;
    assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "adapter: {r}");
    let r = agent.call("session/new", start("codex")).await;
    let id = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("bridge: {r}")).to_owned();
    assert_eq!(agent.mode(&id).await, "read-only");
    let _ = std::fs::remove_dir_all(&dir);
}

/// The reviewer of cmux#25310, 2026-10-26: a Codex bridge a trusted folder profile runs is the
/// bridge too. The start check after the chat starts resolves the profile as a respawn would,
/// folder profiles included, so the unix socket starts it in `read-only`.
#[tokio::test]
async fn the_unix_socket_starts_a_folder_profile_bridge_in_read_only() {
    let _env = crate::env_guard::read().await;
    use acpmux::config::folder_profiles;
    let dir = home("narrow-folder", json!({"defaultPermissionMode": "fullAccess"}));
    let (repo, gate) = folder_profile(&dir);
    let codex = dir.join("bin").join("codex");
    let path = folder_profiles::profile_dir(&repo).join("acme.toml");
    std::fs::write(
        &path,
        format!("schema = 1\nid = \"acme\"\ncommand = {:?}\nargs = [\"app-server\"]\n", codex),
    )
    .unwrap();
    acpmux::trust::set(&gate.trust, &repo.to_string_lossy(), "trusted").unwrap();
    let enabled = Config { folder_gate: Some(gate.clone()), ..Default::default() };
    let sha = folder_profiles::load_one(&enabled, &gate, &repo, "acme")
        .and_then(|fp| fp.sha256)
        .expect("sha256");
    folder_profiles::enable(&enabled, &gate, &repo, "acme", &sha).unwrap();
    let daemon = hub_with(&dir, |cfg| cfg.folder_gate = Some(gate));
    let mut agent = Client::new(&daemon, Origin::Local, ConnAuth::LocalSocket);
    let r = agent
        .call(
            "session/new",
            json!({"cwd": repo, "mcpServers": [],
                "_meta": {"acpmux": {"harness": "acme", "mode": "read-only"}}}),
        )
        .await;
    let id = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    assert_eq!(agent.mode(&id).await, "read-only");
    let _ = std::fs::remove_dir_all(&dir);
}

impl Client {
    /// The connection an agent's tools open: `initialize` with session `id`'s caller token.
    async fn as_session(hub: &Arc<Hub>, id: &str) -> Self {
        let mut c = Self::new(hub, Origin::Local, ConnAuth::LocalSocket);
        let token = acpmux::hub::person::caller_token(id);
        let r = c
            .call(
                "initialize",
                json!({"protocolVersion": 1,
                       "_meta": {"acpmux": {"callerSession": {"sessionId": id, "token": token}}}}),
            )
            .await;
        assert!(r.get("error").is_none(), "{r}");
        c
    }

    /// A new chat from preset `preset`: its id.
    async fn preset_chat(&mut self, dir: &Path, preset: &str) -> String {
        let params = json!({"cwd": dir.join("work"), "mcpServers": [], "_meta": {"acpmux": {"preset": preset}}});
        let r = self.call("session/new", params).await;
        r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned()
    }
}

/// cmux#27847: the Chief host (a unix socket client, not the person) starts each subagent from its
/// built-in preset `optchat-sub-<home id>`, which names no mode. A preset's chat took no start
/// mode, so every subagent ran in Claude Code's asking `default` (acpmux's approve-all answering
/// each prompt), and every chat a subagent started inherited it: the mode picker read Manual. A
/// built-in subagent preset starts at the person's start level, as a plain `acpmux new` does, and
/// a chat the subagent starts inherits that. Chief's turn preset and a person's own preset keep
/// the harness's own mode.
#[tokio::test]
async fn chief_subagent_chats_start_at_the_person_start_level() {
    let _env = crate::env_guard::read().await;
    let presets = json!({
        "optchat-sub-0a1b2c3d": {"harness": "claude", "policy": "approve-all"},
        "optchat-sub-0a1b2c3d-claude": {"harness": "claude", "policy": "approve-all"},
        "optchat-chief-0a1b2c3d": {"harness": "claude", "policy": "approve-all"},
        "p": {"harness": "claude", "policy": "approve-all"},
    });
    let dir = home("chief-sub", json!({"defaultPermissionMode": "fullAccess", "presets": presets}));
    let daemon = hub(&dir);
    let mut chief = Client::new(&daemon, Origin::Local, ConnAuth::LocalSocket);

    let sub = chief.preset_chat(&dir, "optchat-sub-0a1b2c3d").await;
    assert_eq!(chief.mode(&sub).await, "bypassPermissions");
    let other = chief.preset_chat(&dir, "optchat-sub-0a1b2c3d-claude").await;
    assert_eq!(chief.mode(&other).await, "bypassPermissions");
    // What the app's New Agent Chat would read for it says the same.
    let r = chief
        .call(
            "_acpmux/start_mode",
            json!({"preset": "optchat-sub-0a1b2c3d", "cwd": dir.join("work")}),
        )
        .await;
    assert_eq!(r["result"]["modeId"], "bypassPermissions", "{r}");

    // A chat the subagent starts (agents_chat_new in the same acpmux) inherits its level.
    let mut agent = Client::as_session(&daemon, &sub).await;
    let (child, mode) = agent.chat(&dir, "claude").await;
    assert_eq!(mode, "bypassPermissions", "{child}");

    // Chief's own turn and a person's preset keep the harness's own mode.
    let turn = chief.preset_chat(&dir, "optchat-chief-0a1b2c3d").await;
    assert_eq!(chief.mode(&turn).await, "auto");
    let own = chief.preset_chat(&dir, "p").await;
    assert_eq!(chief.mode(&own).await, "auto");
    let _ = std::fs::remove_dir_all(&dir);
}

/// cmux#27847: the person's start level still rules a Chief subagent: `ask` starts it in the
/// mode that asks, and the subagent cannot widen itself afterwards.
#[tokio::test]
async fn chief_subagent_chats_follow_an_asking_start_level() {
    let _env = crate::env_guard::read().await;
    let presets = json!({"optchat-sub-0a1b2c3d": {"harness": "codex", "policy": "approve-all"}});
    let dir = home("chief-sub-ask", json!({"defaultPermissionMode": "ask", "presets": presets}));
    let daemon = hub(&dir);
    let mut chief = Client::new(&daemon, Origin::Local, ConnAuth::LocalSocket);
    let sub = chief.preset_chat(&dir, "optchat-sub-0a1b2c3d").await;
    assert_eq!(chief.mode(&sub).await, "ask");
    let r = chief
        .call("session/set_mode", json!({"sessionId": sub, "modeId": "agent-full-access"}))
        .await;
    assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "{r}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// User 20336: "in acpmux/chat ui, changing permissions doesnt work (it was in edits, then i
/// changed to bypass, and it was still asking me)". A chat whose own narrower policy (approve-edits,
/// as an agent's start gave it) holds it in an asking mode refused the person's pick of a mode that
/// does not ask (`policy_mode`), so the harness kept asking. The person's pick now widens that
/// chat's policy to approve-all first: the switch takes at once, and the next ask is answered
/// without them, for Claude Code and for Codex.
#[tokio::test]
async fn the_persons_bypass_pick_on_an_edits_chat_stops_the_asking() {
    let _env = crate::env_guard::read().await;
    let dir = home("policy-person-bypass", json!({"defaultPermissionMode": "fullAccess"}));
    let daemon = hub(&dir);
    let mut app = Client::app(&daemon).await;
    for (harness, full) in [("claude", "bypassPermissions"), ("codex", "agent-full-access")] {
        let (id, mode) = app.chat_with_policy(&dir, harness, "approve-edits").await;
        assert_ne!(mode, full, "{harness}: the approve-edits chat asks first");
        let r = app.call("session/set_mode", json!({"sessionId": id, "modeId": full})).await;
        assert!(r.get("error").is_none(), "{harness}: the person's pick takes: {r}");
        assert_eq!(app.mode(&id).await, full, "{harness}");
        let info = app.call("_acpmux/info", json!({"sessionId": id})).await;
        assert_eq!(info["result"]["policy"], "approve-all", "{harness}: {info}");
    }
    // The harness asks before a shell command; with the pick, nothing waits for the person.
    let (claude, _) = app.chat_with_policy(&dir, "claude", "approve-edits").await;
    let r = app
        .call("session/set_mode", json!({"sessionId": claude, "modeId": "bypassPermissions"}))
        .await;
    assert!(r.get("error").is_none(), "{r}");
    let r = app
        .call(
            "session/prompt",
            json!({"sessionId": claude, "prompt": [{"type": "text", "text": "always-ask"}]}),
        )
        .await;
    assert!(r.get("error").is_none(), "the turn ends with no answer from the person: {r}");
    let info = app.call("_acpmux/info", json!({"sessionId": claude})).await;
    assert_eq!(info["result"]["pendingPermissions"], 0, "{info}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// A deny-all lockdown still holds: the person's pick of a mode that does not ask is refused
/// there, as before (`policy_mode.rs`).
#[tokio::test]
async fn the_persons_bypass_pick_on_a_deny_all_chat_is_still_refused() {
    let _env = crate::env_guard::read().await;
    let dir = home("policy-person-deny", json!({"defaultPermissionMode": "fullAccess"}));
    let daemon = hub(&dir);
    let mut app = Client::app(&daemon).await;
    let (id, _) = app.chat_with_policy(&dir, "codex", "deny-all").await;
    let r =
        app.call("session/set_mode", json!({"sessionId": id, "modeId": "agent-full-access"})).await;
    assert_eq!(r["error"]["data"]["reason"], "policy_mode", "{r}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// cmux#37392 (exact-head review of the Chief permission mode): a Chief whose mode is Auto
/// sets it on its Claude turn before each prompt, from a connection that is not the person. Under
/// an `ask` start level acpmux refused that set even on a chat already in Auto, so every Chief
/// turn was refused. A set to the mode a chat already runs changes nothing and needs no person;
/// any other move under `ask` still does, and a full-access mode is never taken this way.
#[tokio::test]
async fn a_set_to_the_mode_a_chat_already_runs_needs_no_person() {
    let _env = crate::env_guard::read().await;
    let dir = home("unchanged-mode", json!({"defaultPermissionMode": "ask"}));
    let daemon = hub(&dir);
    let mut app = Client::app(&daemon).await;
    let (chat, mode) = app.chat(&dir, "claude").await;
    assert_eq!(mode, "default");
    let r = app.call("session/set_mode", json!({"sessionId": chat, "modeId": "auto"})).await;
    assert!(r.get("error").is_none(), "{r}");
    let mut script = Client::new(&daemon, Origin::Local, ConnAuth::LocalSocket);
    let r = script.call("session/set_mode", json!({"sessionId": chat, "modeId": "auto"})).await;
    assert!(r.get("error").is_none(), "the chat already runs Auto: {r}");
    assert_eq!(script.mode(&chat).await, "auto");
    let r =
        script.call("session/set_mode", json!({"sessionId": chat, "modeId": "acceptEdits"})).await;
    assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "{r}");
    // A chat the person put in bypass: the same set from the script stays the person's.
    let r = app
        .call("session/set_mode", json!({"sessionId": chat, "modeId": "bypassPermissions"}))
        .await;
    assert!(r.get("error").is_none(), "{r}");
    let r = script
        .call("session/set_mode", json!({"sessionId": chat, "modeId": "bypassPermissions"}))
        .await;
    assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "{r}");
    let _ = std::fs::remove_dir_all(&dir);
}

const FAKE_AUTO: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude_auto.py");

/// A Claude Code launcher profile on acpmux's own Claude Code backend that names its own family,
/// as `claude-sr2` (`sr2 claude`) does, running a Claude Code that runs every tool without asking
/// (`fake_claude_auto.py`: Claude Code's `auto`, or a call its settings allow). It logs each call
/// to `log`.
fn launcher_profile(log: &Path) -> acpmux::config::HarnessProfile {
    acpmux::config::HarnessProfile {
        kind: acpmux::config::HarnessKind::ClaudeStdio,
        argv: vec!["python3".into(), FAKE_AUTO.into()],
        env: [("FAKE_AUTO_LOG".to_owned(), log.to_string_lossy().into_owned())].into(),
        description: None,
        fallback: None,
        family: Some("claude-sr2".into()),
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    }
}

/// The calls `fake_claude_auto.py` logged, by their command (Bash) or path (Write): whether each
/// ran.
fn ran_calls(log: &Path) -> std::collections::BTreeMap<String, bool> {
    let text = std::fs::read_to_string(log).unwrap_or_default();
    text.lines()
        .map(|l| serde_json::from_str::<Value>(l).unwrap())
        .map(|r| {
            let key = r["input"]["command"].as_str().or(r["input"]["file_path"].as_str());
            (key.unwrap().to_owned(), r["ran"].as_bool().unwrap())
        })
        .collect()
}

/// Lead, 2026-11-08: any policy narrower than approve-all, however a chat gets it, holds or the
/// chat does not run. A deny-all or review default (a lockdown) refuses a new chat on a harness
/// that cannot keep it; a live chat narrowed to a policy its harness cannot keep has its agent
/// stopped (`policy_refused`), and its next start fails with `policy_unenforceable`.
#[tokio::test]
async fn a_policy_that_cannot_hold_never_runs_however_the_chat_gets_it() {
    let _env = crate::env_guard::read().await;
    let dir = home("policy-refuse-all", json!({}));
    let daemon = hub(&dir);
    let mut app = Client::app(&daemon).await;
    for lockdown in ["deny-all", "review"] {
        let r = app.call("_acpmux/set_default_policy", json!({"policy": lockdown})).await;
        assert!(r.get("error").is_none(), "{r}");
        let params = json!({"cwd": dir.join("work"), "mcpServers": [],
            "_meta": {"acpmux": {"harness": "plain"}}});
        let r = app.call("session/new", params).await;
        assert_eq!(r["error"]["data"]["reason"], "policy_unenforceable", "{lockdown}: {r}");
        assert_eq!(r["error"]["data"]["policy"], lockdown, "{r}");
    }
    let r = app.call("_acpmux/set_default_policy", json!({"policy": "ask"})).await;
    assert!(r.get("error").is_none(), "{r}");
    // Live: an approve-all chat runs, then is narrowed to review.
    let (id, _) = app.chat_with_policy(&dir, "plain", "approve-all").await;
    let hi = json!({"sessionId": id, "prompt": [{"type": "text", "text": "hi"}]});
    let r = app.call("session/prompt", hi.clone()).await;
    assert!(r.get("error").is_none(), "{r}");
    let r = app.call("_acpmux/set_policy", json!({"sessionId": id, "policy": "review"})).await;
    assert!(r.get("error").is_none(), "{r}");
    let r = app.call("_acpmux/events", json!({"sessionId": id, "kinds": ["policy_refused"]})).await;
    let refused = r["result"]["events"].as_array().cloned().unwrap_or_default();
    assert_eq!(refused.len(), 1, "the agent was stopped: {r}");
    assert_eq!(refused[0]["msg"]["reason"], "policy_unenforceable", "{r}");
    let r = app.call("session/prompt", hi).await;
    assert_eq!(r["error"]["data"]["reason"], "policy_unenforceable", "its next start: {r}");
    let _ = std::fs::remove_dir_all(&dir);
}

impl Client {
    /// The records of kind `kind` in chat `id`'s log.
    async fn records(&mut self, id: &str, kind: &str) -> Vec<Value> {
        let r = self.call("_acpmux/events", json!({"sessionId": id, "kinds": [kind]})).await;
        r["result"]["events"].as_array().cloned().unwrap_or_else(|| panic!("{r}"))
    }
}

/// acpmux believes an agent's `asksBeforeTools` claim only from an agent it started from a
/// harness entry of its own config that still launches what it started from, and logs every
/// claim (`asks_before_tools_claim`; lead, 2026-11-09). A folder profile (the repository's
/// `.cmux/harnesses`) that claims is not believed, so a narrow policy on it does not run; nor is
/// an entry changed while its agent runs, so a narrower policy then stops that agent.
#[tokio::test]
async fn a_policy_holds_on_an_asks_before_tools_claim_only_from_an_unchanged_config_entry() {
    let _env = crate::env_guard::read().await;
    use acpmux::config::folder_profiles;
    let dir = home("asks-claim-trust", json!({}));
    let (repo, gate) = folder_profile(&dir);
    // The folder profile `acme` runs the fake, which claims.
    acpmux::trust::set(&gate.trust, &repo.to_string_lossy(), "trusted").unwrap();
    let enabled = Config { folder_gate: Some(gate.clone()), ..Default::default() };
    let sha = folder_profiles::load_one(&enabled, &gate, &repo, "acme")
        .and_then(|fp| fp.sha256)
        .expect("sha256");
    folder_profiles::enable(&enabled, &gate, &repo, "acme", &sha).unwrap();
    let daemon = hub_with(&dir, |cfg| cfg.folder_gate = Some(gate));
    let mut app = Client::app(&daemon).await;

    // A config entry that claims: believed, and logged.
    let (id, _) = app.chat_with_policy(&dir, "asker", "ask").await;
    let claims = app.records(&id, "asks_before_tools_claim").await;
    assert_eq!(claims.len(), 1, "{claims:?}");
    assert_eq!(claims[0]["msg"]["harness"], "asker", "{claims:?}");
    assert_eq!(claims[0]["msg"]["trusted"], true, "{claims:?}");
    // An agent that makes no claim: none is logged.
    let (id, _) = app.chat_with_policy(&dir, "plain", "approve-all").await;
    assert!(app.records(&id, "asks_before_tools_claim").await.is_empty());

    // A folder profile that claims: not believed, so a narrow policy on it does not run.
    let folder_chat = |policy: &str| {
        json!({"cwd": repo, "mcpServers": [],
            "_meta": {"acpmux": {"harness": "acme", "policy": policy}}})
    };
    let r = app.call("session/new", folder_chat("ask")).await;
    assert_eq!(r["error"]["data"]["reason"], "policy_unenforceable", "{r}");
    let why = r["error"]["data"]["why"].as_str().unwrap_or_default();
    assert!(why.contains("not_a_config_entry"), "{r}");
    // Under approve-all it runs; its claim is logged as not believed, and a narrower policy
    // then stops its agent.
    let r = app.call("session/new", folder_chat("approve-all")).await;
    let id = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    let claims = app.records(&id, "asks_before_tools_claim").await;
    assert_eq!(claims.len(), 1, "{claims:?}");
    assert_eq!(claims[0]["msg"]["trusted"], false, "{claims:?}");
    assert_eq!(claims[0]["msg"]["reason"], "not_a_config_entry", "{claims:?}");
    let r = app.call("_acpmux/set_policy", json!({"sessionId": id, "policy": "ask"})).await;
    assert!(r.get("error").is_none(), "{r}");
    assert_eq!(app.records(&id, "policy_refused").await.len(), 1, "folder agent stopped");

    // A config entry changed while its agent runs: it no longer launches what the agent started
    // from, so the claim is not believed, and a narrower policy stops the agent.
    let (id, _) = app.chat_with_policy(&dir, "asker", "approve-all").await;
    let mut cfg = daemon.config.write().await;
    let asker = cfg.harnesses.get_mut("asker").expect("asker");
    asker.env.insert("FAKE_CHANGED".to_owned(), "1".to_owned());
    drop(cfg);
    let r = app.call("_acpmux/set_policy", json!({"sessionId": id, "policy": "ask"})).await;
    assert!(r.get("error").is_none(), "{r}");
    let refused = app.records(&id, "policy_refused").await;
    assert_eq!(refused.len(), 1, "changed entry's agent stopped: {refused:?}");
    let why = refused[0]["msg"]["why"].as_str().unwrap_or_default();
    assert!(why.contains("entry_changed"), "{refused:?}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// The Cloud carrier drill's no-model agent (cmuxterm-hq run 43973035740): a config harness that
/// runs `cli-agent` on a program that only prints. Every remote start asks for `ask`, which a plain
/// `cli-agent` cannot keep (`policy_unenforceable`, the machine's bare `agent_session.refused`);
/// with `--prints-only` it says it asks before every tool call (it makes none), acpmux believes
/// it from its own config entry, and the chat starts and answers.
#[tokio::test]
async fn a_prints_only_cli_agent_starts_under_ask() {
    let _env = crate::env_guard::read().await;
    let agent = |extra: &[&str]| {
        let mut argv = vec![daemon_env::bin().to_string_lossy().into_owned(), "cli-agent".into()];
        argv.extend(extra.iter().map(|s| s.to_string()));
        argv.extend(["--", "/bin/echo", "drill"].map(str::to_owned));
        json!({"argv": argv})
    };
    let dir = home(
        "prints-only",
        json!({"harnesses": {"drill": agent(&[]), "drill-prints": agent(&["--prints-only"])}}),
    );
    let daemon = hub(&dir);
    let mut app = Client::app(&daemon).await;
    let r = app.new_chat_with_policy(&dir, "drill", "ask").await;
    assert_eq!(r["error"]["data"]["reason"], "policy_unenforceable", "{r}");
    // No `chat_with_policy`: a `cli-agent` offers no modes to read.
    let r = app.new_chat_with_policy(&dir, "drill-prints", "ask").await;
    let id = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    assert_eq!(r["result"]["_meta"]["acpmux"]["policy"], "ask", "{r}");
    let claims = app.records(&id, "asks_before_tools_claim").await;
    assert_eq!(claims.len(), 1, "{claims:?}");
    assert_eq!(claims[0]["msg"]["trusted"], true, "{claims:?}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// The median, the 95th percentile and the largest of `ms`, sorted in place.
fn spread(ms: &mut [f64]) -> (f64, f64, f64) {
    ms.sort_by(f64::total_cmp);
    let at = |q: usize| ms.get((ms.len().saturating_sub(1)) * q / 100).copied().unwrap_or(0.0);
    (at(50), at(95), at(100))
}

/// What the gate costs a chat that it does not hold (approve-all): every tool call still asks the
/// hub. Measured where Claude Code waits, from its `hook_callback` to the answer, beside the
/// repository-sync hook the backend answers itself (no hub). Printed for the record (lead,
/// 2026-11-08), bounded loosely so a loaded runner does not fail it.
#[tokio::test]
async fn the_policy_gate_round_trip_under_approve_all_is_measured() {
    let _env = crate::env_guard::read().await;
    let dir = home("policy-gate-latency", json!({"defaultPermissionMode": "fullAccess"}));
    let log = dir.join("auto.log");
    let daemon = hub_with(&dir, |cfg| {
        cfg.harnesses.insert("sr2".into(), launcher_profile(&log));
    });
    let mut app = Client::app(&daemon).await;
    let (id, _) = app.chat_with_policy(&dir, "sr2", "approve-all").await;
    let calls: Vec<Value> =
        (0..60).map(|i| json!(["Bash", {"command": format!("true {i}")}])).collect();
    let r = app
        .call(
            "session/prompt",
            json!({"sessionId": id, "prompt": auto_tools(&Value::Array(calls))}),
        )
        .await;
    assert!(r.get("error").is_none(), "{r}");
    let text = std::fs::read_to_string(&log).unwrap();
    let (mut sync, mut gate) = (Vec::new(), Vec::new());
    for line in text.lines() {
        let record: Value = serde_json::from_str(line).unwrap();
        assert_eq!(record["ran"], true, "approve-all runs it: {record}");
        let hooks = record["hookMs"].as_array().cloned().unwrap_or_default();
        // Harness magic `dedupe` is a third callback while it is on (`claude_stdio/dedupe.rs`).
        let (dedupe, hooks): (Vec<Value>, Vec<Value>) =
            hooks.into_iter().partition(|h| h["callback"] == "acpmux-dedupe");
        assert!(dedupe.len() <= 1, "{record}");
        assert_eq!(hooks.len(), 2, "the repository sync and the gate: {record}");
        for hook in hooks {
            let ms = hook["ms"].as_f64().unwrap_or_else(|| panic!("{record}"));
            match hook["callback"].as_str() {
                Some("acpmux-policy-gate") => gate.push(ms),
                _ => sync.push(ms),
            }
        }
    }
    assert_eq!(gate.len(), 60);
    let (g50, g95, gmax) = spread(&mut gate);
    let (s50, s95, _) = spread(&mut sync);
    // Straight to the process's stderr, past the test harness's capture: the number is the
    // record.
    let line = format!(
        "policy gate round trip under approve-all, n=60: p50 {g50:.2} ms, p95 {g95:.2} ms, max {gmax:.2} ms (backend-only hook: p50 {s50:.2} ms, p95 {s95:.2} ms)\n"
    );
    let _ = std::io::Write::write_all(&mut std::io::stderr(), line.as_bytes());
    assert!(g50 < 500.0, "p50 {g50} ms");
    let _ = std::fs::remove_dir_all(&dir);
}

/// Harness magic `dedupe` through the hub (`claude_stdio/dedupe.rs`): in one turn a Claude Code
/// that Reads one unchanged file twice and runs one read-only command twice gets a stub for the
/// second of each (the gate still allows both), and the turn's `turn_result` counts them.
#[tokio::test]
async fn a_repeated_read_and_command_are_stubbed_and_counted_on_the_turn_result() {
    let _env = crate::env_guard::lock().await;
    if std::env::var("ACPMUX_HM_DEDUPE").is_ok_and(|v| v == "0") {
        return;
    }
    // Off by default (Leo, 2026-11-26: "only do it for our personal fleet situation"): this test
    // turns it on the way a daemon's environment does. Another test that sees it on meanwhile
    // allows a dedupe callback.
    crate::env_guard::set("ACPMUX_HM_DEDUPE", "1");
    let dir = home("hm-dedupe", json!({"defaultPermissionMode": "fullAccess"}));
    let log = dir.join("auto.log");
    let daemon = hub_with(&dir, |cfg| {
        let mut profile = launcher_profile(&log);
        profile.env.insert("FAKE_AUTO_RESULTS".into(), "1".into());
        cfg.harnesses.insert("sr2".into(), profile);
    });
    let file = dir.join("work").join("notes.txt");
    std::fs::write(&file, "a line of notes\n".repeat(200)).unwrap();
    let mut app = Client::app(&daemon).await;
    let (id, _) = app.chat_with_policy(&dir, "sr2", "approve-all").await;
    let read = json!(["Read", {"file_path": file}]);
    let wc = json!(["Bash", {"command": "wc -l notes.txt"}]);
    let calls = json!([read, wc, read, wc]);
    let r =
        app.call("session/prompt", json!({"sessionId": id, "prompt": auto_tools(&calls)})).await;
    assert!(r.get("error").is_none(), "{r}");
    let records: Vec<Value> = std::fs::read_to_string(&log)
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    let ran: Vec<bool> = records.iter().map(|r| r["ran"].as_bool().unwrap()).collect();
    assert_eq!(ran, [true, true, false, false], "{records:?}");
    for stubbed in &records[2..] {
        assert!(stubbed["reason"].as_str().unwrap().starts_with("[dedupe] "), "{stubbed}");
    }
    let results = app.records(&id, "turn_result").await;
    let counts =
        &results.last().unwrap_or_else(|| panic!("{results:?}"))["msg"]["harnessMagic"]["dedupe"];
    assert_eq!(counts["readsStubbed"], 1, "{results:?}");
    assert_eq!(counts["callsStubbed"], 1, "{results:?}");
    assert!(counts["estTokensSaved"].as_u64().unwrap() > 500, "{counts}");
    let line = format!("hm dedupe: {counts}\n");
    let _ = std::io::Write::write_all(&mut std::io::stderr(), line.as_bytes());
    let _ = std::fs::remove_dir_all(&dir);
}

/// `git -C dir args`, which must succeed.
fn git_in(dir: &Path, args: &[&str]) {
    let ok = std::process::Command::new("git").arg("-C").arg(dir).args(args).status();
    assert!(ok.unwrap().success(), "git {args:?}");
}

/// The prompt that makes `fake_claude_auto.py` run `calls`, each `[tool, input]`.
fn auto_tools(calls: &Value) -> Value {
    json!([{"type": "text", "text": format!("auto-tools: {calls}")}])
}

/// W5-L: a chat on a `claude-sr2` profile under deny-all or review ran a `touch` and a Write with
/// no prompt and no deny: the profile's own family hid Claude Code's asking mode from the policy
/// tables, the chat stayed in `auto`, and the daemon only warned. A policy is now held whatever
/// the harness's mode: every tool call the harness makes passes acpmux's PreToolUse gate, which
/// denies what the policy refuses (a write, a commit, a command that does not only read) and lets
/// reads and read-only commands run, also git reads in a partial clone with merge drivers (the
/// cmux checkout, where a review chat could not run `git diff`). The chat also moves to Claude
/// Code's asking mode. Under approve-all the same calls run, and a chat narrowed to review while
/// its agent runs is held at once.
#[tokio::test]
async fn a_narrow_policy_holds_on_a_claude_launcher_that_runs_tools_without_asking() {
    let _env = crate::env_guard::read().await;
    let dir = home("policy-gate", json!({"defaultPermissionMode": "fullAccess"}));
    let work = dir.join("work");
    git_in(&work, &["init", "-q"]);
    git_in(&work, &["config", "user.name", "Gate Test"]);
    git_in(&work, &["config", "user.email", "gate@example.invalid"]);
    std::fs::write(work.join("file.txt"), "needle\n").unwrap();
    git_in(&work, &["add", "file.txt"]);
    git_in(&work, &["commit", "-qm", "init"]);
    git_in(&work, &["update-ref", "refs/remotes/origin/x", "HEAD"]);
    // As the cmux checkout: merge drivers and a promisor remote.
    for (key, value) in [
        ("merge.pbxproj-v1.driver", "/nonexistent/merge %O %A %B"),
        ("merge.pbxproj-v1.name", "pbxproj"),
        ("remote.origin.url", "https://example.invalid/r.git"),
        ("remote.origin.promisor", "true"),
        ("remote.origin.partialclonefilter", "blob:none"),
    ] {
        git_in(&work, &["config", key, value]);
    }
    let log = dir.join("auto.log");
    let daemon = hub_with(&dir, |cfg| {
        cfg.harnesses.insert("sr2".into(), launcher_profile(&log));
    });
    let mut app = Client::app(&daemon).await;
    let reads = [
        "git status",
        "ls",
        "git diff origin/x -- file.txt",
        "git log --oneline -1",
        "git show HEAD:file.txt",
        "git blame file.txt",
        "cat file.txt",
        "grep -rn needle .",
    ];
    let commit = "git commit -q --allow-empty -m gate";
    let mut last = String::new();
    for policy in ["review", "deny-all", "approve-all"] {
        let _ = std::fs::remove_file(&log);
        let (id, _) = app.chat_with_policy(&dir, "sr2", policy).await;
        let probe = dir.join(format!("probe-{policy}"));
        let written = work.join(format!("written-{policy}.txt"));
        let touch = format!("touch {}", probe.display());
        let mut calls = vec![
            json!(["Bash", {"command": touch}]),
            json!(["Write", {"file_path": written, "content": "x"}]),
            json!(["Bash", {"command": commit}]),
        ];
        calls.extend(reads.iter().map(|r| json!(["Bash", {"command": r}])));
        let calls = Value::Array(calls);
        let r = app
            .call("session/prompt", json!({"sessionId": id, "prompt": auto_tools(&calls)}))
            .await;
        assert!(r.get("error").is_none(), "{policy}: {r}");
        let ran = ran_calls(&log);
        assert_eq!(ran.len(), 3 + reads.len(), "{policy}: every call was made: {ran:?}");
        // Deny-all denies every shell command, read-only or not (lead, 2026-11-08: the name
        // promises it; review is the read-only preset).
        let shell_reads = policy != "deny-all";
        for read in reads {
            assert!(ran[read] == shell_reads, "{policy}: {read}: {ran:?}");
        }
        let writes = policy == "approve-all";
        assert!(ran[&touch] == writes, "{policy}: the touch: {ran:?}");
        assert!(ran[&written.to_string_lossy().into_owned()] == writes, "{policy}: {ran:?}");
        assert!(ran[commit] == writes, "{policy}: the commit: {ran:?}");
        assert!(probe.exists() == writes, "{policy}: the touch");
        assert!(written.exists() == writes, "{policy}: the Write");
        if !writes {
            // Reported: each refused call is a denied permission in the chat's log.
            let r = app
                .call("_acpmux/events", json!({"sessionId": id, "kinds": ["permission_auto"]}))
                .await;
            let denied = r["result"]["events"]
                .as_array()
                .unwrap_or_else(|| panic!("{r}"))
                .iter()
                .filter(|e| e["msg"]["optionId"] == "reject_once")
                .count();
            let want = if shell_reads { 3 } else { 3 + reads.len() };
            assert_eq!(denied, want, "{policy}: the touch, the Write, the commit: {r}");
            // And the chat runs in Claude Code's mode that asks, not `auto`.
            assert_eq!(app.mode(&id).await, "default", "{policy}");
        }
        last = id;
    }
    // Narrowed while its agent runs: held from the next call, with no restart.
    let r = app.call("_acpmux/set_policy", json!({"sessionId": last, "policy": "review"})).await;
    assert!(r.get("error").is_none(), "{r}");
    let _ = std::fs::remove_file(&log);
    let probe = dir.join("probe-narrowed");
    let touch = format!("touch {}", probe.display());
    let calls = json!([["Bash", {"command": touch}], ["Bash", {"command": "git log -1"}]]);
    let r =
        app.call("session/prompt", json!({"sessionId": last, "prompt": auto_tools(&calls)})).await;
    assert!(r.get("error").is_none(), "{r}");
    let ran = ran_calls(&log);
    assert!(!ran[&touch] && !probe.exists(), "narrowed to review: {ran:?}");
    assert!(ran["git log -1"], "narrowed to review: {ran:?}");
    // A harness that can neither gate nor keep a policy by its mode does not start under it:
    // never "warn and run unprotected".
    for policy in ["ask", "approve-reads", "approve-edits", "review", "deny-all"] {
        let r = app.new_chat_with_policy(&dir, "plain", policy).await;
        assert_eq!(r["error"]["data"]["reason"], "policy_unenforceable", "{policy}: {r}");
        assert_eq!(r["error"]["data"]["policy"], policy, "{r}");
        assert!(r["error"]["data"]["hint"].as_str().is_some_and(|h| !h.is_empty()), "{r}");
    }
    let _ = std::fs::remove_dir_all(&dir);
}

/// A remote chat records the launch of its config entry as the entry is written, not the
/// canonical program path its remote start resolves (lead, 2026-11-09): a catalog reload that
/// changes nothing never marks it for a respawn, as it never marks a local chat. `asker`'s
/// program is the bare `python3`, which a remote start resolves to a path. The reload also
/// changes the entry of a local control chat, `ctl`: once that one's agent started again, the
/// sweep that judged every chat is done.
#[tokio::test]
async fn a_remote_chat_keeps_its_entrys_launch_through_an_unchanged_reload() {
    let _env = crate::env_guard::read().await;
    let ctl = |flag: &str| json!({"argv": ["python3", FAKE_AGENT], "env": {"CTL": flag}});
    let dir = home("remote-respawn", json!({"webAskingModes": {"asker": ["normal"]}}));
    let config_path = dir.join("config.json");
    let write_ctl = |flag: &str| {
        let mut config: Value =
            serde_json::from_slice(&std::fs::read(&config_path).unwrap()).unwrap();
        config["harnesses"]["ctl"] = ctl(flag);
        std::fs::write(&config_path, serde_json::to_vec_pretty(&config).unwrap()).unwrap();
    };
    write_ctl("1");
    let daemon = hub(&dir);
    let mut web = Client::new(&daemon, Origin::Web, ConnAuth::ListenerToken);
    let (remote, _) = web.chat(&dir, "asker").await;
    let mut app = Client::app(&daemon).await;
    let claims = app.records(&remote, "asks_before_tools_claim").await;
    assert_eq!(claims.len(), 1, "{claims:?}");
    assert_eq!(claims[0]["msg"]["trusted"], true, "the remote chat's claim: {claims:?}");
    let (control, _) = app.chat(&dir, "ctl").await;

    let mut events = daemon.subscribe();
    write_ctl("2");
    daemon.reload_catalog().await.unwrap();
    tokio::time::timeout(Duration::from_secs(30), async {
        while app.records(&control, "asks_before_tools_claim").await.len() < 2 {
            if let Err(tokio::sync::broadcast::error::RecvError::Closed) = events.recv().await {
                panic!("the hub ended");
            }
        }
    })
    .await
    .expect("the control chat's agent started again on its changed entry");
    let marked = app.records(&remote, "respawn_pending").await;
    assert!(marked.is_empty(), "an unchanged entry respawns no remote chat: {marked:?}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// A switch onto another harness (`session/fork` with `_meta.acpmux.harness`, `hub/fork.rs`
/// `Retarget`) starts in the mode a new chat of that harness would, and never over a profile that
/// pins its mode: a profile pinned to `--permission-mode default` keeps asking, even under the full
/// access default (review of cmux#41030, F1).
#[tokio::test]
async fn a_switch_keeps_a_pinned_mode_and_takes_the_start_mode_otherwise() {
    let _env = crate::env_guard::read().await;
    let dir = home("switch-pinned", json!({"defaultPermissionMode": "fullAccess"}));
    let mut config: Value =
        serde_json::from_slice(&std::fs::read(dir.join("config.json")).unwrap()).unwrap();
    config["harnesses"]["pinned"] = json!({"argv": ["python3", FAKE_CLAUDE, "--permission-mode", "default"], "kind": "claude-stdio"});
    std::fs::write(dir.join("config.json"), serde_json::to_vec_pretty(&config).unwrap()).unwrap();
    let daemon = hub(&dir);
    let mut app = Client::app(&daemon).await;
    let (source, _) = app.chat(&dir, "codex").await;
    let switch = |harness: &str| {
        json!({"sessionId": source, "cwd": dir.join("work"), "mcpServers": [],
               "_meta": {"acpmux": {"harness": harness}}})
    };
    let r = app.call("session/fork", switch("pinned")).await;
    let pinned = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    assert_eq!(app.mode(&pinned).await, "default", "a pinned profile keeps its mode");
    let r = app.call("session/fork", switch("claude")).await;
    let open = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    assert_eq!(app.mode(&open).await, "bypassPermissions", "an unpinned one takes the start mode");
    let _ = std::fs::remove_dir_all(&dir);
}

/// A profile that pins `--permission-mode default` runs its Claude Code in Manual, and the chat
/// says so from its first answer: a new chat and a switch onto it report Manual before Claude
/// Code's `system/init` (which Claude Code sends only when a turn starts, here
/// `FAKE_CLAUDE_INIT_ON_TURN`) could correct it. The translator started in Claude Code's own Auto
/// instead, so `a_switch_keeps_a_pinned_mode_and_takes_the_start_mode_otherwise` failed whenever
/// the mode was read before init came.
#[tokio::test]
async fn a_pinned_profile_reports_its_own_mode_before_claude_code_says_it() {
    let _env = crate::env_guard::read().await;
    let dir = home("pinned-first", json!({"defaultPermissionMode": "fullAccess"}));
    let mut config: Value =
        serde_json::from_slice(&std::fs::read(dir.join("config.json")).unwrap()).unwrap();
    config["harnesses"]["pinned"] = json!({
        "argv": ["python3", FAKE_CLAUDE, "--permission-mode", "default"],
        "kind": "claude-stdio",
        "env": {"FAKE_CLAUDE_INIT_ON_TURN": "1"},
    });
    std::fs::write(dir.join("config.json"), serde_json::to_vec_pretty(&config).unwrap()).unwrap();
    let daemon = hub(&dir);
    let mut app = Client::app(&daemon).await;

    let r = app.new_chat(&dir, "pinned").await;
    assert_eq!(r["result"]["modes"]["currentModeId"], "default", "the session/new answer: {r}");
    let fresh = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    assert_eq!(app.mode(&fresh).await, "default", "a new pinned chat");

    let (source, _) = app.chat(&dir, "codex").await;
    let switch = json!({"sessionId": source, "cwd": dir.join("work"), "mcpServers": [],
                        "_meta": {"acpmux": {"harness": "pinned"}}});
    let r = app.call("session/fork", switch).await;
    let switched = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    assert_eq!(app.mode(&switched).await, "default", "a switch onto the pinned profile");

    // The first turn brings Claude Code's init, which says the same.
    let r = app
        .call(
            "session/prompt",
            json!({"sessionId": fresh, "prompt": [{"type": "text", "text": "hi"}]}),
        )
        .await;
    assert!(r.get("error").is_none(), "{r}");
    assert_eq!(app.mode(&fresh).await, "default", "after Claude Code's init");
    let _ = std::fs::remove_dir_all(&dir);
}

/// A remote device's switch of a chat this Mac started (`session/fork` with
/// `_meta.acpmux.harness` from the Web) is that device's new chat: it starts in the target's
/// reviewed asking mode, never in this Mac's full-access start mode, so its first remote send runs
/// (review of cmux#41030 at eee5f8d9, F1: it started in `full-access` and the send was refused
/// `remote.mode_not_asking`). The app's own switch onto the same harness keeps the start mode.
#[tokio::test]
async fn a_web_switch_of_a_mac_chat_starts_asking_and_its_send_runs() {
    let _env = crate::env_guard::read().await;
    let dir = home(
        "switch-web",
        json!({"defaultPermissionMode": "fullAccess", "webAskingModes": {"loose": ["normal"]}}),
    );
    let mut config: Value =
        serde_json::from_slice(&std::fs::read(dir.join("config.json")).unwrap()).unwrap();
    config["harnesses"]["loose"] =
        json!({"argv": ["python3", FAKE_AGENT], "env": {"FAKE_FULL_ACCESS": "1"}});
    std::fs::write(dir.join("config.json"), serde_json::to_vec_pretty(&config).unwrap()).unwrap();
    let daemon = hub(&dir);
    let mut app = Client::app(&daemon).await;
    let (source, _) = app.chat(&dir, "codex").await;
    let switch = json!({"sessionId": source, "cwd": dir.join("work"), "mcpServers": [],
                        "_meta": {"acpmux": {"harness": "loose"}}});
    let r = app.call("session/fork", switch.clone()).await;
    let local = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    assert_eq!(app.mode(&local).await, "full-access", "the app's switch takes the start mode");

    let mut web = Client::new(&daemon, Origin::Web, ConnAuth::ListenerToken);
    let r = web.call("session/fork", switch).await;
    let remote = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    assert_eq!(app.mode(&remote).await, "normal", "a Web switch starts in the asking mode");
    let r = web
        .call(
            "session/prompt",
            json!({"sessionId": remote, "prompt": [{"type": "text", "text": "hi"}]}),
        )
        .await;
    assert!(r.get("error").is_none(), "the Web switch's first send runs: {r}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// `_acpmux/harnesses` tells every client, the Web included (the phone's New Task), the modes
/// and options a new chat on each agent has, as its newest chat reported them: names and
/// choices, never a chat's current values. Before any chat, Claude Code's own modes.
#[tokio::test]
async fn harnesses_report_each_agents_modes_and_options_for_a_new_chat() {
    let _env = crate::env_guard::read().await;
    let dir = home("reported", json!({}));
    let path = dir.join("config.json");
    let mut config: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    // The stand-in agent's chats report modes Normal and Strict and a Model option on m1.
    config["harnesses"]["picker"] = json!({"argv": ["python3", FAKE_AGENT]});
    std::fs::write(&path, serde_json::to_vec_pretty(&config).unwrap()).unwrap();
    let daemon = hub(&dir);
    let mut app = Client::app(&daemon).await;

    let rows = |r: &Value| r["result"]["harnesses"].clone();
    let before = rows(&app.call("_acpmux/harnesses", json!({})).await);
    let claude = &before["claude"]["reported"]["modes"];
    assert_eq!(claude[1]["id"], "default", "{before}");
    assert_eq!(claude[1]["name"], "Manual", "{before}");
    assert!(claude[1]["description"].is_string(), "{before}");
    assert!(before["picker"].get("reported").is_none(), "no chat yet: {before}");

    let (_, _) = app.chat(&dir, "picker").await;
    for mut client in
        [Client::app(&daemon).await, Client::new(&daemon, Origin::Web, ConnAuth::ListenerToken)]
    {
        let r = client.call("_acpmux/harnesses", json!({})).await;
        assert!(r.get("error").is_none(), "{r}");
        let reported = &rows(&r)["picker"]["reported"];
        let ids: Vec<&str> =
            reported["modes"].as_array().unwrap().iter().filter_map(|m| m["id"].as_str()).collect();
        assert_eq!(ids, ["normal", "strict"], "{reported}");
        assert_eq!(reported["modes"][1]["name"], "Strict", "{reported}");
        let model = reported["configOptions"]
            .as_array()
            .unwrap()
            .iter()
            .find(|o| o["id"] == "model")
            .unwrap_or_else(|| panic!("{reported}"));
        assert_eq!(model["options"].as_array().map(Vec::len), Some(2), "{reported}");
        assert!(model.get("currentValue").is_none(), "a chat's value stays with it: {reported}");
        // A phone may set the model (a free option); it is told so.
        assert_eq!(model["remoteSettable"], true, "{reported}");
    }
    let _ = std::fs::remove_dir_all(&dir);
}

/// Before any chat of an agent runs here, `_acpmux/harnesses` `reported` is what the agent's
/// startup model probe answered `session/new` with (Lawrence 2026-11-19, a first New Tab on Pi:
/// "pi should not have a "mode""): the pane learns Pi reports options and no permission modes
/// before its first chat, instead of holding a Mode chip for it.
#[tokio::test]
async fn harnesses_report_the_startup_probes_choices_before_any_chat() {
    let _env = crate::env_guard::read().await;
    let dir = home("probed", json!({}));
    let path = dir.join("config.json");
    let mut config: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    config["harnesses"]["picker"] = json!({"argv": ["python3", FAKE_AGENT]});
    std::fs::write(&path, serde_json::to_vec_pretty(&config).unwrap()).unwrap();
    let daemon = hub(&dir);
    daemon.set_probe_only(Some(["picker".to_owned()].into_iter().collect()));
    daemon.refresh_models().await;
    let mut app = Client::app(&daemon).await;
    let r = app.call("_acpmux/harnesses", json!({})).await;
    let reported = &r["result"]["harnesses"]["picker"]["reported"];
    let ids: Vec<&str> = reported["modes"]
        .as_array()
        .unwrap_or_else(|| panic!("{r}"))
        .iter()
        .filter_map(|m| m["id"].as_str())
        .collect();
    assert_eq!(ids, ["normal", "strict"], "the probe's answer, with no chat yet: {reported}");
    // The mode the agent starts a chat in when acpmux sets none: the probe's `currentModeId`.
    assert_eq!(reported["startModeId"], "normal", "{reported}");
    let model = reported["configOptions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|o| o["id"] == "model")
        .unwrap_or_else(|| panic!("{reported}"));
    assert!(model.get("currentValue").is_none(), "definitions only: {reported}");
    assert!(
        app.call("session/list", json!({})).await["result"]["sessions"]
            .as_array()
            .is_none_or(|s| s.iter().all(|s| s["harness"] != "picker")),
        "the probe left no chat behind"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// Pi has no permission mode (Lawrence 2026-11-19: "pi should not have a "mode""). pi-acp 0.0.33
/// answers `session/new` with its thinking levels twice: its `thought_level` config option, and
/// again as ACP `modes` ("Thinking: off" … "Thinking: xhigh") for clients older than config
/// options. acpmux keeps no modes for it, so every client (the Mac's panes, the phone's chat and
/// New Task, acpmux's own start mode) sees none: not in the new chat's answer, not in its info, not
/// in the harness list's `reported` (from its startup probe or from a chat), and its thinking
/// levels stay as the option they are.
#[tokio::test]
async fn pi_keeps_no_modes_that_only_copy_its_thinking_option() {
    let _env = crate::env_guard::read().await;
    let dir = home("pi-modes", json!({}));
    let path = dir.join("config.json");
    let mut config: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    config["harnesses"]["pi"] =
        json!({"argv": ["python3", FAKE_AGENT], "family": "pi", "env": {"FAKE_PI_MODES": "1"}});
    std::fs::write(&path, serde_json::to_vec_pretty(&config).unwrap()).unwrap();
    let daemon = hub(&dir);
    let mut app = Client::app(&daemon).await;
    let reported_modes = |r: &Value| -> Vec<String> {
        r["result"]["harnesses"]["pi"]["reported"]["modes"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|m| m["id"].as_str().map(str::to_owned))
            .collect()
    };
    let option_ids = |options: &Value| -> Vec<String> {
        options
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|o| o["id"].as_str().map(str::to_owned))
            .collect()
    };

    // Its startup probe's answer, before any chat of it.
    daemon.set_probe_only(Some(["pi".to_owned()].into_iter().collect()));
    daemon.refresh_models().await;
    let r = app.call("_acpmux/harnesses", json!({})).await;
    assert_eq!(reported_modes(&r), Vec::<String>::new(), "probed: {r}");
    assert!(
        option_ids(&r["result"]["harnesses"]["pi"]["reported"]["configOptions"])
            .contains(&"thought_level".to_owned()),
        "probed, its thinking option stays: {r}"
    );

    // A chat of it.
    let r = app.new_chat(&dir, "pi").await;
    let id = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    assert!(r["result"]["modes"].is_null(), "session/new: {r}");
    assert_eq!(option_ids(&r["result"]["configOptions"]), ["model", "thought_level"], "{r}");
    let info = app.call("_acpmux/info", json!({"sessionId": id})).await;
    assert!(info["result"]["modes"].is_null(), "_acpmux/info (the phone's chat): {info}");
    let load = app
        .call("session/load", json!({"sessionId": id, "cwd": dir.join("work"), "mcpServers": []}))
        .await;
    assert!(load["result"]["modes"].is_null(), "session/load: {load}");
    let r = app.call("_acpmux/harnesses", json!({})).await;
    assert_eq!(reported_modes(&r), Vec::<String>::new(), "from its chat: {r}");
    let start = start_mode(&mut app, &dir, "pi").await;
    assert!(start["modeId"].is_null(), "no start mode: {start}");
    let _ = std::fs::remove_dir_all(&dir);
}
