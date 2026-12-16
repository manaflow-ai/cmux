//! `acpmux task-wait ARGS` runs the standalone `task-wait` (`cli/task_wait.rs`): its output and
//! its exit are the command's. Before, clap refused the word and a background task's
//! `acpmux task-wait bg-A ... 2>&1 | tail -5` ended exit 0 with no wait at all (2026-12-15).

#[path = "support/daemon_env.rs"]
mod daemon_env;

const HERMETIC: daemon_env::Process = daemon_env::Process::deny();

#[cfg(unix)]
#[test]
fn acpmux_task_wait_exits_with_the_tools_code_and_prints_its_output() {
    use std::os::unix::fs::PermissionsExt;
    let scratch = daemon_env::Scratch::new("task-wait-forward");
    let tools = scratch.join("tools");
    std::fs::create_dir_all(&tools).unwrap();
    let tool = tools.join("task-wait");
    std::fs::write(&tool, "#!/bin/sh\necho \"waited $*\"\nexit 3\n").unwrap();
    std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o755)).unwrap();
    let out = daemon_env::acpmux(&scratch)
        .env("PATH", &tools)
        .args(["task-wait", "bg-A", "bg-B", "--timeout", "5"])
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(3), "{out:?}");
    assert_eq!(String::from_utf8_lossy(&out.stdout), "waited bg-A bg-B --timeout 5\n");
}

#[cfg(unix)]
#[test]
fn acpmux_task_wait_with_no_tool_on_path_fails_and_says_so() {
    let scratch = daemon_env::Scratch::new("task-wait-missing");
    let empty = scratch.join("empty");
    std::fs::create_dir_all(&empty).unwrap();
    let out = daemon_env::acpmux(&scratch)
        .env("PATH", &empty)
        .args(["task-wait", "bg-A"])
        .output()
        .unwrap();
    assert_ne!(out.status.code(), Some(0), "{out:?}");
    assert!(String::from_utf8_lossy(&out.stderr).contains("no `task-wait` is on PATH"), "{out:?}");
}
