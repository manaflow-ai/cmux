use super::{TOOL, find, forwarded_args};
use std::ffi::OsString;

fn os(argv: &[&str]) -> Vec<OsString> {
    argv.iter().map(OsString::from).collect()
}

/// The 2026-12-15 command forwards every argument in order, flags and `--help` included; any
/// other command is left to clap.
#[test]
fn acpmux_task_wait_forwards_every_argument() {
    let argv = os(&["acpmux", "task-wait", "bg-A", "bg-B", "bg-C", "--timeout", "1500", "--any"]);
    assert_eq!(
        forwarded_args(argv),
        Some(os(&["bg-A", "bg-B", "bg-C", "--timeout", "1500", "--any"]))
    );
    assert_eq!(forwarded_args(os(&["acpmux", "task-wait", "--help"])), Some(os(&["--help"])));
    assert_eq!(forwarded_args(os(&["acpmux", "task-wait"])), Some(vec![]));
    assert_eq!(forwarded_args(os(&["acpmux", "task", "wait"])), None);
    assert_eq!(forwarded_args(os(&["acpmux", "ls", "task-wait"])), None);
    assert_eq!(forwarded_args(os(&["acpmux"])), None);
}

#[cfg(unix)]
fn write_tool(dir: &std::path::Path, body: &str, mode: u32) -> std::path::PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let path = dir.join(TOOL);
    std::fs::write(&path, body).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode)).unwrap();
    path
}

/// The first executable `task-wait` on PATH, skipping one that is not executable, and never
/// this binary.
#[cfg(unix)]
#[test]
fn the_tool_is_the_first_executable_task_wait_on_path_and_never_this_binary() {
    let not_exec = tempfile::tempdir().unwrap();
    let real = tempfile::tempdir().unwrap();
    let later = tempfile::tempdir().unwrap();
    write_tool(not_exec.path(), "#!/bin/sh\nexit 3\n", 0o644);
    let tool = write_tool(real.path(), "#!/bin/sh\nexit 3\n", 0o755);
    let next = write_tool(later.path(), "#!/bin/sh\nexit 3\n", 0o755);
    let path: OsString =
        std::env::join_paths([not_exec.path(), real.path(), later.path()]).unwrap();
    assert_eq!(find(Some(&path), None), Some(tool.clone()));
    assert_eq!(find(Some(&path), Some(&tool)), Some(next));
    let empty = tempfile::tempdir().unwrap();
    assert_eq!(find(Some(empty.path().as_os_str()), None), None);
    assert_eq!(find(None, None), None);
}
