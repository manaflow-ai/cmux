//! Low-priority background `git` execution for mirror fills and repacks.
//!
//! Uses `nice -n 19` plus `ionice -c 2 -n 7` on Linux when `ionice` is on `PATH`. macOS and
//! minimal Linux containers ship no `ionice`, so wrapping unconditionally in `ionice` fails every
//! background mirror fill and repack with exit 127.
//!
//! On macOS `nice` alone leaves the disk at full priority: a fill's `index-pack` of
//! manaflow-ai/cmux (4.37M objects) wrote at the same I/O tier as the person's apps and kept
//! fseventsd busy on Leo's Mac (2026-12-10). There `taskpolicy -d throttle` puts the git (and the
//! `index-pack`/`pack-objects` it starts, which inherit it) on the throttled disk tier. Not `-b`:
//! background QoS also throttles the network and starves a job that has a deadline on a loaded
//! Mac (hq `docs/handbook/job-outgrows-its-timeout.md` rule 9), and every fill has one.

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

/// macOS's `taskpolicy`, by absolute path: an app's `PATH` often leaves out `/usr/sbin`.
const TASKPOLICY: &str = "/usr/sbin/taskpolicy";

fn taskpolicy_available() -> bool {
    static HAS_TASKPOLICY: OnceLock<bool> = OnceLock::new();
    *HAS_TASKPOLICY
        .get_or_init(|| cfg!(target_os = "macos") && std::path::Path::new(TASKPOLICY).is_file())
}

/// The program and arguments that run `git` at background priority: each wrapper present
/// `exec`s the next, so a timeout's kill still reaches git.
pub(crate) fn argv_with(
    has_nice: bool,
    has_ionice: bool,
    has_taskpolicy: bool,
) -> Vec<&'static str> {
    let mut argv = Vec::new();
    if has_nice {
        argv.extend(["nice", "-n", "19"]);
    }
    if has_ionice {
        argv.extend(["ionice", "-c", "2", "-n", "7"]);
    }
    if has_taskpolicy {
        argv.extend([TASKPOLICY, "-d", "throttle"]);
    }
    argv.push("git");
    argv
}

pub(crate) fn command_with(has_nice: bool, has_ionice: bool, has_taskpolicy: bool) -> Command {
    let argv = argv_with(has_nice, has_ionice, has_taskpolicy);
    if let Some((program, rest)) = argv.split_first() {
        let mut cmd = Command::new(program);
        cmd.args(rest);
        cmd
    } else {
        Command::new("git")
    }
}

pub(crate) fn command() -> Command {
    command_with(nice_available(), ionice_available(), taskpolicy_available())
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::*;

    #[tokio::test]
    async fn low_priority_git_runs_with_and_without_ionice() {
        for (label, mut cmd) in [
            ("detected", command()),
            ("nice-only", command_with(true, false, false)),
            ("bare-git", command_with(false, false, false)),
        ]
        .into_iter()
        .chain(taskpolicy_available().then(|| ("taskpolicy", command_with(true, false, true))))
        {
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

    /// The disk tier is lowered on macOS, and never with `-b` (background QoS starves a fill
    /// with a deadline on a loaded Mac and throttles its network).
    #[test]
    fn a_mac_fill_runs_on_the_throttled_disk_tier_not_background_qos() {
        assert_eq!(
            argv_with(true, false, true),
            ["nice", "-n", "19", TASKPOLICY, "-d", "throttle", "git"]
        );
        assert_eq!(argv_with(false, false, false), ["git"]);
        assert_eq!(
            argv_with(true, true, false),
            ["nice", "-n", "19", "ionice", "-c", "2", "-n", "7", "git"]
        );
        assert!(!argv_with(true, true, true).contains(&"-b"));
        assert_eq!(taskpolicy_available(), cfg!(target_os = "macos"));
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
