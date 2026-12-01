//! No prompt from the app's agent pane (LocalApp) or a remote browser (Web)
//! reaches an agent while the session's folder has no trust answer: acpmux
//! refuses `session/prompt` and `_acpmux/handoff_start` with `trust.pending`
//! until the user trusts the folder, and with `trust.untrusted` after "Don't
//! trust". A record that cannot be read is no answer. The page cannot get
//! around it: the refusal is in the daemon, on the connection the page uses.
//! A Web connection cannot answer the question itself. The unix socket (the
//! CLI, the TUI) is not gated.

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
use acpmux::trust::Paths;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
const FAKE_CLAUDE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");

fn dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("atg-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(d.join("work")).unwrap();
    std::fs::create_dir_all(d.join("work").join("other")).unwrap();
    std::fs::create_dir_all(d.join("home")).unwrap();
    std::fs::canonicalize(&d).unwrap()
}

fn paths(d: &Path) -> Paths {
    Paths {
        claude_json: d.join("home").join(".claude.json"),
        codex_config: d.join("home").join("config.toml"),
        record: d.join("home").join("trust.json"),
        agent_home: Some(d.join("agent-home")),
        cmux_worktrees: Some(d.join("home").join(".cmux").join("worktrees")),
        peer_scratch: None,
    }
}

fn hub(d: &Path) -> Arc<Hub> {
    hub_with(d, "approve-all")
}

/// `policy`: a Web connection works only under an asking policy (`ask`).
fn hub_with(d: &Path, policy: &str) -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {
            "fclaude": {"argv": ["python3", FAKE], "family": "claude"},
            "fcodex": {"argv": ["python3", FAKE], "family": "codex"},
            // A launcher of acpmux's own Claude Code backend under its own family, as
            // `claude-pool` (`the pool launcher`) is configured.
            "fsr2": {"argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio", "family": "claude-pool"},
            // An ACP agent that only calls its family by a Claude-like name: not Claude Code.
            "flookalike": {"argv": ["python3", FAKE], "family": "claude-pool"},
        },
        "defaultHarness": "fclaude",
        "permissionPolicy": policy,
        "webRoots": [d.join("work")],
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    hub.set_trust_gate(Some(paths(d)));
    hub
}

struct Client(mpsc::Sender<String>, mpsc::Receiver<String>, i64);

impl Client {
    fn new(hub: &Arc<Hub>, origin: Origin) -> Self {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_with(hub.clone(), in_rx, out_tx, origin));
        Client(in_tx, out_rx, 0)
    }

    async fn call(&mut self, m: &str, params: Value) -> Value {
        self.2 += 1;
        let id = self.2;
        self.0.send(Message::request(id, m, params).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(20), self.1.recv())
                .await
                .unwrap()
                .unwrap();
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                return v;
            }
        }
    }

    async fn prompt(&mut self, s: &str, text: &str) -> Value {
        let p = json!({"sessionId": s, "prompt": [{"type": "text", "text": text}]});
        self.call("session/prompt", p).await
    }

    async fn new_session(&mut self, cwd: &Path, harness: &str) -> String {
        let p = json!({"cwd": cwd, "mcpServers": [], "_meta": {"acpmux": {"harness": harness}}});
        let r = self.call("session/new", p).await;
        r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned()
    }

    async fn trust(&mut self, cwd: &Path, level: &str) {
        let r = self.call("acp.trust.set", json!({"cwd": cwd, "level": level})).await;
        assert!(r.get("error").is_none(), "trust.set {level}: {r}");
    }

    /// The prompts the agent took, from the session's own log.
    async fn agent_saw(&mut self, s: &str, text: &str) -> bool {
        let r = self.call("_acpmux/events", json!({"sessionId": s, "limit": 500})).await;
        r.to_string().contains(text)
    }
}

fn reason(v: &Value) -> &str {
    v["error"]["data"]["reason"].as_str().unwrap_or_default()
}

#[tokio::test]
async fn the_local_app_sends_no_prompt_while_the_folders_trust_is_pending() {
    let d = dir("pending");
    let hub = hub(&d);
    let mut app = Client::new(&hub, Origin::LocalApp);
    let mut local = Client::new(&hub, Origin::Local);
    let work = d.join("work");
    let s = local.new_session(&work, "fclaude").await;

    let r = app.prompt(&s, "secret-before-trust").await;
    assert_eq!(reason(&r), "trust.pending", "{r}");
    assert_eq!(r["error"]["data"]["cwd"], json!(work.to_string_lossy()), "{r}");
    assert!(!app.agent_saw(&s, "secret-before-trust").await, "the agent got the prompt");

    // Don't trust: still no prompt, with its own reason.
    app.trust(&work, "untrusted").await;
    let r = app.prompt(&s, "secret-after-distrust").await;
    assert_eq!(reason(&r), "trust.untrusted", "{r}");
    assert!(!app.agent_saw(&s, "secret-after-distrust").await, "the agent got the prompt");

    // Undo goes back to pending.
    app.trust(&work, "unknown").await;
    assert_eq!(reason(&app.prompt(&s, "again").await), "trust.pending");

    // Trust: the prompt goes.
    app.trust(&work, "trusted").await;
    let r = app.prompt(&s, "hello-after-trust").await;
    assert!(r.get("error").is_none(), "{r}");
    assert!(app.agent_saw(&s, "hello-after-trust").await);
    let _ = std::fs::remove_dir_all(&d);
}

/// "Trust this repo" answers every worktree of it: a worktree cmux made for a chat (outside the
/// repository, as `~/.cmux/worktrees/...` is) starts and prompts with no second question. A
/// `.git` file the repository does not name back proves nothing and still waits.
#[tokio::test]
async fn a_worktree_of_a_trusted_repo_starts_and_prompts_with_no_question() {
    let d = dir("worktree");
    let hub = hub(&d);
    let main = d.join("work");
    let tree = d.join("worktrees").join("work").join("fix-retry");
    let gitdir = main.join(".git").join("worktrees").join("fix-retry");
    std::fs::create_dir_all(&gitdir).unwrap();
    std::fs::create_dir_all(&tree).unwrap();
    std::fs::write(tree.join(".git"), format!("gitdir: {}\n", gitdir.display())).unwrap();
    std::fs::write(gitdir.join("gitdir"), format!("{}\n", tree.join(".git").display())).unwrap();
    std::fs::write(gitdir.join("commondir"), "../..\n").unwrap();
    let forged = d.join("forged");
    std::fs::create_dir_all(&forged).unwrap();
    std::fs::write(forged.join(".git"), format!("gitdir: {}\n", gitdir.display())).unwrap();
    // A gitdir of its own that names the file back and claims the repository as its commondir.
    let own = d.join("forged-own");
    std::fs::create_dir_all(own.join("meta")).unwrap();
    std::fs::write(own.join(".git"), "gitdir: meta\n").unwrap();
    std::fs::write(own.join("meta/gitdir"), format!("{}\n", own.join(".git").display())).unwrap();
    std::fs::write(own.join("meta/commondir"), format!("{}\n", main.join(".git").display()))
        .unwrap();

    let mut app = Client::new(&hub, Origin::LocalApp);
    let new = |cwd: &Path| json!({"cwd": cwd, "mcpServers": [], "_meta": {"acpmux": {"harness": "fclaude"}}});
    assert_eq!(reason(&app.call("session/new", new(&tree)).await), "trust.pending");
    app.trust(&main, "trusted").await;
    let r = app.call("session/new", new(&tree)).await;
    assert!(r.get("error").is_none(), "worktree session/new after Trust this repo: {r}");
    let s = r["result"]["sessionId"].as_str().unwrap().to_owned();
    let r = app.prompt(&s, "hello-from-the-worktree").await;
    assert!(r.get("error").is_none(), "{r}");
    assert!(app.agent_saw(&s, "hello-from-the-worktree").await);
    let r = app.call("acp.trust.get", json!({"cwd": tree})).await;
    assert_eq!(r["result"]["via"], json!(main.to_string_lossy()), "{r}");

    assert_eq!(reason(&app.call("session/new", new(&forged)).await), "trust.pending");
    assert_eq!(reason(&app.call("session/new", new(&own)).await), "trust.pending");
    let _ = std::fs::remove_dir_all(&d);
}

/// A worktree cmux made (`~/.cmux/worktrees/<project>/<name>`) starts and prompts with no
/// question, though nobody answered for its repository: on 2026-10-21 a lane's chat in
/// `~/.cmux/worktrees/cmux/directional-motion` refused every send with `trust.pending`.
#[tokio::test]
async fn a_worktree_cmux_made_starts_and_prompts_with_no_question() {
    let d = dir("cmux-worktree");
    let hub = hub(&d);
    let main = d.join("work");
    let tree = d.join("home/.cmux/worktrees/work/directional-motion");
    let gitdir = main.join(".git").join("worktrees").join("directional-motion");
    std::fs::create_dir_all(&gitdir).unwrap();
    std::fs::create_dir_all(&tree).unwrap();
    std::fs::write(tree.join(".git"), format!("gitdir: {}\n", gitdir.display())).unwrap();
    std::fs::write(gitdir.join("gitdir"), format!("{}\n", tree.join(".git").display())).unwrap();
    std::fs::write(gitdir.join("commondir"), "../..\n").unwrap();

    let mut app = Client::new(&hub, Origin::LocalApp);
    let new = json!({"cwd": tree, "mcpServers": [], "_meta": {"acpmux": {"harness": "fclaude"}}});
    let r = app.call("session/new", new).await;
    assert!(r.get("error").is_none(), "session/new in a cmux worktree: {r}");
    let s = r["result"]["sessionId"].as_str().unwrap().to_owned();
    let r = app.prompt(&s, "hello-from-a-cmux-worktree").await;
    assert!(r.get("error").is_none(), "{r}");
    assert!(app.agent_saw(&s, "hello-from-a-cmux-worktree").await);
    // Its repository is still asked about.
    let r = app
        .call(
            "session/new",
            json!({"cwd": main, "mcpServers": [], "_meta": {"acpmux": {"harness": "fclaude"}}}),
        )
        .await;
    assert_eq!(reason(&r), "trust.pending");
    let _ = std::fs::remove_dir_all(&d);
}

/// A chat whose agent already runs is never held up by an open trust question: a lane a
/// coordinator started over the unix socket in a folder nobody answered for takes the person's
/// prompts from the app's pane. Only an explicit Don't trust refuses them.
#[tokio::test]
async fn a_running_chat_is_not_held_by_an_open_trust_question() {
    let d = dir("running");
    let hub = hub(&d);
    let folder = d.join("work").join("other");
    let mut cli = Client::new(&hub, Origin::Local);
    let s = cli.new_session(&folder, "fclaude").await;
    let r = cli.prompt(&s, "started-by-the-coordinator").await;
    assert!(r.get("error").is_none(), "{r}");

    let mut app = Client::new(&hub, Origin::LocalApp);
    let r = app.prompt(&s, "sent-from-the-pane").await;
    assert!(r.get("error").is_none(), "a running chat refused the pane's prompt: {r}");
    assert!(app.agent_saw(&s, "sent-from-the-pane").await);
    let r = app.call("session/set_mode", json!({"sessionId": s, "modeId": "default"})).await;
    assert_ne!(reason(&r), "trust.pending", "{r}");

    app.trust(&folder, "untrusted").await;
    assert_eq!(reason(&app.prompt(&s, "after-dont-trust").await), "trust.untrusted");
    // A reconnect starts an MCP server's command again in the folder: gated as set_tools is.
    let r = app.call("_acpmux/mcp/reconnect", json!({"sessionId": s, "server": "github"})).await;
    assert_eq!(reason(&r), "trust.untrusted", "{r}");
    let r = app
        .call("_acpmux/set_tools", json!({"sessionId": s, "id": "mcp:github", "enabled": true}))
        .await;
    assert_eq!(reason(&r), "trust.untrusted", "{r}");
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn local_app_and_web_cannot_create_an_agent_before_folder_trust() {
    let d = dir("new");
    let hub = hub_with(&d, "ask");
    let work = d.join("work");
    for origin in [Origin::LocalApp, Origin::Web] {
        let mut client = Client::new(&hub, origin);
        let r = client
            .call(
                "session/new",
                json!({"cwd": work, "mcpServers": [], "_meta": {"acpmux": {"harness": "fclaude"}}}),
            )
            .await;
        assert_eq!(reason(&r), "trust.pending", "{origin:?}: {r}");
        assert!(r["result"].is_null(), "the agent was created: {r}");
    }
    let mut local = Client::new(&hub, Origin::Local);
    local.trust(&work, "trusted").await;
    let r = local
        .call(
            "session/new",
            json!({"cwd": work, "mcpServers": [], "_meta": {"acpmux": {"harness": "fclaude"}}}),
        )
        .await;
    assert!(r.get("error").is_none(), "trusted creation: {r}");
    let _ = std::fs::remove_dir_all(&d);
}

/// cmux's own agent-home folder (the private folder the app makes for a new chat) is trusted by
/// construction: the app's first prompt there starts the agent and runs. A symlink inside
/// agent-home to a user folder is that user folder, and still waits for the answer.
#[tokio::test]
async fn a_new_chat_in_a_fresh_agent_home_folder_is_not_asked_about() {
    let d = dir("agent-home");
    let hub = hub(&d);
    let home = d.join("agent-home").join("6c1d2e3f-4a5b-4c6d-8e7f-9a0b1c2d3e4f");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::write(home.join(acpmux::trust::AGENT_HOME_MARKER), b"").unwrap();
    let mut app = Client::new(&hub, Origin::LocalApp);
    let new = |cwd: &Path| json!({"cwd": cwd, "mcpServers": [], "_meta": {"acpmux": {"harness": "fclaude"}}});
    let r = app.call("session/new", new(&home)).await;
    assert!(r.get("error").is_none(), "agent-home session/new: {r}");
    let s = r["result"]["sessionId"].as_str().unwrap().to_owned();
    let r = app.prompt(&s, "hello-agent-home").await;
    assert!(r.get("error").is_none(), "agent-home prompt: {r}");
    assert!(app.agent_saw(&s, "hello-agent-home").await);

    // A symlink inside agent-home to a user folder (with a copied marker) is still asked about.
    let user = d.join("work").join("other");
    std::fs::write(user.join(acpmux::trust::AGENT_HOME_MARKER), b"").unwrap();
    let link = d.join("agent-home").join("link");
    std::os::unix::fs::symlink(&user, &link).unwrap();
    let r = app.call("session/new", new(&link)).await;
    assert_eq!(reason(&r), "trust.pending", "{r}");
    assert_eq!(r["error"]["data"]["cwd"], json!(user.to_string_lossy()), "{r}");
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn the_sessions_own_agent_answers_without_a_decision() {
    let d = dir("harness");
    let hub = hub(&d);
    let mut app = Client::new(&hub, Origin::LocalApp);
    let mut local = Client::new(&hub, Origin::Local);
    let work = d.join("work");
    // Claude Code accepted its own trust dialog for a parent folder; Codex knows nothing.
    std::fs::write(
        &paths(&d).claude_json,
        json!({"projects": {d.to_string_lossy(): {"hasTrustDialogAccepted": true}}}).to_string(),
    )
    .unwrap();
    let claude = local.new_session(&work, "fclaude").await;
    let r = app.prompt(&claude, "claude-trusted").await;
    assert!(r.get("error").is_none(), "Claude Code's own trust answers: {r}");
    // A Codex session in the same folder still waits for an answer.
    let codex = local.new_session(&work, "fcodex").await;
    assert_eq!(reason(&app.prompt(&codex, "codex-unknown").await), "trust.pending");
    let _ = std::fs::remove_dir_all(&d);
}

/// A folder trusted once for Claude Code is trusted for every launcher of it: a `claude-stdio`
/// profile under its own family (`claude-pool`) reads Claude's level, in the gate (a prompt, a new
/// chat, a prewarm) and in the read the pane asks with (`family`). Keyed by its own family it read
/// the stricter of Claude's and Codex's, so a folder Claude trusts asked again (cmux#66062).
#[tokio::test]
async fn a_claude_launcher_alias_reads_claudes_own_trust() {
    let d = dir("alias");
    let hub = hub(&d);
    let mut app = Client::new(&hub, Origin::LocalApp);
    let mut local = Client::new(&hub, Origin::Local);
    let work = d.join("work");
    std::fs::write(
        &paths(&d).claude_json,
        json!({"projects": {d.to_string_lossy(): {"hasTrustDialogAccepted": true}}}).to_string(),
    )
    .unwrap();
    // The pane's own start in the folder passes the gate, by the profile and by its family.
    for harness in ["fsr2"] {
        let r = app
            .call(
                "session/new",
                json!({"cwd": work, "mcpServers": [], "_meta": {"acpmux": {"harness": harness}}}),
            )
            .await;
        assert!(r.get("error").is_none(), "a new {harness} chat in a folder Claude trusts: {r}");
    }
    let r = app.call("_acpmux/prewarm", json!({"harness": "fsr2", "cwd": work})).await;
    assert_ne!(reason(&r), "trust.pending", "a prewarm for the alias: {r}");
    let pool = local.new_session(&work, "fsr2").await;
    let r = app.prompt(&pool, "alias-trusted").await;
    assert!(r.get("error").is_none(), "Claude Code's own trust answers for its launcher: {r}");
    // The pane reads what the gate reads: Claude, for the alias's chat.
    let r = app.call("acp.trust.get", json!({"cwd": work, "sessionId": pool})).await;
    assert_eq!(r["result"]["family"], json!("claude"), "{r}");
    assert_eq!(r["result"]["harnesses"]["claude"], json!("trusted"), "{r}");
    // A Codex chat in the folder names its own agent, and still waits for an answer.
    let codex = local.new_session(&work, "fcodex").await;
    let r = app.call("acp.trust.get", json!({"cwd": work, "sessionId": codex})).await;
    assert_eq!(r["result"]["family"], json!("codex"), "{r}");
    assert_eq!(reason(&app.prompt(&codex, "codex-unknown").await), "trust.pending");
    // An agent that is not Claude Code gets no Claude answer from a Claude-like family name.
    let lookalike = local.new_session(&work, "flookalike").await;
    let r = app.call("acp.trust.get", json!({"cwd": work, "sessionId": lookalike})).await;
    assert_eq!(r["result"]["family"], json!("claude-pool"), "{r}");
    assert_eq!(reason(&app.prompt(&lookalike, "lookalike").await), "trust.pending");
    // A read for no chat names no agent.
    let r = app.call("acp.trust.get", json!({"cwd": work})).await;
    assert!(r["result"].get("family").is_none(), "{r}");
    let _ = std::fs::remove_dir_all(&d);
}

/// A guest from another harness starts that harness's agent in the chat's folder: the folder
/// must be trusted for the guest's family, not only for the chat's own agent.
#[tokio::test]
async fn a_guest_from_another_harness_waits_for_its_own_folder_trust() {
    let d = dir("guest");
    let hub = hub(&d);
    let mut app = Client::new(&hub, Origin::LocalApp);
    let mut local = Client::new(&hub, Origin::Local);
    let work = d.join("work");
    // Claude Code trusts the folder on its own; Codex has no answer for it.
    std::fs::write(
        &paths(&d).claude_json,
        json!({"projects": {d.to_string_lossy(): {"hasTrustDialogAccepted": true}}}).to_string(),
    )
    .unwrap();
    let claude = local.new_session(&work, "fclaude").await;
    let before =
        local.call("session/list", json!({})).await.to_string().matches("sessionId").count();
    let guest = json!({"sessionId": claude, "question": "second opinion?", "inline": true, "targetHarness": "fcodex"});
    let r = app.call("_acpmux/btw", guest.clone()).await;
    assert_eq!(reason(&r), "trust.pending", "{r}");
    let after =
        local.call("session/list", json!({})).await.to_string().matches("sessionId").count();
    assert_eq!(before, after, "no guest agent started");

    app.trust(&work, "untrusted").await;
    assert_eq!(reason(&app.call("_acpmux/btw", guest).await), "trust.untrusted");
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn the_unix_socket_is_not_gated() {
    let d = dir("unix");
    let hub = hub(&d);
    let mut local = Client::new(&hub, Origin::Local);
    let s = local.new_session(&d.join("work"), "fclaude").await;
    let r = local.prompt(&s, "from-the-cli").await;
    assert!(r.get("error").is_none(), "{r}");
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn a_handoff_start_waits_for_the_targets_folder_trust() {
    let d = dir("handoff");
    let hub = hub(&d);
    let mut app = Client::new(&hub, Origin::LocalApp);
    let mut local = Client::new(&hub, Origin::Local);
    let work = d.join("work");
    let src = local.new_session(&work, "fclaude").await;
    app.trust(&work, "trusted").await;
    let p = json!({"sessionId": src, "harness": "fcodex", "handoffKey": "k-trust"});
    let h = app.call("_acpmux/handoff_prepare", p).await;
    let id = h["result"]["handoffId"].as_str().unwrap_or_else(|| panic!("{h}")).to_owned();
    let target = h["result"]["target"]["sessionId"].as_str().unwrap().to_owned();
    app.trust(&work, "unknown").await;
    let start = json!({
        "handoffId": id,
        "revision": 1,
        "capsule": {"text": "capsule-before-trust"},
        "checkpoint": {"ref": "abc123", "attest": true},
    });

    let r = app.call("_acpmux/handoff_start", start.clone()).await;
    assert_eq!(reason(&r), "trust.pending", "{r}");
    let got = app.call("_acpmux/handoff_get", json!({"handoffId": id})).await;
    assert_eq!(got["result"]["state"], json!("draft"), "{got}");
    assert!(!app.agent_saw(&target, "capsule-before-trust").await, "the target got the capsule");

    app.trust(&work, "untrusted").await;
    let r = app.call("_acpmux/handoff_start", start.clone()).await;
    assert_eq!(reason(&r), "trust.untrusted", "{r}");

    app.trust(&work, "trusted").await;
    let r = app.call("_acpmux/handoff_start", start).await;
    assert_eq!(r["result"]["outcome"], json!("started"), "{r}");
    assert!(app.agent_saw(&target, "capsule-before-trust").await);
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn a_web_prompt_waits_for_the_folders_trust_and_the_web_cannot_answer() {
    let d = dir("web");
    let hub = hub_with(&d, "ask");
    let mut web = Client::new(&hub, Origin::Web);
    // The user's own CLI answers the question; the remote browser cannot.
    let mut local = Client::new(&hub, Origin::Local);
    let work = d.join("work");
    local.trust(&work, "trusted").await;
    let s = web.new_session(&work, "fclaude").await;
    local.trust(&work, "unknown").await;

    let r = web.prompt(&s, "web-before-trust").await;
    assert_eq!(reason(&r), "trust.pending", "{r}");
    assert!(!web.agent_saw(&s, "web-before-trust").await, "the agent got the prompt");

    // A Web connection does not answer the trust question itself.
    let r = web.call("acp.trust.set", json!({"cwd": work, "level": "trusted"})).await;
    assert_eq!(reason(&r), "trust.remote", "{r}");
    assert_eq!(reason(&web.prompt(&s, "web-after-own-trust").await), "trust.pending");

    // A peer that forwards for its own Web client is held to the same gate.
    let mut peer = Client::new(&hub, Origin::Peer);
    let p = json!({
        "sessionId": s,
        "prompt": [{"type": "text", "text": "peer-web-before-trust"}],
        "_meta": {"acpmux": {"via": "web"}},
    });
    assert_eq!(reason(&peer.call("session/prompt", p).await), "trust.pending");

    local.trust(&work, "untrusted").await;
    let r = web.prompt(&s, "web-after-distrust").await;
    assert_eq!(reason(&r), "trust.untrusted", "{r}");
    assert!(!web.agent_saw(&s, "web-after-distrust").await, "the agent got the prompt");

    local.trust(&work, "trusted").await;
    let r = web.prompt(&s, "web-after-trust").await;
    assert!(r.get("error").is_none(), "{r}");
    assert!(web.agent_saw(&s, "web-after-trust").await);
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn a_trust_record_that_cannot_be_read_is_no_answer() {
    let d = dir("damaged");
    let hub = hub(&d);
    let mut app = Client::new(&hub, Origin::LocalApp);
    let mut local = Client::new(&hub, Origin::Local);
    let work = d.join("work");
    // Claude Code trusts the folder, but acpmux's own record is damaged: the
    // decision in it cannot be known, so the prompt waits.
    std::fs::write(
        &paths(&d).claude_json,
        json!({"projects": {work.to_string_lossy(): {"hasTrustDialogAccepted": true}}}).to_string(),
    )
    .unwrap();
    std::fs::write(&paths(&d).record, "{not json").unwrap();
    let s = local.new_session(&work, "fclaude").await;
    std::fs::write(&paths(&d).record, "{not json").unwrap();
    let r = app.prompt(&s, "secret-with-damaged-record").await;
    assert_eq!(reason(&r), "trust.pending", "{r}");
    assert!(!app.agent_saw(&s, "secret-with-damaged-record").await, "the agent got the prompt");
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn a_fork_into_a_folder_without_trust_waits_for_it() {
    let d = dir("fork");
    let hub = hub(&d);
    let mut app = Client::new(&hub, Origin::LocalApp);
    let work = d.join("work");
    let other = work.join("other");
    app.trust(&work, "trusted").await;
    let s = app.new_session(&work, "fcodex").await;
    // Its own (trusted) folder: the fork goes.
    let r = app.call("session/fork", json!({"sessionId": s})).await;
    assert!(r.get("error").is_none(), "{r}");
    // Another folder with no answer (a plain folder's answer covers only itself): refused
    // before any agent runs there.
    let r = app.call("session/fork", json!({"sessionId": s, "cwd": other})).await;
    assert_eq!(reason(&r), "trust.pending", "{r}");
    assert_eq!(r["error"]["data"]["cwd"], json!(other.to_string_lossy()), "{r}");
    app.trust(&other, "trusted").await;
    let r = app.call("session/fork", json!({"sessionId": s, "cwd": other})).await;
    assert!(r.get("error").is_none(), "{r}");
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn warm_starts_no_agent_in_a_folder_without_trust() {
    let d = dir("warm");
    let hub = hub(&d);
    let mut app = Client::new(&hub, Origin::LocalApp);
    let mut local = Client::new(&hub, Origin::Local);
    let work = d.join("work");
    let s = local.new_session(&work, "fcodex").await;
    let r = app.call("_acpmux/warm", json!({"sessionIds": [s]})).await;
    assert_eq!(r["result"]["warmed"], json!([]), "{r}");
    app.trust(&work, "trusted").await;
    let r = app.call("_acpmux/warm", json!({"sessionIds": [s]})).await;
    assert_eq!(r["result"]["warmed"][0]["sessionId"], json!(s), "{r}");
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn a_peer_request_for_the_app_waits_and_a_peers_own_does_not() {
    let d = dir("peer");
    let hub = hub(&d);
    let mut local = Client::new(&hub, Origin::Local);
    let mut peer = Client::new(&hub, Origin::Peer);
    let s = local.new_session(&d.join("work"), "fclaude").await;
    let p = |text: &str, via: Option<&str>| {
        let mut p = json!({"sessionId": s, "prompt": [{"type": "text", "text": text}]});
        if let Some(via) = via {
            p["_meta"] = json!({"acpmux": {"via": via}});
        }
        p
    };
    let r = peer.call("session/prompt", p("peer-for-its-app", Some("app"))).await;
    assert_eq!(reason(&r), "trust.pending", "{r}");
    assert!(!peer.agent_saw(&s, "peer-for-its-app").await, "the agent got the prompt");
    // The peer's own user (its unix socket): the peer judges, as today.
    let r = peer.call("session/prompt", p("peer-own-user", None)).await;
    assert!(r.get("error").is_none(), "{r}");
    let _ = std::fs::remove_dir_all(&d);
}

/// A side question a machine's cmux-tui asks for the app's pane (`agent-session-btw`, over the
/// unix socket marked `via: app`) is held by the folder's trust as the app's own: in a pending
/// or untrusted folder it opens no side session.
#[tokio::test]
async fn an_inline_side_question_for_the_app_waits_for_the_folders_trust() {
    let d = dir("btw");
    let hub = hub(&d);
    let mut local = Client::new(&hub, Origin::Local);
    let mut app = Client::new(&hub, Origin::LocalApp);
    let work = d.join("work");
    let s = local.new_session(&work, "fclaude").await;
    let ask = json!({"sessionId": s, "question": "why?", "inline": true,
                     "_meta": {"acpmux": {"via": "app"}}});
    let before = hub.sessions().len();
    let r = local.call("_acpmux/btw", ask.clone()).await;
    assert_eq!(reason(&r), "trust.pending", "{r}");
    app.trust(&work, "untrusted").await;
    let r = local.call("_acpmux/btw", ask).await;
    assert_eq!(reason(&r), "trust.untrusted", "{r}");
    assert_eq!(hub.sessions().len(), before, "a held side question opens nothing");
    let _ = std::fs::remove_dir_all(&d);
}

/// A switch onto another harness (`session/fork` with `_meta.acpmux.harness`) starts that
/// harness's agent in the folder: the folder must be trusted for the picked harness's family, so
/// a switch that answer does not cover is refused before a fork exists, as `session/new` is
/// (review of cmux#41030). Claude Code trusts the folder on its own; Codex has no answer for it.
#[tokio::test]
async fn a_switch_onto_another_harness_waits_for_its_own_folder_trust() {
    let d = dir("switch");
    let hub = hub(&d);
    let mut app = Client::new(&hub, Origin::LocalApp);
    let mut local = Client::new(&hub, Origin::Local);
    let work = d.join("work");
    std::fs::write(
        &paths(&d).claude_json,
        json!({"projects": {d.to_string_lossy(): {"hasTrustDialogAccepted": true}}}).to_string(),
    )
    .unwrap();
    let claude = local.new_session(&work, "fclaude").await;
    let before =
        local.call("session/list", json!({})).await.to_string().matches("sessionId").count();
    let switch = json!({"sessionId": claude, "cwd": work, "mcpServers": [],
                        "_meta": {"acpmux": {"harness": "fcodex"}}});
    let r = app.call("session/fork", switch.clone()).await;
    assert_eq!(reason(&r), "trust.pending", "{r}");
    let after =
        local.call("session/list", json!({})).await.to_string().matches("sessionId").count();
    assert_eq!(before, after, "no fork was made");
    // Its family's own answer: the switch goes.
    app.trust(&work, "trusted").await;
    let r = app.call("session/fork", switch).await;
    assert!(r.get("error").is_none(), "{r}");
    let _ = std::fs::remove_dir_all(&d);
}
