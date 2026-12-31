//! Whether a Codex hook runs inside Codex's shared app-server daemon.
//!
//! A reviewed exception to the no-process-scan rule
//! (`scripts/cmux-next/process-scan-baseline.tsv`, plans/cmux-next/pty-holder.md
//! section 4): no enumeration, only this process's own parent chain, at most
//! two levels, read once by a short-lived hook helper or the codex wrapper.
//! Codex gives a daemon-run hook nothing else to tell it apart: its
//! environment is the daemon's, inherited from whichever shell started it.

/// Whether this process runs for Codex's shared app-server daemon
/// (`codex app-server ... --managed-daemon`, started by the first Codex TUI
/// that needed it). That daemon keeps the environment of whichever shell
/// started it, so `CMUX_TUI_*` values seen by a hook it runs may belong to an
/// unrelated, possibly closed, terminal. Codex starts a hook or a tool command
/// as `$SHELL -lc <command>`: the hook's parent is that shell and its
/// grandparent the daemon, and a single-command tool (`codex ...` through the
/// shim, which execs) has the daemon as its parent. The walk stops there:
/// the daemon also hosts every Codex session's tool commands, so a process
/// further down (a cmux-tui server or a `cargo test` started by Codex, and
/// the shells, wrappers and hooks below it) is not running for the daemon.
/// A launcher between the daemon and the shell (a sandbox wrapper that
/// forks, or one that hides the daemon's argv) makes this return false, so
/// such a hook keeps the old behavior and posts by its inherited route.
pub fn descends_from_codex_app_server_daemon() -> bool {
    const MAX_ANCESTORS: usize = 2;
    // SAFETY: getppid has no preconditions.
    #[cfg(unix)]
    let mut pid = u32::try_from(unsafe { libc::getppid() }).ok();
    #[cfg(not(unix))]
    let mut pid: Option<u32> = None;
    #[cfg(target_os = "macos")]
    let mut scratch: Option<Vec<u8>> = None;
    for _ in 0..MAX_ANCESTORS {
        let Some(current) = pid.filter(|pid| *pid > 1) else { return false };
        #[cfg(target_os = "macos")]
        let matched = mac_process_is_codex_daemon(current, &mut scratch);
        #[cfg(not(target_os = "macos"))]
        let matched =
            process_arguments(current).is_some_and(|argv| is_codex_app_server_daemon(&argv));
        if matched {
            return true;
        }
        pid = parent_process_id(current);
    }
    false
}

#[cfg(any(test, not(target_os = "macos")))]
fn is_codex_app_server_daemon(argv: &[String]) -> bool {
    is_codex_app_server_daemon_bytes(argv.iter().map(String::as_bytes))
}

fn is_codex_app_server_daemon_bytes<'a>(mut argv: impl Iterator<Item = &'a [u8]>) -> bool {
    const DAEMON_PATH: &[u8] = b"/app-server-daemon/";
    let Some(program) = argv.next() else {
        return false;
    };
    let mut has_app_server = false;
    let mut has_managed = program == b"--managed-daemon"
        || program.windows(DAEMON_PATH.len()).any(|w| w == DAEMON_PATH);
    for arg in argv {
        if arg == b"app-server" {
            has_app_server = true;
        }
        if arg == b"--managed-daemon" {
            has_managed = true;
        }
        if has_app_server && has_managed {
            return true;
        }
    }
    false
}

#[cfg(target_os = "linux")]
fn process_arguments(pid: u32) -> Option<Vec<String>> {
    let cmdline = std::fs::read(format!("/proc/{pid}/cmdline")).ok()?;
    let cmdline = cmdline.strip_suffix(&[0]).unwrap_or(&cmdline);
    Some(
        cmdline
            .split(|byte| *byte == 0)
            .map(|arg| String::from_utf8_lossy(arg).into_owned())
            .collect(),
    )
}

#[cfg(target_os = "linux")]
fn parent_process_id(pid: u32) -> Option<u32> {
    let stat = crate::process_resources::stat_line(format!("/proc/{pid}/stat")).ok()?;
    // Fields after the parenthesized command name are state(3) ppid(4).
    let fields = stat.get(stat.rfind(')')?.checked_add(1)?..)?;
    fields.split_whitespace().nth(1)?.parse().ok()
}

#[cfg(target_os = "macos")]
fn mac_process_is_codex_daemon(pid: u32, scratch: &mut Option<Vec<u8>>) -> bool {
    let Ok(pid) = libc::c_int::try_from(pid) else {
        return false;
    };
    let buffer = match scratch {
        Some(buf) => buf,
        None => {
            let Some(arg_max) = crate::mac_arg_max() else {
                return false;
            };
            scratch.insert(vec![0u8; arg_max])
        }
    };
    let mut size = buffer.len();
    let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
    let Ok(mib_len) = libc::c_uint::try_from(mib.len()) else {
        return false;
    };
    // SAFETY: the out pointer and size describe `buffer`.
    let result = unsafe {
        libc::sysctl(
            mib.as_mut_ptr(),
            mib_len,
            buffer.as_mut_ptr().cast(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    };
    if result != 0 {
        return false;
    }
    // Layout: argc (int), the executable path, NUL padding, then argc
    // NUL-terminated arguments followed by the environment.
    let Some(buffer) = buffer.get(..size) else {
        return false;
    };
    let Some(argc) = buffer
        .get(..4)
        .and_then(|b| <[u8; 4]>::try_from(b).ok())
        .and_then(|b| usize::try_from(i32::from_ne_bytes(b)).ok())
    else {
        return false;
    };
    let Some(rest) = buffer.get(4..) else {
        return false;
    };
    let Some(path_end) = rest.iter().position(|byte| *byte == 0) else {
        return false;
    };
    let Some(rest) = rest.get(path_end..) else {
        return false;
    };
    let Some(start) = rest.iter().position(|byte| *byte != 0) else {
        return false;
    };
    let Some(rest) = rest.get(start..) else {
        return false;
    };
    let mut seen = 0usize;
    let matched = is_codex_app_server_daemon_bytes(
        rest.split(|byte| *byte == 0).take(argc).inspect(|_| seen = seen.saturating_add(1)),
    );
    matched && (seen == argc || rest.split(|byte| *byte == 0).take(argc).count() == argc)
}

#[cfg(target_os = "macos")]
fn parent_process_id(pid: u32) -> Option<u32> {
    let pid = libc::c_int::try_from(pid).ok()?;
    let mut info = std::mem::MaybeUninit::<libc::proc_bsdinfo>::zeroed();
    let size = libc::c_int::try_from(size_of::<libc::proc_bsdinfo>()).ok()?;
    // SAFETY: proc_pidinfo writes at most `size` bytes into `info` and
    // returns the initialized byte count.
    let written = unsafe {
        libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, info.as_mut_ptr().cast(), size)
    };
    if written != size {
        return None;
    }
    // SAFETY: proc_pidinfo initialized the full structure.
    Some(unsafe { info.assume_init() }.pbi_ppid)
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn process_arguments(_pid: u32) -> Option<Vec<String>> {
    None
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn parent_process_id(_pid: u32) -> Option<u32> {
    None
}

#[cfg(test)]
#[path = "codex_daemon_tests.rs"]
mod tests;
