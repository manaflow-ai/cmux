use super::*;

fn git_in(dir: &Path, args: &[&str]) -> String {
    let out = StdCommand::new("git")
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main"])
        .args(args)
        .current_dir(dir)
        .output()
        .expect("git");
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).trim().to_owned()
}

/// A plain folder's print changes with every change a pack would carry (a new file, an edit, a
/// deletion, a mode) and with none it would not (a file under `node_modules`).
#[test]
fn a_plain_folders_print_changes_only_with_what_a_pack_carries() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    std::fs::create_dir_all(root.join("src")).unwrap();
    std::fs::create_dir_all(root.join("node_modules/dep")).unwrap();
    std::fs::write(root.join("src/a.txt"), "one").unwrap();
    let first = files_print(root).expect("a print");
    assert_eq!(files_print(root).as_ref(), Some(&first), "an unchanged tree prints the same");
    std::fs::write(root.join("node_modules/dep/index.js"), "x").unwrap();
    assert_eq!(files_print(root).as_ref(), Some(&first), "what a pack leaves out is not read");
    std::fs::write(root.join("src/a.txt"), "three").unwrap();
    let edited = files_print(root).expect("a print");
    assert_ne!(edited, first, "an edit");
    std::fs::write(root.join("src/b.txt"), "new").unwrap();
    let added = files_print(root).expect("a print");
    assert_ne!(added, edited, "a new file");
    std::fs::remove_file(root.join("src/b.txt")).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(root.join("src/a.txt"), std::fs::Permissions::from_mode(0o755))
            .unwrap();
    }
    #[cfg(not(unix))]
    {
        let mut read_only = std::fs::metadata(root.join("src/a.txt")).unwrap().permissions();
        read_only.set_readonly(true);
        std::fs::set_permissions(root.join("src/a.txt"), read_only).unwrap();
    }
    assert_ne!(files_print(root).expect("a print"), edited, "a mode");
    assert_eq!(files_print(&root.join("gone")), None, "a folder that does not read");
}

/// A bundle's print changes when a commit, a branch or a tag does.
#[test]
fn a_checkouts_refs_print_changes_with_a_commit_a_branch_or_a_tag() {
    let dir = tempfile::tempdir().unwrap();
    let top = dir.path();
    git_in(top, &["init", "-q"]);
    assert_eq!(refs_print(top), None, "no commit yet");
    std::fs::write(top.join("a"), "1").unwrap();
    git_in(top, &["add", "a"]);
    git_in(top, &["commit", "-q", "-m", "one"]);
    let first = refs_print(top).expect("a print");
    assert_eq!(head_of(top).as_deref(), first.lines().next());
    std::fs::write(top.join("a"), "uncommitted").unwrap();
    assert_eq!(refs_print(top).as_ref(), Some(&first), "uncommitted work is the carry's");
    git_in(top, &["tag", "v1"]);
    let tagged = refs_print(top).expect("a print");
    assert_ne!(tagged, first, "a tag");
    git_in(top, &["branch", "side"]);
    let branched = refs_print(top).expect("a print");
    assert_ne!(branched, tagged, "a branch");
    git_in(top, &["commit", "-q", "-am", "two"]);
    assert_ne!(refs_print(top).expect("a print"), branched, "a commit");
}

/// The three updates, on this machine: a staged checkout fast-forwards to a later push, a staged
/// repository takes a later bundle, and a staged plain folder holds the later pack's files and
/// nothing a deletion left behind.
#[test]
fn a_staged_folder_is_brought_up_to_date_in_place() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    // A checkout with an origin.
    let origin = root.join("origin.git");
    git_in(root, &["init", "-q", "--bare", origin.to_str().unwrap()]);
    let source = root.join("source");
    git_in(root, &["clone", "-q", origin.to_str().unwrap(), source.to_str().unwrap()]);
    git_in(&source, &["checkout", "-q", "-b", "work"]);
    std::fs::write(source.join("a"), "1").unwrap();
    git_in(&source, &["add", "a"]);
    git_in(&source, &["commit", "-q", "-m", "one"]);
    git_in(&source, &["push", "-q", "origin", "work"]);
    let staged = root.join("staged");
    git_in(root, &["clone", "-q", "--branch", "work", origin.to_str().unwrap(), "staged"]);
    std::fs::write(source.join("a"), "2").unwrap();
    git_in(&source, &["commit", "-q", "-am", "two"]);
    git_in(&source, &["push", "-q", "origin", "work"]);
    let two = head_of(&source).unwrap();
    let there = update_worktree("", staged.to_str().unwrap(), "refs/heads/work", &two, false)
        .expect("fast-forwarded");
    assert_eq!(PathBuf::from(there), staged.canonicalize().unwrap());
    assert_eq!(std::fs::read_to_string(staged.join("a")).unwrap(), "2");
    assert_eq!(head_of(&staged).as_deref(), Some(two.as_str()));
    // A commit the origin does not have is refused, and the checkout stays where it was.
    let missing = "0123456789012345678901234567890123456789";
    assert!(
        update_worktree("", staged.to_str().unwrap(), "refs/heads/work", missing, false).is_err()
    );
    assert_eq!(head_of(&staged).as_deref(), Some(two.as_str()));

    // A checkout with no origin: its bundle, then a later one.
    let bare = root.join("solo");
    std::fs::create_dir(&bare).unwrap();
    git_in(&bare, &["init", "-q"]);
    std::fs::write(bare.join("a"), "1").unwrap();
    git_in(&bare, &["add", "a"]);
    git_in(&bare, &["commit", "-q", "-m", "one"]);
    let branch = git_in(&bare, &["symbolic-ref", "--short", "HEAD"]);
    let (one, bundle) = read_bundle(None, &bare).expect("a bundle");
    let unbundled = root.join("unbundled");
    let made = unbundle_folder("", unbundled.to_str().unwrap(), &branch, "", &one, &bundle, false)
        .expect("unbundled");
    std::fs::write(bare.join("a"), "2").unwrap();
    git_in(&bare, &["commit", "-q", "-am", "two"]);
    let (two, later) = read_bundle(None, &bare).expect("a later bundle");
    assert_ne!(one, two);
    let there = update_bundle("", &made, &branch, &two, &later).expect("updated");
    assert_eq!(there, made);
    assert_eq!(std::fs::read_to_string(Path::new(&made).join("a")).unwrap(), "2");

    // A plain folder: a file deleted on the source is gone after the refresh.
    let plain = root.join("plain");
    std::fs::create_dir(&plain).unwrap();
    std::fs::write(plain.join("keep.txt"), "old").unwrap();
    std::fs::write(plain.join("gone.txt"), "x").unwrap();
    let files::Packed::Files(first) = files::pack_folder(None, &plain).unwrap() else {
        panic!("a pack")
    };
    let landed = root.join("landed");
    let made = files::unpack_folder("", landed.to_str().unwrap(), &first).expect("unpacked");
    std::fs::remove_file(plain.join("gone.txt")).unwrap();
    std::fs::write(plain.join("keep.txt"), "new").unwrap();
    let files::Packed::Files(second) = files::pack_folder(None, &plain).unwrap() else {
        panic!("a pack")
    };
    let there = refresh_plain("", &made, &second).expect("refreshed");
    assert_eq!(there, made);
    assert_eq!(std::fs::read_to_string(Path::new(&made).join("keep.txt")).unwrap(), "new");
    assert!(!Path::new(&made).join("gone.txt").exists(), "the deleted file is gone there too");
    // Never the home folder.
    let home = dirs::home_dir().unwrap();
    assert!(refresh_plain("", home.to_str().unwrap(), &second).is_err());
}
