use super::*;

fn write(p: &Path, text: &str) {
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(p, text).unwrap();
}

/// The disk decides which names are the same: asked about a folder of files, it says what git
/// would find there, in any spelling this disk joins.
#[test]
fn a_repository_among_files_is_found_as_this_disk_reads_it() {
    let base = tempfile::tempdir().unwrap();
    let top = base.path().canonicalize().unwrap();
    let ask = |name: &str| no_repository("", &top.join(name).to_string_lossy());
    write(&top.join("plain/HEAD"), "only a file");
    write(&top.join("plain/x.git/f"), "x");
    ask("plain").unwrap();
    write(&top.join("deep/a b/c/HEAD"), "ref: refs/heads/main\n");
    write(&top.join("deep/a b/c/commondir"), "..");
    let why = format!("{:#}", ask("deep").unwrap_err());
    assert!(why.ends_with("deep/a b/c"), "{why}");
    write(&top.join("file/.git"), "gitdir: ../elsewhere");
    assert!(ask("file").is_err());
    std::fs::create_dir_all(top.join("link")).unwrap();
    std::os::unix::fs::symlink("nowhere", top.join("link/.git")).unwrap();
    assert!(ask("link").is_err());
    write(&top.join("odd/HEAD"), "ref: refs/heads/main\n");
    write(&top.join("odd/ref\u{17f}/k"), "x");
    assert_eq!(ask("odd").is_err(), top.join("odd/refs").exists());
}

/// On a Mac's own disk `ref\u{17f}` is `refs`, so git opens a repository that no list of names
/// shows. The test fails on another disk, where it would show nothing.
#[cfg(target_os = "macos")]
#[test]
fn a_repository_that_only_apfs_reads_as_one_is_found() {
    let base = tempfile::tempdir().unwrap();
    let top = base.path().canonicalize().unwrap();
    let path = std::ffi::CString::new(top.to_string_lossy().as_bytes()).unwrap();
    // SAFETY: `path` ends with a zero byte and `disk` is a whole statfs that the call fills.
    let mut disk: libc::statfs = unsafe { std::mem::zeroed() };
    assert_eq!(unsafe { libc::statfs(path.as_ptr(), &mut disk) }, 0);
    // SAFETY: the kernel ends the name with a zero byte.
    let kind = unsafe { std::ffi::CStr::from_ptr(disk.f_fstypename.as_ptr()) };
    assert_eq!(kind.to_str().unwrap(), "apfs");

    write(&top.join("odd/HEAD"), "ref: refs/heads/main\n");
    write(&top.join("odd/object\u{17f}/k"), "x");
    write(&top.join("odd/ref\u{17f}/k"), "x");
    assert!(top.join("odd/refs/k").exists(), "this disk keeps the two names apart");
    let odd = top.join("odd").to_string_lossy().into_owned();
    let git = StdCommand::new("git")
        .args(["-c", "safe.bareRepository=all", "-C", &odd, "rev-parse", "--absolute-git-dir"])
        .output()
        .unwrap();
    assert_eq!(String::from_utf8_lossy(&git.stdout).trim(), odd, "git opens it as a repository");
    let why = format!("{:#}", no_repository("", &top.to_string_lossy()).unwrap_err());
    assert!(why.ends_with("/odd"), "{why}");
}

#[test]
fn a_folder_that_cannot_be_read_is_refused() {
    use std::os::unix::fs::PermissionsExt as _;
    let base = tempfile::tempdir().unwrap();
    let shut = base.path().join("shut");
    write(&shut.join("in/HEAD"), "x");
    let mode = |m| std::fs::set_permissions(&shut, std::fs::Permissions::from_mode(m)).unwrap();
    mode(0);
    // Root reads it all the same.
    let hidden = std::fs::read_dir(&shut).is_err();
    let found = no_repository("", &base.path().to_string_lossy());
    mode(0o700);
    assert_eq!(found.is_err(), hidden, "{found:?}");
}

#[test]
fn the_person_is_told_what_can_start_programs() {
    let base = tempfile::tempdir().unwrap();
    let top = base.path().canonicalize().unwrap();
    for name in ["in/.mcp.json", "in/deep/.claude/settings.json", ".envrc", ".git/.vscode/x"] {
        write(&top.join(name), "x");
    }
    write(&top.join("fixture/HEAD"), "x");
    write(&top.join("fixture/config"), "x");
    let there = top.join("in").to_string_lossy().into_owned();
    let of = |checkout| {
        let mut holds = tell("", &there, checkout).unwrap();
        holds.runs.sort();
        holds
    };
    let all = of(true);
    assert_eq!(all.top, top.to_string_lossy());
    assert_eq!(all.runs, [".envrc", "in/.mcp.json", "in/deep/.claude"]);
    assert_eq!(all.repositories, ["fixture"]);
    let said = all.notice();
    assert!(said.contains("not trusted yet"), "{said}");
    assert!(said.contains("can start programs: .envrc in/.mcp.json in/deep/.claude."), "{said}");
    assert!(said.contains("before you run git there: fixture."), "{said}");
    // A folder in no checkout is told by itself.
    let alone = of(false);
    assert_eq!((alone.top, alone.runs), (there, vec![".mcp.json".into(), "deep/.claude".into()]));
}

/// A move through the hub makes the chat's worktree here from the origin (`transfer_pull.rs`):
/// the branch can hold such a folder too, and the message names the chat's folder.
#[test]
fn a_hub_moves_folder_is_no_repository_its_branch_holds() {
    let base = tempfile::Builder::new().prefix("amx-hub-look-").tempdir().unwrap();
    let origin = base.path().join("origin");
    for name in ["plain/f", "sub/HEAD", "sub/config", "sub/objects/k", "sub/refs/k"] {
        write(&origin.join(name), if name == "sub/HEAD" { "ref: refs/heads/topic\n" } else { "" });
    }
    for args in [
        &["init", "-q", "-b", "topic"][..],
        &["add", "-A"],
        &["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "one"],
    ] {
        let git = StdCommand::new("git").args(args).current_dir(&origin).status();
        assert!(git.unwrap().success(), "{args:?}");
    }
    let repo = base.path().file_name().unwrap().to_string_lossy().into_owned();
    let make = |subdir: &str| {
        prepare_folder_here(&Folder::Worktree {
            repo: format!("amx-test/{repo}"),
            url: format!("file://{}", origin.display()),
            branch: "topic".into(),
            subdir: subdir.into(),
            dirty: false,
            snapshot: false,
        })
    };
    let (sub, plain) = (make("sub"), make("plain"));
    // Its checkouts are made below the home folder.
    let made = dirs::home_dir().unwrap().join(format!("Projects/checkouts/amx-test-{repo}"));
    std::fs::remove_dir_all(made).unwrap();
    let why = format!("{:#}", sub.expect_err("git finds another repository in sub"));
    assert!(why.contains("repository of its own"), "{why}");
    assert!(plain.unwrap().ends_with("/plain"));
}
