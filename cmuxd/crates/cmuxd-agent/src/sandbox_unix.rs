#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use tokio::process::Command;

/// Place spawned agent child in its own POSIX process group so teardown reaps all sub-tools.
pub(crate) fn configure_process_group(cmd: &mut Command) {
    cmd.process_group(0);
}

/// Gracefully terminate the entire POSIX process group (`SIGTERM`, then `SIGKILL`).
pub(crate) async fn terminate_process_group(pid: u32) {
    let pgid = -(pid as libc::pid_t);
    unsafe {
        libc::kill(pgid, libc::SIGTERM);
    }
    for _ in 0..10 {
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        let alive = unsafe { libc::kill(pgid, 0) } == 0;
        if !alive {
            return;
        }
    }
    unsafe {
        libc::kill(pgid, libc::SIGKILL);
    }
}

/// Restrict file permissions to owner read/write (`0600`) for ephemeral MCP/config files.
pub(crate) fn restrict_file_0600(path: &Path) {
    let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
}

/// Optionally wrap command in OS sandbox (`sandbox-exec` Seatbelt on macOS, `bwrap` on Linux).
pub(crate) fn wrap_sandbox(
    program: String,
    args: Vec<String>,
    cwd: &str,
    enabled: bool,
) -> (String, Vec<String>) {
    if !enabled {
        return (program, args);
    }

    #[cfg(target_os = "macos")]
    {
        if Path::new("/usr/bin/sandbox-exec").is_file() {
            let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".to_string());
            let tmp = std::env::var("TMPDIR").unwrap_or_else(|_| "/tmp".to_string());
            let esc = |s: &str| s.replace('\\', "\\\\").replace('"', "\\\"");
            let profile = format!(
                "(version 1)\n\
                 (allow default)\n\
                 (deny file-write*)\n\
                 (allow file-write* (subpath \"{}\") (subpath \"/tmp\") (subpath \"/private/tmp\") \
                 (subpath \"{}\") (subpath \"{}/.claude\") (subpath \"{}/.codex\") \
                 (subpath \"{}/.config\") (literal \"/dev/null\") (literal \"/dev/tty\"))\n",
                esc(cwd),
                esc(&tmp),
                esc(&home),
                esc(&home),
                esc(&home),
            );
            let mut wrapped = vec!["-p".to_string(), profile, "--".to_string(), program];
            wrapped.extend(args);
            return ("/usr/bin/sandbox-exec".to_string(), wrapped);
        }
    }

    #[cfg(target_os = "linux")]
    {
        if let Some(bwrap) = find_in_path("bwrap") {
            let mut wrapped = vec![
                "--die-with-parent".to_string(),
                "--ro-bind".to_string(),
                "/".to_string(),
                "/".to_string(),
                "--bind".to_string(),
                cwd.to_string(),
                cwd.to_string(),
                "--bind".to_string(),
                "/tmp".to_string(),
                "/tmp".to_string(),
                "--dev".to_string(),
                "/dev".to_string(),
                "--proc".to_string(),
                "/proc".to_string(),
                "--".to_string(),
                program,
            ];
            wrapped.extend(args);
            return (bwrap, wrapped);
        }
    }

    let _ = cwd;
    (program, args)
}

#[cfg(target_os = "linux")]
fn find_in_path(bin: &str) -> Option<String> {
    let path_var = std::env::var("PATH").ok()?;
    for dir in path_var.split(':') {
        let candidate = Path::new(dir).join(bin);
        if candidate.is_file() {
            return Some(candidate.display().to_string());
        }
    }
    None
}
