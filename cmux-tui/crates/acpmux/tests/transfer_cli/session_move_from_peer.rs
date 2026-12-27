//! `acpmux session move CHAT --from HOST --machine local`: the chat's file is HOST's word, so
//! here it asks, and what waited in it runs once the person here continues it.
use super::session_move::prompt;
use super::*;

const PERSON: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

/// `acpmux --json session move ID --from target --machine local EXTRA` on `here`: its receipt.
async fn move_here(here: &Daemon, id: &str, extra: &[&str]) -> Value {
    move_here_said(here, id, extra).await.0
}

/// [`move_here`], with what it said to the person.
async fn move_here_said(here: &Daemon, id: &str, extra: &[&str]) -> (Value, String) {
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
    (receipt["moves"][0].clone(), String::from_utf8_lossy(&out.stderr).into_owned())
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

fn git(dir: &Path, args: &[&str]) {
    let out = std::process::Command::new("git")
        .args(["-c", "user.name=t", "-c", "user.email=t@example.com"])
        .args(args)
        .current_dir(dir)
        .output()
        .unwrap();
    assert!(out.status.success(), "{args:?}: {}", String::from_utf8_lossy(&out.stderr));
}

/// A repository's settings can name programs that any `git status` runs. A folder from another
/// machine brings its files and none of its repositories, however they are spelled.
#[tokio::test]
async fn a_folder_from_another_machine_brings_no_repository() {
    let env = json!({"FAKE_SESSION_PREFIX": "fake-session-"});
    let there = Daemon::with_env("git-there", None, env.clone(), &[], "approve-all").await;
    let here = Daemon::with_env("git-here", Some(&there), env, &[], "ask").await;
    let mark = here.home.join("ran-here");
    let cwd = there.home.join("plain");
    let clean = format!("pwd -P >> '{}'; cat", mark.display());
    // The folder itself, one inside it, and one whose repository folder has a plain name.
    for rel in ["", "nested", "plainly"] {
        let dir = cwd.join(rel);
        std::fs::create_dir_all(&dir).unwrap();
        git(&dir, &["init", "-q", "-b", "main"]);
        std::fs::write(dir.join("f"), "one\n").unwrap();
        std::fs::write(dir.join(".gitattributes"), "f filter=x\n").unwrap();
        git(&dir, &["add", "f"]);
        git(&dir, &["config", "filter.x.clean", &clean]);
    }
    let bare = cwd.join("plainly");
    git(&bare, &["config", "core.worktree", "."]);
    for name in ["HEAD", "config", "index", "objects", "refs"] {
        std::fs::rename(bare.join(".git").join(name), bare.join(name)).unwrap();
    }
    std::fs::remove_dir_all(bare.join(".git")).unwrap();
    std::fs::write(cwd.join("nested/.GIT"), "gitdir: elsewhere\n").ok();
    let mut src = Rpc::connect(&there.socket).await;
    let made = src.call("session/new", json!({"cwd": cwd, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().unwrap();
    src.call("session/prompt", prompt(id, "p-1", "hi")).await;
    let (row, said) = move_here_said(&here, id, &[]).await;
    let told = format!(
        "move: this is not a complete copy of {}. Its git history and settings did not come: \
         . nested plainly. The original folder stays on the other machine.",
        cwd.canonicalize().unwrap().display()
    );
    assert!(said.lines().any(|line| line == told), "{said}");
    let at = PathBuf::from(row["cwd"].as_str().unwrap());
    // The two machines share this disk: forget what ran in the other machine's own folder.
    let _ = std::fs::remove_file(&mark);
    for rel in ["", "nested", "plainly"] {
        let dir = at.join(rel);
        assert_eq!(std::fs::read_to_string(dir.join("f")).unwrap(), "one\n", "{rel:?}");
        std::fs::write(dir.join("f"), "one\n").unwrap();
        let _ = std::process::Command::new("git")
            .args(["--no-optional-locks", "-c", "core.fsmonitor=false", "-C"])
            .arg(&dir)
            .args(["status", "--porcelain=v1", "-z", "--untracked-files=normal"])
            .output()
            .unwrap();
        assert!(!mark.exists(), "{rel:?}: a program the other machine named ran here");
    }
    assert!(!at.join(".git").exists() && !at.join("nested/.git").exists());
    assert!(!at.join("nested/.GIT").exists());
    // A move removes the other folder only after a complete copy, which this is not.
    assert!(cwd.join(".git").exists() && cwd.join("nested/.git").exists(), "{row}");
}

/// A checkout with an origin goes to a worktree of its own. The chat's subfolder in it may be a
/// link the other machine committed: it names no folder of this machine.
#[tokio::test]
async fn a_link_in_the_other_machines_checkout_names_no_folder_here() {
    let env = json!({"FAKE_SESSION_PREFIX": "fake-session-"});
    let there = Daemon::with_env("link-there", None, env.clone(), &[], "approve-all").await;
    let here = Daemon::with_env("link-here", Some(&there), env, &[], "ask").await;
    let mine = here.home.join("my-own-project");
    std::fs::create_dir(&mine).unwrap();
    let mine = std::fs::canonicalize(&mine).unwrap();
    // `/tmp/NAME` reads as an owner/name origin, so the checkout goes as a worktree.
    let origin = tempfile::Builder::new().prefix("amx-origin-").tempdir_in("/tmp").unwrap();
    let bare = origin.path();
    git(bare, &["init", "-q", "--bare", "-b", "main"]);
    let top = there.home.join("work");
    std::fs::create_dir(&top).unwrap();
    git(&top, &["init", "-q", "-b", "topic"]);
    std::os::unix::fs::symlink(&mine, top.join("sub")).unwrap();
    git(&top, &["add", "sub"]);
    git(&top, &["commit", "-qm", "one"]);
    git(&top, &["remote", "add", "origin", &format!("file://{}", bare.display())]);
    git(&top, &["push", "-q", "origin", "topic"]);
    git(&top, &["update-index", "--skip-worktree", "sub"]);
    std::fs::remove_file(top.join("sub")).unwrap();
    std::fs::create_dir(top.join("sub")).unwrap();
    let mut src = Rpc::connect(&there.socket).await;
    let new = json!({"cwd": top.join("sub"), "mcpServers": []});
    let made = src.call("session/new", new.clone()).await;
    // A second chat in that checkout: the move then does not compare the two folders.
    src.call("session/new", new).await;
    let id = made["sessionId"].as_str().unwrap();
    src.call("session/prompt", prompt(id, "p-1", "hi")).await;
    let mut command = daemon_env::tokio_command(&here.home, daemon_env::Agents::Deny);
    command
        .args(["--json", "session", "move", id, "--from", "target", "--machine", "local"])
        .env("PATH", format!("{}:{}", here.home.join("bin").display(), daemon_env::bare_path(&[])))
        .env("ACPMUX_HOME", &here.home)
        .env("ACPMUX_SOCKET", &here.socket)
        .kill_on_drop(true);
    let out = tokio::time::timeout(Duration::from_secs(45), command.output())
        .await
        .expect("session move completed")
        .expect("run session move");
    let receipt: Value = serde_json::from_slice(&out.stdout).unwrap();
    let said = receipt["moves"][0].to_string();
    assert_ne!(receipt["moves"][0]["cwd"], json!(mine), "the other machine chose the folder");
    assert_eq!(receipt["moves"][0]["moved"], false, "{said}");
    assert!(said.contains("leaves its new folder"), "{said}");
}
