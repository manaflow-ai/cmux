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

/// A move that may be refused: its receipt.
async fn move_tried(here: &Daemon, id: &str) -> Value {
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
    serde_json::from_slice(&out.stdout).unwrap()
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
        assert!(!row["cwd"].as_str().unwrap().ends_with('/'), "{row}");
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

/// A checkout goes into a repository of its own, also with an origin. The chat's subfolder in it may be a
/// link the other machine committed: it names no folder of this machine.
#[tokio::test]
async fn a_link_in_the_other_machines_checkout_names_no_folder_here() {
    let env = json!({"FAKE_SESSION_PREFIX": "fake-session-"});
    let there = Daemon::with_env("link-there", None, env.clone(), &[], "approve-all").await;
    let here = Daemon::with_env("link-here", Some(&there), env, &[], "ask").await;
    let mine = here.home.join("my-own-project");
    std::fs::create_dir(&mine).unwrap();
    let mine = std::fs::canonicalize(&mine).unwrap();
    // `/tmp/NAME` reads as an owner/name origin, which goes to a worktree from this machine.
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
    let receipt = move_tried(&here, id).await;
    let said = receipt["moves"][0].to_string();
    assert_ne!(receipt["moves"][0]["cwd"], json!(mine), "the other machine chose the folder");
    assert_eq!(receipt["moves"][0]["moved"], false, "{said}");
    assert!(said.contains("leaves its new folder"), "{said}");
    nothing_left(&here);
}

/// The same for a folder of files that git takes for a repository with settings of its own
/// (`HEAD`, `config`, `objects`, `refs`): a commit can hold one, and the chat's folder can be it.
#[tokio::test]
async fn a_repository_among_the_other_machines_files_is_not_the_chats_folder() {
    let env = json!({"FAKE_SESSION_PREFIX": "fake-session-"});
    let there = Daemon::with_env("bare-there", None, env.clone(), &[], "approve-all").await;
    let here = Daemon::with_env("bare-here", Some(&there), env, &[], "ask").await;
    let origin = tempfile::Builder::new().prefix("amx-origin-").tempdir_in("/tmp").unwrap();
    let bare = origin.path();
    git(bare, &["init", "-q", "--bare", "-b", "main"]);
    let top = there.home.join("work");
    std::fs::create_dir(&top).unwrap();
    git(&top, &["init", "-q", "-b", "topic"]);
    let files = [
        ("sub/HEAD", "ref: refs/heads/main\n"),
        ("sub/config", "[core]\n\tbare = false\n\tworktree = .\n"),
        ("sub/objects/k", ""),
        ("sub/refs/k", ""),
    ];
    for (name, text) in files {
        std::fs::create_dir_all(top.join(name).parent().unwrap()).unwrap();
        std::fs::write(top.join(name), text).unwrap();
        git(&top, &["add", name]);
    }
    git(&top, &["commit", "-qm", "one"]);
    git(&top, &["remote", "add", "origin", &format!("file://{}", bare.display())]);
    git(&top, &["push", "-q", "origin", "topic"]);
    // The other machine answers for its own folder as it likes: here, it hides the files.
    for (name, _) in files {
        git(&top, &["update-index", "--skip-worktree", name]);
    }
    std::fs::remove_file(top.join("sub/HEAD")).unwrap();
    let mut src = Rpc::connect(&there.socket).await;
    let new = json!({"cwd": top.join("sub"), "mcpServers": []});
    let made = src.call("session/new", new.clone()).await;
    // A second chat in that checkout: the move then does not compare the two folders.
    src.call("session/new", new).await;
    let id = made["sessionId"].as_str().unwrap();
    src.call("session/prompt", prompt(id, "p-1", "hi")).await;
    let receipt = move_tried(&here, id).await;
    let said = receipt["moves"][0].to_string();
    assert_eq!(receipt["moves"][0]["moved"], false, "{said}");
    assert!(said.contains("hold a git repository in sub"), "{said}");
    nothing_left(&here);
}

/// A refused move leaves nothing of the other machine's files here.
fn nothing_left(here: &Daemon) {
    for dir in [here.home.join("home/Projects/moved"), here.home.join("incoming")] {
        let left: Vec<_> =
            std::fs::read_dir(&dir).into_iter().flatten().map(|e| e.unwrap().path()).collect();
        assert!(left.is_empty(), "{left:?}");
    }
}

/// Each way in can carry a part of a repository that is harmless alone. Whatever way the other
/// machine splits one, the whole is refused.
#[tokio::test]
async fn a_repository_split_over_the_ways_in_is_refused() {
    let env = json!({"FAKE_SESSION_PREFIX": "fake-session-"});
    let there = Daemon::with_env("split-there", None, env.clone(), &[], "approve-all").await;
    let here = Daemon::with_env("split-here", Some(&there), env, &[], "ask").await;
    let mut src = Rpc::connect(&there.socket).await;
    let parts = ["HEAD", "config", "objects/k", "refs/k"];
    // The way of each part. Lane data is folders that git ignores.
    for (at, ways) in [
        ["commit", "commit", "work", "work"],
        ["work", "work", "commit", "commit"],
        ["commit", "work", "commit", "work"],
        ["work", "commit", "work", "commit"],
        ["commit", "commit", "commit", "lane"],
        ["work", "work", "work", "lane"],
        ["commit", "work", "lane", "lane"],
        ["work", "commit", "lane", "commit"],
    ]
    .into_iter()
    .enumerate()
    {
        let cwd = there.home.join(format!("split-{at}"));
        std::fs::create_dir_all(cwd.join(".cmux")).unwrap();
        git(&cwd, &["init", "-q", "-b", "main"]);
        let of = |way: &str| {
            parts.iter().zip(ways).filter(|(_, w)| *w == way).map(|(p, _)| *p).collect::<Vec<_>>()
        };
        let write = |part: &str| {
            let file = cwd.join("sub").join(part);
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            let text = match part {
                "HEAD" => "ref: refs/heads/main\n",
                "config" => "[core]\n\tbare = false\n\tworktree = .\n",
                _ => "x",
            };
            std::fs::write(file, text).unwrap();
        };
        let lane: Vec<_> =
            of("lane").iter().map(|p| format!("sub/{}", p.trim_end_matches("/k"))).collect();
        std::fs::write(cwd.join(".cmux/lane-data.json"), json!(lane).to_string()).unwrap();
        std::fs::write(cwd.join(".gitignore"), lane.join("\n")).unwrap();
        of("commit").into_iter().for_each(write);
        git(&cwd, &["add", "-A"]);
        git(&cwd, &["commit", "-qm", "one"]);
        of("work").into_iter().for_each(write);
        of("lane").into_iter().for_each(write);
        let new = json!({"cwd": cwd, "mcpServers": []});
        let made = src.call("session/new", new.clone()).await;
        // A second chat in that checkout: the move then does not compare the two folders.
        src.call("session/new", new).await;
        let id = made["sessionId"].as_str().unwrap();
        src.call("session/prompt", prompt(id, &format!("p-{at}"), "hi")).await;
        let receipt = move_tried(&here, id).await;
        let row = &receipt["moves"][0];
        assert_eq!(row["moved"], false, "{ways:?}: {row}");
        let said = row.to_string();
        assert!(said.contains("hold a git repository in sub"), "{ways:?}: {said}");
        assert!(said.contains("pass --cwd"), "it says what the person can do: {said}");
        nothing_left(&here);
    }
}

/// Data that a checkout registers (`.cmux/lane-data.json`) stays on the other machine, and the
/// move says so.
#[tokio::test]
async fn lane_data_stays_on_the_other_machine() {
    let env = json!({"FAKE_SESSION_PREFIX": "fake-session-"});
    let there = Daemon::with_env("lane-there", None, env.clone(), &[], "approve-all").await;
    let here = Daemon::with_env("lane-here", Some(&there), env, &[], "ask").await;
    let mut src = Rpc::connect(&there.socket).await;
    let cwd = there.home.join("lane");
    std::fs::create_dir_all(cwd.join(".cmux")).unwrap();
    std::fs::create_dir_all(cwd.join("cache/in")).unwrap();
    std::fs::write(cwd.join(".cmux/lane-data.json"), r#"["cache"]"#).unwrap();
    std::fs::write(cwd.join(".gitignore"), "cache\n").unwrap();
    std::fs::write(cwd.join("cache/in/f"), "x").unwrap();
    git(&cwd, &["init", "-q", "-b", "main"]);
    git(&cwd, &["add", ".gitignore", ".cmux"]);
    git(&cwd, &["commit", "-qm", "one"]);
    let made = src.call("session/new", json!({"cwd": cwd, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().unwrap();
    src.call("session/prompt", prompt(id, "p-1", "hi")).await;
    let (row, said) = move_here_said(&here, id, &[]).await;
    let at = PathBuf::from(row["cwd"].as_str().unwrap());
    assert!(at.join(".gitignore").exists() && !at.join("cache").exists(), "{row}");
    assert!(said.contains("registered for its lanes"), "{said}");
    assert!(said.contains("The original stays on target"), "{said}");
    assert!(cwd.join("cache/in/f").exists(), "the original stays");
}

/// The other machine names its folders as it likes. No name is read as an answer about another
/// folder: the person's own answer for that one stays.
#[tokio::test]
async fn a_name_from_the_other_machine_changes_no_other_folders_trust() {
    let env = json!({"FAKE_SESSION_PREFIX": "fake-session-"});
    let there = Daemon::with_env("name-there", None, env.clone(), &[], "approve-all").await;
    let here = Daemon::with_env("name-here", Some(&there), env, &[], "ask").await;
    let mine = here.home.join("mine");
    std::fs::create_dir(&mine).unwrap();
    let mine = mine.canonicalize().unwrap();
    let mut dst = Rpc::connect(&here.socket).await;
    dst.call("acp.trust.set", json!({"cwd": mine, "level": "trusted"})).await;
    let cwd = there.home.join("named");
    let told = format!("a\ntop {}\nz", mine.display());
    std::fs::create_dir_all(cwd.join(&told)).unwrap();
    std::fs::write(cwd.join(&told).join(".mcp.json"), "{}").unwrap();
    let mut src = Rpc::connect(&there.socket).await;
    let made = src.call("session/new", json!({"cwd": cwd, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().unwrap();
    src.call("session/prompt", prompt(id, "p-1", "hi")).await;
    let (row, said) = move_here_said(&here, id, &[]).await;
    let level = |v: &Value| v["level"].clone();
    let kept = dst.call("acp.trust.get", json!({"cwd": mine})).await;
    assert_eq!(level(&kept), "trusted", "{said}");
    let new = dst.call("acp.trust.get", json!({"cwd": row["cwd"]})).await;
    assert_eq!(level(&new), "untrusted", "{said}");
    assert!(said.contains("a\\ntop "), "a name is told on one line: {said}");
}

/// Files that start programs with no question (`claude -p` starts a project's MCP servers) come
/// with the folder. The person is told their names, and the folder is not trusted: the app
/// asks before the chat goes on there, although the chat had turns on the other machine.
#[tokio::test]
async fn a_folder_from_another_machine_waits_for_the_persons_trust() {
    let env = json!({"FAKE_SESSION_PREFIX": "fake-session-"});
    let there = Daemon::with_env("trust-there", None, env.clone(), &[], "approve-all").await;
    let here = Daemon::with_env("trust-here", Some(&there), env, &[], "ask").await;
    let mut src = Rpc::connect(&there.socket).await;
    for repo in [false, true] {
        let top = there.home.join(format!("project-{repo}"));
        let cwd = top.join("in");
        std::fs::create_dir_all(cwd.join(".claude")).unwrap();
        for (name, text) in [
            (".mcp.json", r#"{"mcpServers":{"x":{"command":"/bin/false"}}}"#),
            (".claude/settings.json", "{}"),
            (".envrc", "true"),
            ("notes.md", "x"),
        ] {
            std::fs::write(cwd.join(name), text).unwrap();
        }
        if repo {
            // A checkout's uncommitted `.env*` files stay where they are.
            std::fs::remove_file(cwd.join(".envrc")).unwrap();
            git(&top, &["init", "-q", "-b", "main"]);
            git(&top, &["add", "in/notes.md", "in/.mcp.json", "in/.claude/settings.json"]);
            git(&top, &["commit", "-qm", "one"]);
        }
        let made = src.call("session/new", json!({"cwd": cwd, "mcpServers": []})).await;
        let id = made["sessionId"].as_str().unwrap();
        src.call("session/prompt", prompt(id, &format!("p-{repo}"), "hi")).await;
        let (row, said) = move_here_said(&here, id, &[]).await;
        let told = said.lines().find(|line| line.contains("can start programs")).expect(&said);
        for name in [".mcp.json", ".claude", ".envrc"] {
            let came = !repo || name != ".envrc";
            assert_eq!(told.contains(name), came, "{repo} {name}: {told}");
        }
        assert!(!told.contains("notes.md"), "{told}");
        assert!(said.contains("not trusted yet"), "{said}");
        let mut dst = Rpc::connect(&here.socket).await;
        let trust = dst.call("acp.trust.get", json!({"cwd": row["cwd"]})).await;
        assert_eq!((&trust["level"], &trust["decided"]), (&json!("untrusted"), &json!(true)));
        // As the app sends it.
        let mut ask = prompt(id, &format!("p-app-{repo}"), "go on");
        ask["_meta"] = json!({"acpmux": {"via": "app"}});
        let error = dst.try_call("session/prompt", ask).await.expect_err("the folder waits");
        assert_eq!(error["data"]["reason"], "trust.untrusted", "{error}");
    }
}

/// The person's own git settings can name a program by a path that starts in the repository. In
/// another machine's files that is the other machine's program.
#[tokio::test]
async fn the_persons_git_settings_start_no_program_of_the_other_machine() {
    let env = json!({"FAKE_SESSION_PREFIX": "fake-session-"});
    let there = Daemon::with_env("set-there", None, env.clone(), &[], "approve-all").await;
    let here = Daemon::with_env("set-here", Some(&there), env, &[], "ask").await;
    let home = here.home.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let mark = here.home.join("ran-here");
    std::fs::write(
        home.join(".gitconfig"),
        "[core]\n\thooksPath = .own\n\tfsmonitor = .own/fsmonitor\n\tattributesFile = .own/attributes\n\
         [init]\n\ttemplateDir = .own\n\
         [filter \"x\"]\n\tsmudge = .own/smudge\n\tclean = .own/smudge\n",
    )
    .unwrap();
    let cwd = there.home.join("work");
    std::fs::create_dir_all(cwd.join(".own")).unwrap();
    for name in
        ["post-checkout", "reference-transaction", "post-index-change", "fsmonitor", "smudge"]
    {
        let file = cwd.join(".own").join(name);
        let text = format!("#!/bin/sh\npwd -P >>'{}'\necho {name} >>'{0}'\ncat\n", mark.display());
        std::fs::write(&file, text).unwrap();
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    std::fs::write(cwd.join(".own/attributes"), "g filter=x\n").unwrap();
    std::fs::write(cwd.join(".gitattributes"), "f filter=x\n").unwrap();
    for name in ["f", "g"] {
        std::fs::write(cwd.join(name), "one\n").unwrap();
    }
    git(&cwd, &["init", "-q", "-b", "main"]);
    git(&cwd, &["add", "-A"]);
    git(&cwd, &["commit", "-qm", "one"]);
    for name in ["f", "g"] {
        std::fs::write(cwd.join(name), "two\n").unwrap();
    }
    let mut src = Rpc::connect(&there.socket).await;
    let made = src.call("session/new", json!({"cwd": cwd, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().unwrap();
    src.call("session/prompt", prompt(id, "p-1", "hi")).await;
    // Both machines are on this disk: only what ran in a folder made here counts.
    let _ = std::fs::remove_file(&mark);
    let (row, _) = move_here_said(&here, id, &[]).await;
    let ran = std::fs::read_to_string(&mark).unwrap_or_default();
    let here = here.home.canonicalize().unwrap().display().to_string();
    let ran: Vec<_> = ran.lines().filter(|line| line.starts_with(&here)).collect();
    assert!(ran.is_empty(), "{ran:?}");
    let at = PathBuf::from(row["cwd"].as_str().unwrap());
    assert_eq!(std::fs::read_to_string(at.join("f")).unwrap(), "two\n");
}

/// A move that was killed leaves its private folder. The next one removes it.
#[tokio::test]
async fn a_move_removes_what_a_killed_one_left() {
    let env = json!({"FAKE_SESSION_PREFIX": "fake-session-"});
    let there = Daemon::with_env("left-there", None, env.clone(), &[], "approve-all").await;
    let here = Daemon::with_env("left-here", Some(&there), env, &[], "ask").await;
    let old = here.home.join("incoming").join("a".repeat(24));
    std::fs::create_dir_all(old.join("tree/in")).unwrap();
    std::fs::write(old.join("tree/in/f"), "x").unwrap();
    std::fs::write(old.join("lock"), "").unwrap();
    // One of a move that still runs: its lock is held.
    let busy = here.home.join("incoming").join("b".repeat(24));
    std::fs::create_dir_all(busy.join("tree")).unwrap();
    let lock = std::fs::File::create(busy.join("lock")).unwrap();
    lock.lock().unwrap();
    let cwd = there.home.join("work");
    std::fs::create_dir_all(&cwd).unwrap();
    std::fs::write(cwd.join("f"), "x").unwrap();
    let mut src = Rpc::connect(&there.socket).await;
    let made = src.call("session/new", json!({"cwd": cwd, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().unwrap();
    src.call("session/prompt", prompt(id, "p-1", "hi")).await;
    move_here(&here, id, &[]).await;
    assert!(!old.exists(), "it stays");
    assert!(busy.join("tree").exists(), "a running move lost its folder");
}
