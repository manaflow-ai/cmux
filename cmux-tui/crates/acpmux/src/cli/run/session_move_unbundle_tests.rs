//! `session move` of a checkout with no origin into a folder that already exists makes no new
//! copy each time (one machine held 18 copies of a 2.9 GB checkout, `NAME.moved.XXXXXX`).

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

/// A source repository with no remote, one commit on `main` and a branch `side`.
fn source(base: &Path) -> PathBuf {
    let src = base.join("src");
    std::fs::create_dir_all(&src).unwrap();
    git(&src, &["init", "-q"]);
    std::fs::write(src.join("a.txt"), "a").unwrap();
    git(&src, &["add", "."]);
    git(&src, &["commit", "-q", "-m", "a"]);
    git(&src, &["branch", "side"]);
    src.canonicalize().unwrap()
}

fn commit(src: &Path, text: &str) {
    std::fs::write(src.join("a.txt"), text).unwrap();
    git(src, &["commit", "-q", "-a", "-m", text]);
}

/// The source's bundle moved to `top`, the chats there running in `busy`.
fn move_to(src: &Path, top: &Path, busy: Option<&[String]>) -> PathBuf {
    let (at, bundle) = read_bundle(None, src).unwrap();
    let there =
        unbundle_folder("", &top.to_string_lossy(), "main", "", &at, &bundle, busy).unwrap();
    let there = PathBuf::from(there);
    assert_eq!(git(&there, &["rev-parse", "HEAD"]), at);
    assert_eq!(git(&there, &["symbolic-ref", "--short", "HEAD"]), "main");
    assert!(git(&there, &["status", "--porcelain"]).is_empty());
    assert!(git(&there, &["remote"]).is_empty(), "no remote");
    there
}

fn copies(top: &Path) -> Vec<PathBuf> {
    let name = top.file_name().unwrap().to_string_lossy().into_owned();
    let mut found: Vec<PathBuf> = std::fs::read_dir(top.parent().unwrap())
        .unwrap()
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with(&format!("{name}.moved.")))
        })
        .collect();
    found.sort();
    found
}

/// The regression: a folder that already holds other work gets one copy beside it on the first
/// move, and every later move (new commits included) runs in that copy: no extra copy.
#[cfg(unix)]
#[test]
fn moving_twice_into_an_existing_folder_leaves_no_extra_copy() {
    let base = tempfile::tempdir().unwrap();
    let src = source(base.path());
    let top = base.path().canonicalize().unwrap().join("target").join("demo");
    std::fs::create_dir_all(&top).unwrap();
    std::fs::write(top.join("theirs.txt"), "someone else's").unwrap();

    let first = move_to(&src, &top, Some(&[]));
    assert_eq!(copies(&top), vec![first.clone()]);
    commit(&src, "b");
    let second = move_to(&src, &top, Some(&[]));
    assert_eq!(second, first, "the earlier move's copy is brought forward");
    let third = move_to(&src, &top, Some(&[]));
    assert_eq!(third, first);
    assert_eq!(copies(&top).len(), 1, "{:?}", copies(&top));
    assert_eq!(git(&first, &["for-each-ref", "--format=%(refname)"]).lines().count(), 2);
    assert_eq!(std::fs::read_to_string(top.join("theirs.txt")).unwrap(), "someone else's");
}

/// The folder is already this checkout at this commit, clean, and no chat's: the chat runs in it.
#[cfg(unix)]
#[test]
fn the_same_checkout_at_the_same_commit_is_reused_in_place() {
    let base = tempfile::tempdir().unwrap();
    let src = source(base.path());
    let top = base.path().canonicalize().unwrap().join("target").join("demo");
    assert_eq!(move_to(&src, &top, Some(&[])), top);
    assert_eq!(move_to(&src, &top, Some(&[])), top);
    assert!(copies(&top).is_empty(), "{:?}", copies(&top));
}

/// A folder a chat runs in, or any folder when the target's daemon did not say, is never
/// reused: one copy is made beside it, its git objects hard links of the folder's.
#[cfg(unix)]
#[test]
fn a_folder_a_chat_runs_in_is_never_reused_and_its_copy_shares_objects() {
    use std::os::unix::fs::MetadataExt as _;
    let base = tempfile::tempdir().unwrap();
    let src = source(base.path());
    let top = base.path().canonicalize().unwrap().join("target").join("demo");
    assert_eq!(move_to(&src, &top, Some(&[])), top);
    let busy = vec![top.join("sub").to_string_lossy().into_owned()];
    let copy = move_to(&src, &top, Some(&busy));
    assert_ne!(copy, top);
    let linked = walk(&copy.join(".git/objects"))
        .into_iter()
        .filter(|f| std::fs::metadata(f).is_ok_and(|m| m.nlink() > 1))
        .count();
    assert!(linked > 0, "the copy's objects are hard links of the folder's");
    // Unknown (the daemon did not answer): nothing is reused, the copy either.
    let other = move_to(&src, &top, None);
    assert!(other != top && other != copy);
    // Known again and the copy is free: it is reused, nothing new.
    let again = move_to(&src, &top, Some(&busy));
    assert!(again == copy || again == other, "{again:?}");
    assert_eq!(copies(&top).len(), 2);
}

fn walk(dir: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for e in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        let p = e.path();
        if p.is_dir() {
            out.extend(walk(&p));
        } else {
            out.push(p);
        }
    }
    out
}

/// An earlier copy with a commit of its own, or uncommitted work, is never moved under: a new
/// copy is made and the old one keeps its work.
#[cfg(unix)]
#[test]
fn a_copy_with_work_of_its_own_is_left_as_it_is() {
    let base = tempfile::tempdir().unwrap();
    let src = source(base.path());
    let top = base.path().canonicalize().unwrap().join("target").join("demo");
    std::fs::create_dir_all(&top).unwrap();
    std::fs::write(top.join("theirs.txt"), "x").unwrap();
    let copy = move_to(&src, &top, Some(&[]));
    commit(&copy, "made there");
    let mine = git(&copy, &["rev-parse", "HEAD"]);
    commit(&src, "made here");
    let next = move_to(&src, &top, Some(&[]));
    assert_ne!(next, copy);
    assert_eq!(git(&copy, &["rev-parse", "HEAD"]), mine, "its commit stays");
}

/// A move that fails leaves no copy behind.
#[cfg(unix)]
#[test]
fn a_failed_move_leaves_no_copy() {
    let base = tempfile::tempdir().unwrap();
    let src = source(base.path());
    let top = base.path().canonicalize().unwrap().join("target").join("demo");
    std::fs::create_dir_all(&top).unwrap();
    std::fs::write(top.join("theirs.txt"), "x").unwrap();
    let (_, bundle) = read_bundle(None, &src).unwrap();
    let wrong = "0".repeat(40);
    let made = unbundle_folder("", &top.to_string_lossy(), "main", "", &wrong, &bundle, None);
    assert!(made.is_err(), "{made:?}");
    assert!(copies(&top).is_empty(), "{:?}", copies(&top));
}

#[test]
fn the_daemon_rows_name_the_folders_chats_run_in() {
    let rows = vec![
        json!({"sessionId": "a", "cwd": "/w/a"}),
        json!({"sessionId": "b", "cwd": "/w/b", "movedTo": {"host": "x"}}),
        json!({"sessionId": "c", "cwd": "/w/c", "peer": "other"}),
        json!({"sessionId": "d", "cwd": "relative"}),
    ];
    assert_eq!(busy_in(&rows), vec!["/w/a".to_owned()]);
    let input = unbundle_input("/t", "main", "", "abc", Some(&["/w/a".to_owned()]));
    assert_eq!(String::from_utf8(input).unwrap(), "/t\nmain\nabc\n\n1\n/w/a\n");
    let unknown = unbundle_input("/t", "main", "s", "abc", None);
    assert_eq!(String::from_utf8(unknown).unwrap(), "/t\nmain\nabc\ns\n-\n");
}
