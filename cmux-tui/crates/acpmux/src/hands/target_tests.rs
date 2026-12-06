use super::*;

#[test]
fn bash_runs_as_a_shell_line_with_spill_in_the_home_folder_by_default() {
    let call =
        to_files_call(&json!({"action": "hands.bash", "params": {"command": "hostname"}})).unwrap();
    assert_eq!(call["action"], "exec");
    assert_eq!(call["params"]["argv"], json!([SHELL, "-c", "hostname"]));
    assert_eq!(call["params"]["spill"], true);
    if let Some(home) = dirs::home_dir() {
        assert_eq!(call["params"]["cwd"], home.display().to_string());
    }
    let call = to_files_call(&json!({"action": "hands.bash",
        "params": {"command": "ls", "cwd": "/tmp", "timeout_ms": 5}}))
    .unwrap();
    assert_eq!(call["params"]["cwd"], "/tmp");
    assert_eq!(call["params"]["timeout_ms"], 5);
}

#[test]
fn bash_refuses_argv_spill_and_an_empty_command() {
    for params in [
        json!({"command": "ls", "argv": ["ls"]}),
        json!({"command": "ls", "spill": false}),
        json!({"command": "  "}),
        json!({}),
        json!({"command": "a\0b"}),
    ] {
        assert!(to_files_call(&json!({"action": "hands.bash", "params": params})).is_err());
    }
}

#[test]
fn file_actions_keep_their_params_and_unknown_ones_are_refused() {
    let call =
        to_files_call(&json!({"action": "hands.read", "params": {"path": "/tmp/x"}})).unwrap();
    assert_eq!(call, json!({"action": "fs.read", "params": {"path": "/tmp/x"}}));
    assert!(to_files_call(&json!({"action": "hands.read", "params": {"spill": true}})).is_err());
    assert!(to_files_call(&json!({"action": "exec", "params": {}})).is_err());
    assert!(to_files_call(&json!({"action": "hands.agent", "params": {}})).is_err());
    assert!(to_files_call(&json!({"action": "hands.read", "params": "x"})).is_err());
}

#[test]
fn every_action_runs_as_one_the_files_call_takes() {
    for (_, files) in ACTIONS {
        assert!(crate::machine_files::ACTIONS.contains(files), "{files}");
    }
}

#[cfg(unix)]
fn sh(line: &str) -> Vec<String> {
    vec![SHELL.into(), "-c".into(), line.into()]
}

#[cfg(unix)]
#[tokio::test]
async fn small_output_comes_back_whole_with_no_file() {
    let dir = tempfile::tempdir().unwrap();
    let spill = dir.path().join("spill");
    let out = crate::hand::exec::run_spilling(
        &sh("echo hi; echo oops >&2; exit 3"),
        dir.path(),
        Some(10_000),
        Some(&spill),
    )
    .await
    .unwrap();
    assert_eq!(out["exit"], 3);
    assert_eq!(out["stdout"], "hi\n");
    assert_eq!(out["stderr"], "oops\n");
    assert_eq!(out["stdout_path"], Value::Null);
    assert_eq!(out["stdout_bytes"], 3);
    assert_eq!(std::fs::read_dir(&spill).unwrap().count(), 0);
}

#[cfg(unix)]
#[tokio::test]
async fn a_big_stream_stays_here_whole_and_comes_back_as_head_and_tail() {
    let dir = tempfile::tempdir().unwrap();
    let spill = dir.path().join("spill");
    let line = "echo first; head -c 200000 /dev/zero | tr '\\0' a; echo; echo last";
    let out = crate::hand::exec::run_spilling(&sh(line), dir.path(), Some(20_000), Some(&spill))
        .await
        .unwrap();
    assert_eq!(out["exit"], 0);
    let bytes = 6 + 200_000 + 1 + 5;
    assert_eq!(out["stdout_bytes"], bytes);
    let text = out["stdout"].as_str().unwrap();
    assert!(text.starts_with("first\n"), "{}", &text[..20]);
    assert!(text.ends_with("\nlast\n"));
    assert!(text.contains("not shown; kept whole on this machine"));
    assert!(text.len() < crate::hand::exec::SPILL_INLINE + 300);
    let path = out["stdout_path"].as_str().unwrap();
    assert_eq!(std::fs::metadata(path).unwrap().len(), bytes);
}

#[cfg(unix)]
#[tokio::test]
async fn a_cancelled_run_kills_its_process_group() {
    let dir = tempfile::tempdir().unwrap();
    let pid_file = dir.path().join("pid");
    let line = format!("sleep 30 & echo $! > {}; wait", pid_file.display());
    let argv = sh(&line);
    let cwd = dir.path().to_owned();
    let run = tokio::spawn(async move {
        crate::hand::exec::run_spilling(&argv, &cwd, Some(60_000), None).await
    });
    let mut pid = None;
    for _ in 0..100 {
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        pid = std::fs::read_to_string(&pid_file).ok().and_then(|p| p.trim().parse::<i32>().ok());
        if pid.is_some() {
            break;
        }
    }
    let pid = pid.expect("the run started its child");
    run.abort();
    let _ = run.await;
    let mut gone = false;
    for _ in 0..100 {
        // Reaped or a zombie of the shell: either way no longer running `sleep`.
        if unsafe { libc::kill(pid, 0) } != 0 {
            gone = true;
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    assert!(gone, "sleep {pid} outlived its cancelled run");
}
