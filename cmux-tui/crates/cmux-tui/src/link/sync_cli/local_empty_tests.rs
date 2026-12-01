use super::super::{Rules, listed};
use super::*;

fn git(folder: &Path, args: &[&str]) {
    let done = std::process::Command::new("git")
        .arg("-C")
        .arg(folder)
        .args(["-c", "user.name=t", "-c", "user.email=t@example.com"])
        .args(args)
        .output()
        .unwrap();
    assert!(done.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&done.stderr));
}

#[test]
fn a_git_folders_empty_folders_are_named_and_one_with_a_file_is_not() {
    let folder = tempfile::tempdir().unwrap();
    let at = folder.path();
    git(at, &["init", "-q"]);
    std::fs::create_dir_all(at.join("src")).unwrap();
    std::fs::write(at.join("src/a.rs"), b"x").unwrap();
    git(at, &["add", "."]);
    git(at, &["commit", "-qm", "one"]);
    std::fs::create_dir_all(at.join("out")).unwrap();
    std::fs::create_dir_all(at.join("deep/one/two")).unwrap();
    std::fs::create_dir_all(at.join("deep/full")).unwrap();
    std::fs::write(at.join("deep/full/f.txt"), b"x").unwrap();
    std::fs::create_dir_all(at.join("src/empty")).unwrap();
    let (mut set, _) = listed(at, Rules::Copy, None).unwrap();
    note(&mut set, at);
    set.empty_dirs.sort();
    assert_eq!(set.empty_dirs, ["deep/one/two", "out", "src/empty"]);
}

#[test]
fn a_plain_folders_walk_names_its_empty_folders() {
    let folder = tempfile::tempdir().unwrap();
    let at = folder.path();
    std::fs::create_dir_all(at.join("a/empty")).unwrap();
    std::fs::create_dir_all(at.join("b")).unwrap();
    std::fs::write(at.join("b/f.txt"), b"x").unwrap();
    let (mut set, _) = listed(at, Rules::Copy, None).unwrap();
    // Nothing to add outside git: the walk said them.
    note(&mut set, at);
    assert_eq!(set.empty_dirs, ["a/empty"]);
}
