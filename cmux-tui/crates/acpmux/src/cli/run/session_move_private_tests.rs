use super::*;
use std::os::unix::fs::{PermissionsExt as _, symlink};

fn write(p: &Path, text: &str) {
    fs::create_dir_all(p.parent().unwrap()).unwrap();
    fs::write(p, text).unwrap();
}

/// A folder of files `names`, looked at.
fn seen(names: &[&str]) -> Result<Vec<String>> {
    let base = tempfile::tempdir().unwrap();
    for name in names {
        write(&base.path().join("tree").join(name), "x");
    }
    look(&base.path().join("tree"), &base.path().join("blank"))
}

/// One part is only a file. Two, or a `HEAD`, need no more than one later write to be one.
#[test]
fn a_repository_or_a_part_of_one_is_refused() {
    for good in [
        &["a/config", "b/objects/k", "c/refs/k", "d/commondir"][..],
        // A folder is not what git reads as a `config`, nor a file as `objects`.
        &["src/config/a", "src/objects/b", "src/commondir/c", "src/HEAD/d"],
        &["src/config", "src/objects", "src/refs"],
        &["x.git/f", "notes"],
    ] {
        assert!(seen(good).is_ok(), "{good:?}");
    }
    for (bad, at) in [
        (&["HEAD"][..], "."),
        (&["a/b/HEAD"], "a/b"),
        (&["a/config", "a/objects/k"], "a"),
        (&["a/config", "a/refs/k"], "a"),
        (&["a/objects/k", "a/refs/k"], "a"),
        (&["a/commondir", "a/config"], "a"),
        (&["a/.git/x"], "a"),
        (&["a/.git"], "a"),
        (&[".git/x"], ""),
    ] {
        let why = format!("{:#}", seen(bad).expect_err(at));
        if at.is_empty() {
            assert!(why.contains("not as it was made"), "{bad:?}: {why}");
        } else {
            assert!(why.ends_with(&format!("hold a git repository in {at}")), "{bad:?}: {why}");
        }
    }
}

#[test]
fn a_part_can_be_a_link() {
    let base = tempfile::tempdir().unwrap();
    write(&base.path().join("a/one"), "x");
    write(&base.path().join("a/two/k"), "x");
    symlink("one", base.path().join("a/config")).unwrap();
    assert!(look(base.path(), base.path()).is_ok());
    symlink("two", base.path().join("a/refs")).unwrap();
    assert!(look(base.path(), base.path()).is_err());
}

#[test]
fn no_link_leaves_the_files() {
    let base = tempfile::tempdir().unwrap();
    let tree = base.path().canonicalize().unwrap().join("tree");
    write(&tree.join("p/q/r/f"), "x");
    write(&base.path().join("mine"), "x");
    symlink("../..", tree.join("p/q/r/up")).unwrap();
    symlink("q/r", tree.join("p/down")).unwrap();
    let with = |to: &Path| {
        let link = tree.join("p/q/r/link");
        symlink(to, &link).unwrap();
        let seen = look(&tree, &tree);
        fs::remove_file(link).unwrap();
        seen
    };
    for good in ["f", "../r/f", "not/there", "up/q", "../../down/f", "."] {
        with(Path::new(good)).unwrap();
    }
    // The last three stay inside only as they are written.
    for bad in [
        "../../../../mine",
        "/etc/passwd",
        "../../../..",
        "up/../../mine",
        "up/../../no",
        "up/../..",
    ] {
        let why = format!("{:#}", with(Path::new(bad)).expect_err(bad));
        assert!(why.contains("leaves them: p/q/r/link"), "{bad}: {why}");
    }
    assert!(with(&tree.join("p")).is_err(), "a whole path names the place it was made in");
}

/// The repository made here holds what git wrote and nothing else of the other machine.
#[test]
fn our_own_repository_is_as_it_was_made() {
    let base = tempfile::tempdir().unwrap();
    let base = base.path().canonicalize().unwrap();
    let git = |args: &[&str]| {
        let out = StdCommand::new("git").current_dir(&base).args(args).output().unwrap();
        assert!(out.status.success(), "{args:?}");
    };
    git(&["init", "-q", "blank"]);
    let looked = |change: &dyn Fn(&Path)| {
        let _ = fs::remove_dir_all(base.join("tree"));
        git(&["init", "-q", "tree"]);
        write(&base.join("tree/f"), "x");
        git(&["-C", "tree", "add", "f"]);
        git(&[
            "-C",
            "tree",
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@example.com",
            "commit",
            "-qm",
            "x",
        ]);
        change(&base.join("tree/.git"));
        look(&base.join("tree"), &base.join("blank"))
    };
    looked(&|_| {}).unwrap();
    let changes: [(&str, &dyn Fn(&Path)); 6] = [
        ("config", &|g| write(&g.join("config"), "[core]\n\tfsmonitor = x\n")),
        ("hook", &|g| write(&g.join("hooks/pre-commit"), "x")),
        ("attributes", &|g| write(&g.join("info/attributes"), "* filter=x\n")),
        ("worktree config", &|g| write(&g.join("config.worktree"), "x")),
        ("commondir", &|g| write(&g.join("commondir"), "x")),
        ("alternates", &|g| write(&g.join("objects/info/alternates"), "/x")),
    ];
    for (what, change) in changes {
        let why = format!("{:#}", looked(change).expect_err(what));
        assert!(why.contains("not as it was made"), "{what}: {why}");
    }
    let linked = looked(&|g| symlink(".git/config", g.parent().unwrap().join("in")).unwrap());
    assert!(linked.is_err(), "a link into it");
}

/// The other machine names the chat's folder in its files.
#[test]
fn the_chats_folder_is_not_gits_own_and_git_finds_our_repository_in_it() {
    let base = tempfile::tempdir().unwrap();
    let tree = base.path().canonicalize().unwrap().join("tree");
    for name in ["sub/f", "plain/deep/f", "bare/objects/k", "bare/refs/k"] {
        write(&tree.join(name), "x");
    }
    write(&tree.join("bare/HEAD"), "ref: refs/heads/main\n");
    symlink("sub", tree.join("link")).unwrap();
    // With no repository of ours, git finds none of theirs.
    for good in ["", "sub", "plain/deep"] {
        chats_folder(&tree, &tree.join(good)).unwrap();
    }
    assert!(chats_folder(&tree, &tree.join("link")).is_err());
    assert!(StdCommand::new("git").args(["init", "-q"]).arg(&tree).status().unwrap().success());
    for good in ["", "sub", "plain/deep"] {
        chats_folder(&tree, &tree.join(good)).unwrap();
    }
    for bad in [".git", ".git/hooks", ".git/objects/info", "bare", "link", "none"] {
        assert!(chats_folder(&tree, &tree.join(bad)).is_err(), "{bad}");
    }
}

/// Counted on the disk: uncommitted changes and a filter can write more than what came.
#[test]
fn files_past_the_limit_are_refused() {
    let base = tempfile::tempdir().unwrap();
    let half = pack::MAX_UNPACKED / 2;
    for name in ["a", "in/b"] {
        write(&base.path().join(name), "");
        fs::File::options()
            .write(true)
            .open(base.path().join(name))
            .unwrap()
            .set_len(half)
            .unwrap();
    }
    look(base.path(), base.path()).unwrap();
    write(&base.path().join("in/c"), "x");
    let why = format!("{:#}", look(base.path(), base.path()).unwrap_err());
    assert!(why.contains("more than 2 GiB"), "{why}");
}

/// A Git LFS file of another machine stays a pointer: its checkout here asks no server.
#[test]
fn a_checkout_of_another_machines_bundle_downloads_no_file() {
    let base = tempfile::tempdir().unwrap();
    let base = base.path().canonicalize().unwrap();
    write(&base.join("work/.gitattributes"), "*.bin filter=lfs\n");
    write(&base.join("work/a.bin"), "pointer\n");
    // Stands for git-lfs, which reads this name.
    write(
        &base.join(".gitconfig"),
        "[filter \"lfs\"]\n\tclean = cat\n\tsmudge = \"cat; echo skip=$GIT_LFS_SKIP_SMUDGE\"\n",
    );
    let run = |script: &str, input: &[u8]| {
        use std::io::Write as _;
        let mut child = StdCommand::new("/bin/sh")
            .args(["-c", script])
            .current_dir(base.join("work"))
            .env("HOME", &base)
            .env_remove("GIT_LFS_SKIP_SMUDGE")
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(input).unwrap();
        let out = child.wait_with_output().unwrap();
        assert!(out.status.success(), "{script}");
        String::from_utf8(out.stdout).unwrap().trim().to_owned()
    };
    let head = run(
        "git init -q -b one . && git add -A && git -c user.name=t -c user.email=t@example.com \
         commit -qm x && git bundle create -q ../b HEAD --branches && git rev-parse HEAD",
        b"",
    );
    for (limit, bytes) in [("9999", "pointer\nskip=1\n"), ("", "pointer\nskip=\n")] {
        let new = base.join(format!("new{limit}"));
        let mut input = format!("{}\none\n{head}\n\n", new.display()).into_bytes();
        input.extend(fs::read(base.join("b")).unwrap());
        run(&format!("limit={limit} most=99\n{UNBUNDLE_SCRIPT}"), &input);
        assert_eq!(fs::read_to_string(new.join("a.bin")).unwrap(), bytes, "limit {limit:?}");
    }
}

#[test]
fn a_folder_that_cannot_be_read_is_refused() {
    let base = tempfile::tempdir().unwrap();
    let shut = base.path().join("shut");
    write(&shut.join("in/f"), "x");
    let mode = |m| fs::set_permissions(&shut, fs::Permissions::from_mode(m)).unwrap();
    mode(0);
    // Root reads it all the same.
    let hidden = fs::read_dir(&shut).is_err();
    let found = look(base.path(), base.path());
    mode(0o700);
    assert_eq!(found.is_err(), hidden, "{found:?}");
}

#[test]
fn the_person_is_told_what_can_start_programs_and_what_did_not_come() {
    let starts =
        seen(&[".envrc", "in/.mcp.json", "in/a\nb/.claude/settings.json", "notes"]).unwrap();
    assert_eq!(starts, [".envrc", "in/.mcp.json", "in/a\nb/.claude"]);
    let came = Published { top: "/here/new".into(), there: "/here/new/in".into(), starts };
    let said = came.notice("studio", Path::new("/there/work"), true);
    for part in [
        "/here/new came from studio and is not trusted yet",
        "can start programs: .envrc in/.mcp.json in/a\\nb/.claude.",
        "The original stays on studio in /there/work.",
        "registered for its lanes did not come",
    ] {
        assert!(said.contains(part), "{part}: {said}");
    }
    assert!(!came.notice("studio", Path::new("/there/work"), false).contains("lanes"));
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
    let why = format!("{:#}", look(&top, &top).unwrap_err());
    assert!(why.contains("hold a git repository in odd"), "{why}");
}
