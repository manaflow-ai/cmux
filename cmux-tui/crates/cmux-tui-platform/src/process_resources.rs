//! Process resources of a terminal, read on request for `terminal-resources`.
//!
//! Nothing here runs in the background: a `Sampler` reads the operating
//! system once when a request asks for it and is dropped with the reply. There
//! is no cache between requests and no timer.
//!
//! The process tree is a pure breadth-first walk (`walk_tree`) over a
//! children function, so it is tested without live processes. On Linux the
//! children come from one `/proc` scan per request (`ChildIndex` over the
//! pid to ppid map); on macOS from `proc_listchildpids` per visited process.

mod tree;
#[cfg(feature = "full")]
pub use tree::{
    ChildIndex, MAX_PROCESSES_PER_TERMINAL, ProcessTree, TreeNode, executable_basename,
    parse_statm_resident_pages, walk_tree,
};
pub use tree::{ProcStat, parse_proc_stat, stat_line};

/// Resource figures of one process at sample time.
#[cfg(feature = "full")]
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcessSample {
    /// Executable basename.
    pub name: String,
    /// Cumulative user plus system CPU time since the process started.
    pub cpu_ns: u64,
    /// macOS physical footprint; Linux resident set size; Windows private
    /// working set.
    pub memory_bytes: u64,
}

/// Monotonic clock in nanoseconds: `CLOCK_UPTIME_RAW` on macOS,
/// `CLOCK_MONOTONIC` on Linux. Other platforms count from the first call in
/// this process.
#[cfg(feature = "full")]
pub fn monotonic_now_ns() -> u64 {
    imp::monotonic_now_ns()
}

/// Operating-system reads for one request.
#[cfg(feature = "full")]
pub struct Sampler {
    inner: imp::Sampler,
}

#[cfg(feature = "full")]
impl Sampler {
    /// Read what a request needs up front. On Linux this is one `/proc` scan.
    pub fn new() -> Self {
        Self { inner: imp::Sampler::new() }
    }

    /// The process tree under `root`, capped at
    /// [`MAX_PROCESSES_PER_TERMINAL`].
    pub fn tree(&self, root: u32) -> ProcessTree {
        walk_tree(root, MAX_PROCESSES_PER_TERMINAL, |pid| self.inner.children(pid))
    }

    /// The parent pid, when the process still exists.
    pub fn parent(&self, pid: u32) -> Option<u32> {
        self.inner.parent(pid)
    }

    /// Name, CPU time and memory, or `None` when the process is gone or the
    /// platform does not report it.
    pub fn sample(&self, pid: u32) -> Option<ProcessSample> {
        self.inner.sample(pid)
    }

    /// The process runs this daemon's own executable.
    pub fn runs_own_executable(&self, pid: u32) -> bool {
        self.inner.runs_own_executable(pid)
    }
}

/// Name, CPU time and memory of one process, reading only that process. A
/// periodic self-sample (the owner's memory guard) must not scan every
/// process: on Linux [`Sampler::new`] reads `/proc/<pid>/stat` of every
/// process on the machine (34,000 syscalls at one daemon start on a busy
/// builder).
#[cfg(feature = "full")]
pub fn sample_process(pid: u32) -> Option<ProcessSample> {
    imp::sample_process(pid)
}

/// What a process did besides CPU and memory, cumulative since it started (macOS `proc_pid_rusage`): its wakeups
/// (package idle exits plus interrupt wakeups: timers, polling, run-loop sources and watchers waking it) and the
/// bytes it wrote to disk (store writes, logs, caches). `cmux app perf doctor` reads it twice and reports the
/// per-second rates per process. `None` when the process is gone or on a platform that does not count these.
#[cfg(feature = "full")]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ProcessActivity {
    pub wakeups: u64,
    pub disk_written_bytes: u64,
}

/// [`ProcessActivity`] of one process, reading only that process.
#[cfg(feature = "full")]
pub fn process_activity(pid: u32) -> Option<ProcessActivity> {
    #[cfg(target_os = "macos")]
    {
        imp::activity(pid)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = pid;
        None
    }
}

/// The parent of one process, reading only that process: `None` when the
/// process is gone, or on a platform where this reads no process. The
/// daemon's accept loop asks it for the leader of a client's process
/// session (cmux-tui-core `diagnostics/terminal_seats.rs`), so it must not
/// scan the processes ([`Sampler::new`] does on Linux).
#[cfg(feature = "full")]
pub fn parent_process(pid: u32) -> Option<u32> {
    imp::parent_process(pid)
}

#[cfg(feature = "full")]
mod uid;
#[cfg(feature = "full")]
pub use uid::process_uid;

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
    let started = start_imp::process_start(pid);
    #[cfg(target_os = "macos")]
    let started = start_imp::process_start(pid);
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    let started = None::<u64>.filter(|_| pid != 0);
    started.map(ProcessStart)
}

#[cfg(target_os = "linux")]
mod start_imp {
    /// One process's parsed `/proc/<pid>/stat`, or None when it is gone.
    pub(super) fn read_stat(pid: u32) -> Option<super::ProcStat> {
        super::parse_proc_stat(&super::stat_line(format!("/proc/{pid}/stat")).ok()?)
    }

    pub(super) fn process_start(pid: u32) -> Option<u64> {
        read_stat(pid).map(|stat| stat.start_ticks)
    }
}

#[cfg(target_os = "macos")]
mod start_imp {
    /// The start of a process that `proc_pidinfo` answers for (one of this
    /// user). No other read is tried: a process that does not answer has no
    /// start here.
    pub(super) fn process_start(pid: u32) -> Option<u64> {
        let pid = libc::c_int::try_from(pid).ok()?;
        // SAFETY: proc_bsdinfo is plain old data; all-zero is valid.
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        let size = libc::c_int::try_from(size_of::<libc::proc_bsdinfo>()).ok()?;
        // SAFETY: `info` is a writable buffer of `size` bytes for this flavor.
        let written = unsafe {
            libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size)
        };
        (written == size).then(|| {
            info.pbi_start_tvsec.saturating_mul(1_000_000).saturating_add(info.pbi_start_tvusec)
        })
    }
}

#[cfg(feature = "full")]
impl Default for Sampler {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(all(target_os = "linux", feature = "full"))]
mod imp {
    use std::collections::HashMap;
    use std::path::PathBuf;

    use super::{ChildIndex, ProcStat, ProcessSample, parse_statm_resident_pages};

    pub(super) fn monotonic_now_ns() -> u64 {
        // SAFETY: timespec is plain old data; all-zero is valid.
        let mut now: libc::timespec = unsafe { std::mem::zeroed() };
        // SAFETY: `now` is a valid, writable timespec.
        if unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &raw mut now) } != 0 {
            return 0;
        }
        let secs = u64::try_from(now.tv_sec).unwrap_or(0);
        let nanos = u64::try_from(now.tv_nsec).unwrap_or(0);
        secs.saturating_mul(1_000_000_000).saturating_add(nanos)
    }

    pub(super) fn sample_process(pid: u32) -> Option<ProcessSample> {
        let stat = read_stat(pid)?;
        Sampler { stats: HashMap::from([(pid, stat)]), ..Sampler::empty() }.sample(pid)
    }

    pub(super) fn parent_process(pid: u32) -> Option<u32> {
        read_stat(pid).map(|stat| stat.ppid)
    }

    /// One process's parsed `/proc/<pid>/stat`, or None when it is gone.
    fn read_stat(pid: u32) -> Option<ProcStat> {
        super::start_imp::read_stat(pid)
    }

    pub(super) struct Sampler {
        stats: HashMap<u32, ProcStat>,
        children: ChildIndex,
        ticks_per_second: u64,
        page_size: u64,
    }

    impl Sampler {
        fn empty() -> Self {
            // SAFETY: sysconf has no preconditions.
            let ticks = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
            // SAFETY: sysconf has no preconditions.
            let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
            Self {
                stats: HashMap::new(),
                children: ChildIndex::from_ppid_map(&HashMap::new()),
                ticks_per_second: u64::try_from(ticks).ok().filter(|t| *t > 0).unwrap_or(100),
                page_size: u64::try_from(page).ok().filter(|p| *p > 0).unwrap_or(4096),
            }
        }

        pub(super) fn new() -> Self {
            let mut stats = HashMap::new();
            for entry in std::fs::read_dir("/proc").into_iter().flatten().flatten() {
                let Some(pid) = entry.file_name().to_str().and_then(|name| name.parse().ok())
                else {
                    continue;
                };
                // A process that exits during the scan has no stat file left.
                if let Some(stat) = read_stat(pid) {
                    stats.insert(pid, stat);
                }
            }
            let ppids = stats.iter().map(|(pid, stat)| (*pid, stat.ppid)).collect();
            // SAFETY: sysconf has no preconditions.
            let ticks = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
            // SAFETY: sysconf has no preconditions.
            let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
            Self {
                children: ChildIndex::from_ppid_map(&ppids),
                stats,
                ticks_per_second: u64::try_from(ticks).ok().filter(|t| *t > 0).unwrap_or(100),
                page_size: u64::try_from(page).ok().filter(|p| *p > 0).unwrap_or(4096),
            }
        }

        pub(super) fn children(&self, pid: u32) -> Vec<u32> {
            self.children.children(pid)
        }

        pub(super) fn parent(&self, pid: u32) -> Option<u32> {
            self.stats.get(&pid).map(|stat| stat.ppid)
        }

        pub(super) fn sample(&self, pid: u32) -> Option<ProcessSample> {
            let stat = self.stats.get(&pid)?;
            let statm = std::fs::read_to_string(format!("/proc/{pid}/statm")).ok()?;
            let pages = parse_statm_resident_pages(&statm)?;
            let cpu_ns =
                u128::from(stat.cpu_ticks) * 1_000_000_000 / u128::from(self.ticks_per_second);
            Some(ProcessSample {
                name: stat.name.clone(),
                cpu_ns: u64::try_from(cpu_ns).unwrap_or(u64::MAX),
                memory_bytes: pages.saturating_mul(self.page_size),
            })
        }

        pub(super) fn runs_own_executable(&self, pid: u32) -> bool {
            let exe = |path: String| -> Option<(PathBuf, Option<(u64, u64)>)> {
                use std::os::unix::fs::MetadataExt;
                let link = std::fs::read_link(&path).ok()?;
                // After an in-place upgrade the link reads "<path> (deleted)".
                let text = link.to_string_lossy();
                let link = PathBuf::from(text.strip_suffix(" (deleted)").unwrap_or(&text));
                let inode = std::fs::metadata(&path).ok().map(|meta| (meta.dev(), meta.ino()));
                Some((link, inode))
            };
            let (Some(own), Some(other)) =
                (exe("/proc/self/exe".to_string()), exe(format!("/proc/{pid}/exe")))
            else {
                return false;
            };
            if own.0 == other.0 || (own.1.is_some() && own.1 == other.1) {
                return true;
            }
            // A terminal host on the slim sibling (host_exe/linux.rs) runs this daemon's build too.
            crate::host_exe::linux_sibling_in_use().is_some_and(|sibling| other.0 == sibling)
        }
    }
}

#[cfg(all(target_os = "macos", feature = "full"))]
mod imp {
    /// Reads only `pid` already (no process scan here).
    pub(super) fn sample_process(pid: u32) -> Option<ProcessSample> {
        Sampler::new().sample(pid)
    }

    use std::os::raw::{c_int, c_void};

    use super::{ProcessSample, executable_basename};

    /// `struct rusage_info_v4` from `<sys/resource.h>`.
    #[repr(C)]
    struct RusageInfoV4 {
        uuid: [u8; 16],
        user_time: u64,
        system_time: u64,
        pkg_idle_wkups: u64,
        interrupt_wkups: u64,
        pageins: u64,
        wired_size: u64,
        resident_size: u64,
        phys_footprint: u64,
        /// proc_start_abstime through runnable_time: 27 more `uint64_t`.
        rest: [u64; 27],
    }

    #[repr(C)]
    #[derive(Default)]
    struct Timebase {
        numer: u32,
        denom: u32,
    }

    const RUSAGE_INFO_V4: c_int = 4;
    const CLOCK_UPTIME_RAW: u32 = 8;

    unsafe extern "C" {
        fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *mut c_void) -> c_int;
        fn proc_name(pid: c_int, buffer: *mut c_void, size: u32) -> c_int;
        fn mach_timebase_info(info: *mut Timebase) -> c_int;
        fn clock_gettime_nsec_np(clock: u32) -> u64;
    }

    pub(super) fn monotonic_now_ns() -> u64 {
        // SAFETY: CLOCK_UPTIME_RAW is a valid clock id; the call has no
        // other preconditions and returns 0 on failure.
        unsafe { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    }

    pub(super) struct Sampler {
        timebase: Timebase,
        own_path: Option<String>,
        /// The verified copy terminal hosts run from (host_exe.rs, cx-0tgl LF).
        host_copy: Option<String>,
    }

    impl Sampler {
        pub(super) fn new() -> Self {
            let mut timebase = Timebase::default();
            // SAFETY: `timebase` is a valid, writable mach_timebase_info_data_t.
            if unsafe { mach_timebase_info(&raw mut timebase) } != 0 || timebase.denom == 0 {
                timebase = Timebase { numer: 1, denom: 1 };
            }
            let host_copy = crate::host_exe::terminal_host_executable()
                .ok()
                .and_then(|path| std::fs::canonicalize(path).ok())
                .map(|path| path.to_string_lossy().into_owned());
            Self { timebase, own_path: pid_path(std::process::id()), host_copy }
        }

        pub(super) fn children(&self, pid: u32) -> Vec<u32> {
            let Ok(pid) = libc::pid_t::try_from(pid) else {
                return Vec::new();
            };
            // SAFETY: a null buffer asks libproc for the child count only.
            let count = unsafe { libc::proc_listchildpids(pid, std::ptr::null_mut(), 0) };
            let Ok(count) = usize::try_from(count) else {
                return Vec::new();
            };
            if count == 0 {
                return Vec::new();
            }
            // Room for children forked between the two calls.
            let mut children = vec![0 as libc::pid_t; count + 16];
            let Ok(bytes) =
                c_int::try_from(children.len().saturating_mul(size_of::<libc::pid_t>()))
            else {
                return Vec::new();
            };
            // SAFETY: `children` owns a writable buffer of exactly `bytes` bytes.
            let written =
                unsafe { libc::proc_listchildpids(pid, children.as_mut_ptr().cast(), bytes) };
            let Ok(written) = usize::try_from(written) else {
                return Vec::new();
            };
            children.truncate(written.min(children.len()));
            let mut children: Vec<u32> = children
                .into_iter()
                .filter(|child| *child > 0)
                .filter_map(|child| u32::try_from(child).ok())
                .collect();
            children.sort_unstable();
            children
        }

        pub(super) fn parent(&self, pid: u32) -> Option<u32> {
            parent_process(pid)
        }

        pub(super) fn sample(&self, pid: u32) -> Option<ProcessSample> {
            let raw_pid = c_int::try_from(pid).ok()?;
            let mut usage = std::mem::MaybeUninit::<RusageInfoV4>::zeroed();
            // SAFETY: `usage` is a writable buffer of sizeof(rusage_info_v4)
            // bytes, the size the V4 flavor writes.
            if unsafe { proc_pid_rusage(raw_pid, RUSAGE_INFO_V4, usage.as_mut_ptr().cast()) } != 0 {
                return None;
            }
            // SAFETY: zero-initialized and then filled by the kernel; every
            // field is a plain integer.
            let usage = unsafe { usage.assume_init() };
            // CPU times are Mach absolute units (ticks on Apple silicon).
            let ticks = u128::from(usage.user_time) + u128::from(usage.system_time);
            let cpu_ns =
                ticks * u128::from(self.timebase.numer) / u128::from(self.timebase.denom.max(1));
            let name = pid_path(pid)
                .map(|path| executable_basename(&path).to_string())
                .filter(|name| !name.is_empty())
                .or_else(|| short_name(raw_pid))
                .unwrap_or_default();
            Some(ProcessSample {
                name,
                cpu_ns: u64::try_from(cpu_ns).unwrap_or(u64::MAX),
                memory_bytes: usage.phys_footprint,
            })
        }

        pub(super) fn runs_own_executable(&self, pid: u32) -> bool {
            let path = pid_path(pid);
            path.is_some() && (path == self.own_path || path == self.host_copy)
        }
    }

    pub(super) fn parent_process(pid: u32) -> Option<u32> {
        let pid = c_int::try_from(pid).ok()?;
        // SAFETY: proc_bsdinfo is plain old data; all-zero is valid.
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        let size = c_int::try_from(size_of::<libc::proc_bsdinfo>()).ok()?;
        // SAFETY: `info` is a writable buffer of `size` bytes for this flavor.
        let written = unsafe {
            libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size)
        };
        if written == size {
            return Some(info.pbi_ppid);
        }
        // A login(1) PTY child runs setuid root, which proc_pidinfo does
        // not answer for; the process table does.
        let pid = u32::try_from(pid).ok()?;
        crate::kinfo_proc::KinfoProc::read(pid).map(|process| process.parent())
    }

    fn pid_path(pid: u32) -> Option<String> {
        let pid = c_int::try_from(pid).ok()?;
        let mut path = [0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
        // SAFETY: proc_pidpath writes at most `path.len()` bytes and returns
        // the written byte count (0 or less on failure).
        let written =
            unsafe { libc::proc_pidpath(pid, path.as_mut_ptr().cast(), path.len() as u32) };
        let written = usize::try_from(written).ok().filter(|n| *n > 0)?;
        let path = std::str::from_utf8(&path[..written.min(path.len())]).ok()?;
        (!path.is_empty()).then(|| path.to_string())
    }

    fn short_name(pid: c_int) -> Option<String> {
        let mut name = [0u8; 256];
        // SAFETY: proc_name writes at most `name.len()` bytes and returns the
        // written byte count (0 or less on failure).
        let written = unsafe { proc_name(pid, name.as_mut_ptr().cast(), name.len() as u32) };
        let written = usize::try_from(written).ok().filter(|n| *n > 0)?;
        let name = std::str::from_utf8(&name[..written.min(name.len())]).ok()?;
        let name = name.trim_end_matches('\0');
        (!name.is_empty()).then(|| name.to_string())
    }

    /// `ri_diskio_byteswritten`: the tenth `uint64_t` after `ri_phys_footprint`.
    const DISKIO_BYTES_WRITTEN: usize = 9;

    pub(super) fn activity(pid: u32) -> Option<super::ProcessActivity> {
        let raw_pid = c_int::try_from(pid).ok()?;
        let mut usage = std::mem::MaybeUninit::<RusageInfoV4>::zeroed();
        // SAFETY: `usage` is a writable buffer of sizeof(rusage_info_v4) bytes, the size the V4 flavor writes.
        if unsafe { proc_pid_rusage(raw_pid, RUSAGE_INFO_V4, usage.as_mut_ptr().cast()) } != 0 {
            return None;
        }
        // SAFETY: zero-initialized and then filled by the kernel; every field is a plain integer.
        let usage = unsafe { usage.assume_init() };
        Some(super::ProcessActivity {
            wakeups: usage.pkg_idle_wkups.saturating_add(usage.interrupt_wkups),
            disk_written_bytes: usage.rest[DISKIO_BYTES_WRITTEN],
        })
    }
}

#[cfg(all(windows, feature = "full"))]
#[path = "process_resources/windows.rs"]
mod imp;

#[cfg(all(not(any(target_os = "linux", target_os = "macos", windows)), feature = "full"))]
#[path = "process_resources/fallback.rs"]
mod imp;

/// Whether this platform reads process trees for `terminal-resources`.
#[cfg(feature = "full")]
pub const fn reads_process_trees() -> bool {
    cfg!(any(target_os = "linux", target_os = "macos", windows))
}

#[cfg(test)]
mod stat_line_tests;

#[cfg(all(test, feature = "full", target_os = "macos"))]
mod activity_tests {
    use super::process_activity;

    #[test]
    fn this_process_has_activity_and_a_gone_pid_has_none() {
        // A fresh process may have no wakeups yet; it has a reading.
        assert!(process_activity(std::process::id()).is_some());
        assert!(process_activity(u32::MAX).is_none());
    }
}

#[cfg(all(test, any(target_os = "linux", target_os = "macos")))]
mod process_start_tests {
    use super::*;

    #[test]
    fn current_process_has_a_start_time() {
        assert!(process_start(std::process::id()).is_some());
    }
}
