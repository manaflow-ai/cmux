//! Low-priority background `git` execution for mirror fills and repacks.
//!
//! Uses `nice -n 19` plus `ionice -c 2 -n 7` on Linux when `ionice` is on `PATH`. macOS and
//! minimal Linux containers ship no `ionice`, so wrapping unconditionally in `ionice` fails every
//! background mirror fill and repack with exit 127.

use std::ffi::OsStr;
use std::sync::OnceLock;

use cmux_process::Command;

fn executable_on_path_in(name: &str, path_env: Option<&OsStr>) -> bool {
    let Some(path_env) = path_env else {
        return false;
    };
    std::env::split_paths(path_env).any(|dir| {
        let candidate = dir.join(name);
        let Ok(meta) = std::fs::metadata(&candidate) else {
            return false;
        };
        if !meta.is_file() {
            return false;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            meta.permissions().mode() & 0o111 != 0
        }
        #[cfg(not(unix))]
        {
            true
        }
    })
}

fn nice_available() -> bool {
    static HAS_NICE: OnceLock<bool> = OnceLock::new();
    *HAS_NICE.get_or_init(|| {
        #[cfg(unix)]
        {
            executable_on_path_in("nice", std::env::var_os("PATH").as_deref())
        }
        #[cfg(not(unix))]
        {
            false
        }
    })
}

fn ionice_available() -> bool {
    static HAS_IONICE: OnceLock<bool> = OnceLock::new();
    *HAS_IONICE.get_or_init(|| {
        #[cfg(target_os = "linux")]
        {
            executable_on_path_in("ionice", std::env::var_os("PATH").as_deref())
        }
        #[cfg(not(target_os = "linux"))]
        {
            false
        }
    })
}

pub(crate) fn command_with(has_nice: bool, has_ionice: bool) -> Command {
    if has_nice {
        let mut cmd = Command::new("nice");
        cmd.args(["-n", "19"]);
        if has_ionice {
            cmd.args(["ionice", "-c", "2", "-n", "7"]);
        }
        cmd.arg("git");
        cmd
    } else if has_ionice {
        let mut cmd = Command::new("ionice");
        cmd.args(["-c", "2", "-n", "7", "git"]);
        cmd
    } else {
        Command::new("git")
    }
}

pub(crate) fn command() -> Command {
    command_with(nice_available(), ionice_available())
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::*;

    #[tokio::test]
    async fn low_priority_git_runs_with_and_without_ionice() {
        for (label, mut cmd) in [
            ("detected", command()),
            ("nice-only", command_with(true, false)),
            ("bare-git", command_with(false, false)),
        ] {
            cmd.arg("--version");
            let ran = crate::mirror::run(cmd, None, Duration::from_secs(30)).await.expect(label);
            assert!(
                ran.success,
                "{label} failed ({}): {}",
                ran.status,
                String::from_utf8_lossy(&ran.stderr)
            );
            assert!(
                String::from_utf8_lossy(&ran.stdout).contains("git version"),
                "{label} stdout: {}",
                String::from_utf8_lossy(&ran.stdout)
            );
        }
    }

    #[test]
    fn executable_on_path_in_checks_exec_bit_and_missing_dirs() {
        let dir = tempfile::tempdir().unwrap();
        let non_exec = dir.path().join("noexec-tool");
        std::fs::write(
            &non_exec,
            b"#!/bin/sh
",
        )
        .unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&non_exec, std::fs::Permissions::from_mode(0o644)).unwrap();
        }
        let exec = dir.path().join("exec-tool");
        std::fs::write(
            &exec,
            b"#!/bin/sh
",
        )
        .unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&exec, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        let path = std::ffi::OsString::from(dir.path().as_os_str());
        assert!(!executable_on_path_in("missing-tool", Some(path.as_os_str())));
        assert!(!executable_on_path_in("exec-tool", None));
        #[cfg(unix)]
        assert!(!executable_on_path_in("noexec-tool", Some(path.as_os_str())));
        assert!(executable_on_path_in("exec-tool", Some(path.as_os_str())));
    }
}
