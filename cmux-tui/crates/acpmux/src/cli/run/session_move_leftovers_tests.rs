//! `session move-leftovers` removes only the copies that lose nothing.

use super::*;

fn git(dir: &Path, args: &[&str]) -> String {
    let out = StdCommand::new("git")
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main"])
        .arg("-C")
        .arg(dir)
        .args(args)
        .output()
        .unwrap();
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).trim().to_owned()
}

/// A repository at `dir` with one commit of `text`.
fn repo(dir: &Path, text: &str) {
    std::fs::create_dir_all(dir).unwrap();
    git(dir, &["init", "-q"]);
    std::fs::write(dir.join("a.txt"), text).unwrap();
    git(dir, &["add", "."]);
    git(dir, &["commit", "-q", "-m", text]);
}

fn clone(from: &Path, to: &Path) {
    git(from.parent().unwrap(), &["clone", "-q", &from.to_string_lossy(), &to.to_string_lossy()]);
    git(to, &["remote", "remove", "origin"]);
}

#[test]
fn a_copy_is_named_for_the_folder_and_six_characters() {
    assert!(is_leftover_name("demo.moved.AbC123"));
    assert!(is_leftover_name("a.b.moved.zzzzzz"));
    assert!(!is_leftover_name("demo.moved.AbC12"));
    assert!(!is_leftover_name(".moved.AbC123"));
    assert!(!is_leftover_name("demo.moved.AbC-23"));
    assert!(!is_leftover_name("demo"));
    let parents = search_parents(&["/w/r/sub".to_owned()], &[PathBuf::from("/x")]);
    let want: BTreeSet<PathBuf> = ["/w/r", "/w", "/x"].into_iter().map(PathBuf::from).collect();
    assert_eq!(parents, want);
}

#[cfg(unix)]
#[test]
fn only_clean_copies_no_chat_runs_in_whose_commits_are_elsewhere_go() {
    let base = tempfile::tempdir().unwrap();
    let base = base.path().canonicalize().unwrap();
    let orig = base.join("demo");
    repo(&orig, "a");
    // Its commits are all in the folder beside it: goes.
    let same = base.join("demo.moved.AAAAAA");
    clone(&orig, &same);
    // A chat runs in it: stays.
    let busy = base.join("demo.moved.BBBBBB");
    clone(&orig, &busy);
    // Uncommitted work: stays.
    let dirty = base.join("demo.moved.CCCCCC");
    clone(&orig, &dirty);
    std::fs::write(dirty.join("a.txt"), "edited").unwrap();
    // A commit found nowhere else: stays.
    let own = base.join("demo.moved.DDDDDD");
    clone(&orig, &own);
    std::fs::write(own.join("a.txt"), "own").unwrap();
    git(&own, &["commit", "-q", "-a", "-m", "own"]);
    // A commit of its own, but the chat that ran in it moved on with it: goes.
    let moved = base.join("demo.moved.EEEEEE");
    clone(&orig, &moved);
    std::fs::write(moved.join("a.txt"), "moved").unwrap();
    git(&moved, &["commit", "-q", "-a", "-m", "moved"]);
    // Plain files: stays.
    let plain = base.join("demo.moved.FFFFFF");
    std::fs::create_dir_all(&plain).unwrap();
    std::fs::write(plain.join("f"), "x").unwrap();
    // Not a copy's name: never looked at.
    let other = base.join("demo.moved");
    std::fs::create_dir_all(&other).unwrap();

    let parents: BTreeSet<PathBuf> = [base.clone()].into_iter().collect();
    let found = find_leftovers(&parents);
    assert_eq!(found.len(), 6, "{found:?}");
    let busy_cwds = vec![busy.join("sub").to_string_lossy().into_owned()];
    let moved_away = vec![moved.to_string_lossy().into_owned()];

    let listed = sweep(found.clone(), &busy_cwds, &moved_away, false);
    assert!(listed.iter().all(|l| !l.removed && l.path.exists()), "a list changes nothing");
    let swept = sweep(found, &busy_cwds, &moved_away, true);
    let gone: BTreeSet<PathBuf> =
        swept.iter().filter(|l| l.removed).map(|l| l.path.clone()).collect();
    let want: BTreeSet<PathBuf> = [same.clone(), moved.clone()].into_iter().collect();
    assert_eq!(gone, want, "{swept:?}");
    for kept in [&busy, &dirty, &own, &plain, &orig, &other] {
        assert!(kept.exists(), "{} was removed", kept.display());
    }
}

/// Two copies holding the same commits that the folder beside them lacks: one is kept.
#[cfg(unix)]
#[test]
fn of_copies_holding_the_same_commits_one_stays() {
    let base = tempfile::tempdir().unwrap();
    let base = base.path().canonicalize().unwrap();
    let orig = base.join("demo");
    std::fs::create_dir_all(&orig).unwrap();
    std::fs::write(orig.join("theirs.txt"), "x").unwrap();
    let first = base.join("demo.moved.AAAAAA");
    repo(&first, "a");
    let second = base.join("demo.moved.BBBBBB");
    clone(&first, &second);
    let parents: BTreeSet<PathBuf> = [base.clone()].into_iter().collect();
    let swept = sweep(find_leftovers(&parents), &[], &[], true);
    assert_eq!(swept.iter().filter(|l| l.removed).count(), 1, "{swept:?}");
    assert!(first.exists() != second.exists());
}
