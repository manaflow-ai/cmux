//! Which process a pid names. A pid alone does not: the kernel gives a dead process's pid to
//! the next one, and after a reboot any pid a file recorded can belong to anything. A process
//! is named by its pid, its start time and the boot it started in ([`Identity`]), and
//! [`check`] says whether that process still runs:
//!
//! - [`Liveness::Alive`]: the pid runs, in this boot, with the recorded start time;
//! - [`Liveness::Dead`]: no process has the pid (a zombie counts as exited), the pid runs with
//!   another start time (reused), or the record is from another boot;
//! - [`Liveness::Unknown`]: the start time or the boot could not be read. Nothing is proven,
//!   so a caller keeps what it has: never signals, never takes over, never restarts.
//!
//! The same rule as leo-workspace `tools/process_identity.py` (handbook
//! `kill-by-recorded-owner`), in Rust for every cmux supervisor.

use std::sync::OnceLock;

use serde::{Deserialize, Serialize};

/// Cached machine boot id: constant for the lifetime of the running process.
static BOOT_ID_CACHE: OnceLock<String> = OnceLock::new();

/// A process as recorded: enough to tell it from any later holder of its pid.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Identity {
    pub pid: u32,
    /// The kernel's start time of the process: clock ticks since boot on Linux
    /// (`/proc/<pid>/stat` field 22), microseconds since the epoch on macOS
    /// (`proc_bsdinfo.pbi_start_*`). Compared for equality only.
    pub start_time: u64,
    /// The process group, for a group signal to the whole tree the process leads.
    pub pgid: u32,
    /// This boot: `/proc/sys/kernel/random/boot_id` on Linux, `kern.boottime` on macOS.
    pub boot_id: String,
}

/// Whether a recorded process still runs.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Liveness {
    Alive,
    Dead,
    Unknown,
}

/// What reading one pid found.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Read {
    /// It runs (not a zombie).
    Running { start_time: u64, pgid: u32 },
    /// No process has the pid, or it has exited and waits for its parent.
    Gone,
    /// It could not be told.
    Unknown,
}

/// The identity of the process `pid` now, when it runs and can be read.
pub fn of(pid: u32) -> Option<Identity> {
    let boot_id = boot_id()?;
    match read(pid) {
        Read::Running { start_time, pgid } => Some(Identity { pid, start_time, pgid, boot_id }),
        Read::Gone | Read::Unknown => None,
    }
}

/// This process's identity. `None` only where the platform cannot say (no `/proc`, a sandbox).
pub fn current() -> Option<Identity> {
    of(std::process::id())
}

/// Whether `recorded` still runs. A record from another boot is dead whatever its pid holds now.
pub fn check(recorded: &Identity) -> Liveness {
    check_parts(recorded.pid, recorded.start_time, &recorded.boot_id)
}

/// Allocation-free liveness check from a record's identity fields.
pub(crate) fn check_parts(pid: u32, start_time: u64, recorded_boot_id: &str) -> Liveness {
    let Some(boot) = boot_id_str() else { return Liveness::Unknown };
    if boot != recorded_boot_id {
        return Liveness::Dead;
    }
    match read(pid) {
        Read::Running { start_time: current_start, .. } if current_start == start_time => {
            Liveness::Alive
        }
        Read::Running { .. } | Read::Gone => Liveness::Dead,
        Read::Unknown => Liveness::Unknown,
    }
}

/// Whether the given identity fields name the calling process, short-circuiting on pid mismatch
/// before reading process identity.
pub(crate) fn is_current_parts(
    pid: u32,
    start_time: u64,
    pgid: u32,
    recorded_boot_id: &str,
) -> bool {
    if pid != std::process::id() {
        return false;
    }
    let Some(boot) = boot_id_str() else { return false };
    if boot != recorded_boot_id {
        return false;
    }
    matches!(
        read(pid),
        Read::Running { start_time: current_start, pgid: current_pgid }
            if current_start == start_time && current_pgid == pgid
    )
}

/// The id of this boot as a cached static slice; `None` when it cannot be read.
pub(crate) fn boot_id_str() -> Option<&'static str> {
    if let Some(id) = BOOT_ID_CACHE.get() {
        return Some(id.as_str());
    }
    let id = platform::boot_id()?;
    let _ = BOOT_ID_CACHE.set(id);
    BOOT_ID_CACHE.get().map(String::as_str)
}

/// The id of this boot; `None` when it cannot be read.
pub fn boot_id() -> Option<String> {
    boot_id_str().map(str::to_owned)
}

/// One read of `pid`.
pub fn read(pid: u32) -> Read {
    if pid == 0 || pid > i32::MAX as u32 {
        return Read::Gone;
    }
    platform::read(pid)
}

#[cfg(target_os = "linux")]
mod platform {
    use super::Read;

    pub(super) fn boot_id() -> Option<String> {
        let text = std::fs::read_to_string("/proc/sys/kernel/random/boot_id").ok()?;
        let id = text.trim();
        (!id.is_empty()).then(|| id.to_owned())
    }

    /// The one pid's start (clock ticks since the boot), through the platform crate's single-process
    /// read (`cmux_tui_platform::process_resources::process_start`), never a scan. A zombie still reads running: it
    /// holds its pid until reaped, so no other process can take it meanwhile.
    pub(super) fn read(pid: u32) -> Read {
        let Some(start) = cmux_tui_platform::process_resources::process_start(pid) else {
            // No start: gone, or there and unreadable (another user's under hidepid).
            // SAFETY: signal 0 only checks that the pid exists.
            let exists = unsafe { libc::kill(pid as libc::pid_t, 0) } == 0
                || std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH);
            return if exists { Read::Unknown } else { Read::Gone };
        };
        // SAFETY: getpgid reads one pid's process group.
        let pgid = unsafe { libc::getpgid(pid as libc::pid_t) };
        if pgid < 0 {
            return Read::Gone;
        }
        Read::Running { start_time: start.0, pgid: pgid as u32 }
    }
}

#[cfg(target_os = "macos")]
mod platform {
    use super::Read;

    pub(super) fn boot_id() -> Option<String> {
        let mut tv = libc::timeval { tv_sec: 0, tv_usec: 0 };
        let mut len = size_of::<libc::timeval>();
        let name = c"kern.boottime";
        // SAFETY: `tv` and `len` are valid out parameters of the sizes passed.
        let rc = unsafe {
            libc::sysctlbyname(
                name.as_ptr(),
                (&raw mut tv).cast(),
                &mut len,
                std::ptr::null_mut(),
                0,
            )
        };
        (rc == 0 && tv.tv_sec > 0).then(|| format!("{}.{:06}", tv.tv_sec, tv.tv_usec))
    }

    pub(super) fn read(pid: u32) -> Read {
        let mut info: libc::proc_bsdinfo = unsafe {
            // SAFETY: a plain C struct of integers and byte arrays; all zero is valid.
            std::mem::zeroed()
        };
        let size = size_of::<libc::proc_bsdinfo>() as libc::c_int;
        // SAFETY: `info` is a valid buffer of `size` bytes for PROC_PIDTBSDINFO.
        let got = unsafe {
            libc::proc_pidinfo(
                pid as libc::c_int,
                libc::PROC_PIDTBSDINFO,
                0,
                (&raw mut info).cast(),
                size,
            )
        };
        if got != size {
            return match std::io::Error::last_os_error().raw_os_error() {
                Some(libc::ESRCH) => Read::Gone,
                // No error and no data: the pid is gone (proc_pidinfo answers 0 for it).
                Some(0) | None if got == 0 => Read::Gone,
                _ => Read::Unknown,
            };
        }
        // SZOMB
        if info.pbi_status == 5 {
            return Read::Gone;
        }
        Read::Running {
            start_time: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
            pgid: info.pbi_pgid,
        }
    }
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
mod platform {
    use super::Read;

    pub(super) fn boot_id() -> Option<String> {
        None
    }

    pub(super) fn read(_pid: u32) -> Read {
        Read::Unknown
    }
}

#[cfg(test)]
#[cfg(target_os = "linux")]
#[path = "identity_tests.rs"]
mod tests;
