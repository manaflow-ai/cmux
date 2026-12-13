//! An agent stops its own background task from its shell: `acpmux bg stop` (`cli/bg.rs`).
//!
//! On 2026-12-03 a Chief subagent started CI waiters as daemon tasks (acpmux's Bash hook moves a
//! long wait into one, `bg_hook.rs`) and could not stop the duplicates: Claude Code's TaskStop
//! does not know `bg-` ids, and its chat listed no `bg_stop` tool. The CLI is in every agent's
//! shell; like `bg_stop` it reaches only the tasks its caller started.

use super::*;

/// The chat's agent's shell: `acpmux ARGS` with the session id, caller token and token socket
/// the daemon put in that agent's env, and `extra` on top. Its exit status, stdout and stderr.
fn agent_cli(
    daemon: &Daemon,
    session: &str,
    token: &str,
    extra: &[(&str, &str)],
    args: &[&str],
) -> (bool, String, String) {
    let out = daemon_env::acpmux(&daemon.home)
        .args(args)
        .env("ACPMUX_HOME", &daemon.home)
        .env("ACPMUX_SOCKET", &daemon.socket)
        .env("ACPMUX_SESSION_ID", session)
        .env("ACPMUX_SESSION_TOKEN", token)
        .env("ACPMUX_SESSION_TOKEN_SOCKET", &daemon.socket)
        .envs(extra.iter().copied())
        .output()
        .expect("run acpmux");
    let text = |b: &[u8]| String::from_utf8_lossy(b).into_owned();
    (out.status.success(), text(&out.stdout), text(&out.stderr))
}

#[tokio::test]
async fn an_agent_stops_its_own_background_task_from_its_shell_and_no_one_elses() {
    let daemon = Daemon::new("bgclistop", "approve-all");
    let session = new_session(&daemon).await;
    let token = agent_env(&daemon, &session, "ACPMUX_SESSION_TOKEN").await;
    let cli = |args: &[&str]| agent_cli(&daemon, &session, &token, &[], args);

    let (ok, out, err) = cli(&["--json", "bg", "start", "echo started; sleep 60"]);
    assert!(ok, "{err}");
    let started: Value = serde_json::from_str(&out).unwrap_or_else(|e| panic!("{e}: {out}"));
    let id = started["id"].as_str().unwrap_or_else(|| panic!("{started}")).to_owned();
    assert!(id.starts_with("bg-"), "{started}");

    // Its output, read from the shell.
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let (ok, out, err) = cli(&["bg", "output", &id]);
        assert!(ok, "{err}");
        if out.contains("started") {
            break;
        }
        assert!(Instant::now() < deadline, "the task's output never showed: {out:?}");
        std::thread::sleep(Duration::from_millis(100));
    }

    // Not another chat's agent: neither with its own session nor with this chat's id.
    let other = new_session(&daemon).await;
    let other_token = agent_env(&daemon, &other, "ACPMUX_SESSION_TOKEN").await;
    let (ok, _, err) = agent_cli(&daemon, &other, &other_token, &[], &["bg", "stop", &id]);
    assert!(!ok, "another chat stopped this chat's task: {err}");
    let (ok, _, err) = agent_cli(&daemon, &session, &other_token, &[], &["bg", "stop", &id]);
    assert!(!ok, "another chat's token stopped this chat's task: {err}");
    // Nor a Claude Code subagent of this chat: the lead started it.
    let sub = [("ACPMUX_CALLER_SUBAGENT", "Explore:a0a68e7af3df5967e")];
    let (ok, _, err) = agent_cli(&daemon, &session, &token, &sub, &["bg", "stop", &id]);
    assert!(!ok, "a subagent stopped its lead's task");
    assert!(err.contains("not by you"), "{err}");
    let (ok, out, err) = cli(&["--json", "bg", "list"]);
    assert!(ok, "{err}");
    let listed: Value = serde_json::from_str(&out).unwrap_or_else(|e| panic!("{e}: {out}"));
    assert_eq!(listed["tasks"][0]["state"], "running", "a refused stop stopped it: {listed}");

    // Its own agent stops it.
    let (ok, out, err) = cli(&["--json", "bg", "stop", &id]);
    assert!(ok, "{err}");
    let stopped: Value = serde_json::from_str(&out).unwrap_or_else(|e| panic!("{e}: {out}"));
    assert_eq!(stopped["state"], "stopped", "{stopped}");
    let (ok, out, err) = cli(&["bg", "list"]);
    assert!(ok, "{err}");
    assert!(out.contains(&format!("{id}  [stopped]")), "{out}");
}
