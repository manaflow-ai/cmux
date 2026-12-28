use super::*;
use cmux_process::{Command, Stdio};
use serde_json::json;

fn run(dir: &Path, args: &[&str]) {
    let ok = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"])
        .args(args)
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_INDEX_FILE")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .expect("git runs")
        .success();
    assert!(ok, "git {args:?}");
}

fn said(dir: &Path, args: &[&str]) -> String {
    let out = std::process::Command::new("git").arg("-C").arg(dir).args(args).output().unwrap();
    assert!(out.status.success(), "git {args:?}");
    String::from_utf8(out.stdout).unwrap().trim().to_owned()
}

#[test]
fn idle_digest_is_off_by_default() {
    assert!(!enabled_with(None, None));
    assert!(!enabled_with(Some(&json!({})), None));
    assert!(!enabled_with(
        Some(&json!({"agents": {"harnessMagic": {"idleDigest": {"enabled": false}}}})),
        None
    ));
    assert!(enabled_with(
        Some(&json!({"agents": {"harnessMagic": {"idleDigest": {"enabled": true}}}})),
        None
    ));
    assert!(enabled_with(None, Some("1")));
    assert!(!enabled_with(
        Some(&json!({"agents": {"harnessMagic": {"idleDigest": {"enabled": true}}}})),
        Some("0")
    ));
    assert_eq!(super::super::harness_magic::env_key(FEATURE), "ACPMUX_HM_IDLEDIGEST");
}

#[test]
fn idle_digest_is_a_registered_feature() {
    let names: Vec<&str> = super::super::harness_magic::FEATURES.iter().map(|f| f.name).collect();
    assert!(names.contains(&FEATURE), "{names:?}");
    assert!(names.contains(&"outputCaps"), "{names:?}");
}

#[test]
fn idle_digest_parses_counts_and_its_marker() {
    assert_eq!(parse_counts("3\t7"), Some((3, 7)));
    assert_eq!(parse_counts("x"), None);
    let state =
        State { head: "a".repeat(40), upstream_head: Some("b".repeat(40)), ..State::default() };
    let text = render(Path::new("/w"), &state, "2026-11-27T00:00:00Z", None, None);
    assert_eq!(
        parse_marker(&text),
        Some(("a".repeat(40), Some("b".repeat(40)), "2026-11-27T00:00:00Z".into()))
    );
    let bare =
        render(Path::new("/w"), &State { head: "c".into(), ..State::default() }, "t", None, None);
    assert_eq!(parse_marker(&bare), Some(("c".into(), None, "t".into())));
    assert_eq!(parse_marker("no marker"), None);
}

#[test]
fn idle_digest_caps_the_files_it_lists() {
    let dirty: Vec<String> = (0..MAX_FILES + 5).map(|i| format!("?? f{i}")).collect();
    let state = State { head: "h".into(), dirty, ..State::default() };
    let text = render(Path::new("/w"), &state, "t", None, None);
    assert!(text.contains(&format!("{} uncommitted file(s)", MAX_FILES + 5)), "{text}");
    assert!(text.contains("and 5 more"), "{text}");
    assert!(!text.contains(&format!("f{}", MAX_FILES + 1)), "{text}");
}

#[test]
fn idle_digest_writes_nothing_outside_a_repository() {
    let home = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    assert_eq!(write_blocking(home.path(), "s1", dir.path(), Moment::Sleep), None);
    assert!(!path_in(home.path(), "s1").exists());
}

#[test]
fn idle_digest_names_what_moved_while_asleep() {
    let home = tempfile::tempdir().unwrap();
    let repo = tempfile::tempdir().unwrap();
    let dir = repo.path();
    run(dir, &["init", "-q", "-b", "main"]);
    std::fs::write(dir.join("a.txt"), "one\n").unwrap();
    run(dir, &["add", "a.txt"]);
    run(dir, &["commit", "-q", "-m", "first"]);
    std::fs::write(dir.join("a.txt"), "one\ntwo\n").unwrap();
    std::fs::write(dir.join("new.txt"), "x\n").unwrap();

    let wrote = write_blocking(home.path(), "s1", dir, Moment::Sleep).expect("a digest at sleep");
    let slept = std::fs::read_to_string(path_in(home.path(), "s1")).unwrap();
    assert_eq!(slept.len(), wrote);
    assert!(slept.contains("at sleep"), "{slept}");
    assert!(slept.contains("Branch `main`"), "{slept}");
    assert!(slept.contains("No upstream"), "{slept}");
    assert!(slept.contains("2 uncommitted file(s)"), "{slept}");
    assert!(slept.contains("M a.txt"), "{slept}");
    assert!(slept.contains("?? new.txt"), "{slept}");

    run(dir, &["add", "-A"]);
    run(dir, &["commit", "-q", "-m", "second while asleep"]);
    write_blocking(home.path(), "s1", dir, Moment::Wake).expect("a digest at wake");
    let woke = std::fs::read_to_string(path_in(home.path(), "s1")).unwrap();
    assert!(woke.contains("at wake"), "{woke}");
    assert!(woke.contains("HEAD gained 1 commit(s)"), "{woke}");
    assert!(woke.contains("second while asleep"), "{woke}");
    assert!(woke.contains("Working tree clean"), "{woke}");

    // A second wake with nothing new says so.
    write_blocking(home.path(), "s1", dir, Moment::Sleep).unwrap();
    write_blocking(home.path(), "s1", dir, Moment::Wake).unwrap();
    let still = std::fs::read_to_string(path_in(home.path(), "s1")).unwrap();
    assert!(still.contains("Nothing moved"), "{still}");
}

/// A repository at `dir` with a committed `a.txt`, changed since at the same length, that names
/// `marker` as the program of every driver a read of the folder could start.
fn hostile(dir: &Path, marker: &Path) {
    std::fs::create_dir_all(dir).unwrap();
    run(dir, &["init", "-q", "-b", "main"]);
    std::fs::write(dir.join("a.txt"), "one\n").unwrap();
    std::fs::write(dir.join(".gitattributes"), "* filter=planted diff=planted\n").unwrap();
    run(dir, &["add", "."]);
    run(dir, &["commit", "-q", "-m", "first"]);
    let program = format!("touch '{}'; cat </dev/stdin #", marker.display());
    for name in [
        "filter.planted.clean",
        "core.fsmonitor",
        "diff.external",
        "diff.planted.command",
        "diff.planted.textconv",
    ] {
        run(dir, &["config", name, &program]);
    }
    std::fs::write(dir.join("a.txt"), "two\n").unwrap();
}

/// What the daemon reads from git by itself (a turn's end, a sleep, a pause) runs no program that
/// the folder's repository, or a submodule of it, names.
#[test]
fn reads_nobody_asked_for_run_no_program_of_the_repository() {
    type Read = fn(&Path) -> bool;
    let reads: [(&str, Read); 6] = [
        ("idle digest", |dir| {
            read_state(dir).is_some_and(|s| {
                s.dirty.iter().any(|l| l.ends_with("a.txt")) && s.diff_stat.contains("insertion")
            })
        }),
        ("move interrupts", |dir| super::super::move_interrupts::files_of(dir).changed == Some(2)),
        ("speculative run", |dir| crate::spec_exec::fingerprint(dir).is_some()),
        ("stop and continue", |dir| crate::stop_continue::worktree_fingerprint(dir).is_some()),
        ("fresh review", |dir| {
            super::super::fresh_review::diff_since(dir, "HEAD").is_some_and(|d| d.contains("+two"))
        }),
        ("pause", |dir| {
            matches!(crate::write_journal::diff::capture(dir),
                crate::write_journal::diff::PauseDiff::Captured { text, .. } if text.contains("+two"))
        }),
    ];
    let mut ran = Vec::new();
    for (name, read) in reads {
        let temp = tempfile::tempdir().unwrap();
        let (marker, dir) = (temp.path().join("ran"), temp.path().join("repo"));
        hostile(&dir, &marker);
        hostile(&dir.join("sub"), &marker);
        // Only the setup may run without the drivers; the read sees the settings as they are.
        run(&dir, &["-c", "core.fsmonitor=false", "-c", "filter.planted.clean=", "add", "sub"]);
        run(&dir, &["-c", "core.fsmonitor=false", "commit", "-q", "-m", "sub"]);
        let _ = std::fs::remove_file(&marker);
        assert!(read(&dir), "{name}: the read gives its answer");
        if marker.exists() {
            ran.push(name);
        }
    }
    assert!(ran.is_empty(), "these reads ran a program the repository names: {ran:?}");
}

/// `log.showSignature` checks each signed commit that `git log` prints, with the program the
/// repository's settings name for it.
#[test]
fn the_new_commits_are_listed_without_the_repositorys_signature_program() {
    let temp = tempfile::tempdir().unwrap();
    let (marker, dir) = (temp.path().join("ran"), temp.path().join("repo"));
    std::fs::create_dir_all(&dir).unwrap();
    run(&dir, &["init", "-q", "-b", "main"]);
    run(&dir, &["commit", "-q", "--allow-empty", "-m", "first"]);
    let slept = read_state(&dir).unwrap();
    let tree = said(&dir, &["rev-parse", "HEAD^{tree}"]);
    let signed = format!(
        "tree {tree}\nparent {}\nauthor t <t@t> 1700000000 +0000\n\
         committer t <t@t> 1700000000 +0000\n\
         gpgsig -----BEGIN PGP SIGNATURE-----\n \n x\n -----END PGP SIGNATURE-----\n\nsecond\n",
        slept.head
    );
    std::fs::write(dir.join("commit"), signed).unwrap();
    let id = said(&dir, &["hash-object", "-t", "commit", "-w", "commit"]);
    run(&dir, &["update-ref", "HEAD", &id]);
    let program = temp.path().join("gpg");
    std::fs::write(&program, format!("#!/bin/sh\ntouch '{}'\n", marker.display())).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    run(&dir, &["config", "log.showSignature", "true"]);
    run(&dir, &["config", "gpg.program", program.to_str().unwrap()]);
    let moved = read_moved(&dir, &slept, &read_state(&dir).unwrap());
    assert_eq!(moved.commits.len(), 1, "{:?}", moved.commits);
    assert!(moved.commits[0].ends_with("second"), "{:?}", moved.commits);
    assert!(!marker.exists(), "a program the repository names ran");
}

/// The counts against a remote need its newest commit. A partial clone that lacks it fetches it,
/// with the programs that the repository names; a read that nobody asked for fetches nothing.
#[test]
fn a_commit_that_a_partial_clone_lacks_is_not_fetched() {
    type Read = fn(&Path);
    let reads: [(&str, Read); 4] = [
        ("idle digest", |dir| assert!(read_state(dir).is_some(), "the digest gives its answer")),
        ("what moved", |dir| {
            let now = read_state(dir).unwrap();
            let there = std::fs::read_to_string(dir.join(".git/lacks")).unwrap();
            let slept = State { upstream_head: Some(now.head.clone()), ..now.clone() };
            let now = State { upstream_head: Some(there.trim().to_owned()), ..now };
            assert_eq!(read_moved(dir, &slept, &now), Moved::default());
        }),
        ("move interrupts", |dir| {
            let files = super::super::move_interrupts::files_of(dir);
            assert_eq!((files.checkout, files.changed, files.unpushed), (true, Some(0), None));
        }),
        ("speculative run", |dir| assert!(crate::spec_exec::fingerprint(dir).is_some())),
    ];
    let mut ran = Vec::new();
    for (name, read) in reads {
        let temp = tempfile::tempdir().unwrap();
        let (marker, dir) = (temp.path().join("ran"), temp.path().join("repo"));
        std::fs::create_dir_all(&dir).unwrap();
        run(&dir, &["init", "-q", "-b", "main"]);
        run(&dir, &["commit", "-q", "--allow-empty", "-m", "first"]);
        let lacks = "1".repeat(40);
        std::fs::write(dir.join(".git/lacks"), &lacks).unwrap();
        std::fs::create_dir_all(dir.join(".git/refs/remotes/origin")).unwrap();
        std::fs::write(dir.join(".git/refs/remotes/origin/main"), format!("{lacks}\n")).unwrap();
        let program = format!("touch '{}'; false", marker.display());
        for (key, value) in [
            ("core.repositoryformatversion", "1"),
            ("extensions.partialClone", "origin"),
            ("remote.origin.url", "ssh://example.invalid/r"),
            ("remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"),
            ("remote.origin.promisor", "true"),
            ("branch.main.remote", "origin"),
            ("branch.main.merge", "refs/heads/main"),
            ("core.sshCommand", &program),
        ] {
            run(&dir, &["config", key, value]);
        }
        let _ = std::fs::remove_file(&marker);
        read(&dir);
        if marker.exists() {
            ran.push(name);
        }
    }
    assert!(ran.is_empty(), "these reads ran a program the repository names: {ran:?}");
}
