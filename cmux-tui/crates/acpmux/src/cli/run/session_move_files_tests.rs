use super::super::look::still_there;
use super::*;

fn write(p: &Path, text: &str) {
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(p, text).unwrap();
}

#[test]
fn a_plain_folder_goes_with_its_files_and_leaves_secrets() {
    let base = tempfile::tempdir().unwrap();
    let src = base.path().join("notes");
    write(&src.join("a.txt"), "a");
    write(&src.join("sub/b.md"), "b");
    write(&src.join(".env"), "SECRET=1");
    write(&src.join("sub/key.pem"), "k");
    write(&src.join("node_modules/x/index.js"), "x");
    write(&src.join(".ssh/id_rsa"), "r");
    let Packed::Files(pack) = pack_folder(None, &src).unwrap() else { panic!("not packed") };

    let target = base.path().join("target/notes");
    let there = unpack_folder("", &target.to_string_lossy(), &pack).unwrap();
    let there = PathBuf::from(there);
    assert_eq!(there, target.canonicalize().unwrap());
    assert_eq!(std::fs::read_to_string(there.join("a.txt")).unwrap(), "a");
    assert_eq!(std::fs::read_to_string(there.join("sub/b.md")).unwrap(), "b");
    assert!(!there.join(".env").exists());
    assert!(!there.join("sub/key.pem").exists());
    assert!(!there.join("node_modules").exists());
    assert!(!there.join(".ssh").exists());
}

#[test]
fn a_folder_already_holding_files_is_never_written_into() {
    let base = tempfile::tempdir().unwrap();
    let src = base.path().join("p");
    write(&src.join("new.txt"), "n");
    let Packed::Files(pack) = pack_folder(None, &src).unwrap() else { panic!("not packed") };
    let target = base.path().join("t/p");
    write(&target.join("mine.txt"), "m");
    let there = PathBuf::from(unpack_folder("", &target.to_string_lossy(), &pack).unwrap());
    assert_ne!(there, target.canonicalize().unwrap());
    assert!(there.join("new.txt").exists());
    assert!(!target.join("new.txt").exists());
    assert_eq!(std::fs::read_to_string(target.join("mine.txt")).unwrap(), "m");
}

#[test]
fn a_missing_folder_is_only_a_path_and_a_big_one_is_named() {
    let base = tempfile::tempdir().unwrap();
    assert_eq!(pack_folder(None, &base.path().join("nope")).unwrap(), Packed::Missing);
    // The bound is read from stdin: a zero bound makes any pack too big.
    let src = base.path().join("p");
    write(&src.join("a.txt"), "a");
    let input = format!("{}\n0\n", src.display());
    let out = run_here(PACK_SCRIPT, input.as_bytes()).unwrap();
    assert!(out.stdout.starts_with("big "), "{out:?}");
}

#[test]
fn an_over_max_folder_is_big_and_writes_at_most_max_plus_one_bytes() {
    let base = tempfile::tempdir().unwrap();
    let src = base.path().join("p");
    // Incompressible-ish data well over the bound.
    let data: Vec<u8> = (0..400_000u32).map(|i| (i.wrapping_mul(2654435761) >> 13) as u8).collect();
    std::fs::create_dir_all(&src).unwrap();
    std::fs::write(src.join("blob"), &data).unwrap();
    // The script's temp dir is removed on exit: watch what it writes through a TMPDIR we own.
    let tmp = base.path().join("tmp");
    std::fs::create_dir_all(&tmp).unwrap();
    let script = PACK_SCRIPT.replace(
        "if [ \"$n\" -gt \"$max\" ]; then echo \"big $n\"; exit 0; fi",
        "if [ \"$n\" -gt \"$max\" ]; then echo \"big $n\"; echo \"$n\" >\"$TMPDIR/size\"; exit 0; fi",
    );
    let input = format!("{}\n1000\n", src.display());
    let out = std::process::Command::new("/bin/sh")
        .arg("-c")
        .arg(&script)
        .env("TMPDIR", &tmp)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .and_then(|mut c| {
            use std::io::Write as _;
            c.stdin.take().unwrap().write_all(input.as_bytes())?;
            c.wait_with_output()
        })
        .unwrap();
    assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "big 1001");
    assert_eq!(std::fs::read_to_string(tmp.join("size")).unwrap().trim(), "1001");
}

#[test]
fn the_wt_mirrors_folder_stays_behind() {
    let base = tempfile::tempdir().unwrap();
    let src = base.path().join("p");
    write(&src.join("a.txt"), "a");
    write(&src.join(".wt-mirrors/x/pack"), "m");
    let Packed::Files(pack) = pack_folder(None, &src).unwrap() else { panic!("not packed") };
    let there =
        PathBuf::from(unpack_folder("", &base.path().join("t").to_string_lossy(), &pack).unwrap());
    assert!(there.join("a.txt").exists());
    assert!(!there.join(".wt-mirrors").exists());
}

#[test]
fn ai_provider_oauth_credentials_and_acpmux_state_are_never_packed() {
    let base = tempfile::tempdir().unwrap();
    let src = base.path().join("workspace");
    write(&src.join("notes.md"), "ok");
    write(&src.join(".codex/auth.json"), "{\"refresh_token\":\"rt-chatgpt-secret\"}");
    write(&src.join(".claude/.credentials.json"), "{\"oauth\":\"claude-secret\"}");
    write(&src.join(".claude.json"), "{\"oauthAccount\":\"secret\"}");
    write(&src.join(".config/claude/oauth-token"), "sk-ant-oat01-secret");
    write(&src.join(".acpmux/auth.token"), "local-daemon-token");
    write(&src.join("cert.p12"), "pkcs12");
    write(&src.join("id_ecdsa"), "ecdsa-key");
    let Packed::Files(pack) = pack_folder(None, &src).unwrap() else { panic!("not packed") };
    let there = PathBuf::from(
        unpack_folder("", &base.path().join("dst").to_string_lossy(), &pack).unwrap(),
    );
    assert_eq!(std::fs::read_to_string(there.join("notes.md")).unwrap(), "ok");
    assert!(!there.join(".codex").exists());
    assert!(!there.join(".claude/.credentials.json").exists());
    assert!(!there.join(".claude.json").exists());
    assert!(!there.join(".config/claude/oauth-token").exists());
    assert!(!there.join(".acpmux").exists());
    assert!(!there.join("cert.p12").exists());
    assert!(!there.join("id_ecdsa").exists());
}

/// A bundle from another machine: its subfolder's way goes through a link it holds. Nothing is
/// made where the link leads.
#[test]
fn a_bundles_subfolder_is_never_made_through_a_link() {
    let base = tempfile::tempdir().unwrap();
    let (src, mine) = (base.path().join("src"), base.path().join("mine"));
    std::fs::create_dir_all(&src).unwrap();
    std::fs::create_dir_all(&mine).unwrap();
    let run = |args: &[&str]| {
        let mut git = StdCommand::new("git");
        git.args(["-c", "user.name=t", "-c", "user.email=t@example.com"]).args(args);
        assert!(git.current_dir(&src).status().unwrap().success(), "{args:?}");
    };
    run(&["init", "-q", "-b", "main"]);
    std::os::unix::fs::symlink(&mine, src.join("way")).unwrap();
    run(&["add", "way"]);
    run(&["commit", "-qm", "one"]);
    let (commit, bundle) = read_bundle(None, &src).unwrap();
    for sub in ["way/made", "../made", "new/../../made"] {
        let top = base.path().join("new-folder");
        let made = unbundle_folder("", &top.to_string_lossy(), "main", sub, &commit, &bundle, true);
        let why = format!("{:#}", made.expect_err(sub));
        assert!(why.contains("leaves its new folder"), "{sub}: {why}");
        assert!(!mine.join("made").exists() && !base.path().join("made").exists(), "{sub}");
    }
    let top = base.path().join("plain-folder");
    let made = unbundle_folder("", &top.to_string_lossy(), "main", "a/b", &commit, &bundle, true);
    assert!(Path::new(&made.unwrap()).ends_with("plain-folder/a/b"));
}

/// Uncommitted work from another machine is applied after the folder is made: it can put a link
/// where the chat's subfolder was.
#[test]
fn a_folder_that_became_a_link_is_not_the_chats_any_more() {
    let base = tempfile::tempdir().unwrap();
    let base = base.path().canonicalize().unwrap();
    let there = base.join("new/sub");
    std::fs::create_dir_all(&there).unwrap();
    still_there("", &there.to_string_lossy()).unwrap();
    std::fs::remove_dir(&there).unwrap();
    assert!(still_there("", &there.to_string_lossy()).is_err());
    std::os::unix::fs::symlink(&base, &there).unwrap();
    assert!(still_there("", &there.to_string_lossy()).is_err());
}

/// A small bundle can hold a tree of any size: each folder of it names the one below ten times.
/// Another machine's is measured before anything is checked out, and the count stops at the limit.
#[test]
fn another_machines_huge_bundle_is_refused_before_its_checkout() {
    let base = tempfile::tempdir().unwrap();
    let src = base.path().join("src");
    std::fs::create_dir_all(&src).unwrap();
    let run = |args: &[&str], input: &str| {
        use std::io::Write as _;
        let mut git = StdCommand::new("git");
        git.args(["-c", "user.name=t", "-c", "user.email=t@example.com"]).args(args);
        let mut child = git
            .current_dir(&src)
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(input.as_bytes()).unwrap();
        let out = child.wait_with_output().unwrap();
        assert!(out.status.success(), "{args:?}");
        String::from_utf8_lossy(&out.stdout).trim().to_owned()
    };
    run(&["init", "-q", "-b", "main"], "");
    let file = format!("100644 blob {}", run(&["hash-object", "-w", "--stdin"], "x"));
    let empty = format!("040000 tree {}", run(&["mktree"], ""));
    // A million files, and a million folders with no file in any of them.
    for (what, mut below) in [("files", file), ("folders", empty)] {
        for _ in 0..6 {
            let rows: String = (0..10).map(|n| format!("{below}\t{n}\n")).collect();
            below = format!("040000 tree {}", run(&["mktree"], &rows));
        }
        let tree = below.rsplit(' ').next().unwrap().to_owned();
        let commit = run(&["commit-tree", &tree, "-m", "one"], "");
        run(&["update-ref", "refs/heads/main", &commit], "");
        let (at, bundle) = read_bundle(None, &src).unwrap();
        assert!(bundle.len() < 64 << 10);
        for branch in ["main", ""] {
            let top = base.path().join(format!("{what}-{branch}"));
            let made = unbundle_folder("", &top.to_string_lossy(), branch, "", &at, &bundle, true);
            let why = format!("{:#}", made.expect_err(what));
            assert!(why.contains("more than 2 GiB or 500000 files"), "{why}");
            assert_eq!(std::fs::read_dir(&top).unwrap().count(), 1, "only its .git was made");
        }
    }
}

/// The other machine measures its pack itself: what it answers is measured again here.
#[test]
fn an_answer_over_the_limit_is_refused_whatever_the_other_machine_said() {
    let most = (MAX_BYTES as usize).div_ceil(3) * 4;
    assert!(answered("AAAA").is_ok());
    let why = format!("{:#}", answered(&"A".repeat(most + 4)).expect_err("over the limit"));
    assert!(why.contains("more than"), "{why}");
}

/// What makes git take a folder of plain files for a repository, whose settings are then read
/// from it: `config` names a program that a `git status` runs.
fn looks_like_a_repository(dir: &Path) {
    write(&dir.join("HEAD"), "ref: refs/heads/main\n");
    write(&dir.join("config"), "[core]\n\tbare = false\n\tworktree = .\n\tfsmonitor = false\n");
    write(&dir.join("objects/k"), "");
    write(&dir.join("refs/k"), "");
}

/// A commit, or the uncommitted work over it, can hold such a folder, and the other machine
/// says which folder is the chat's: git asked there must find the new checkout.
#[test]
fn the_chats_folder_is_no_repository_the_other_machine_wrote() {
    let base = tempfile::tempdir().unwrap();
    let src = base.path().join("src");
    write(&src.join("plain/f"), "x");
    looks_like_a_repository(&src.join("sub"));
    let run = |args: &[&str]| {
        let mut git = StdCommand::new("git");
        git.args(["-c", "user.name=t", "-c", "user.email=t@example.com"]).args(args);
        assert!(git.current_dir(&src).status().unwrap().success(), "{args:?}");
    };
    run(&["init", "-q", "-b", "main"]);
    run(&["add", "plain/f", "sub/HEAD", "sub/config", "sub/objects/k", "sub/refs/k"]);
    run(&["commit", "-qm", "one"]);
    let (commit, bundle) = read_bundle(None, &src).unwrap();
    let make = |name: &str, sub: &str| {
        let top = base.path().join(name);
        let made = unbundle_folder("", &top.to_string_lossy(), "main", sub, &commit, &bundle, true);
        made.and_then(|there| still_there("", &there).map(|()| there))
    };
    for sub in ["sub", "sub/refs"] {
        let why = format!("{:#}", make(&format!("new-{}", sub.len()), sub).expect_err(sub));
        assert!(why.contains("repository of its own"), "{sub}: {why}");
    }
    // The same through the uncommitted work, which is applied after the folder was made.
    let there = make("later", "plain").unwrap();
    looks_like_a_repository(Path::new(&there));
    let why = format!("{:#}", still_there("", &there).expect_err("a repository came later"));
    assert!(why.contains("repository of its own"), "{why}");
}
