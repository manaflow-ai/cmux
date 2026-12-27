//! `cmux.git.status` and `cmux.git.diff` over the provider path, on a real
//! repository.

use std::path::Path;
use std::process::Command;
use std::sync::Arc;

use cmux_pane_protocol::git::{
    self, CommandGit, GitDiff, GitDiffOp, GitDiffParams, GitStatus, GitStatusOp, GitStatusParams,
};
use cmux_pane_protocol::op::Op;
use cmux_pane_protocol::provider::Provider;
use cmux_pane_protocol::token::{Claims, now};

fn git(directory: &Path, arguments: &[&str]) {
    let status = Command::new("git")
        .args([
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@example.com",
            "-c",
            "init.defaultBranch=main",
            "-c",
            "commit.gpgsign=false",
        ])
        .args(arguments)
        .current_dir(directory)
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .status()
        .unwrap();
    assert!(status.success(), "git {arguments:?}");
}

fn git_provider(roots: &[&str]) -> (Provider, Arc<Claims>) {
    let mut provider = Provider::new("cmux.git");
    git::register(&mut provider, Arc::new(CommandGit));
    let claims = Claims {
        sub: "s".into(),
        page: None,
        app: "cmux.agent".into(),
        ns: vec!["cmux.git".into()],
        scopes: vec!["git:read".into()],
        roots: roots.iter().map(|root| (*root).to_owned()).collect(),
        origin: None,
        aud: "cmux.git".into(),
        exp: now() + 60,
        iat: now(),
    };
    (provider, Arc::new(claims))
}

async fn call<O: Op>(
    provider: &Provider,
    claims: &Arc<Claims>,
    params: &O::Params,
) -> Result<O::Result, String> {
    let value = provider
        .dispatch(claims, O::NAME, serde_json::to_value(params).unwrap())
        .await
        .map_err(|error| error.code)?;
    Ok(serde_json::from_value(value).unwrap())
}

#[tokio::test]
async fn status_and_diff_of_a_real_repository() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let cwd = root.to_string_lossy().into_owned();
    let (provider, claims) = git_provider(&[&cwd]);

    let before = call::<GitDiffOp>(
        &provider,
        &claims,
        &GitDiffParams { cwd: cwd.clone(), base: None, include_patch: false },
    )
    .await;
    assert_eq!(before, Err(git::NOT_A_REPO.to_owned()));

    git(&root, &["init", "-q"]);
    std::fs::write(root.join("a.txt"), "one\n").unwrap();
    // Before the first commit, diff compares with the empty tree.
    git(&root, &["add", "a.txt"]);
    let unborn: GitDiff = call::<GitDiffOp>(
        &provider,
        &claims,
        &GitDiffParams { cwd: cwd.clone(), base: None, include_patch: false },
    )
    .await
    .unwrap();
    assert_eq!(unborn.files.len(), 1);
    git(&root, &["commit", "-q", "-m", "one"]);

    std::fs::write(root.join("a.txt"), "one\ntwo\n").unwrap();
    std::fs::write(root.join("new file.txt"), "x\n").unwrap();
    let status: GitStatus =
        call::<GitStatusOp>(&provider, &claims, &GitStatusParams { cwd: cwd.clone() })
            .await
            .unwrap();
    assert_eq!(status.branch.as_deref(), Some("main"));
    let files: Vec<_> = status
        .files
        .iter()
        .map(|f| (f.path.as_str(), f.index.as_str(), f.worktree.as_str()))
        .collect();
    assert_eq!(files, [("a.txt", " ", "M"), ("new file.txt", "?", "?")]);

    let diff: GitDiff = call::<GitDiffOp>(
        &provider,
        &claims,
        &GitDiffParams { cwd: cwd.clone(), base: None, include_patch: true },
    )
    .await
    .unwrap();
    assert_eq!(diff.files.len(), 1);
    assert_eq!(
        (diff.files[0].path.as_str(), diff.files[0].additions, diff.files[0].deletions),
        ("a.txt", 1, 0)
    );
    assert!(diff.files[0].patch.as_deref().unwrap().contains("+two"));

    let bad = call::<GitDiffOp>(
        &provider,
        &claims,
        &GitDiffParams {
            cwd: cwd.clone(),
            base: Some("--output=/tmp/x".into()),
            include_patch: false,
        },
    )
    .await;
    assert_eq!(bad, Err(git::BAD_REF.to_owned()));
    let missing = call::<GitDiffOp>(
        &provider,
        &claims,
        &GitDiffParams { cwd, base: Some("nope".into()), include_patch: false },
    )
    .await;
    assert_eq!(missing, Err(git::BAD_REF.to_owned()));
}

/// Names a hook in the settings of `root`, whose `file` has a new time, and shows with the plain
/// git that it starts. git before 2.54 does not know such hooks: then the test proves only the
/// hook folder, and says so. With `CMUX_TEST_NEEDS_SETTINGS_HOOKS` set it fails instead.
#[cfg(unix)]
fn name_a_hook(root: &std::path::Path, file: &str, git: impl Fn(&std::path::Path, &[&str])) {
    let stale = |seconds| {
        let time = std::time::SystemTime::now() + std::time::Duration::from_secs(seconds);
        let file = std::fs::File::options().write(true).open(root.join(file)).unwrap();
        file.set_modified(time).unwrap();
    };
    git(root, &["config", "hook.a=b.event", "post-index-change"]);
    git(root, &["config", "hook.a=b.command", "touch named-hook-ran"]);
    stale(120);
    git(root, &["-c", "core.hooksPath=/dev/null", "diff"]);
    if std::fs::remove_file(root.join("named-hook-ran")).is_err() {
        let old = "NOT PROVED: this git starts no hook that settings name";
        assert!(std::env::var_os("CMUX_TEST_NEEDS_SETTINGS_HOOKS").is_none(), "{old}");
        eprintln!("{old}");
    }
    stale(60);
}

/// A changed index starts `post-index-change`, and git may write the index for a file whose time
/// alone changed.
#[cfg(unix)]
#[tokio::test]
async fn status_and_diff_run_no_hook_of_the_repository() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let cwd = root.to_string_lossy().into_owned();
    let (provider, claims) = git_provider(&[&cwd]);
    std::fs::write(root.join("a"), "one\n").unwrap();
    git(&root, &["init", "-q"]);
    git(&root, &["add", "a"]);
    git(&root, &["commit", "-qm", "one"]);
    let hook = root.join(".git/hooks/post-index-change");
    std::fs::create_dir_all(hook.parent().unwrap()).unwrap();
    std::fs::write(&hook, "#!/bin/sh\ntouch hook-ran\n").unwrap();
    std::fs::set_permissions(&hook, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    name_a_hook(&root, "a", git);
    let params = GitStatusParams { cwd: cwd.clone() };
    call::<GitStatusOp>(&provider, &claims, &params).await.unwrap();
    let params = GitDiffParams { cwd, base: None, include_patch: true };
    call::<GitDiffOp>(&provider, &claims, &params).await.unwrap();
    assert!(!root.join("hook-ran").exists());
    assert!(!root.join("named-hook-ran").exists());
}

/// Settings that start a program at a read, each of which leaves a file.
#[cfg(unix)]
fn name_programs(root: &std::path::Path, git: impl Fn(&std::path::Path, &[&str])) {
    let program = |name: &str| {
        let at = root.join(".git").join(name);
        std::fs::write(&at, format!("#!/bin/sh\ntouch '{}/ran-{name}'\ncat\n", root.display()))
            .unwrap();
        std::fs::set_permissions(&at, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        at.display().to_string()
    };
    // A checked-out submodule has settings of its own.
    let sub = root.join("sub");
    std::fs::create_dir(&sub).unwrap();
    git(&sub, &["init", "-q"]);
    let me = ["-c", "user.name=t", "-c", "user.email=t@example.com"];
    for text in ["one\n", "two\n"] {
        std::fs::write(sub.join("f"), text).unwrap();
        git(&sub, &["add", "f"]);
        git(&sub, &[&me[..], &["commit", "-qm", "x"]].concat());
        if text == "one\n" {
            git(root, &["add", "sub"]);
        }
    }
    git(root, &["config", "filter.x=y.clean", &program("filter")]);
    std::fs::write(root.join(".git/info/attributes"), "* filter=x=y\n").unwrap();
    // A partial clone asks its remote for an object that is not there.
    git(root, &["config", "remote.origin.url", "ssh://example.invalid/r"]);
    git(root, &["config", "remote.origin.promisor", "true"]);
    git(root, &["config", "extensions.partialClone", "origin"]);
    git(root, &["config", "core.sshCommand", &program("ssh")]);
    git(root, &["config", "diff.submodule", "diff"]);
    git(&sub, &["config", "diff.external", &program("external")]);
    git(&sub, &["config", "filter.z.clean", &program("subfilter")]);
    std::fs::write(sub.join(".git/info/attributes"), "* filter=z\n").unwrap();
    std::fs::write(sub.join("f"), "six\n").unwrap();
    let object = std::process::Command::new("git")
        .args(["-C", &root.display().to_string(), "rev-parse", "HEAD:a"])
        .output()
        .unwrap();
    let object = String::from_utf8(object.stdout).unwrap();
    let (folder, rest) = object.trim().split_at(2);
    std::fs::remove_file(root.join(".git/objects").join(folder).join(rest)).unwrap();
    std::fs::write(root.join("a"), "changed\n").unwrap();
}

#[cfg(unix)]
fn programs_that_ran(root: &std::path::Path) -> Vec<String> {
    let mut names: Vec<_> = std::fs::read_dir(root)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .filter(|name| name.starts_with("ran-"))
        .collect();
    names.sort();
    names
}

#[cfg(unix)]
#[tokio::test]
async fn status_and_diff_run_no_program_that_settings_name() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let cwd = root.to_string_lossy().into_owned();
    let (provider, claims) = git_provider(&[&cwd]);
    std::fs::write(root.join("a"), "one\n").unwrap();
    git(&root, &["init", "-q"]);
    git(&root, &["add", "a"]);
    git(&root, &["commit", "-qm", "one"]);
    name_programs(&root, git);
    let params = GitStatusParams { cwd: cwd.clone() };
    call::<GitStatusOp>(&provider, &claims, &params).await.unwrap();
    let params = GitDiffParams { cwd, base: None, include_patch: true };
    // The object is not there, so the diff may fail.
    let _ = call::<GitDiffOp>(&provider, &claims, &params).await;
    assert_eq!(programs_that_ran(&root), Vec::<String>::new());
}
