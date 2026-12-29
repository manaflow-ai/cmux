use super::*;
fn sh(dir: &std::path::Path, args: &[&str]) {
    crate::placement::sub_fork::git(dir, None, args, None).unwrap();
}

fn checkout() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    let p = dir.path();
    sh(p, &["init", "-q", "-b", "main"]);
    sh(p, &["config", "user.email", "t@example.com"]);
    sh(p, &["config", "user.name", "t"]);
    std::fs::write(p.join(".gitignore"), "target/\n").unwrap();
    std::fs::write(p.join("keep.txt"), "keep\n").unwrap();
    std::fs::write(p.join("gone.txt"), "to be deleted\n").unwrap();
    std::fs::write(p.join("old_name.rs"), "fn moved() {}\n".repeat(20)).unwrap();
    std::fs::write(p.join("run.sh"), "#!/bin/sh\necho hi\n").unwrap();
    std::fs::write(p.join("blob.bin"), [0u8, 1, 2, 255, 254, 0, 10, 13]).unwrap();
    sh(p, &["add", "-A"]);
    sh(p, &["commit", "-q", "-m", "base"]);
    std::fs::write(p.join("keep.txt"), "keep, edited before the fork\n").unwrap();
    std::fs::write(p.join("untracked.txt"), "new before the fork\n").unwrap();
    std::fs::create_dir_all(p.join("target")).unwrap();
    std::fs::write(p.join("target/out"), "ignored\n").unwrap();
    dir
}

fn fork_of(src: &std::path::Path) -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    let ok = std::process::Command::new("cp")
        .arg("-a")
        .arg(format!("{}/.", src.display()))
        .arg(dir.path())
        .status()
        .unwrap()
        .success();
    assert!(ok);
    dir
}

fn read(dir: &Path, name: &str) -> String {
    std::fs::read_to_string(dir.join(name)).unwrap()
}

fn status(dir: &Path) -> String {
    text(git(dir, None, &["status", "--porcelain"], None).unwrap())
}

#[test]
fn branch_names_are_fork_parent_child_and_safe() {
    assert_eq!(branch_name("ses_A1", "ses_B2"), "fork/ses_A1/ses_B2");
    assert_eq!(branch_name("a/b c", "..x.."), "fork/a-b-c/x");
    assert_eq!(branch_name("", "~"), "fork/unnamed/unnamed");
    assert!(valid_branch(&branch_name("p", "c")).is_ok());
    for bad in ["main", "fork/a", "fork/a/b/c", "fork/../b", "fork/-x/y", "refs/heads/fork/a/b"] {
        assert!(valid_branch(bad).is_err(), "{bad}");
    }
}

#[test]
fn a_forks_work_comes_back_to_the_parent_on_its_branch() {
    let parent = checkout();
    let staged_before = status(parent.path());
    let head_before = head(parent.path());
    let base = take_base(parent.path(), "child1").unwrap();
    let child = fork_of(parent.path());
    std::fs::write(child.path().join("new_in_fork.txt"), "from the fork\n").unwrap();
    std::fs::write(child.path().join("run.sh"), "#!/bin/sh\necho fork\n").unwrap();
    std::fs::remove_file(child.path().join("gone.txt")).unwrap();
    let branch = branch_name("parent", "child1");
    let bundle = pack(child.path(), &base, &branch).unwrap().expect("the fork changed files");

    let merged = merge_back(parent.path(), &bundle, &branch).unwrap();
    assert_eq!(merged, Merged { branch: branch.clone(), files: 3, conflicts: vec![] });
    assert_eq!(read(parent.path(), "new_in_fork.txt"), "from the fork\n");
    assert_eq!(read(parent.path(), "run.sh"), "#!/bin/sh\necho fork\n");
    assert!(!parent.path().join("gone.txt").exists());
    // The parent's own uncommitted edit before the fork is still there.
    assert_eq!(read(parent.path(), "keep.txt"), "keep, edited before the fork\n");
    assert_eq!(head(parent.path()), head_before, "HEAD is not moved");
    assert!(git(parent.path(), None, &["rev-parse", "--verify", &branch], None).is_ok());
    assert!(
        git(
            parent.path(),
            None,
            &["rev-parse", "--verify", "-q", "refs/cmux/fork-base/child1"],
            None
        )
        .is_err(),
        "the base ref is dropped once merged"
    );
    assert_ne!(status(parent.path()), staged_before);
    assert!(note(&merged).contains("3 files changed"));
}

#[test]
fn parent_edits_made_meanwhile_merge_with_the_forks() {
    let parent = checkout();
    std::fs::write(parent.path().join("lines.txt"), "one\ntwo\nthree\nfour\nfive\n").unwrap();
    let base = take_base(parent.path(), "c").unwrap();
    let child = fork_of(parent.path());
    std::fs::write(child.path().join("lines.txt"), "one\ntwo\nthree\nfour\nFIVE\n").unwrap();
    std::fs::write(parent.path().join("lines.txt"), "ONE\ntwo\nthree\nfour\nfive\n").unwrap();
    let branch = branch_name("p", "c");
    let bundle = pack(child.path(), &base, &branch).unwrap().unwrap();
    let merged = merge_back(parent.path(), &bundle, &branch).unwrap();
    assert!(merged.conflicts.is_empty(), "{merged:?}");
    assert_eq!(read(parent.path(), "lines.txt"), "ONE\ntwo\nthree\nfour\nFIVE\n");
}

#[test]
fn a_conflict_is_shown_as_a_merge_never_an_overwrite() {
    let parent = checkout();
    let base = take_base(parent.path(), "c").unwrap();
    let child = fork_of(parent.path());
    std::fs::write(child.path().join("keep.txt"), "the fork's line\n").unwrap();
    std::fs::write(child.path().join("only_fork.txt"), "clean\n").unwrap();
    std::fs::write(parent.path().join("keep.txt"), "the parent's line\n").unwrap();
    let branch = branch_name("p", "c");
    let bundle = pack(child.path(), &base, &branch).unwrap().unwrap();

    let merged = merge_back(parent.path(), &bundle, &branch).unwrap();
    assert_eq!(merged.conflicts, vec!["keep.txt".to_owned()]);
    let keep = read(parent.path(), "keep.txt");
    assert!(keep.contains("<<<<<<<") && keep.contains(">>>>>>>"), "{keep}");
    assert!(keep.contains("the parent's line") && keep.contains("the fork's line"), "{keep}");
    assert_eq!(read(parent.path(), "only_fork.txt"), "clean\n");
    let line = note(&merged);
    assert!(line.contains("conflicts in 1 file: keep.txt"), "{line}");
    assert!(line.contains(&branch), "{line}");
}

#[test]
fn a_fork_that_changed_nothing_packs_nothing() {
    let parent = checkout();
    let base = take_base(parent.path(), "c").unwrap();
    let child = fork_of(parent.path());
    assert_eq!(pack(child.path(), &base, &branch_name("p", "c")).unwrap(), None);
}

#[test]
fn merging_the_same_work_twice_changes_nothing_the_second_time() {
    let parent = checkout();
    let base = take_base(parent.path(), "c").unwrap();
    let child = fork_of(parent.path());
    std::fs::write(child.path().join("x.txt"), "x\n").unwrap();
    let branch = branch_name("p", "c");
    let bundle = pack(child.path(), &base, &branch).unwrap().unwrap();
    assert_eq!(merge_back(parent.path(), &bundle, &branch).unwrap().files, 1);
    let again = merge_back(parent.path(), &bundle, &branch).unwrap();
    assert_eq!((again.files, again.conflicts.len()), (0, 0));
    assert!(note(&again).contains("already in this checkout"));
}

#[test]
fn a_bad_bundle_or_branch_leaves_the_parent_untouched() {
    let parent = checkout();
    let before = status(parent.path());
    assert!(merge_back(parent.path(), b"not a bundle", &branch_name("p", "c")).is_err());
    assert!(merge_back(parent.path(), b"", "main").is_err());
    assert_eq!(status(parent.path()), before);
}

#[test]
fn a_base_the_child_does_not_have_is_named() {
    let parent = checkout();
    let err =
        pack(parent.path(), "0123456789012345678901234567890123456789", &branch_name("p", "c"))
            .unwrap_err();
    assert!(err.contains("fork base"), "{err}");
}
