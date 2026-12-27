#![cfg(acpmux_tests_cli)]
//! What a hub move's checkout fetches: the branch, and nothing that its files name.

use super::*;
use std::os::unix::fs::PermissionsExt as _;

fn git(at: &Path, args: &[&str]) {
    let out = StdCommand::new("git")
        .arg("-C")
        .arg(at)
        .args(["-c", "user.name=t", "-c", "user.email=t@example.com"])
        .args(["-c", "protocol.file.allow=always"])
        .args(args)
        .output()
        .unwrap();
    assert!(out.status.success(), "{args:?}: {}", String::from_utf8_lossy(&out.stderr));
}

/// A repository in `base` with the files of `files` on the branch `lane`.
fn repository(base: &Path, name: &str, files: &[(&str, &str)]) -> PathBuf {
    let at = base.join(name);
    std::fs::create_dir_all(&at).unwrap();
    git(&at, &["init", "-q", "-b", "lane"]);
    for (file, text) in files {
        std::fs::write(at.join(file), text).unwrap();
    }
    git(&at, &["add", "-A"]);
    git(&at, &["commit", "-qm", "one"]);
    at
}

/// Runs the hub's script for `origin` as a person who has Git LFS and lets git fetch from a
/// local path. Returns the checkout, the script's stderr and what the stand-in `git-lfs` did.
fn checkout(base: &Path, origin: &Path) -> (PathBuf, String, String) {
    let home = base.join(format!("home-{}", origin.file_name().unwrap().to_string_lossy()));
    let bin = home.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let lfs = bin.join("git-lfs");
    std::fs::write(
        &lfs,
        "#!/bin/sh\necho \"$1 skip=${GIT_LFS_SKIP_SMUDGE:-}\" >> \"$HOME/lfs.log\"\n\
         [ \"$1\" != smudge ] || cat\n",
    )
    .unwrap();
    std::fs::set_permissions(&lfs, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::write(
        home.join(".gitconfig"),
        "[protocol \"file\"]\n\tallow = always\n[filter \"lfs\"]\n\tsmudge = git-lfs smudge\n",
    )
    .unwrap();
    let mut child = StdCommand::new("/bin/sh")
        .arg("-c")
        .arg(hub_worktree_script())
        .env("HOME", &home)
        .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    {
        use std::io::Write as _;
        let input = format!("o/r\nlane\n{}\n\n", origin.display());
        child.stdin.take().unwrap().write_all(input.as_bytes()).unwrap();
    }
    let out = child.wait_with_output().unwrap();
    let said = String::from_utf8_lossy(&out.stderr).into_owned();
    assert!(out.status.success(), "{said}");
    let at = String::from_utf8_lossy(&out.stdout).trim().to_owned();
    let log = std::fs::read_to_string(home.join("lfs.log")).unwrap_or_default();
    (PathBuf::from(at), said, log)
}

/// A submodule's URL is the other machine's choice, and git sends the person's credentials there.
#[test]
fn a_hub_moves_checkout_fetches_no_submodule() {
    let base = tempfile::tempdir().unwrap();
    let part = repository(base.path(), "part", &[("part.txt", "x")]);
    let origin = repository(base.path(), "origin", &[("a.txt", "a")]);
    git(&origin, &["submodule", "--quiet", "add", &part.display().to_string(), "part"]);
    git(&origin, &["commit", "-qm", "two"]);
    let (at, said, _) = checkout(base.path(), &origin);
    assert!(at.join("a.txt").exists());
    assert!(!at.join("part/part.txt").exists(), "nothing was fetched for it");
    assert!(said.contains("acpmux move: its submodules were not fetched"), "{said}");
}

/// The same for a Git LFS server that the checkout's `.lfsconfig` names. Without one, Git LFS
/// asks the origin, and its files come as before.
#[test]
fn a_hub_moves_checkout_asks_no_lfs_server_that_its_files_name() {
    let base = tempfile::tempdir().unwrap();
    let rule = (".gitattributes", "*.bin filter=lfs\n");
    let plain = repository(base.path(), "plain", &[rule, ("a.bin", "pointer")]);
    let (at, said, log) = checkout(base.path(), &plain);
    assert!(at.join("a.bin").exists());
    assert!(log.lines().any(|l| l.starts_with("pull")), "from the origin: {log}");
    assert!(!said.contains("LFS"), "{said}");

    let config = (".lfsconfig", "[lfs]\n\turl = https://lfs.example/x\n");
    let named = repository(base.path(), "named", &[rule, config, ("a.bin", "pointer")]);
    let (at, said, log) = checkout(base.path(), &named);
    assert!(at.join("a.bin").exists());
    assert!(!log.lines().any(|l| l.starts_with("pull")), "{log}");
    assert!(log.lines().all(|l| l.ends_with("skip=1")), "{log}");
    assert!(said.contains("acpmux move: its Git LFS files were not fetched"), "{said}");
}
