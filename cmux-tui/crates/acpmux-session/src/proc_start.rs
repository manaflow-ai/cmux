//! When a process started, as `proc_bsdinfo` reports it (macOS): a pid plus
//! its start time names one process, so a reused pid is not taken for it
//! (the Claude Code registry check, `adopt_live.rs`, and the owner watch,
//! `daemon/owner_exit.rs`).

/// `pbi_start_tvsec` / `pbi_start_tvusec` of `pid`.
#[cfg(target_os = "macos")]
pub fn start_time(pid: i32) -> Option<(u64, u64)> {
    // SAFETY: proc_bsdinfo is plain C data; all zero bytes is a valid value.
    let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
    // SAFETY: `info` is a writable proc_bsdinfo of `size` bytes.
    let read =
        unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size) };
    (read == size).then_some((info.pbi_start_tvsec, info.pbi_start_tvusec))
}

/// The kernel's start time of `pid` in its own units (clock ticks since boot on Linux,
/// microseconds since the epoch on macOS): with the pid it names one process, which a later
/// process under the same pid does not match. None when it cannot be read (no such process).
pub fn process_start(pid: u32) -> Option<u64> {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        // Field 22 (`starttime`); the command name before it may hold spaces and parentheses.
        let raw = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        let (_, fields) = raw.rsplit_once(')')?;
        fields.split_whitespace().nth(19)?.parse().ok()
    }
    #[cfg(target_os = "macos")]
    {
        let (sec, usec) = start_time(i32::try_from(pid).ok()?)?;
        sec.checked_mul(1_000_000)?.checked_add(usec)
    }
    #[cfg(not(any(target_os = "linux", target_os = "android", target_os = "macos")))]
    {
        let _ = pid;
        None
    }
}
