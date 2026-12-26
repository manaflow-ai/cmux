//! `acpmux session move CHAT --from HOST --machine local`: the chat's file is HOST's word, so
//! here it asks, and what waited in it runs once the person here continues it.
use super::session_move::prompt;
use super::*;

const PERSON: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

/// `acpmux --json session move ID --from target --machine local EXTRA` on `here`: its receipt.
async fn move_here(here: &Daemon, id: &str, extra: &[&str]) -> Value {
    let mut command = daemon_env::tokio_command(&here.home, daemon_env::Agents::Deny);
    command
        .args(["--json", "session", "move", id, "--from", "target", "--machine", "local"])
        .args(extra)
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
    receipt["moves"][0].clone()
}

#[tokio::test]
async fn a_chat_moved_from_another_machine_asks_and_waits_here() {
    // An agent session id as agents make them: a guarded move takes no shorter one.
    let env = json!({"FAKE_SESSION_PREFIX": "fake-session-"});
    let there = Daemon::with_env("from-there", None, env.clone(), &[], "approve-all").await;
    let here = Daemon::with_person("from-here", Some(&there), env, &[], "ask", PERSON).await;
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
    let destination = destination.to_string_lossy().into_owned();
    move_here(&here, id, &["--interrupt", "--cwd", &destination]).await;
    let mut dst = Rpc::connect(&here.socket).await;
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(dst.texts(id, "user_message").await, ["hi", "until-cancel"], "its queue ran");
    let info = dst.call("_acpmux/info", json!({"sessionId": id})).await;
    assert_eq!(info["enforcement"]["policy"], "ask", "{info}");
    // Only the person's own release lets what waited run.
    let mut person = Rpc::connect_person(&here.socket, PERSON).await;
    person.call("_acpmux/session_hold", json!({"sessionId": id, "held": false})).await;
    let ask = json!({"sessions": [id], "until": ["ready"], "all": true, "timeoutMs": 20000});
    dst.call("_acpmux/wait", ask).await;
    // The turn that the move cut off is told first; then the prompt that waited runs.
    let ran = dst.texts(id, "user_message").await;
    assert!(ran.iter().any(|text| text == "a"), "{ran:?}");
}

/// The other machine says where its chat worked. With no `--cwd` its files go into a new folder
/// here, never into the folder of that name: it could name one a program reads its settings from.
#[tokio::test]
async fn files_from_another_machine_go_into_a_new_folder() {
    let env = json!({"FAKE_SESSION_PREFIX": "fake-session-"});
    let there = Daemon::with_env("new-there", None, env.clone(), &[], "approve-all").await;
    let here = Daemon::with_env("new-here", Some(&there), env, &[], "ask").await;
    let mut src = Rpc::connect(&there.socket).await;
    // A plain folder, and a repository with no origin, which goes as a bundle.
    for (rel, repo) in [(".config/tool", false), (".config/repo", true)] {
        let cwd = there.home.join(rel);
        std::fs::create_dir_all(&cwd).unwrap();
        std::fs::write(cwd.join("config"), "from there\n").unwrap();
        if repo {
            for args in [
                &["init", "-q", "-b", "main"][..],
                &["add", "config"],
                &["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "one"],
            ] {
                let git = std::process::Command::new("git").args(args).current_dir(&cwd).status();
                assert!(git.unwrap().success(), "{args:?}");
            }
        }
        let made = src.call("session/new", json!({"cwd": cwd, "mcpServers": []})).await;
        let id = made["sessionId"].as_str().unwrap();
        src.call("session/prompt", prompt(id, &format!("p-{repo}"), "hi")).await;
        let row = move_here(&here, id, &[]).await;
        let at = PathBuf::from(row["cwd"].as_str().unwrap());
        assert_eq!(std::fs::read_to_string(at.join("config")).unwrap(), "from there\n", "{row}");
        let parent = at.parent().unwrap();
        assert!(parent.ends_with("Projects/moved"), "{rel} landed in {at:?}");
        let home = parent.parent().unwrap().parent().unwrap();
        assert!(!home.join(rel).exists(), "{rel} was made here");
        let mut dst = Rpc::connect(&here.socket).await;
        let info = dst.call("_acpmux/info", json!({"sessionId": id})).await;
        assert_eq!(info["cwd"], row["cwd"], "{info}");
    }
}
