use super::*;
use crate::hub::transfer_pull::folder_pull::members;

fn git(dir: &Path, args: &[&str]) -> String {
    let out = StdCommand::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"])
        .args(args)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .output()
        .unwrap();
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).trim().to_owned()
}

/// The payload as the target reads it back.
fn landed(read: &Read) -> crate::hub::transfer_pull::folder_pull::Payload {
    members(&std::fs::read(&read.handed.0).unwrap(), &read.meta).unwrap()
}

/// A plain folder's files go with a hub move, as with a move over ssh: before, the target made
/// the folder only, and the chat found it empty there.
#[test]
fn a_plain_folders_files_go_over_the_hub() {
    let (src, dst) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    std::fs::write(src.path().join("step1.txt"), "made before the move\n").unwrap();
    let folder = Folder::Plain { cwd: src.path().to_string_lossy().into_owned() };
    let home = Path::new("/nonexistent-home");
    let read = read_here(&folder, src.path(), home, None, false, false, true, None)
        .unwrap()
        .expect("a plain folder's files go");
    assert_eq!(read.meta["files"], true);
    let payload = landed(&read);
    let there = dst.path().join("chat");
    let made = crate::cli::run::session_move::unpack_here(
        &there.to_string_lossy(),
        payload.files.as_deref().unwrap(),
        false,
    )
    .unwrap();
    let text = std::fs::read_to_string(Path::new(&made).join("step1.txt")).unwrap();
    assert_eq!(text, "made before the move\n");
}

/// A checkout with no origin goes as its bundle, its uncommitted work with it: before, the hub
/// refused it ("such a checkout does not move through the team hub yet").
#[test]
fn a_checkout_with_no_origin_goes_over_the_hub_with_its_uncommitted_work() {
    let (src, dst) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let top = src.path();
    git(top, &["init", "-q", "-b", "lane/x"]);
    std::fs::write(top.join("a.txt"), "one\n").unwrap();
    git(top, &["add", "."]);
    git(top, &["commit", "-q", "-m", "a"]);
    let head = git(top, &["rev-parse", "HEAD"]);
    std::fs::write(top.join("a.txt"), "one\ntwo, not committed\n").unwrap();
    let folder = Folder::Bundle {
        top: top.to_string_lossy().into_owned(),
        branch: "lane/x".into(),
        subdir: String::new(),
        dirty: true,
    };
    let source = (Some(top), true);
    let read = read_here(
        &folder,
        top,
        Path::new("/nonexistent-home"),
        source.0,
        source.1,
        false,
        true,
        None,
    )
    .unwrap()
    .expect("the bundle goes");
    assert_eq!(read.meta["bundle"]["commit"], json!(head));
    assert_eq!(read.meta["carry"]["base"], json!(head));
    let payload = landed(&read);
    let (commit, bundle) = payload.bundle.clone().unwrap();
    let there_top = dst.path().join("repo");
    let there = crate::cli::run::session_move::unbundle_here(
        &there_top.to_string_lossy(),
        "lane/x",
        "",
        &commit,
        &bundle,
    )
    .unwrap();
    crate::cli::run::session_move::apply_carry_here(&there, payload.carry.as_ref().unwrap())
        .unwrap();
    let text = std::fs::read_to_string(Path::new(&there).join("a.txt")).unwrap();
    assert_eq!(text, "one\ntwo, not committed\n");
    assert_eq!(git(Path::new(&there), &["rev-parse", "HEAD"]), head);
    assert_eq!(git(Path::new(&there), &["remote"]), "", "no remote is added");
}

/// `--leave-dirty` (no carry): the bundle goes, the uncommitted work stays here.
#[test]
fn a_move_that_leaves_changes_carries_none() {
    let src = tempfile::tempdir().unwrap();
    let top = src.path();
    git(top, &["init", "-q", "-b", "main"]);
    std::fs::write(top.join("a.txt"), "one\n").unwrap();
    git(top, &["add", "."]);
    git(top, &["commit", "-q", "-m", "a"]);
    std::fs::write(top.join("a.txt"), "changed\n").unwrap();
    let folder = Folder::Bundle {
        top: top.to_string_lossy().into_owned(),
        branch: "main".into(),
        subdir: String::new(),
        dirty: true,
    };
    let read = read_here(&folder, top, Path::new("/x"), Some(top), true, false, false, None)
        .unwrap()
        .unwrap();
    assert!(read.meta.get("carry").is_none());
    assert!(landed(&read).carry.is_none());
}

/// A clean worktree or the home folder carries nothing besides the folder's name.
#[test]
fn nothing_goes_for_a_clean_worktree_or_the_home_folder() {
    let home = tempfile::tempdir().unwrap();
    let plain = Folder::Plain { cwd: home.path().to_string_lossy().into_owned() };
    assert!(
        read_here(&plain, home.path(), home.path(), None, false, false, true, None)
            .unwrap()
            .is_none()
    );
    let clean = Folder::Worktree {
        repo: "o/n".into(),
        url: "https://github.com/o/n.git".into(),
        branch: "lane/x".into(),
        subdir: String::new(),
        dirty: false,
        snapshot: false,
    };
    assert!(
        read_here(
            &clean,
            home.path(),
            Path::new("/x"),
            Some(home.path()),
            false,
            false,
            true,
            None
        )
        .unwrap()
        .is_none()
    );
}
