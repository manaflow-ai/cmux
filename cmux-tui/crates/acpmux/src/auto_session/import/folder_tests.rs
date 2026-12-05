//! A handback into the laptop's own folder, driven through the real export (`export/folder.rs`)
//! and the real import (`place`) on real git and tar in temp folders.
#![cfg(unix)]

use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::process::Command;

use cmux_auto_session::wire::Cwd;

use super::folder::place;
use crate::auto_session::export::folder::{self, Folder};

const BIN: &[u8] = &[0, 159, 146, 150, 255, 0, 10, 13, 1];
const BIN_CLOUD: &[u8] = &[255, 0, 0, 7, 200, 0, 13, 10];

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

fn write(path: &Path, bytes: &[u8], mode: u32) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, bytes).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
}

fn mode(path: &Path) -> u32 {
    if std::fs::metadata(path).unwrap().permissions().mode() & 0o111 == 0o111 {
        0o755
    } else {
        0o644
    }
}

/// A laptop checkout and the Cloud machine's clone of the same remote, both at one commit that
/// has `a.txt`, `b.txt`, `sub/s.txt`.
struct Rig {
    _root: tempfile::TempDir,
    laptop: PathBuf,
    cloud: PathBuf,
}

fn rig() -> Rig {
    let root = tempfile::tempdir().unwrap();
    let base = root.path().to_path_buf();
    let origin = base.join("origin.git");
    git(&base, &["init", "-q", "--bare", "-b", "main", origin.to_str().unwrap()]);
    let laptop = base.join("laptop");
    git(&base, &["init", "-q", "-b", "main", laptop.to_str().unwrap()]);
    git(&laptop, &["remote", "add", "origin", origin.to_str().unwrap()]);
    write(&laptop.join("a.txt"), b"a\n", 0o644);
    write(&laptop.join("b.txt"), b"b\n", 0o644);
    write(&laptop.join("sub/s.txt"), b"s\n", 0o644);
    git(&laptop, &["add", "."]);
    git(&laptop, &["commit", "-q", "-m", "one"]);
    git(&laptop, &["push", "-q", "-u", "origin", "main"]);
    let cloud = base.join("cloud");
    git(&base, &["clone", "-q", origin.to_str().unwrap(), cloud.to_str().unwrap()]);
    Rig { _root: root, laptop, cloud }
}

/// The Cloud's copy of the folder at `from`, handed back into `into`.
fn hand_back(from: &Path, into: &Path) -> Result<(), String> {
    let Folder::Git(copy) = folder::read(from, u64::MAX).unwrap() else { panic!("a git folder") };
    let cwd = Cwd::Git {
        remote: copy.remote,
        branch: copy.branch,
        base: copy.base,
        bundle: vec![],
        patch: vec![],
    };
    let Cwd::Git { .. } = &cwd else { unreachable!() };
    place(into, false, &cwd, &copy.bundle, &copy.patch, "chat-2")
}

#[test]
fn an_identical_untracked_file_is_no_conflict() {
    let rig = rig();
    for dir in [&rig.laptop, &rig.cloud] {
        write(&dir.join("new/bin.dat"), BIN, 0o644);
        write(&dir.join("run.sh"), b"#!/bin/sh\n", 0o755);
    }
    write(&rig.cloud.join("a.txt"), b"a by the cloud\n", 0o644);
    hand_back(&rig.cloud, &rig.laptop).unwrap();
    assert_eq!(std::fs::read(rig.laptop.join("new/bin.dat")).unwrap(), BIN);
    assert_eq!(std::fs::read(rig.laptop.join("run.sh")).unwrap(), b"#!/bin/sh\n");
    assert_eq!(mode(&rig.laptop.join("run.sh")), 0o755);
    assert_eq!(std::fs::read(rig.laptop.join("a.txt")).unwrap(), b"a by the cloud\n");
    // Nothing differed, so nothing is kept aside.
    assert!(!rig.laptop.join(".git/cmux-auto/quarantine/chat-2/run.sh").exists());
}

#[test]
fn a_modified_untracked_file_is_set_aside_and_the_clouds_goes_in() {
    let rig = rig();
    write(&rig.laptop.join("new/bin.dat"), BIN, 0o644);
    write(&rig.laptop.join("run.sh"), b"#!/bin/sh\necho laptop\n", 0o644);
    write(&rig.cloud.join("new/bin.dat"), BIN_CLOUD, 0o644);
    write(&rig.cloud.join("run.sh"), b"#!/bin/sh\necho cloud\n", 0o755);
    hand_back(&rig.cloud, &rig.laptop).unwrap();
    assert_eq!(std::fs::read(rig.laptop.join("new/bin.dat")).unwrap(), BIN_CLOUD);
    assert_eq!(std::fs::read(rig.laptop.join("run.sh")).unwrap(), b"#!/bin/sh\necho cloud\n");
    assert_eq!(mode(&rig.laptop.join("run.sh")), 0o755);
    let kept = rig.laptop.join(".git/cmux-auto/quarantine/chat-2");
    assert_eq!(std::fs::read(kept.join("new/bin.dat")).unwrap(), BIN);
    assert_eq!(std::fs::read(kept.join("run.sh")).unwrap(), b"#!/bin/sh\necho laptop\n");
}

#[test]
fn a_chat_in_a_subfolder_gets_the_clouds_edit_of_a_root_file() {
    let rig = rig();
    write(&rig.cloud.join("a.txt"), b"a at the root by the cloud\n", 0o644);
    write(&rig.cloud.join("sub/s.txt"), b"s by the cloud\n", 0o644);
    hand_back(&rig.cloud.join("sub"), &rig.laptop.join("sub")).unwrap();
    assert_eq!(std::fs::read(rig.laptop.join("a.txt")).unwrap(), b"a at the root by the cloud\n");
    assert_eq!(std::fs::read(rig.laptop.join("sub/s.txt")).unwrap(), b"s by the cloud\n");
}

#[test]
fn a_file_the_cloud_deleted_is_gone_here() {
    let rig = rig();
    std::fs::remove_file(rig.cloud.join("b.txt")).unwrap();
    hand_back(&rig.cloud, &rig.laptop).unwrap();
    assert!(!rig.laptop.join("b.txt").exists());
}

#[test]
fn a_conflicting_local_edit_is_kept_under_a_ref() {
    let rig = rig();
    write(&rig.laptop.join("a.txt"), b"a by the laptop\n", 0o644);
    write(&rig.cloud.join("a.txt"), b"a by the cloud\n", 0o644);
    hand_back(&rig.cloud, &rig.laptop).unwrap();
    assert_eq!(std::fs::read(rig.laptop.join("a.txt")).unwrap(), b"a by the cloud\n");
    let kept = git(&rig.laptop, &["show", "refs/cmux/auto/before/chat-2:a.txt"]);
    assert_eq!(kept, "a by the laptop");
}

#[test]
fn a_plain_folder_handback_never_resurrects_or_overwrites() {
    let root = tempfile::tempdir().unwrap();
    let cloud = root.path().join("cloud");
    let laptop = root.path().join("laptop");
    for dir in [&cloud, &laptop] {
        write(&dir.join("keep.txt"), b"keep\n", 0o644);
        write(&dir.join("gone.txt"), b"gone\n", 0o644);
    }
    std::fs::remove_file(cloud.join("gone.txt")).unwrap();
    // The laptop changed a file after the copy went out.
    write(&laptop.join("keep.txt"), b"keep, edited on the laptop\n", 0o644);
    let Folder::Plain(copy) = folder::read(&cloud, u64::MAX).unwrap() else { panic!("a tar") };
    let cwd = Cwd::Folder { tar: vec![] };
    let placed = place(&laptop, false, &cwd, &copy.tar, &[], "chat-2");
    // A snapshot of a plain folder cannot say what to delete, so it is not laid over a folder:
    // the folder here stays as it is, and the import still succeeds so the chat comes home.
    assert_eq!(placed, Ok(()), "a plain folder's handback comes home");
    assert_eq!(std::fs::read(laptop.join("keep.txt")).unwrap(), b"keep, edited on the laptop\n");
    assert_eq!(std::fs::read(laptop.join("gone.txt")).unwrap(), b"gone\n");
    // The Cloud's copy is beside it, whole: nothing the Cloud did is lost.
    let aside = root.path().join("laptop.cloud-chat-2");
    assert_eq!(std::fs::read(aside.join("keep.txt")).unwrap(), b"keep\n");
    assert!(!aside.join("gone.txt").exists(), "the Cloud deleted gone.txt");
    let mut names = siblings(&laptop);
    names.sort();
    assert_eq!(names, vec!["cloud".to_owned(), "laptop.cloud-chat-2".to_owned()]);
}

/// A chat stuck "coming back" retries its import with backoff: the retry of the same import
/// finds the copy it set aside and is done, and leaves no half-made folder behind.
#[test]
fn a_plain_folder_handback_retried_is_done_once() {
    let root = tempfile::tempdir().unwrap();
    let cloud = root.path().join("cloud");
    let laptop = root.path().join("laptop");
    write(&cloud.join("a.txt"), b"a by the cloud\n", 0o644);
    write(&laptop.join("a.txt"), b"a by the laptop\n", 0o644);
    let Folder::Plain(copy) = folder::read(&cloud, u64::MAX).unwrap() else { panic!("a tar") };
    let cwd = Cwd::Folder { tar: vec![] };
    for _ in 0..3 {
        assert_eq!(place(&laptop, false, &cwd, &copy.tar, &[], "chat-7-4"), Ok(()));
    }
    assert_eq!(std::fs::read(laptop.join("a.txt")).unwrap(), b"a by the laptop\n");
    let aside = root.path().join("laptop.cloud-chat-7-4");
    assert_eq!(std::fs::read(aside.join("a.txt")).unwrap(), b"a by the cloud\n");
    let mut names = siblings(&laptop);
    names.sort();
    assert_eq!(names, vec!["cloud".to_owned(), "laptop.cloud-chat-7-4".to_owned()]);
}

/// A label that would put the Cloud's copy somewhere else than beside the folder is refused,
/// and nothing is made.
#[test]
fn a_label_that_is_no_file_name_is_refused() {
    let root = tempfile::tempdir().unwrap();
    let laptop = root.path().join("laptop");
    write(&laptop.join("a.txt"), b"a\n", 0o644);
    let cwd = Cwd::Folder { tar: vec![] };
    for label in ["../x", "a/b", "-x", ""] {
        assert!(place(&laptop, false, &cwd, &[], &[], label).is_err(), "{label:?}");
    }
    assert!(siblings(&laptop).is_empty());
}

/// What is beside `dir` in its parent, but `dir` itself.
fn siblings(dir: &Path) -> Vec<String> {
    let name = dir.file_name().unwrap();
    std::fs::read_dir(dir.parent().unwrap())
        .unwrap()
        .map(|entry| entry.unwrap().file_name())
        .filter(|entry| entry != name)
        .map(|entry| entry.to_string_lossy().into_owned())
        .collect()
}

/// The laptop's copy (a local commit and uncommitted work) placed in a new folder at `into`.
fn arrive_new(from: &Path, into: &Path) -> Result<(), String> {
    let Folder::Git(copy) = folder::read(from, u64::MAX).unwrap() else { panic!("a git folder") };
    let cwd = Cwd::Git {
        remote: copy.remote,
        branch: copy.branch,
        base: copy.base,
        bundle: vec![],
        patch: vec![],
    };
    place(into, true, &cwd, &copy.bundle, &copy.patch, "chat-1")
}

#[test]
fn a_new_folder_arrives_whole_with_the_commit_and_the_uncommitted_work() {
    let rig = rig();
    write(&rig.laptop.join("local.txt"), b"a local commit\n", 0o644);
    git(&rig.laptop, &["add", "local.txt"]);
    git(&rig.laptop, &["commit", "-q", "-m", "local"]);
    write(&rig.laptop.join("uncommitted.txt"), b"uncommitted\n", 0o644);
    let head = git(&rig.laptop, &["rev-parse", "HEAD"]);
    let auto = rig.cloud.parent().unwrap().join("auto");
    std::fs::create_dir(&auto).unwrap();
    let into = auto.join("chat-1");
    arrive_new(&rig.laptop, &into).unwrap();
    assert_eq!(git(&into, &["rev-parse", "HEAD"]), head);
    assert_eq!(std::fs::read(into.join("local.txt")).unwrap(), b"a local commit\n");
    assert_eq!(std::fs::read(into.join("uncommitted.txt")).unwrap(), b"uncommitted\n");
    // It was laid out under another name and moved here whole: nothing of it is left beside.
    let left: Vec<_> =
        siblings(&into).into_iter().filter(|n| n.starts_with(".arriving-")).collect();
    assert!(left.is_empty(), "a partial folder was left beside the chat's: {left:?}");
}

#[test]
fn a_new_folder_that_cannot_be_finished_is_never_there() {
    let rig = rig();
    let auto = rig.cloud.parent().unwrap().join("auto");
    std::fs::create_dir(&auto).unwrap();
    let into = auto.join("chat-1");
    // A base no remote has and no bundle: the folder cannot be finished.
    let cwd = Cwd::Git {
        remote: rig.cloud.join("no-such-remote").to_string_lossy().into_owned(),
        branch: "main".into(),
        base: "0123456789012345678901234567890123456789".into(),
        bundle: vec![],
        patch: vec![],
    };
    assert!(place(&into, true, &cwd, &[], &[], "chat-1").is_err());
    assert!(!into.exists(), "a folder that failed is not the chat's");
    let left: Vec<_> =
        siblings(&into).into_iter().filter(|n| n.starts_with(".arriving-")).collect();
    assert!(left.is_empty(), "the partial folder was not removed: {left:?}");
}

#[test]
fn a_new_folder_is_never_laid_over_one_with_files() {
    let root = tempfile::tempdir().unwrap();
    let into = root.path().join("chat-1");
    write(&into.join("someone.txt"), b"theirs\n", 0o644);
    let cwd = Cwd::Folder { tar: vec![] };
    assert!(place(&into, true, &cwd, &[], &[], "chat-1").is_err());
    assert_eq!(std::fs::read(into.join("someone.txt")).unwrap(), b"theirs\n");
    assert_eq!(siblings(&into), Vec::<String>::new());
}

/// A plain folder past the cap is `TooLarge` from the walk itself, before every file under it is
/// listed (`export/folder.rs` `walk`): a home folder that is no repository was walked whole on
/// every retry (a NIGHTLY, 2026-12-03). The cap still lets a folder under it through whole.
#[test]
fn a_plain_folder_past_the_cap_stops_the_walk() {
    let root = tempfile::tempdir().unwrap();
    for (name, bytes) in [("a/one.txt", 600usize), ("b/two.txt", 600), ("c/three.txt", 600)] {
        write(&root.path().join(name), &vec![b'x'; bytes], 0o644);
    }
    let error = folder::read(root.path(), 1000).expect_err("past the cap");
    assert!(error.downcast_ref::<folder::TooLarge>().is_some(), "{error:#}");
    let Folder::Plain(_) = folder::read(root.path(), 1800).unwrap() else { panic!("a tar") };
}
