use std::path::Path;
use std::sync::Mutex;
use std::time::Instant;

use super::super::super::size_cap::Cap;
use super::super::{Rules, collect, collect_within, listed};

fn write(top: &Path, relative: &str) {
    let path = top.join(relative);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, "x\n").unwrap();
}

fn folder() -> (tempfile::TempDir, std::path::PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let top = std::fs::canonicalize(dir.path()).unwrap();
    (dir, top)
}

/// A repository inside a folder copied outside git is its own unit: its `.git` goes as a git
/// copy's does (state, cleaned config; never hooks, other worktrees or a checkout kept inside it),
/// a linked worktree's `.git` file stays and is named, and its files go by its own ignore rules
/// (`.gitignore`, `.git/info/exclude`), never the outer folder's.
#[test]
fn a_nested_repository_goes_as_its_own_git_copy_by_its_own_ignores() {
    let (_dir, top) = folder();
    std::fs::write(top.join(".gitignore"), "outer.txt\n").unwrap();
    for path in [
        "outer.txt",
        "notes.md",
        "app/.git/HEAD",
        "app/.git/hooks/pre-commit",
        "app/.git/objects/ab/cdef",
        "app/.git/refs/heads/main",
        "app/.git/worktrees/other/HEAD",
        "app/.git/review-1/big/checkout.txt",
        "app/src/main.rs",
        "app/outer.txt",
        "app/debug.log",
        "app/scratch.tmp",
        "app/deep/inner.txt",
        "tree/README.md",
    ] {
        write(&top, path);
    }
    std::fs::write(
        top.join("app/.git/config"),
        "[core]\n\tfsmonitor = evil\n[remote \"origin\"]\n\turl = https://me:token@example.com/r.git\n",
    )
    .unwrap();
    std::fs::write(top.join("app/.gitignore"), "*.log\n").unwrap();
    std::fs::create_dir_all(top.join("app/.git/info")).unwrap();
    std::fs::write(top.join("app/.git/info/exclude"), "*.tmp\n").unwrap();
    // A linked worktree's checkout: `.git` is a file naming its repository elsewhere.
    std::fs::write(top.join("tree/.git"), "gitdir: /elsewhere/.git/worktrees/tree\n").unwrap();

    let set = collect(&top, Rules::Copy, None).unwrap();
    for path in [
        "notes.md",
        "app/src/main.rs",
        "app/outer.txt",
        "app/deep/inner.txt",
        "tree/README.md",
        "app/.gitignore",
        "app/.git/HEAD",
        "app/.git/objects/ab/cdef",
        "app/.git/refs/heads/main",
        "app/.git/info/exclude",
    ] {
        assert!(set.files.contains_key(path), "{path} stayed: {:?}", set.files.keys());
    }
    for path in [
        "outer.txt",
        "app/debug.log",
        "app/scratch.tmp",
        "app/.git/hooks/pre-commit",
        "app/.git/worktrees/other/HEAD",
        "app/.git/review-1/big/checkout.txt",
        "tree/.git",
    ] {
        assert!(!set.files.contains_key(path), "{path} went");
    }
    let config = match set.files.get("app/.git/config").map(|file| &file.source) {
        Some(super::super::Source::Bytes(bytes)) => String::from_utf8_lossy(bytes).into_owned(),
        other => panic!("the config did not go cleaned: {other:?}"),
    };
    assert!(!config.contains("fsmonitor") && !config.contains("token"), "{config}");
    let (named, counts) = set.skips.json();
    assert!(named.to_string().contains("\"tree/.git\""), "{named}");
    assert_eq!(counts["repository"], serde_json::json!(1), "{counts}");

    // A share (`cmux link access`) lists what it always did.
    let shared = collect(&top, Rules::Share, None).unwrap();
    assert!(shared.files.contains_key("app/.git/HEAD"));
}

/// The walk lists folders on several threads, yet the listing is the one a walk on one thread
/// makes: the same files, symlinks and skips whatever the timing, run after run.
#[test]
fn a_wide_folder_lists_the_same_every_time() {
    let (_dir, top) = folder();
    for a in 0..12 {
        for b in 0..6 {
            write(&top, &format!("d{a}/e{b}/f.txt"));
            write(&top, &format!("d{a}/e{b}/.env"));
        }
        std::os::unix::fs::symlink("e0/f.txt", top.join(format!("d{a}/link"))).unwrap();
    }
    let first = collect(&top, Rules::Copy, None).unwrap();
    assert_eq!(first.files.len(), 72);
    assert_eq!(first.links.len(), 12);
    let named = first.skips.json();
    for _ in 0..5 {
        let again = collect(&top, Rules::Copy, None).unwrap();
        assert_eq!(again.files.keys().collect::<Vec<_>>(), first.files.keys().collect::<Vec<_>>());
        assert_eq!(again.links.keys().collect::<Vec<_>>(), first.links.keys().collect::<Vec<_>>());
        assert_eq!(again.skips.json(), named);
    }
}

/// A listing whose time bound has passed stops as at the file limit and says it ran out of time
/// (the estimate takes that for a first pass), never a listing that looks whole. The clock is read
/// once every 1,024 files, so it still holds the files before the 1,024th, in the walk's order.
#[test]
fn a_listing_past_its_time_bound_stops_timed_out() {
    let (_dir, top) = folder();
    for index in 0..2200 {
        write(&top, &format!("d{:02}/f{index:05}.txt", index / 110));
    }
    let (set, stopped) = listed(&top, Rules::Copy, Some(Cap::until(Instant::now()))).unwrap();
    assert!(stopped);
    assert!(set.cap.as_ref().is_some_and(Cap::timed_out));
    // The clock is read at the 1,024th file, which the cap counts and which ends the listing
    // there, as the file past the file limit does: the listing holds the 1,023 before it.
    assert_eq!(set.cap.as_ref().map(|cap| cap.listed().0), Some(1024));
    assert_eq!(set.files.len(), 1023);
    // A prefix of the walk (folders come in the order the folder lists them): nine folders
    // whole, then 33 files of the next one, never files scattered over every folder.
    let mut per_folder = std::collections::BTreeMap::<&str, usize>::new();
    for name in set.files.keys() {
        *per_folder.entry(name.split('/').next().unwrap()).or_default() += 1;
    }
    let mut counts: Vec<usize> = per_folder.values().copied().collect();
    counts.sort_unstable();
    assert_eq!(counts, [33, 110, 110, 110, 110, 110, 110, 110, 110, 110], "{per_folder:?}");
}

/// A folder of fewer files than the clock is read at lists whole past its time bound, as a walk on
/// one thread did: a whole listing, never an empty first pass.
#[test]
fn a_small_folder_past_its_time_bound_lists_whole() {
    let (_dir, top) = folder();
    for a in 0..20 {
        write(&top, &format!("d{a}/f.txt"));
    }
    let (set, stopped) = listed(&top, Rules::Copy, Some(Cap::until(Instant::now()))).unwrap();
    assert!(!stopped);
    assert!(!set.cap.as_ref().is_some_and(Cap::timed_out));
    assert_eq!(set.files.len(), 20);
}

/// A listing that enters only some folders (a held copy's head) never lists the others: one
/// read of each folder the head can be in, none of the rest of the tree.
#[test]
fn a_head_listing_enters_only_the_folders_it_takes() {
    let (_dir, top) = folder();
    for path in ["CLAUDE.md", ".claude/skills/s.md", "src/a/b.rs", "docs/x.md", "big/deep/f.bin"] {
        write(&top, path);
    }
    let asked = Mutex::new(Vec::new());
    let enter = |dir: &str| {
        asked.lock().unwrap().push(dir.to_owned());
        dir == ".claude" || dir.starts_with(".claude/")
    };
    let set = collect_within(&top, Rules::Copy, None, &enter).unwrap();
    let files: Vec<&str> = set.files.keys().map(String::as_str).collect();
    assert_eq!(files, [".claude/skills/s.md", "CLAUDE.md"]);
    let mut asked = asked.into_inner().unwrap();
    asked.sort();
    assert_eq!(asked, [".claude", ".claude/skills", "big", "docs", "src"]);
}
