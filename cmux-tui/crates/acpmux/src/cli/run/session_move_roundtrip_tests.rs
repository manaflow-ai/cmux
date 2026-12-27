use super::*;

/// Round-trip move-and-back from a shared default branch (`main`):
/// 1. Mac A (on `main` + dirty tracked/untracked edits) -> Mac B (detached snapshot checkout + edits)
/// 2. Additional edits on Mac B while on detached HEAD
/// 3. Mac B (detached HEAD) -> Mac A (detached snapshot checkout + all edits preserved, `main` never pushed)
#[test]
fn roundtrip_move_from_main_to_detached_snapshot_and_back_preserves_dirty_worktree() {
    let base = tempfile::tempdir().unwrap();
    let origin = base.path().join("origin.git");
    let mac_a = base.path().join("mac-a");
    std::fs::create_dir_all(&origin).unwrap();
    std::fs::create_dir_all(&mac_a).unwrap();
    let git = |dir: &Path, args: &[&str]| {
        let out = StdCommand::new("git")
            .arg("-C")
            .arg(dir)
            .args(["-c", "user.name=t", "-c", "user.email=t@t"])
            .args(args)
            .output()
            .unwrap();
        assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8_lossy(&out.stdout).trim().to_owned()
    };
    git(&origin, &["init", "-q", "--bare", "-b", "main"]);
    git(&mac_a, &["init", "-q", "-b", "main"]);
    git(&mac_a, &["remote", "add", "origin", &origin.to_string_lossy()]);
    std::fs::write(mac_a.join("app.txt"), "v1\n").unwrap();
    git(&mac_a, &["add", "app.txt"]);
    git(&mac_a, &["commit", "-q", "-m", "init"]);
    git(&mac_a, &["push", "-q", "-u", "origin", "main"]);
    let origin_main = git(&origin, &["rev-parse", "refs/heads/main"]);

    // Local unpushed commit + dirty tracked and untracked edits on Mac A (`main`).
    std::fs::write(mac_a.join("app.txt"), "v2\n").unwrap();
    git(&mac_a, &["add", "app.txt"]);
    git(&mac_a, &["commit", "-q", "-m", "local-on-main"]);
    let head = git(&mac_a, &["rev-parse", "HEAD"]);
    std::fs::write(mac_a.join("app.txt"), "v2-dirty-a\n").unwrap();
    std::fs::write(mac_a.join("notes.txt"), "from-mac-a\n").unwrap();

    // Hop 1: Mac A (`main`) -> Mac B (detached snapshot + carried edits).
    let dest1 = snapshot_ref();
    assert_eq!(push_branch(&mac_a, &dest1, None).unwrap(), head);
    let carry1 = carry::snapshot_excluding(&|s, i| run_here(s, i), &mac_a, true, &[]).unwrap();
    carry::check_base(&carry1, &head).unwrap();

    let url = origin.to_string_lossy().into_owned();
    let run_worktree = |home: &Path, branch: &str, ref_name: &str, at: &str| {
        std::fs::create_dir_all(home).unwrap();
        let mut child = StdCommand::new("/bin/sh")
            .arg("-c")
            .arg(WORKTREE_SCRIPT)
            .env("HOME", home)
            .env("PATH", "/usr/bin:/bin")
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        use std::io::Write as _;
        let input = format!("o/r\n{branch}\n{url}\n\n{ref_name}\n{at}\n");
        child.stdin.take().unwrap().write_all(input.as_bytes()).unwrap();
        let out = child.wait_with_output().unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        PathBuf::from(String::from_utf8_lossy(&out.stdout).lines().last().unwrap().trim())
    };
    let mac_b = run_worktree(&base.path().join("home-b"), "main", &dest1, &head);
    drop_ref(&mac_a, &dest1, None);
    apply_carry("", &mac_b.to_string_lossy(), &carry1, false).unwrap();
    assert_eq!(git(&mac_b, &["rev-parse", "HEAD"]), head);
    assert_eq!(std::fs::read_to_string(mac_b.join("app.txt")).unwrap(), "v2-dirty-a\n");

    // Mac B makes additional edits while on detached HEAD, then moves BACK to Mac A.
    std::fs::write(mac_b.join("app.txt"), "v2-dirty-b\n").unwrap();
    std::fs::write(mac_b.join("notes-b.txt"), "from-mac-b\n").unwrap();

    let c_b = checkout_of(&mac_b).unwrap().expect("mac-b checkout");
    assert_eq!(c_b.branch, None, "mac-b snapshot checkout is detached");
    assert!(c_b.dirty);
    let c_b_gh = Checkout { origin: Some("git@github.com:o/r.git".into()), ..c_b.clone() };
    let back_plan = plan::plan_folder(&mac_b, Path::new("/"), Some(&c_b_gh), "/home/a", true, None)
        .expect("detached snapshot must be movable back");
    assert!(
        matches!(back_plan, Folder::Worktree { ref branch, snapshot: true, dirty: true, .. } if branch.is_empty())
    );

    let dest2 = snapshot_ref();
    assert_eq!(push_branch(&mac_b, &dest2, None).unwrap(), head);
    let carry2 = carry::snapshot_excluding(&|s, i| run_here(s, i), &mac_b, true, &[]).unwrap();
    carry::check_base(&carry2, &head).unwrap();

    let mac_a_back = run_worktree(&base.path().join("home-a-back"), "", &dest2, &head);
    drop_ref(&mac_b, &dest2, None);
    apply_carry("", &mac_a_back.to_string_lossy(), &carry2, false).unwrap();

    assert_eq!(git(&mac_a_back, &["rev-parse", "HEAD"]), head);
    assert_eq!(std::fs::read_to_string(mac_a_back.join("app.txt")).unwrap(), "v2-dirty-b\n");
    assert_eq!(std::fs::read_to_string(mac_a_back.join("notes.txt")).unwrap(), "from-mac-a\n");
    assert_eq!(std::fs::read_to_string(mac_a_back.join("notes-b.txt")).unwrap(), "from-mac-b\n");
    assert_eq!(git(&origin, &["rev-parse", "refs/heads/main"]), origin_main, "main never moved");
}

/// A local-only checkout (no origin) on a detached HEAD bundles `HEAD` and restores detached on target.
#[test]
fn detached_bundle_roundtrip_preserves_detached_commit_and_dirty_files() {
    let base = tempfile::tempdir().unwrap();
    let home_a = base.path().join("home-a");
    let home_b = base.path().join("home-b");
    let src = home_a.join("scratch/detached-demo");
    std::fs::create_dir_all(&src).unwrap();
    std::fs::create_dir_all(&home_b).unwrap();
    let git = |dir: &Path, args: &[&str]| {
        let out = StdCommand::new("git")
            .arg("-C")
            .arg(dir)
            .args(["-c", "user.name=t", "-c", "user.email=t@t"])
            .args(args)
            .output()
            .unwrap();
        assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8_lossy(&out.stdout).trim().to_owned()
    };
    git(&src, &["init", "-q", "-b", "main"]);
    std::fs::write(src.join("f.txt"), "base\n").unwrap();
    git(&src, &["add", "f.txt"]);
    git(&src, &["commit", "-q", "-m", "base"]);
    git(&src, &["checkout", "-q", "--detach", "HEAD"]);
    std::fs::write(src.join("f.txt"), "detached-commit\n").unwrap();
    git(&src, &["add", "f.txt"]);
    git(&src, &["commit", "-q", "-m", "detached-only"]);
    let head = git(&src, &["rev-parse", "HEAD"]);
    std::fs::write(src.join("f.txt"), "detached-dirty\n").unwrap();

    let home_a = home_a.canonicalize().unwrap();
    let home_b = home_b.canonicalize().unwrap();
    let src = src.canonicalize().unwrap();
    let c = checkout_of(&src).unwrap().expect("checkout");
    assert_eq!(c.branch, None);
    let folder =
        plan::plan_folder(&src, &home_a, Some(&c), &home_b.to_string_lossy(), true, None).unwrap();
    let Folder::Bundle { top, branch, subdir, dirty: true } = &folder else {
        panic!("expected detached Bundle, got {folder:?}");
    };
    assert!(branch.is_empty());

    let (commit, bundle) = read_bundle(None, &c.top).unwrap();
    assert_eq!(commit, head);
    let read = carry::snapshot_excluding(&|s, i| run_here(s, i), &c.top, true, &[]).unwrap();
    let there = unbundle_folder("", top, branch, subdir, &commit, &bundle, false).unwrap();
    apply_carry("", &there, &read, false).unwrap();

    let dst = PathBuf::from(&there);
    assert_eq!(git(&dst, &["rev-parse", "HEAD"]), head);
    assert_eq!(std::fs::read_to_string(dst.join("f.txt")).unwrap(), "detached-dirty\n");
}

#[cfg(unix)]
#[tokio::test]
async fn named_target_pick_skips_place_rpc() {
    use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};
    let dir = cmux_unix_socket::short_test_dir("move-named-pick");
    let sock = dir.path().join("daemon.sock");
    let listener = tokio::net::UnixListener::bind(&sock).unwrap();
    let place_calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let calls = place_calls.clone();
    tokio::spawn(async move {
        if let Ok((stream, _)) = listener.accept().await {
            let (rd, mut wr) = stream.into_split();
            let mut lines = BufReader::new(rd).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                let Ok(crate::rpc::Message::Request { id, method, .. }) =
                    crate::rpc::Message::parse(&line)
                else {
                    continue;
                };
                if method == method::INITIALIZE {
                    let ok = crate::rpc::Message::ok(id, json!({"protocolVersion": 1}));
                    let _ = wr.write_all(format!("{}\n", ok.to_value()).as_bytes()).await;
                } else if method == "_acpmux/place" {
                    calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    let err = crate::rpc::Message::err(
                        id,
                        crate::rpc::RpcError::internal(
                            "_acpmux/place must not be called for a named host",
                        ),
                    );
                    let _ = wr.write_all(format!("{}\n", err.to_value()).as_bytes()).await;
                }
            }
        }
    });
    let client = Client::connect(&sock).await.unwrap();
    let peers =
        json!({"peers": [{"name": "peer-fast", "url": "ssh://peer-fast", "vmBoundary": true}]});
    let mut targets = Targets::new("peer-fast", &peers).unwrap();
    let picked = targets.pick(&client, Path::new("/tmp/repo"), 0, "claude", 0).await.unwrap();
    assert_eq!(picked.name, "peer-fast");
    assert!(picked.vm_boundary);
    assert_eq!(place_calls.load(std::sync::atomic::Ordering::SeqCst), 0);
}
