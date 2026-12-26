//! A chat's folder while an administrator forces `DisableFileTransfer`. The policy is the
//! process's, so each test runs itself again with it.

use super::*;

/// Runs the test `name` again with the policy forced; false in that second run.
fn ran_with_policy(name: &str, top: &Path) -> bool {
    const CHILD: &str = "ACPMUX_TEST_POLICY_CHILD";
    if std::env::var_os(CHILD).is_some() {
        return false;
    }
    let policy = top.join("managed");
    let text = if cfg!(target_os = "macos") {
        "<plist version=\"1.0\"><dict><key>DisableFileTransfer</key><true/></dict></plist>"
    } else {
        r#"{"DisableFileTransfer": true}"#
    };
    std::fs::write(&policy, text).unwrap();
    let ran = StdCommand::new(std::env::current_exe().unwrap())
        .args([name, "--nocapture"])
        .env(CHILD, "1")
        .env("CMUX_NEXT_MANAGED_PREFS_FILE", &policy)
        .output()
        .unwrap();
    let said = String::from_utf8_lossy(&ran.stdout).into_owned();
    let why = String::from_utf8_lossy(&ran.stderr).into_owned();
    assert!(ran.status.success() && said.contains("1 passed"), "{said}{why}");
    true
}

fn args(cwd: Option<String>) -> MoveArgs {
    MoveArgs {
        sessions: vec![],
        host: "vm-b".into(),
        all_idle: false,
        interrupt: false,
        after_turn: false,
        turn_timeout: std::time::Duration::from_secs(60),
        leave_dirty: false,
        carry_changes: false,
        cwd,
        dry_run: false,
        resume_there: false,
        from: None,
        slow_ok: false,
        from_snapshot: false,
        as_harness: None,
        send_env: Vec::new(),
    }
}

fn remote(home: &Path) -> RemoteDaemon {
    RemoteDaemon {
        home: home.to_string_lossy().into_owned(),
        socket: String::new(),
        disk_free: None,
        harnesses: None,
        rate: None,
        copy_secs: None,
    }
}

fn git_in(dir: &Path, words: &[&str]) -> String {
    let out = StdCommand::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.name=t", "-c", "user.email=t@example.com"])
        .args(["-c", "commit.gpgsign=false"])
        .args(words)
        .output()
        .unwrap();
    assert!(out.status.success(), "{words:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).into_owned()
}

/// Uncommitted work cannot go, so the move is refused before its branch is on origin.
#[tokio::test]
async fn a_refused_move_pushes_no_branch() {
    let dir = tempfile::tempdir().unwrap();
    let top = std::fs::canonicalize(dir.path()).unwrap();
    if ran_with_policy("a_refused_move_pushes_no_branch", &top) {
        return;
    }
    let (origin, cwd) = (top.join("origin.git"), top.join("widget"));
    for made in [&origin, &cwd] {
        std::fs::create_dir_all(made).unwrap();
    }
    git_in(&origin, &["init", "-q", "--bare"]);
    git_in(&cwd, &["init", "-q", "-b", "work"]);
    std::fs::write(cwd.join("a.txt"), "one").unwrap();
    git_in(&cwd, &["add", "."]);
    git_in(&cwd, &["commit", "-q", "-m", "one"]);
    git_in(&cwd, &["remote", "add", "origin", "https://github.com/acme/widget.git"]);
    git_in(&cwd, &["config", "remote.origin.pushurl", &origin.to_string_lossy()]);
    std::fs::write(cwd.join("a.txt"), "two").unwrap();

    let target =
        Target { name: "vm-b".into(), ssh: "move-test.invalid".into(), ..Default::default() };
    let (remote, args) = (remote(&top), args(None));
    let of = FolderOf {
        cwd: &cwd,
        home: &top,
        target: &target,
        remote: &remote,
        args: &args,
        source: &Source::Here,
    };
    let staged = stage(&of, "chat").await;
    assert_eq!(git_in(&origin, &["for-each-ref"]), "", "a branch was pushed");
    let refused = staged.err().expect("the move is refused");
    assert!(refused.is::<crate::hub::managed_transfer::Refused>(), "{refused:#}");
}

/// A chat still moves to a folder named there; its files stay on the source.
#[tokio::test]
async fn a_move_to_a_named_folder_leaves_the_files() {
    let dir = tempfile::tempdir().unwrap();
    let top = std::fs::canonicalize(dir.path()).unwrap();
    if ran_with_policy("a_move_to_a_named_folder_leaves_the_files", &top) {
        return;
    }
    let (cwd, there) = (top.join("notes"), top.join("there"));
    std::fs::create_dir_all(&cwd).unwrap();
    std::fs::write(cwd.join("a.txt"), "one").unwrap();

    // No ssh destination: the folder's script runs on this machine.
    let target = Target { name: "vm-b".into(), ..Default::default() };
    let (remote, args) = (remote(&top), args(Some(there.to_string_lossy().into_owned())));
    let of = FolderOf {
        cwd: &cwd,
        home: &top,
        target: &target,
        remote: &remote,
        args: &args,
        source: &Source::Here,
    };
    let made = make(&of, "chat", None, None, false).await.unwrap();
    assert_eq!(made.record["cwd"], json!(there));
    assert!(made.record.get("filesCopied").is_none(), "{}", made.record);
    assert!(there.is_dir() && !there.join("a.txt").exists());
    assert!(cwd.join("a.txt").exists());
}
