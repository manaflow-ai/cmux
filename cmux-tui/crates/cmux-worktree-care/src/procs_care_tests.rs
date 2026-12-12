#[cfg(unix)]
#[test]
fn care_a_program_working_in_a_folder_has_it_open() {
    let folder = std::env::temp_dir().join(format!("care-open-{}", std::process::id()));
    std::fs::create_dir_all(&folder).unwrap();
    let mut child =
        std::process::Command::new("sleep").arg("30").current_dir(&folder).spawn().unwrap();
    let found = open_inside(&folder);
    let _ = child.kill();
    let _ = child.wait();
    let _ = std::fs::remove_dir_all(&folder);
    match found {
        Ok(pid) => assert_eq!(pid, Some(child.id())),
        // macOS reads libproc in process: it must answer.
        Err(error) if cfg!(target_os = "macos") => panic!("{error}"),
        // No lsof on this machine: the check fails closed, which is
        // what a pass needs; nothing more to test here.
        Err(error) => assert!(error.starts_with("lsof"), "{error}"),
    }
}

/// A child holding `file` open (fd 3) with its working folder elsewhere.
#[cfg(target_os = "macos")]
fn holder(file: &Path) -> std::process::Child {
    std::process::Command::new("/bin/sh")
        .args(["-c", "exec 3<\"$1\"; exec sleep 30", "sh"])
        .arg(file)
        .current_dir("/")
        .spawn()
        .unwrap()
}

/// Asks `check` until it answers `Some` or two seconds pass (the child opens
/// its file after it starts).
#[cfg(target_os = "macos")]
fn eventually(check: impl Fn() -> Option<u32>) -> Option<u32> {
    let end = std::time::Instant::now() + std::time::Duration::from_secs(2);
    loop {
        let got = check();
        if got.is_some() || std::time::Instant::now() > end {
            return got;
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
}

/// macOS answers from libproc with lsof's matching: `+d` sees a file at the
/// folder's top level but not one nested deeper, `+D` sees both, a sibling
/// folder sharing the prefix is never inside, and no lsof process is started.
#[cfg(target_os = "macos")]
#[test]
fn care_open_files_on_macos_match_lsof_depths_without_lsof() {
    // Under /tmp, a symlink to /private/tmp: the given and real spellings both match.
    let base = PathBuf::from(format!("/tmp/care-open-mac-{}", std::process::id()));
    let deep = base.join("a").join("nested");
    let sibling = PathBuf::from(format!("{}-2", base.display()));
    std::fs::create_dir_all(&deep).unwrap();
    std::fs::create_dir_all(&sibling).unwrap();
    let top = base.join("a").join("top.txt");
    let nested = deep.join("deep.txt");
    std::fs::write(&top, "x").unwrap();
    std::fs::write(&nested, "x").unwrap();
    let folder = base.join("a");

    let mut top_child = holder(&top);
    let top_pid = top_child.id();
    let saw_top = eventually(|| open_inside(&folder).unwrap());
    let saw_file = eventually(|| open_inside(&top).unwrap());
    let _ = top_child.kill();
    let _ = top_child.wait();

    let mut deep_child = holder(&nested);
    let deep_pid = deep_child.id();
    let tree = eventually(|| open_tree(&folder).unwrap());
    let shallow = open_inside(&folder).unwrap();
    let sibling_sees = open_tree(&sibling).unwrap();
    let under = open_files_under(&folder, OPEN_CHECK).unwrap();
    let _ = deep_child.kill();
    let _ = deep_child.wait();
    let _ = std::fs::remove_dir_all(&base);
    let _ = std::fs::remove_dir_all(&sibling);

    assert_eq!(saw_top, Some(top_pid), "+d sees a top-level file");
    assert_eq!(saw_file, Some(top_pid), "a lone file is checked as itself");
    assert_eq!(tree, Some(deep_pid), "+D sees a nested file");
    assert_ne!(shallow, Some(deep_pid), "+d does not walk the tree");
    assert_ne!(sibling_sees, Some(deep_pid), "a sibling prefix is not inside");
    assert!(under.contains(&nested), "the given spelling is listed: {under:?}");
    assert!(
        under.contains(&std::fs::canonicalize(&deep).unwrap().join("deep.txt")),
        "the real spelling is listed: {under:?}"
    );
}

/// This process's own open files are never reported (lsof skipped its own pid).
#[cfg(target_os = "macos")]
#[test]
fn care_open_files_on_macos_skip_this_process() {
    let base = PathBuf::from(format!("/tmp/care-open-own-{}", std::process::id()));
    std::fs::create_dir_all(&base).unwrap();
    let file = base.join("mine.txt");
    std::fs::write(&file, "x").unwrap();
    let held = std::fs::File::open(&file).unwrap();
    let found = open_inside(&base).unwrap();
    let under = open_files_under(&base, OPEN_CHECK).unwrap();
    drop(held);
    let _ = std::fs::remove_dir_all(&base);
    assert_eq!(found, None);
    assert!(under.is_empty(), "{under:?}");
}

use super::*;

#[cfg(unix)]
#[test]
fn care_a_held_lone_file_is_open_and_its_idle_sibling_is_not_from_one_snapshot() {
    let dir = crate::store::care_tests::scratch("lone-files");
    let held = dir.join("held.txt");
    let idle = dir.join("idle.txt");
    std::fs::write(&held, "x").unwrap();
    std::fs::write(&idle, "x").unwrap();
    let mut child = std::process::Command::new("sleep")
        .arg("30")
        .stdin(std::fs::File::open(&held).unwrap())
        .spawn()
        .unwrap();
    let found = open_inside(&held);
    let sibling = open_inside(&idle);
    let _ = child.kill();
    let _ = child.wait();
    let _ = std::fs::remove_dir_all(&dir);
    match (found, sibling) {
        (Ok(pid), Ok(none)) => {
            assert_eq!(pid, Some(child.id()));
            assert_eq!(none, None);
        }
        // No lsof on this machine: the check fails closed.
        (Err(error), _) | (_, Err(error)) => assert!(error.starts_with("lsof"), "{error}"),
    }
}

#[test]
fn lsof_pids_map_each_file_to_a_holder_but_never_ourselves() {
    let text = "p10\nf3\nn/tmp/a\np20\nf4\nn/tmp/b\nn/tmp/a\np30\nn/tmp/c\n";
    let map = parse_lsof_pids(text, 30);
    assert_eq!(map.get(Path::new("/tmp/a")), Some(&10));
    assert_eq!(map.get(Path::new("/tmp/b")), Some(&20));
    assert_eq!(map.get(Path::new("/tmp/c")), None);
}

#[test]
fn a_process_in_a_subfolder_is_inside_but_a_sibling_prefix_is_not() {
    let processes = vec![
        Process { pid: 1, cwd: PathBuf::from("/w/a-2/src"), session_id: None },
        Process { pid: 2, cwd: PathBuf::from("/w/a/src"), session_id: None },
    ];
    assert_eq!(inside(&processes, Path::new("/w/a")).map(|p| p.pid), Some(2));
    assert_eq!(inside(&processes, Path::new("/w/b")), None);
}

#[test]
fn care_a_running_claude_session_is_found_and_a_stale_one_is_not() {
    let dir = crate::store::care_tests::scratch("claude-registry");
    let sessions = dir.join("sessions");
    std::fs::create_dir_all(&sessions).unwrap();
    let me = std::process::id();
    std::fs::write(
        sessions.join("1.json"),
        format!(r#"{{"pid":{me},"sessionId":"s-1","cwd":"/w/a","kind":"interactive"}}"#),
    )
    .unwrap();
    // Far above any pid_max: never running.
    std::fs::write(sessions.join("2.json"), r#"{"pid":2000000000,"cwd":"/w/b"}"#).unwrap();
    std::fs::write(sessions.join("3.json"), "{not json").unwrap();
    let found = claude_sessions(&[dir.clone(), dir.join("absent")]).unwrap();
    assert_eq!(
        found,
        vec![Process { pid: me, cwd: PathBuf::from("/w/a"), session_id: Some("s-1".into()) }]
    );
    // A format change: no record reads, so the pass must not act.
    for name in ["1.json", "2.json"] {
        std::fs::write(sessions.join(name), r#"{"processId":1,"folder":"/w/a"}"#).unwrap();
    }
    assert!(claude_sessions(std::slice::from_ref(&dir)).is_err());
    let _ = std::fs::remove_dir_all(dir);
}
