use super::*;

/// Whether a daemon started from a process in the cgroup `contents` names (`/proc/self/cgroup`)
/// must get its own scope. A child stays in its starter's cgroup whatever its session: started
/// from a chat's session scope it shared that chat's memory cap, and started from a unit's pass
/// (a `Type=oneshot` timer) it shared the unit's `MemoryHigh` and its kill at the pass's end. A
/// daemon a timer pass restarted (2026-12-12) kept that pass's 4 GB `MemoryHigh`: at 4.6 GB it sat
/// in reclaim, `machine ls` hung past 20 s, and lane machines reaching their lane-gh broker
/// through it read "no ping answer within 5 s" while the broker answered in 30 ms. So any cgroup
/// under the user manager escapes, except the daemon's own service (systemd tracks its main pid
/// there) and the manager's own `init.scope`.
#[cfg(target_os = "linux")]
fn cgroup_needs_own_scope(contents: &str) -> bool {
    contents.lines().filter_map(|line| line.splitn(3, ':').nth(2)).any(|path| {
        let components = || path.split('/').filter(|c| !c.is_empty());
        if components().any(|c| c == crate::session_scope::SESSIONS_SLICE) {
            return true;
        }
        let under_user_manager =
            components().any(|c| c.starts_with("user@") && c.ends_with(".service"));
        let leaf = components().next_back().unwrap_or("");
        under_user_manager
            && !(leaf.starts_with("user@") && leaf.ends_with(".service"))
            && leaf != "acpmux.service"
            && leaf != "init.scope"
    })
}

#[cfg(target_os = "linux")]
fn daemon_needs_own_scope() -> bool {
    std::fs::read_to_string("/proc/self/cgroup")
        .is_ok_and(|contents| cgroup_needs_own_scope(&contents))
}

#[cfg(target_os = "linux")]
pub(super) fn daemon_command(this: &crate::self_command::SelfCommand) -> cmux_process::Command {
    if daemon_needs_own_scope()
        && let Some(runner) = crate::session_scope::scope_runner()
        && crate::session_scope::can_make_scope(&runner)
    {
        let mut command = cmux_process::Command::new(runner);
        command.args([
            "--user",
            "--scope",
            "--quiet",
            "--collect",
            "--no-block",
            "--description=acpmux daemon",
            "--",
        ]);
        command.arg(&this.exe).args(&this.prefix).args(["daemon", "run", "--ready-fd"]);
        return command;
    }
    this.process_command(&["daemon", "run", "--ready-fd"])
}

#[cfg(not(target_os = "linux"))]
pub(super) fn daemon_command(this: &crate::self_command::SelfCommand) -> cmux_process::Command {
    let mut command = this.process_command(&["daemon", "run", "--ready-fd"]);
    // The daemon's freed pages go back as it frees them (macOS; malloc_space.rs).
    command.envs(cmux_tui_platform::malloc_space::child_env());
    command
}

/// The starter chat's session marks a daemon never keeps (`spawn_detached`, the upgrade
/// handover in `daemon/exe_swap.rs`).
#[cfg_attr(not(unix), allow(dead_code))]
pub(crate) use crate::starter_session_marks::STARTER_SESSION_MARKS;

/// Name the binary a start runs and why, in the daemon log the new daemon writes to and in this
/// command's own log, so a daemon that came back from an unexpected build says who chose it.
#[cfg(unix)]
pub(crate) fn log_start_choice(log: &mut std::fs::File, choice: &start_exe::Choice) {
    use std::io::Write as _;
    let line = format!(
        "acpmux: starting the daemon from {} (pid {} asked): {}",
        choice.this.exe.display(),
        std::process::id(),
        choice.why
    );
    tracing::info!("{line}");
    let _ = writeln!(log, "{line}");
}

/// Write the key on the daemon's key socket after the daemon said it is
/// not dumpable, then close it. No signal (the daemon refused the key, or
/// exited): nothing is written, and the daemon runs without a key.
#[cfg(unix)]
pub(super) fn hand_key(mut link: std::os::unix::net::UnixStream, key: &str) {
    use std::io::{Read, Write};
    // timeout: a child that never reaches KEY_READY must not retain the
    // person key or strand a handoff thread forever.
    let _ = link.set_read_timeout(Some(START_BUDGET));
    let mut said = [0u8; KEY_READY.len()];
    if link.read_exact(&mut said).is_err() || said != KEY_READY {
        tracing::warn!("the daemon did not say it is not dumpable: no person key was handed over");
        return;
    }
    let line = zeroize::Zeroizing::new(format!("{key}\n"));
    if let Err(e) = link.write_all(line.as_bytes()) {
        tracing::warn!("hand the person key to the daemon: {e}");
    }
    let _ = link.shutdown(std::net::Shutdown::Both);
}

#[cfg(all(test, acpmux_tests_rest, target_os = "linux"))]
mod scope_tests {
    use super::cgroup_needs_own_scope;

    #[test]
    fn daemon_scope_escape_matches_only_an_exact_session_slice_component() {
        assert!(cgroup_needs_own_scope(
            "0::/user.slice/user-1000.slice/user@1000.service/acpmuxsessions.slice/run-a.scope\n"
        ));
        assert!(!cgroup_needs_own_scope(
            "0::/user.slice/acpmuxsessions.slice.backup/run-a.scope\n"
        ));
        assert!(cgroup_needs_own_scope(
            "1:name=systemd:/user.slice/acpmuxsessions.slice/run-a.scope\n"
        ));
    }

    /// 2026-12-12: a daemon a timer pass restarted kept the pass's MemoryHigh.
    #[test]
    fn a_daemon_started_from_any_user_unit_gets_its_own_scope() {
        let unit = "0::/user.slice/user-1000.slice/user@1000.service/app.slice/";
        assert!(cgroup_needs_own_scope(&format!("{unit}sync.service\n")));
        assert!(cgroup_needs_own_scope(&format!("{unit}run-a.scope\n")));
        assert!(cgroup_needs_own_scope(&format!("{unit}app-cmux-1.scope\n")));
    }

    #[test]
    fn the_daemons_own_service_and_cgroups_outside_the_user_manager_stay() {
        let app = "0::/user.slice/user-1000.slice/user@1000.service/app.slice/";
        assert!(!cgroup_needs_own_scope(&format!("{app}acpmux.service\n")));
        assert!(!cgroup_needs_own_scope(
            "0::/user.slice/user-1000.slice/user@1000.service/init.scope\n"
        ));
        assert!(!cgroup_needs_own_scope("0::/user.slice/user-1000.slice/user@1000.service\n"));
        assert!(!cgroup_needs_own_scope("0::/user.slice/user-1001.slice/session-30554.scope\n"));
        assert!(!cgroup_needs_own_scope("0::/\n"));
    }
}

/// Open the daemon log for append, owner-only like the config file: the log
/// can carry agent output and request details. A log left by an older build
/// with wider bits is narrowed to 0600.
#[cfg(unix)]
pub(super) fn open_daemon_log(path: &std::path::Path) -> Result<std::fs::File> {
    crate::config::private_state_append(path)
}

/// Start `<exe> [prefix] daemon run --ready-fd N` in its own session and
/// return the read end of its readiness pipe. With `key`, the daemon also
/// gets `--person-key-fd M`, one end of a socket pair: the key is written
/// only after the daemon wrote [`KEY_READY`] on it.
#[cfg(unix)]
pub(super) fn spawn_detached(
    key: Option<zeroize::Zeroizing<String>>,
) -> Result<(std::fs::File, u32)> {
    let choice = start_exe::current(&home())?;
    let this = &choice.this;
    crate::config::private_state_dir(&home())?;
    let mut log = open_daemon_log(&home().join("daemon.log"))?;
    log_start_choice(&mut log, &choice);
    let log_err = log.try_clone()?;
    // Close-on-exec from the start (`pipe2(O_CLOEXEC)` where the OS has it):
    // a child another thread forks meanwhile never inherits either end, and
    // the spawn passes the write end to the daemon only (`inherit_fd`).
    let (reader, writer) = std::io::pipe().context("pipe for acpmux daemon readiness")?;
    let reader = std::fs::File::from(std::os::fd::OwnedFd::from(reader));
    let write_fd = std::os::fd::AsRawFd::as_raw_fd(&writer);
    // The key's socket pair: `ours` stays here, `theirs` goes to the daemon.
    let pair = match &key {
        Some(_) => {
            let (ours, theirs) =
                std::os::unix::net::UnixStream::pair().context("socket pair for the person key")?;
            Some((ours, theirs))
        }
        None => None,
    };
    let key_fd = pair.as_ref().map(|(_, theirs)| std::os::fd::AsRawFd::as_raw_fd(theirs));
    let mut cmd = daemon_command(this);
    crate::config::scrub_nested_claude_env_process(&mut cmd);
    // The daemon serves every session: its starter's turn values are not its own.
    for k in crate::config::inherited_caller_scoped_keys() {
        cmd.env_remove(k);
    }
    // Nor its starter's session marks: a daemon a chat's shell started carried that chat's id and
    // host nonce, and so did everything it started for other sessions, which made them read as
    // that chat's (`acpmux process owner`, `cli/process_owner.rs`).
    for k in STARTER_SESSION_MARKS {
        cmd.env_remove(k);
    }
    // Nor a cmux credential its starter's shell exported: it would serve every later chat.
    for name in crate::config::not_the_daemons() {
        cmd.env_remove(name);
    }
    // Nor its starter's lane: a lane's HOME and LANE_* env would pin the lane's volume for as long as the daemon lives.
    let (lane_keys, real_home) = crate::config::lane_env_reset(|k| std::env::var(k).ok());
    if let Some(home) = real_home {
        cmd.env("HOME", home);
    }
    for k in lane_keys {
        cmd.env_remove(k);
    }
    // The daemon must use this client's state directory and socket, including a host
    // override that its own environment would not reproduce, absolute: it changes into
    // its home before it binds (`login_placement::daemon_env`).
    let cwd = std::env::current_dir().context("this command's folder")?;
    let socket = crate::config::env_path("ACPMUX_SOCKET");
    cmd.env_remove("ACPMUX_SOCKET");
    // A daemon a command starts has no owner app: only the app's launcher names one
    // (`daemon/owner_exit.rs`), so a CLI run from an agent or a harness never ties the new daemon
    // to the app that started an older one.
    cmd.env_remove(owner_exit::OWNER_APP_PID_ENV);
    for (key, value) in login_placement::daemon_env(&home(), socket.as_deref(), &cwd) {
        cmd.env(key, value);
    }
    cmd.arg(write_fd.to_string()).args(
        key_fd.map(|fd| ["--person-key-fd".to_owned(), fd.to_string()]).into_iter().flatten(),
    );
    // The daemon starts through cmux-process (cmuxterm-hq#9096: every process has an owner): its own
    // session so it outlives the terminal, and the readiness and key descriptors passed at the
    // numbers its arguments name and no other descriptor (macOS: POSIX_SPAWN_CLOEXEC_DEFAULT).
    cmd.stdin(cmux_process::Stdio::null())
        .stdout(log)
        .stderr(log_err)
        .new_session()
        .inherit_fd(std::os::fd::AsFd::as_fd(&writer), write_fd)
        .context("pass the readiness descriptor to the acpmux daemon")?;
    if let (Some((_, theirs)), Some(fd)) = (&pair, key_fd) {
        cmd.inherit_fd(std::os::fd::AsFd::as_fd(theirs), fd)
            .context("pass the person key descriptor to the acpmux daemon")?;
    }
    let mut child = cmd.spawn().context("spawn acpmux daemon")?;
    // The builder's copies of the passed descriptors close with it, so end of file on the
    // readiness pipe still means the daemon closed it.
    drop(cmd);
    child.detach(
        "the daemon serves every client of this home after the command that started it exits",
    );
    let child_pid = child.id();
    // A lock-race loser exits promptly. Reap it even when its CLI caller keeps
    // running (stdio/TUI); an unwaited child left a zombie per retry. The waiting
    // thread never holds process exit open, and a detached child is never ended.
    let _ = std::thread::Builder::new().name("acpmux-daemon-reap".into()).spawn(move || {
        let _ = child.wait();
    });
    // Close this process's copy so end of file means the daemon closed it.
    drop(writer);
    if let (Some(key), Some((ours, theirs))) = (key, pair) {
        drop(theirs);
        // The daemon may be alive but busy before it can read its person key.
        // Keep that handoff off the caller's path and let EOF signal a dead
        // child instead of imposing a wall-clock cutoff.
        let _ = std::thread::Builder::new()
            .name("acpmux-person-key".into())
            .spawn(move || hand_key(ours, &key));
    }
    Ok((reader, child_pid))
}
