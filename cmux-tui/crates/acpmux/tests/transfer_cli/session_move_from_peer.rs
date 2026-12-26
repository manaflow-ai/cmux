//! `acpmux session move CHAT --from HOST --machine local`: the chat's file is HOST's word, so
//! here it asks, and what waited in it runs once the person here continues it.
use super::session_move::prompt;
use super::*;

#[tokio::test]
async fn a_chat_moved_from_another_machine_asks_and_waits_here() {
    // An agent session id as agents make them: a guarded move takes no shorter one.
    let env = json!({"FAKE_SESSION_PREFIX": "fake-session-"});
    let there = Daemon::with_env("from-there", None, env.clone(), &[], "approve-all").await;
    let here = Daemon::with_env("from-here", Some(&there), env, &[], "ask").await;
    let cwd = there.home.join("project");
    std::fs::create_dir(&cwd).unwrap();
    let mut src = Rpc::connect(&there.socket).await;
    let new = json!({"cwd": cwd, "mcpServers": [],
                     "_meta": {"acpmux": {"permissionPolicy": "approve-all"}}});
    let made = src.call("session/new", new).await;
    let id = made["sessionId"].as_str().unwrap();
    src.call("session/prompt", prompt(id, "p-hi", "hi")).await;
    src.send_prompt(id, "p-turn", "until-cancel").await;
    src.notification("session/update", |p| p["update"]["content"]["text"] == "running").await;
    src.send_prompt(id, "p-a", "a").await;
    src.notification("_acpmux/prompt_accepted", |p| p["promptId"] == "p-a" && p["queued"] == true)
        .await;
    let destination = here.home.join("arrived");
    std::fs::create_dir(&destination).unwrap();
    let mut command = daemon_env::tokio_command(&here.home, daemon_env::Agents::Deny);
    command
        .args(["--json", "session", "move", id, "--from", "target", "--machine", "local"])
        .args(["--interrupt", "--cwd"])
        .arg(&destination)
        .env("PATH", format!("{}:{}", here.home.join("bin").display(), daemon_env::bare_path(&[])))
        .env("ACPMUX_HOME", &here.home)
        .env("ACPMUX_SOCKET", &here.socket)
        .kill_on_drop(true);
    let out = tokio::time::timeout(Duration::from_secs(45), command.output())
        .await
        .expect("session move completed")
        .expect("run session move");
    assert!(
        out.status.success(),
        "stdout={} stderr={}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    let receipt: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(receipt["moves"][0]["moved"], true, "{receipt}");
    let mut dst = Rpc::connect(&here.socket).await;
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(dst.texts(id, "user_message").await, ["hi", "until-cancel"], "its queue ran");
    let info = dst.call("_acpmux/info", json!({"sessionId": id})).await;
    assert_eq!(info["enforcement"]["policy"], "ask", "{info}");
    // The person's release lets what waited run.
    dst.call("_acpmux/session_hold", json!({"sessionId": id, "held": false})).await;
    let ask = json!({"sessions": [id], "until": ["ready"], "all": true, "timeoutMs": 20000});
    dst.call("_acpmux/wait", ask).await;
}
