//! Which chats may go to the Cloud by hand from a laptop (`folder::comes_back`): only one whose
//! folder's Cloud copy can come back over it, the git form. A folder with no `origin`, an
//! `origin` with none of its commits, or no repository at all goes as a plain tar, which the
//! laptop never lays over the folder that is here (`import/folder.rs`, `PLAIN_BLOCKED`). In a
//! NIGHTLY (2026-12-03) such a chat went to a Cloud machine, then sat "coming back" for good.

use std::path::Path;

use super::folder;

fn git(dir: &Path, args: &[&str]) {
    let out = std::process::Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.name=t", "-c", "user.email=t@example.com"])
        .args(["-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"])
        .args(["-c", "init.defaultBranch=main"])
        .args(args)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .output()
        .unwrap();
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
}

fn committed(dir: &Path) {
    std::fs::create_dir_all(dir).unwrap();
    git(dir, &["init", "-q"]);
    std::fs::write(dir.join("README.md"), "x").unwrap();
    git(dir, &["add", "README.md"]);
    git(dir, &["commit", "-qm", "first"]);
}

#[test]
fn only_a_folder_whose_origin_has_its_commits_comes_back_from_the_cloud() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let home = root.join("home");
    std::fs::create_dir_all(&home).unwrap();

    let plain = home.join("notes");
    std::fs::create_dir_all(&plain).unwrap();
    std::fs::write(plain.join("a.txt"), "x").unwrap();
    assert!(!folder::comes_back_in(&plain, Some(&home)), "a folder that is no repository");

    let no_origin = home.join("no-origin");
    committed(&no_origin);
    assert!(!folder::comes_back_in(&no_origin, Some(&home)), "a repository with no origin");

    let origin = root.join("origin.git");
    git(root, &["init", "-q", "--bare", origin.to_str().unwrap()]);
    let unpushed = home.join("unpushed");
    committed(&unpushed);
    git(&unpushed, &["remote", "add", "origin", origin.to_str().unwrap()]);
    assert!(!folder::comes_back_in(&unpushed, Some(&home)), "an origin with none of its commits");

    git(&unpushed, &["push", "-q", "-u", "origin", "main"]);
    assert!(folder::comes_back_in(&unpushed, Some(&home)), "pushed: the git form comes back");
    std::fs::write(unpushed.join("b.txt"), "y").unwrap();
    git(&unpushed, &["add", "b.txt"]);
    git(&unpushed, &["commit", "-qm", "second"]);
    assert!(folder::comes_back_in(&unpushed, Some(&home)), "commits past origin's still go as git");
    let sub = unpushed.join("src");
    std::fs::create_dir_all(&sub).unwrap();
    assert!(
        folder::comes_back_in(&sub, Some(&home)),
        "a subfolder of a checkout goes from its top"
    );
}
