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
        // No lsof on this machine: the check fails closed, which is
        // what a pass needs; nothing more to test here.
        Err(error) => assert!(error.starts_with("lsof"), "{error}"),
    }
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
