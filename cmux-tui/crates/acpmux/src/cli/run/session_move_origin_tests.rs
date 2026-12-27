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

/// Puts `rows` (mode, text, path) in a commit on the branch as they are, also names that this
/// disk cannot hold together.
fn commit(origin: &Path, rows: &[(&str, &str, &str)]) {
    for (mode, text, path) in rows {
        std::fs::write(origin.join(".git/row"), text).unwrap();
        let made = StdCommand::new("git")
            .arg("-C")
            .arg(origin)
            .args(["hash-object", "-w", ".git/row"])
            .output()
            .unwrap();
        let id = String::from_utf8(made.stdout).unwrap();
        let row = format!("{mode},{},{path}", id.trim());
        git(origin, &["update-index", "--add", "--cacheinfo", &row]);
    }
    git(origin, &["commit", "-qm", "rows"]);
}

/// Runs the hub's script for `origin` as a person who has Git LFS and lets git fetch from a
/// local path. Returns the checkout, the script's stderr and what the stand-in `git-lfs` did.
fn checkout(base: &Path, origin: &Path) -> (PathBuf, String, String) {
    checkout_with(base, origin, "", None)
}

/// [`checkout`] with more of the person's git settings, and a stand-in `wt`.
fn checkout_with(
    base: &Path,
    origin: &Path,
    settings: &str,
    wt: Option<&str>,
) -> (PathBuf, String, String) {
    let home = base.join(format!("home-{}", origin.file_name().unwrap().to_string_lossy()));
    let bin = home.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let lfs = bin.join("git-lfs");
    std::fs::write(
        &lfs,
        // `pull` writes as git-lfs before 3.7.1 does: through a link that is there.
        "#!/bin/sh\necho \"$1 skip=${GIT_LFS_SKIP_SMUDGE:-}\" >> \"$HOME/lfs.log\"\n\
         [ \"$1\" != pull ] || echo fetched > A.bin\n\
         [ \"$1\" = smudge ] || exit 0\n\
         [ \"${GIT_LFS_SKIP_SMUDGE:-}\" != 1 ] || exec cat\n\
         cat > /dev/null; [ ! -e \"$HOME/offline\" ] || exit 1; echo fetched\n",
    )
    .unwrap();
    if let Some(wt) = wt {
        std::fs::write(bin.join("wt"), wt).unwrap();
        std::fs::set_permissions(bin.join("wt"), std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    if settings.contains("offline") {
        std::fs::write(home.join("offline"), "").unwrap();
    }
    std::fs::set_permissions(&lfs, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::write(
        home.join(".gitconfig"),
        format!(
            "[protocol \"file\"]\n\tallow = always\n\
             [filter \"lfs\"]\n\tsmudge = git-lfs smudge\n\trequired = true\n{settings}"
        ),
    )
    .unwrap();
    let mut child = StdCommand::new("/bin/sh")
        .arg("-c")
        .arg(from_hub(WORKTREE_SCRIPT))
        .env("HOME", &home)
        .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
        // The daemon's own environment may have it, and git puts it over `GIT_CONFIG_COUNT`.
        .env(
            "GIT_CONFIG_PARAMETERS",
            "'core.hooksPath=.githooks' 'core.fsmonitor=.githooks/monitor'",
        )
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

const RULE: (&str, &str) = (".gitattributes", "*.bin filter=lfs\n");

/// The same for a Git LFS server that the checkout's `.lfsconfig` names, however a Mac's disk lets
/// it be spelled. Without one, Git LFS asks the origin, and its files come as before.
#[test]
fn a_hub_moves_checkout_asks_no_lfs_server_that_its_files_name() {
    let base = tempfile::tempdir().unwrap();
    let plain = repository(base.path(), "plain", &[RULE, ("a.bin", "pointer")]);
    let (at, said, log) = checkout(base.path(), &plain);
    assert_eq!(std::fs::read_to_string(at.join("a.bin")).unwrap(), "fetched\n", "{log}");
    assert!(!said.contains("LFS"), "{said}");

    let server = "[lfs]\n\turl = https://lfs.example/x\n";
    // U+017F is an `s`, and U+FB01 an `fi`, to a disk that compares without case.
    for (at, name) in
        [".lfsconfig", ".LFSConfig", ".lf\u{17f}config", ".lfscon\u{fb01}g"].iter().enumerate()
    {
        let named = repository(base.path(), &format!("named-{at}"), &[RULE, ("a.bin", "pointer")]);
        commit(&named, &[("100644", server, name)]);
        let (at, said, log) = checkout(base.path(), &named);
        assert_eq!(std::fs::read_to_string(at.join("a.bin")).unwrap(), "pointer", "{name}: {log}");
        assert!(log.lines().all(|l| l == "smudge skip=1"), "{name}: {log}");
        assert!(said.contains("acpmux move: its Git LFS files stay pointers"), "{name}: {said}");
    }
}

/// git-lfs before 3.7.1 follows a link when it writes a file by itself (CVE-2025-26625). On a
/// disk that compares names without case, a link in the branch can have the name of such a file.
/// git writes no file through a link, so git writes them all.
#[test]
fn a_hub_moves_checkout_writes_no_file_through_a_link() {
    let base = tempfile::tempdir().unwrap();
    let mine = base.path().join("mine");
    std::fs::write(&mine, "mine").unwrap();
    let origin = repository(base.path(), "origin", &[RULE]);
    let link = mine.display().to_string();
    commit(&origin, &[("100644", "pointer", "A.bin"), ("120000", &link, "a.bin")]);
    let (at, _, log) = checkout(base.path(), &origin);
    assert_eq!(std::fs::read_to_string(&mine).unwrap(), "mine", "{log}");
    assert!(log.lines().all(|l| l.starts_with("smudge ")), "git-lfs wrote by itself: {log}");
    assert!(at.join("a.bin").symlink_metadata().is_ok());
}

/// A Git LFS server that does not answer does not stop the move.
#[test]
fn a_hub_moves_checkout_comes_without_its_lfs_files_when_they_cannot_be_fetched() {
    let base = tempfile::tempdir().unwrap();
    let origin = repository(base.path(), "origin", &[RULE, ("a.bin", "pointer"), ("b", "b")]);
    let (at, said, log) = checkout_with(base.path(), &origin, "# offline\n", None);
    assert_eq!(std::fs::read_to_string(at.join("a.bin")).unwrap(), "pointer", "{log}");
    assert!(at.join("b").exists());
    assert!(said.contains("acpmux move: its Git LFS files stay pointers"), "{said}");
}

/// The person's settings can name a program by a path in the checkout, which is there the other
/// machine's program: `core.hooksPath = .githooks`. Nobody has answered for the folder yet.
#[test]
fn a_hub_moves_checkout_starts_no_program_of_the_branch() {
    let base = tempfile::tempdir().unwrap();
    let program = "#!/bin/sh\necho \"$0\" >> \"$HOME/ran\"\n";
    // One with Git LFS, where git runs twice for `wt`.
    let origin = repository(base.path(), "origin", &[RULE, ("a.bin", "pointer")]);
    let hooks = ["post-checkout", "post-index-change", "reference-transaction", "monitor"];
    let paths = hooks.map(|hook| format!(".githooks/{hook}"));
    commit(&origin, &paths.each_ref().map(|path| ("100755", program, path.as_str())));
    let settings = "[core]\n\thooksPath = .githooks\n\tfsmonitor = .githooks/monitor\n";
    let url = origin.display();
    // As the person's own tool makes it: with git, and with no word of ours to it.
    let wt = format!(
        "#!/bin/sh\ngit clone -q --branch \"$3\" -- '{url}' \"$HOME/wt\" && echo \"$HOME/wt\"\n"
    );
    for wt in [None, Some(wt.as_str())] {
        let (at, said, log) = checkout_with(base.path(), &origin, settings, wt);
        let home = base.path().join("home-origin");
        assert_eq!(std::fs::read_to_string(home.join("ran")).unwrap_or_default(), "", "{wt:?}");
        assert!(at.join(".githooks/post-checkout").exists(), "{said}");
        assert_eq!(std::fs::read_to_string(at.join("a.bin")).unwrap(), "fetched\n", "{log}");
        assert!(!log.contains("pull"), "{log}");
        std::fs::remove_file(home.join("lfs.log")).unwrap();
        let _ = std::fs::remove_dir_all(home.join("wt"));
    }
}

/// git before 2.31 takes no settings from the environment, so nothing could be turned off for it.
#[test]
fn a_hub_move_makes_no_checkout_with_a_git_that_is_too_old() {
    let base = tempfile::tempdir().unwrap();
    let bin = base.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let old = "#!/bin/sh\nunset GIT_CONFIG_COUNT\nPATH=/usr/bin:/bin exec git \"$@\"\n";
    std::fs::write(bin.join("git"), old).unwrap();
    std::fs::set_permissions(bin.join("git"), std::fs::Permissions::from_mode(0o755)).unwrap();
    let out = StdCommand::new("/bin/sh")
        .arg("-c")
        .arg(from_hub(WORKTREE_SCRIPT))
        .env("HOME", base.path())
        .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
        .stdin(std::process::Stdio::null())
        .output()
        .unwrap();
    let said = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(7), "{said}");
    assert!(said.contains("git is too old here"), "{said}");
    assert!(!base.path().join("Projects").exists());
}
