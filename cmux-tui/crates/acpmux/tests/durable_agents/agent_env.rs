//! The variables an agent is started without (`cmux_process::agent_env`). Every value here is
//! made up.

use super::*;
use std::os::unix::fs::PermissionsExt as _;

/// Two of cmux's own variables, and two a person sets for their agents.
const EXPORTED: [(&str, &str); 4] = [
    ("CMUX_TOKEN", "made-up"),
    ("CMUX_CLOUD_ACCESS_TOKEN", "made-up"),
    ("GITHUB_TOKEN", "made-up"),
    ("ANTHROPIC_API_KEY", "made-up"),
];
const OWN: [&str; 2] = ["CMUX_TOKEN", "CMUX_CLOUD_ACCESS_TOKEN"];
const PERSONS: [&str; 2] = ["GITHUB_TOKEN", "ANTHROPIC_API_KEY"];

/// The harnesses: the fake agent as each family, and one whose profile sets a variable of cmux's.
fn harnesses(daemon: &Daemon) {
    let mut all = serde_json::Map::new();
    for family in ["claude", "codex"] {
        // Before it serves, it calls acpmux as an agent's shell does.
        let calls = format!(
            "#!/bin/sh\n\"$ACPMUX_BIN\" --json ls > {home}/{family}.ls 2> {home}/{family}.err; \
             echo $? > {home}/{family}.exit; exec python3 {FAKE}\n",
            home = daemon.home.display()
        );
        // A program of its own: acpmux may add options to an agent's command.
        let agent = daemon.home.join(format!("{family}-agent"));
        std::fs::write(&agent, calls).unwrap();
        std::fs::set_permissions(&agent, std::fs::Permissions::from_mode(0o755)).unwrap();
        all.insert(family.into(), json!({"argv": [agent], "family": family}));
    }
    all.insert(
        "given".into(),
        json!({"argv": ["python3", FAKE], "env": {"CMUX_TOKEN": "set-for-this-harness"}}),
    );
    std::fs::write(
        daemon.home.join("config.json"),
        json!({"harnesses": all, "defaultHarness": "claude", "permissionPolicy": "approve-all"})
            .to_string(),
    )
    .unwrap();
}

/// The folder of the chats, beside the daemon's own state folder: acpmux starts none in there.
fn work(daemon: &Daemon) -> PathBuf {
    let folder = daemon.home.with_extension("work");
    std::fs::create_dir_all(&folder).unwrap();
    folder
}

/// `acpmux WORDS` from a shell that exported `exported`.
fn shell(daemon: &Daemon, exported: &[(&str, &str)], words: &[&str]) -> String {
    let mut command = std::process::Command::new(&daemon.exe);
    daemon_env::apply(&mut command, &daemon.home, daemon_env::Agents::StandIn, &[]);
    let out = command
        .args(words)
        .env("ACPMUX_HOME", &daemon.home)
        .env("ACPMUX_SOCKET", &daemon.socket)
        .env("ACPMUX_CATALOG_FETCH", "0")
        .env("ACPMUX_LOGIN_ENV", "0")
        .envs(exported.iter().copied())
        .current_dir(work(daemon))
        .stdin(Stdio::null())
        .output()
        .unwrap();
    let text = String::from_utf8_lossy(&out.stdout).into_owned();
    assert!(
        out.status.success(),
        "{words:?}: {}\n{text}\n{}",
        out.status,
        String::from_utf8_lossy(&out.stderr)
    );
    text
}

/// The names of [`EXPORTED`] a new `harness` chat's agent has.
fn seen(daemon: &Daemon, exported: &[(&str, &str)], harness: &str) -> Vec<&'static str> {
    let ask = format!("envs: {}", EXPORTED.map(|(name, _)| name).join(","));
    let text = shell(daemon, exported, &["new", "--quiet", "--harness", harness, &ask]);
    names(&text)
}

/// The names of [`EXPORTED`] that are set in the agent's answer, somewhere in `text`.
fn names(text: &str) -> Vec<&'static str> {
    let answer = text.find('{').and_then(|at| {
        serde_json::Deserializer::from_str(&text[at..]).into_iter::<Value>().next()?.ok()
    });
    let answer = answer.unwrap_or_else(|| panic!("no answer in {text:?}"));
    EXPORTED.map(|(name, _)| name).into_iter().filter(|name| answer[name] != "").collect()
}

/// The names of [`EXPORTED`] the agent of the open chat `session` has.
async fn seen_in(daemon: &Daemon, session: &str) -> Vec<&'static str> {
    let ask = format!("envs: {}", EXPORTED.map(|(name, _)| name).join(","));
    names(&said(daemon, session, &ask).await)
}

/// What the agent of the open chat `session` answers to `ask`.
async fn said(daemon: &Daemon, session: &str, ask: &str) -> String {
    let before = daemon.events(session).len();
    let reply = daemon
        .rpc()
        .await
        .call(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": ask}]}),
        )
        .await;
    assert_eq!(reply["stopReason"], "end_turn", "{reply}");
    let events = daemon.events(session).split_off(before);
    let said = events.iter().filter_map(|e| {
        let update = &e["msg"]["params"]["update"];
        (update["sessionUpdate"] == "agent_message_chunk")
            .then(|| update["content"]["text"].as_str())?
    });
    said.collect()
}

fn none_of_ours(when: &str, harness: &str, seen: &[&str]) {
    let ours: Vec<_> = seen.iter().filter(|name| OWN.contains(name)).collect();
    assert!(ours.is_empty(), "{when}: the {harness} agent has {ours:?}");
}

/// The daemon is started by a command.
#[test]
fn agents_of_a_daemon_a_command_started() {
    let mut daemon = Daemon::new("ownsh", "approve-all");
    daemon.sigterm();
    harnesses(&daemon);
    let first = seen(&daemon, &EXPORTED, "claude");
    let codex = seen(&daemon, &EXPORTED, "codex");
    // A later chat, from another shell.
    let later = seen(&daemon, &[], "claude");
    shell(&daemon, &[], &["daemon", "stop"]);
    none_of_ours("first chat", "claude", &first);
    none_of_ours("second chat", "codex", &codex);
    none_of_ours("a later chat", "claude", &later);
    // The person's own keys for their agent arrive.
    assert_eq!(first, PERSONS, "claude");
}

/// The daemon ran before the shell that starts the chat.
#[test]
fn agents_of_a_daemon_that_ran_before() {
    let mut daemon = Daemon::new("ownrun", "approve-all");
    daemon.sigterm();
    harnesses(&daemon);
    daemon.start();
    for harness in ["claude", "codex"] {
        none_of_ours("daemon ran before", harness, &seen(&daemon, &EXPORTED, harness));
    }
}

/// The daemon's own environment has them. The agents still reach the daemon through its socket.
#[test]
fn agents_reach_the_daemon_through_its_socket() {
    let mut daemon = Daemon::with_env("ownhas", "approve-all", &EXPORTED);
    daemon.sigterm();
    harnesses(&daemon);
    daemon.start();
    for harness in ["claude", "codex"] {
        none_of_ours("the daemon has it", harness, &seen(&daemon, &[], harness));
        let read = |end: &str| {
            std::fs::read_to_string(daemon.home.join(format!("{harness}.{end}"))).unwrap()
        };
        assert_eq!(read("exit").trim(), "0", "{harness}: {}", read("err"));
        assert!(!read("ls").trim().is_empty(), "{harness} listed no session");
    }
}

/// An update while chats are open: the new build takes over, and nobody restarts anything. The same
/// holds for a new chat and for one that was open.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn agents_of_new_and_open_chats_after_an_update() {
    let mut env = EXPORTED.to_vec();
    env.push(("ACPMUX_TEST_QUIET_RESPAWN_MS", "300"));
    let mut daemon = Daemon::with_env("ownupd", "approve-all", &env);
    daemon.sigterm();
    harnesses(&daemon);
    let exe = daemon.home.join("bin").join("acpmux");
    std::fs::create_dir_all(exe.parent().unwrap()).unwrap();
    std::fs::copy(daemon_env::bin(), &exe).unwrap();
    daemon.exe = exe.clone();
    daemon.start();
    let open = new_session(&daemon).await;
    let before = seen_in(&daemon, &open).await;
    assert!(PERSONS.iter().all(|name| before.contains(name)), "{before:?}");

    std::fs::rename(&exe, exe.with_extension("backup")).unwrap();
    std::fs::copy(daemon_env::bin(), &exe).unwrap();
    // The daemon the update starts has the old one's environment.
    daemon.take_over();
    for harness in ["claude", "codex"] {
        none_of_ours("a new chat", harness, &seen(&daemon, &[], harness));
    }
    none_of_ours("the open chat", "claude", &seen_in(&daemon, &open).await);
}

/// A harness whose own settings name one of them has it.
#[test]
fn a_harness_that_sets_one_itself_has_it() {
    let mut daemon = Daemon::with_env("ownset", "approve-all", &EXPORTED);
    daemon.sigterm();
    harnesses(&daemon);
    daemon.start();
    assert!(seen(&daemon, &[], "given").contains(&"CMUX_TOKEN"));
}

/// Every name of the list, for each family.
#[test]
fn every_family_is_started_without_every_name() {
    let own = acpmux::config::NOT_FOR_AGENTS;
    let env: Vec<(&str, &str)> = own.iter().map(|name| (*name, "made-up")).collect();
    let mut daemon = Daemon::with_env("ownall", "approve-all", &env);
    daemon.sigterm();
    let families = ["other", "claude", "codex", "gemini", "grok", "opencode"];
    let harnesses: serde_json::Map<String, Value> = families
        .iter()
        .map(|f| match *f {
            "other" => ("other".to_owned(), json!({"argv": ["python3", FAKE]})),
            f => (f.to_owned(), json!({"argv": ["python3", FAKE], "family": f})),
        })
        .collect();
    std::fs::write(
        daemon.home.join("config.json"),
        json!({"harnesses": harnesses, "defaultHarness": "other"}).to_string(),
    )
    .unwrap();
    daemon.start();
    let ask = format!("envs: {}", own.join(","));
    for family in families {
        let text = shell(&daemon, &[], &["new", "--quiet", "--harness", family, &ask]);
        let answer: Value = serde_json::from_str(text.trim()).unwrap();
        let answer = answer.as_object().unwrap();
        assert_eq!(answer.len(), own.len(), "{family} was not asked for every name");
        let got: Vec<_> = answer.iter().filter(|(_, v)| *v != "").map(|(k, _)| k).collect();
        assert!(got.is_empty(), "the {family} agent has {got:?}");
    }
}

/// The sign-in a Chief on a Cloud machine gives its own sessions (`_meta.acpmux.credentials`,
/// optchat-chief `turn_credential.rs`) arrives as before.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_chiefs_session_has_the_sign_in_its_chief_gives_it() {
    use sha2::Digest;
    const SIGN_IN: &str = "sk-ant-oat01-made-up";
    let own = acpmux::config::NOT_FOR_AGENTS;
    let env: Vec<(&str, &str)> = own.iter().map(|name| (*name, "made-up")).collect();
    let mut daemon = Daemon::with_env("chiefenv", "approve-all", &env);
    daemon.sigterm();
    harnesses(&daemon);
    daemon.start();
    for name in ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY"] {
        let created = daemon
            .rpc()
            .await
            .call(
                "session/new",
                json!({"cwd": work(&daemon), "mcpServers": [],
                       "_meta": {"acpmux": {"tags": {"cmux.chief": "1"},
                                             "credentials": {"env": {name: SIGN_IN}}}}}),
            )
            .await;
        let session = created["sessionId"].as_str().unwrap_or_else(|| panic!("{created}"));
        // The agent says only the digest: acpmux takes the value out of what an agent says.
        let digest: String =
            sha2::Sha256::digest(SIGN_IN).iter().map(|byte| format!("{byte:02x}")).collect();
        let said = said(&daemon, session, &format!("env-sha256: {name}")).await;
        assert!(said.contains(&format!("{name}={digest}")), "{name}: {said}");
        none_of_ours("a Chief's session", "claude", &seen_in(&daemon, session).await);
    }
}
