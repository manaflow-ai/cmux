use std::path::Path;
use std::process::Command;

use super::base_of;

fn git(dir: &Path, args: &[&str]) -> String {
    let out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main"])
        .args(args)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_NO_LAZY_FETCH", "1")
        .output()
        .unwrap();
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8(out.stdout).unwrap().trim().to_owned()
}

#[test]
fn the_base_of_a_working_copy_reads_its_branch_and_head() {
    let dir = tempfile::tempdir().unwrap();
    git(dir.path(), &["init", "-q"]);
    std::fs::write(dir.path().join("f"), "1").unwrap();
    git(dir.path(), &["add", "f"]);
    git(dir.path(), &["commit", "-qm", "1"]);
    let base = base_of(dir.path()).unwrap();
    assert_eq!(base.head_ref.as_deref(), Some("refs/heads/main"));
    assert_eq!(base.head, Some(git(dir.path(), &["rev-parse", "HEAD"])));
}

/// A partial clone whose HEAD names a commit it does not have: reading the base fetched the
/// commit from the remote, minutes at about 1 GB a run on a big repository. Now it fails at once
/// and the commit stays where it was.
#[test]
fn the_base_of_a_partial_clone_never_fetches_a_missing_head() {
    let dir = tempfile::tempdir().unwrap();
    let origin = dir.path().join("origin");
    std::fs::create_dir(&origin).unwrap();
    git(&origin, &["init", "-q"]);
    git(&origin, &["config", "uploadpack.allowfilter", "true"]);
    git(&origin, &["config", "uploadpack.allowanysha1inwant", "true"]);
    git(&origin, &["commit", "-q", "--allow-empty", "-m", "1"]);
    let clone = dir.path().join("clone");
    let url = format!("file://{}", origin.display());
    git(dir.path(), &["clone", "-q", "--filter=tree:0", "--no-local", &url, "clone"]);
    git(&origin, &["commit", "-q", "--allow-empty", "-m", "2"]);
    let missing = git(&origin, &["rev-parse", "HEAD"]);
    std::fs::write(clone.join(".git/refs/heads/main"), format!("{missing}\n")).unwrap();

    let read = base_of(&clone);

    assert!(read.is_err(), "{read:?}");
    let has = Command::new("git")
        .arg("-C")
        .arg(&clone)
        .args(["cat-file", "-e", &missing])
        .env("GIT_NO_LAZY_FETCH", "1")
        .status()
        .unwrap();
    assert!(!has.success(), "the base read fetched {missing}");
}
