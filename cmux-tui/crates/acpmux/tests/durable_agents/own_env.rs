//! cmux's own credentials reach no agent, however its daemon was started. Every value here is
//! made up.

use super::*;

/// What a person exports for a cmux command, and two keys they export for their agents.
const EXPORTED: [(&str, &str); 4] = [
    ("CMUX_TOKEN", "made-up"),
    ("CMUX_CLOUD_ACCESS_TOKEN", "made-up"),
    ("GITHUB_TOKEN", "made-up"),
    ("ANTHROPIC_API_KEY", "made-up"),
];
const OWN: [&str; 2] = ["CMUX_TOKEN", "CMUX_CLOUD_ACCESS_TOKEN"];
const PERSONS: [&str; 2] = ["GITHUB_TOKEN", "ANTHROPIC_API_KEY"];

/// The harnesses: the fake agent as each family, and one whose profile sets a cmux token.
fn harnesses(daemon: &Daemon) {
    let mut all = serde_json::Map::new();
    for family in ["claude", "codex"] {
        // Before it serves, it calls acpmux as an agent's shell does.
        let calls = format!(
            "\"$ACPMUX_BIN\" --json ls > {home}/{family}.ls 2> {home}/{family}.err; \
             echo $? > {home}/{family}.exit; exec python3 {FAKE}",
            home = daemon.home.display()
        );
        all.insert(family.into(), json!({"argv": ["sh", "-c", calls], "family": family}));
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

/// The folder of the chats: not the daemon's own state folder, which it refuses.
fn work(daemon: &Daemon) -> PathBuf {
    let folder = daemon.home.join("work");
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
    let before = daemon.events(session).len();
    let ask = format!("envs: {}", EXPORTED.map(|(name, _)| name).join(","));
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
    names(&said.collect::<String>())
}

fn none_of_ours(when: &str, harness: &str, seen: &[&str]) {
    let ours: Vec<_> = seen.iter().filter(|name| OWN.contains(name)).collect();
    assert!(ours.is_empty(), "{when}: the {harness} agent has {ours:?}");
}

/// The way the help says: a shell exports the token, then runs a command, which starts the daemon.
#[test]
fn a_daemon_started_by_a_shell_with_a_token_gives_it_to_no_agent() {
    let mut daemon = Daemon::new("ownsh", "approve-all");
    daemon.sigterm();
    harnesses(&daemon);
    let first = seen(&daemon, &EXPORTED, "claude");
    let codex = seen(&daemon, &EXPORTED, "codex");
    // A later chat, from a shell that exported nothing.
    let later = seen(&daemon, &[], "claude");
    shell(&daemon, &[], &["daemon", "stop"]);
    none_of_ours("first chat", "claude", &first);
    none_of_ours("second chat", "codex", &codex);
    none_of_ours("a later clean shell", "claude", &later);
    // The person's own keys for their agent still arrive.
    assert_eq!(first, PERSONS, "claude");
}

/// The daemon already ran when the shell exported the token.
#[test]
fn a_running_daemon_takes_no_token_from_a_shell() {
    let mut daemon = Daemon::new("ownrun", "approve-all");
    daemon.sigterm();
    harnesses(&daemon);
    daemon.start();
    for harness in ["claude", "codex"] {
        none_of_ours("daemon ran before", harness, &seen(&daemon, &EXPORTED, harness));
    }
}

/// A daemon that has the token in its own environment, as one an older build started: its agents
/// do not get it, and they still reach the daemon through its socket.
#[test]
fn a_daemon_that_has_a_token_gives_it_to_no_agent() {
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

/// An update while the app and its chats are open: the new build takes over the daemon that has
/// the token, and nobody restarts anything. Neither a new chat nor one that was open keeps it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_update_takes_the_token_from_new_and_open_chats() {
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
    // The daemon the update starts has the old one's environment, the token included.
    daemon.take_over();
    for harness in ["claude", "codex"] {
        none_of_ours("a new chat", harness, &seen(&daemon, &[], harness));
    }
    none_of_ours("the open chat", "claude", &seen_in(&daemon, &open).await);
}

/// A harness whose own settings name the variable keeps it: that is a person's choice.
#[test]
fn a_harness_that_sets_a_token_on_purpose_keeps_it() {
    let mut daemon = Daemon::with_env("ownset", "approve-all", &EXPORTED);
    daemon.sigterm();
    harnesses(&daemon);
    daemon.start();
    assert!(seen(&daemon, &[], "given").contains(&"CMUX_TOKEN"));
}

/// Every name of the list, for each family: a daemon that has them all gives none to an agent.
#[test]
fn no_agent_gets_any_of_cmuxs_own_credentials() {
    let own = acpmux::config::OWN_CREDENTIAL_ENV;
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
