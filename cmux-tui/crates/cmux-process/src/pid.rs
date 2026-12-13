//! Whether a process runs, for every liveness check in the cmux crates (RFD 0082 path 8).
//!
//! `kill(pid, 0)` alone answers "does the pid exist", and a zombie (a process that exited and
//! that its parent has not reaped yet) exists: the check read a daemon that was gone as alive
//! whenever its supervisor reaped it late, and `acpmux daemon restart` then waited its whole 8 s
//! start budget for an owner that had exited (handoff-gap-path8: an 8.5 s first swap with 797
//! failed requests, about 120 ms once reaped). Here a zombie counts as exited: on Linux its
//! `/proc/PID/stat` state is `Z`, on macOS its `proc_bsdinfo.pbi_status` is `SZOMB`.
//!
//! [`state`] is the one probe; [`alive`], [`gone`] and [`running`] are the three questions the
//! call sites ask of it.

/// What one probe of a pid found.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PidState {
    /// It runs, and this process may signal it.
    Running,
    /// It runs as another user's process (`EPERM`): this process may not signal it.
    NotPermitted,
    /// No process has the pid (`ESRCH`), or it has exited and waits to be reaped (a zombie).
    Gone,
    /// It could not be told: a pid out of range (0 or negative names a group, never one
    /// process), or another error from the probe.
    Unknown,
}

/// Probe `pid` once: signal 0, then the zombie check for a pid that exists.
pub fn state(pid: impl TryInto<libc::pid_t>) -> PidState {
    let Ok(pid) = pid.try_into() else { return PidState::Unknown };
    if pid <= 0 {
        return PidState::Unknown;
    }
    // SAFETY: signal 0 sends nothing; it only asks whether the process exists.
    let found = if unsafe { libc::kill(pid, 0) } == 0 {
        PidState::Running
    } else {
        match std::io::Error::last_os_error().raw_os_error() {
            Some(libc::EPERM) => PidState::NotPermitted,
            Some(libc::ESRCH) => return PidState::Gone,
            _ => return PidState::Unknown,
        }
    };
    if is_zombie(pid) { PidState::Gone } else { found }
}

/// Whether `pid` runs, as anyone's process (`EPERM` counts: it exists). A zombie does not run.
pub fn alive(pid: impl TryInto<libc::pid_t>) -> bool {
    matches!(state(pid), PidState::Running | PidState::NotPermitted)
}

/// Whether `pid` provably runs no more: no such process, or a zombie. A pid that cannot be told
/// (another error, an out-of-range pid) is not proven gone.
pub fn gone(pid: impl TryInto<libc::pid_t>) -> bool {
    state(pid) == PidState::Gone
}

/// Whether `pid` runs and this process may signal it (the old `kill(pid, 0) == 0`, without the
/// zombie).
pub fn running(pid: impl TryInto<libc::pid_t>) -> bool {
    state(pid) == PidState::Running
}

/// Whether `pid` has exited and waits for its parent to reap it.
#[cfg(target_os = "linux")]
pub fn is_zombie(pid: libc::pid_t) -> bool {
    // The state is the first field after the command name, which ends at the last ')' (the name
    // itself may hold one). `X` (dead) is the instant after the reap began.
    std::fs::read_to_string(format!("/proc/{pid}/stat")).ok().is_some_and(|stat| {
        stat.rfind(')')
            .and_then(|close| stat.get(close + 1..))
            .and_then(|rest| rest.trim_start().chars().next())
            .is_some_and(|state| state == 'Z' || state == 'X')
    })
}

/// Whether `pid` has exited and waits for its parent to reap it.
///
/// `proc_pidinfo(PROC_PIDTBSDINFO)` cannot tell: it fails with ESRCH for a zombie. The
/// `KERN_PROC_PID` sysctl still answers with its `kinfo_proc`, whose `kp_proc.p_stat` is
/// `SZOMB`. libc has no `kinfo_proc`, so the record is read as bytes: 648 of them, `p_stat` at
/// byte 36 on both 64-bit Macs (two pointers of `p_un`, `p_vmspace`, `p_sigacts`, `p_flag`).
#[cfg(target_os = "macos")]
pub fn is_zombie(pid: libc::pid_t) -> bool {
    const KINFO_PROC_SIZE: usize = 648;
    const P_STAT_OFFSET: usize = 36;
    let mut mib = [libc::CTL_KERN, libc::KERN_PROC, libc::KERN_PROC_PID, pid];
    let mut record = [0u8; KINFO_PROC_SIZE];
    let mut len = record.len();
    // SAFETY: `record` is a writable buffer of `len` bytes; the kernel writes at most `len`
    // and sets `len` to what it wrote (0 when no process has the pid).
    let rc = unsafe {
        libc::sysctl(
            mib.as_mut_ptr(),
            4,
            record.as_mut_ptr().cast(),
            &raw mut len,
            std::ptr::null_mut(),
            0,
        )
    };
    rc == 0 && len == KINFO_PROC_SIZE && u32::from(record[P_STAT_OFFSET]) == libc::SZOMB
}

/// No zombie check on other systems: only signal 0 answers there.
#[cfg(not(any(target_os = "linux", target_os = "macos")))]
pub fn is_zombie(_pid: libc::pid_t) -> bool {
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    /// A child that exited and is not reaped is a zombie: signal 0 still finds it, and every
    /// question here reads it as exited. Reaped, it is gone to signal 0 as well.
    #[test]
    fn an_unreaped_child_that_exited_is_not_alive() {
        let child = std::process::Command::new("/bin/sh").args(["-c", "exit 0"]).spawn().unwrap();
        let pid = child.id();
        let deadline = Instant::now() + Duration::from_secs(10);
        while !is_zombie(pid as libc::pid_t) {
            assert!(Instant::now() < deadline, "the child {pid} never became a zombie");
            std::thread::sleep(Duration::from_millis(5));
        }
        // SAFETY: signal 0 to this test's own unreaped child.
        assert_eq!(unsafe { libc::kill(pid as libc::pid_t, 0) }, 0, "signal 0 finds the zombie");
        assert_eq!(state(pid), PidState::Gone);
        assert!(!alive(pid), "a zombie read alive");
        assert!(!running(pid), "a zombie read running");
        assert!(gone(pid), "a zombie not read gone");
        let mut child = child;
        child.wait().unwrap();
        assert_eq!(state(pid), PidState::Gone);
    }

    #[test]
    fn this_process_runs_and_no_group_is_one_process() {
        assert_eq!(state(std::process::id()), PidState::Running);
        assert!(alive(std::process::id()) && running(std::process::id()));
        assert_eq!(state(0), PidState::Unknown);
        assert_eq!(state(-1), PidState::Unknown);
        assert_eq!(state(u32::MAX), PidState::Unknown);
        assert!(!gone(0));
    }

    #[test]
    fn a_running_child_is_alive_until_it_exits() {
        let mut child = std::process::Command::new("/bin/sleep").arg("30").spawn().unwrap();
        let pid = child.id();
        assert!(alive(pid) && running(pid) && !gone(pid));
        child.kill().unwrap();
        child.wait().unwrap();
        assert!(gone(pid));
    }
}
