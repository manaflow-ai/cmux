//! Single-process start-time reads and `/proc/<pid>/stat` parsing shared
//! between the full `process_resources` module and lean `process-start` callers.

/// One line of `/proc/<pid>/stat`, reduced to the fields this module uses.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcStat {
    pub ppid: u32,
    pub name: String,
    /// utime + stime in clock ticks.
    pub cpu_ticks: u64,
    /// starttime: when the process started, in clock ticks since the boot.
    pub start_ticks: u64,
}

/// Parse `/proc/<pid>/stat`. The command name is in parentheses and may hold
/// spaces and parentheses itself, so the fields start after the last `)`.
pub fn parse_proc_stat(stat: &str) -> Option<ProcStat> {
    let open = stat.find('(')?;
    let close = stat.rfind(')')?;
    let name = stat.get(open + 1..close)?.to_string();
    // After the name: state(3) ppid(4) ... utime(14) stime(15) ...
    // starttime(22), so ppid is index 1, utime/stime are 11 and 12 and
    // starttime is 19 of the remaining fields.
    let fields: Vec<&str> = stat.get(close + 1..)?.split_whitespace().collect();
    let ppid = fields.get(1)?.parse().ok()?;
    let utime: u64 = fields.get(11)?.parse().ok()?;
    let stime: u64 = fields.get(12)?.parse().ok()?;
    let start_ticks = fields.get(19)?.parse().ok()?;
    Some(ProcStat { ppid, name, cpu_ticks: utime.saturating_add(stime), start_ticks })
}

/// The stat line of a process, from its file `path` (`/proc/<pid>/stat`).
///
/// The line is read as bytes. The system keeps 15 bytes of a program's name
/// and can cut it inside a character, so the line is not always UTF-8. Each
/// field after the name is ASCII, and the name's bytes that are no character
/// become U+FFFD here. A reader of the line finds the fields after the last
/// `)`.
pub fn stat_line(path: impl AsRef<std::path::Path>) -> std::io::Result<String> {
    let stat = std::fs::read(path)?;
    Ok(String::from_utf8_lossy(&stat).into_owned())
}

/// When one process started, as the system keeps it for the process: on
/// Linux the clock ticks since the boot (`/proc/<pid>/stat` field 22), on
/// macOS the time of day in microseconds. It does not change while the
/// process lives. Two values compare only when one process read both in one
/// boot of one system.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct ProcessStart(pub u64);

/// The start of one process, reading only that process: `None` when the
/// process is gone or does not answer, or on a platform where this reads no
/// process. A later process that has the same process id has another start
/// (on macOS: while the time of day does not go back).
pub fn process_start(pid: u32) -> Option<ProcessStart> {
    #[cfg(target_os = "linux")]
    let started =
        parse_proc_stat(&stat_line(format!("/proc/{pid}/stat")).ok()?).map(|stat| stat.start_ticks);
    #[cfg(target_os = "macos")]
    let started = macos_process_start(pid);
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    let started = None::<u64>.filter(|_| pid != 0);
    started.map(ProcessStart)
}

#[cfg(target_os = "macos")]
fn macos_process_start(pid: u32) -> Option<u64> {
    let pid = libc::c_int::try_from(pid).ok()?;
    // SAFETY: proc_bsdinfo is plain old data; all-zero is valid.
    let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = libc::c_int::try_from(size_of::<libc::proc_bsdinfo>()).ok()?;
    // SAFETY: `info` is a writable buffer of `size` bytes for this flavor.
    let written =
        unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size) };
    (written == size).then(|| {
        info.pbi_start_tvsec.saturating_mul(1_000_000).saturating_add(info.pbi_start_tvusec)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_proc_stat_start_ticks_with_parens_in_comm() {
        let line =
            "42 (node (worker)) S 1 42 42 0 -1 4194304 0 0 0 0 10 20 0 0 20 0 1 0 987654 0 0";
        let parsed = parse_proc_stat(line).expect("valid stat line");
        assert_eq!(parsed.ppid, 1);
        assert_eq!(parsed.name, "node (worker)");
        assert_eq!(parsed.cpu_ticks, 30);
        assert_eq!(parsed.start_ticks, 987654);
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn current_process_has_a_start_time() {
        assert!(process_start(std::process::id()).is_some());
    }
}
