#![cfg(unix)]

use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use super::WORKTREE_SCRIPT;

fn git(dir: &Path, args: &[&str]) -> String {
    let out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.name=t", "-c", "user.email=t@t.invalid", "-c", "commit.gpgsign=false"])
        .args(args)
        .output()
        .unwrap();
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).trim().to_owned()
}

fn run_script(
    home: &Path,
    mirrors: Option<&Path>,
    fleet_url: Option<&str>,
    input: &str,
) -> (PathBuf, String) {
    let empty_bin = home.join("empty-bin");
    std::fs::create_dir_all(&empty_bin).unwrap();
    let mut cmd = Command::new("/bin/sh");
    cmd.arg("-c")
        .arg(WORKTREE_SCRIPT)
        .env("HOME", home)
        .env("PATH", format!("{}:/usr/bin:/bin", empty_bin.display()))
        .env("CMUX_MOVE_MIRRORS", mirrors.map_or("", |p| p.to_str().unwrap()))
        .env("CMUX_FLEET_GIT_URL", fleet_url.unwrap_or("off"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = cmd.spawn().unwrap();
    child.stdin.take().unwrap().write_all(input.as_bytes()).unwrap();
    let out = child.wait_with_output().unwrap();
    let stderr = String::from_utf8_lossy(&out.stderr).into_owned();
    assert!(out.status.success(), "WORKTREE_SCRIPT failed: {stderr}");
    let dir = PathBuf::from(String::from_utf8_lossy(&out.stdout).lines().last().unwrap().trim());
    (dir, stderr)
}

#[test]
fn snapshot_move_borrows_host_mirror_without_reaching_origin() {
    let tmp = tempfile::tempdir().unwrap();
    let base = tmp.path().canonicalize().unwrap();
    let work = base.join("work");
    git(&base, &["init", "-q", "-b", "main", work.to_str().unwrap()]);
    std::fs::write(work.join("hello.txt"), "from-mirror\n").unwrap();
    git(&work, &["add", "."]);
    git(&work, &["commit", "-q", "-m", "one"]);
    let head = git(&work, &["rev-parse", "HEAD"]);

    let mirrors = base.join("mirrors");
    let mirror = mirrors.join("acme/demo.git");
    std::fs::create_dir_all(mirror.parent().unwrap()).unwrap();
    git(&base, &["clone", "-q", "--bare", work.to_str().unwrap(), mirror.to_str().unwrap()]);
    let unreachable = "https://github.com/acme/demo.git";
    git(&mirror, &["remote", "set-url", "origin", unreachable]);

    let home = base.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let input = format!("acme/demo\nmain\n{unreachable}\n\nrefs/acpmux/moves/x\n{head}\n");
    let (dir, _) = run_script(&home, Some(&mirrors), None, &input);
    assert!(dir.join(".git/objects/info/alternates").is_file(), "must borrow host mirror");
    assert_eq!(git(&dir, &["rev-parse", "HEAD"]), head);
    assert_eq!(std::fs::read_to_string(dir.join("hello.txt")).unwrap(), "from-mirror\n");
}

#[test]
fn branch_move_fetches_from_regional_fleet_git_without_full_clone() {
    let tmp = tempfile::tempdir().unwrap();
    let base = tmp.path().canonicalize().unwrap();
    let work = base.join("work");
    git(&base, &["init", "-q", "-b", "main", work.to_str().unwrap()]);
    std::fs::write(work.join("f.txt"), "regional\n").unwrap();
    git(&work, &["add", "."]);
    git(&work, &["commit", "-q", "-m", "one"]);
    let head = git(&work, &["rev-parse", "HEAD"]);

    let fleet = base.join("fleet");
    let fleet_repo = fleet.join("acme/demo.git");
    std::fs::create_dir_all(fleet_repo.parent().unwrap()).unwrap();
    git(&base, &["clone", "-q", "--bare", work.to_str().unwrap(), fleet_repo.to_str().unwrap()]);
    git(&fleet_repo, &["config", "uploadpack.allowFilter", "true"]);
    git(&fleet_repo, &["config", "uploadpack.allowAnySHA1InWant", "true"]);

    let home = base.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let unreachable = "https://github.com/acme/demo.git";
    let input = format!("acme/demo\nmain\n{unreachable}\n\n");
    let fleet_uri = format!("file://{}", fleet.display());
    let (dir, _) = run_script(&home, None, Some(&fleet_uri), &input);
    assert_eq!(git(&dir, &["rev-parse", "HEAD"]), head);
    assert_eq!(git(&dir, &["rev-parse", "--abbrev-ref", "HEAD"]), "main");
    assert_eq!(std::fs::read_to_string(dir.join("f.txt")).unwrap(), "regional\n");
    assert_eq!(git(&dir, &["config", "--local", "--get", "remote.origin.url"]), unreachable);
}
