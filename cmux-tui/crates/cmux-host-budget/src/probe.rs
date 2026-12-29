//! The real host's readings. The parsers of Linux's
//! `/proc` files, the perf-level fold and the macOS tick, thermal and HID folds are
//! plain functions, so every platform tests them (`probe_tests.rs`).
//!
//! RFD 0072's signals beyond the budget's: CPU busy (two readings, the delta since
//! the last sample), thermal pressure, HID idle and timer lateness. Power (AC,
//! battery, lid) is not read here: acpmux's `host_power` already reads it, so
//! [`Sample::on_ac`] and [`Sample::battery_percent`] are for its caller to fill.
//!
//! Core count, settled from code: `performance_cores` sums every perf level not
//! named `Efficiency`. RFD 0072's run A read `hw.perflevel0.physicalcpu` alone, which
//! is 5 on a 15-CPU M5 Pro (level 0 is its 5 Super cores; level 1, Performance, has
//! 10). The budget's 15 is the sum, so the two readings agree.

use super::{Probe, Sample};

/// The real host's readings. Blocking: run it on a blocking thread (off the async runtime).
pub struct HostProbe;

impl Probe for HostProbe {
    fn sample(&self) -> Sample {
        let logical_cpus = std::thread::available_parallelism()
            .map_or(1, |n| u32::try_from(n.get()).unwrap_or(u32::MAX));
        let mut sample = platform::sample(logical_cpus);
        if let Some(l) = crate::lateness::global_stats() {
            sample.lateness_p50_ms = Some(l.p50_ms);
            sample.lateness_p95_ms = Some(l.p95_ms);
            sample.lateness_over_5ms_share = Some(l.share_over_5ms);
        }
        sample
    }
}

/// The performance cores from macOS's perf levels (`hw.perflevelN.name`,
/// `hw.perflevelN.physicalcpu`): every level not named `Efficiency`. M1 to M4
/// name theirs Performance and Efficiency; the M5 names its fastest Super, and
/// an M5 Pro's second level is Performance (full cores, not efficiency ones).
pub fn performance_cores(levels: &[(String, u32)]) -> Option<u32> {
    let n: u32 = levels.iter().filter(|(name, _)| name != "Efficiency").map(|(_, n)| n).sum();
    (n > 0).then_some(n)
}

/// `/proc/loadavg`: the first field.
pub fn parse_loadavg(text: &str) -> Option<f64> {
    text.split_whitespace().next()?.parse().ok()
}

/// `/proc/pressure/memory`: `some avg10=1.23 avg60=... total=...` → 1.23.
pub fn parse_psi_some_avg10(text: &str) -> Option<f64> {
    let line = text.lines().find(|l| l.starts_with("some "))?;
    line.split_whitespace().find_map(|w| w.strip_prefix("avg10=")?.parse().ok())
}

#[inline]
fn parse_meminfo_kb_f64(rest: &str) -> Option<f64> {
    rest.trim().trim_end_matches("kB").trim().parse::<f64>().ok()
}

#[inline]
fn parse_meminfo_kb_u64(rest: &str) -> Option<u64> {
    rest.trim().trim_end_matches("kB").trim().parse::<u64>().ok()
}

/// `/proc/meminfo`: MemAvailable / MemTotal (single-pass with early exit).
pub fn parse_meminfo_available(text: &str) -> Option<f64> {
    let mut total: Option<f64> = None;
    let mut avail: Option<f64> = None;
    for l in text.lines() {
        if total.is_none()
            && let Some(rest) = l.strip_prefix("MemTotal:")
        {
            total = parse_meminfo_kb_f64(rest);
        } else if avail.is_none()
            && let Some(rest) = l.strip_prefix("MemAvailable:")
        {
            avail = parse_meminfo_kb_f64(rest);
        }
        if total.is_some() && avail.is_some() {
            break;
        }
    }
    let total = total.filter(|t| *t > 0.0)?;
    Some(avail? / total)
}

/// Single-pass parse of both `available_ram_fraction` and `swap_used_bytes` from one `/proc/meminfo` read.
#[cfg(any(target_os = "linux", test))]
pub(crate) fn parse_meminfo_ram_and_swap(text: &str) -> (Option<f64>, Option<u64>) {
    let mut mem_total: Option<f64> = None;
    let mut mem_avail: Option<f64> = None;
    let mut swap_total: Option<u64> = None;
    let mut swap_free: Option<u64> = None;
    for l in text.lines() {
        let first = l.as_bytes().first().copied();
        if first == Some(b'M') {
            if mem_total.is_none()
                && let Some(rest) = l.strip_prefix("MemTotal:")
            {
                mem_total = parse_meminfo_kb_f64(rest);
            } else if mem_avail.is_none()
                && let Some(rest) = l.strip_prefix("MemAvailable:")
            {
                mem_avail = parse_meminfo_kb_f64(rest);
            }
        } else if first == Some(b'S') {
            if swap_total.is_none()
                && let Some(rest) = l.strip_prefix("SwapTotal:")
            {
                swap_total = parse_meminfo_kb_u64(rest);
            } else if swap_free.is_none()
                && let Some(rest) = l.strip_prefix("SwapFree:")
            {
                swap_free = parse_meminfo_kb_u64(rest);
            }
        }
        if mem_total.is_some() && mem_avail.is_some() && swap_total.is_some() && swap_free.is_some()
        {
            break;
        }
    }
    let avail = mem_total.filter(|t| *t > 0.0).and_then(|t| mem_avail.map(|a| a / t));
    let swap = swap_total.zip(swap_free).map(|(t, f)| t.saturating_sub(f).saturating_mul(1024));
    (avail, swap)
}

/// `/proc/vmstat`: pages swapped out since boot (`pswpout`).
pub fn parse_vmstat_pswpout(text: &str) -> Option<u64> {
    text.lines().find_map(|l| l.strip_prefix("pswpout ")?.trim().parse().ok())
}

/// Any `/proc/pressure/*` file: the `avg60` of its `some` or `full` line.
pub fn parse_psi_avg60(text: &str, line: &str) -> Option<f64> {
    let found = text.lines().find(|l| l.split_whitespace().next() == Some(line))?;
    found.split_whitespace().find_map(|w| w.strip_prefix("avg60=")?.parse().ok())
}

/// `/proc/vmstat`: processes the OOM killer killed since boot (`oom_kill`).
pub fn parse_vmstat_oom_kill(text: &str) -> Option<u64> {
    text.lines().find_map(|l| l.strip_prefix("oom_kill ")?.trim().parse().ok())
}

/// `/proc/vmstat`'s reclaim counters since boot: the memory stall the kernel counts even with
/// PSI off (Freestyle guests boot with `CONFIG_PSI_DEFAULT_DISABLED`, cmuxterm-hq RFD 0133 and
/// RFD 0182 B1). A task that has to free memory before it can allocate is an `allocstall_*`;
/// the pages it scans doing so are `pgscan_direct`; a page read back soon after it was evicted
/// is a `workingset_refault_*` (thrashing: with no swap, the binaries' own pages).
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Reclaim {
    /// Allocations that stalled on direct reclaim (every `allocstall_*` zone).
    pub alloc_stalls: u64,
    /// Pages scanned by direct reclaim (`pgscan_direct`).
    pub direct_scanned: u64,
    /// Evicted pages read back (`workingset_refault_anon` + `_file`, or the older `workingset_refault`).
    pub refaults: u64,
}

/// [`Reclaim`] from `/proc/vmstat`; none when the file has no `allocstall` line.
pub fn parse_vmstat_reclaim(text: &str) -> Option<Reclaim> {
    let mut r = Reclaim::default();
    let mut seen = false;
    for line in text.lines() {
        let Some(&first) = line.as_bytes().first() else { continue };
        match first {
            b'a' => {
                if let Some((key, value)) = line.split_once(' ')
                    && key.starts_with("allocstall")
                    && let Ok(n) = value.trim().parse::<u64>()
                {
                    r.alloc_stalls = r.alloc_stalls.saturating_add(n);
                    seen = true;
                }
            }
            b'p' => {
                if let Some(value) = line.strip_prefix("pgscan_direct ")
                    && let Ok(n) = value.trim().parse::<u64>()
                {
                    r.direct_scanned = n;
                }
            }
            b'w' => {
                if let Some((key, value)) = line.split_once(' ')
                    && matches!(
                        key,
                        "workingset_refault"
                            | "workingset_refault_anon"
                            | "workingset_refault_file"
                    )
                    && let Ok(n) = value.trim().parse::<u64>()
                {
                    r.refaults = r.refaults.saturating_add(n);
                }
            }
            _ => {}
        }
    }
    seen.then_some(r)
}

/// `/proc/meminfo`: (SwapTotal - SwapFree) / SwapTotal; none without swap (single-pass).
pub fn parse_meminfo_swap_used(text: &str) -> Option<f64> {
    let mut total: Option<f64> = None;
    let mut free: Option<f64> = None;
    for l in text.lines() {
        if total.is_none()
            && let Some(rest) = l.strip_prefix("SwapTotal:")
        {
            total = parse_meminfo_kb_f64(rest);
        } else if free.is_none()
            && let Some(rest) = l.strip_prefix("SwapFree:")
        {
            free = parse_meminfo_kb_f64(rest);
        }
        if total.is_some() && free.is_some() {
            break;
        }
    }
    let total = total.filter(|t| *t > 0.0)?;
    Some(((total - free?) / total).clamp(0.0, 1.0))
}

/// `/proc/meminfo`: swap in use, SwapTotal - SwapFree, in bytes; none when either is missing (single-pass).
pub fn parse_meminfo_swap_used_bytes(text: &str) -> Option<u64> {
    let mut total: Option<u64> = None;
    let mut free: Option<u64> = None;
    for l in text.lines() {
        if total.is_none()
            && let Some(rest) = l.strip_prefix("SwapTotal:")
        {
            total = parse_meminfo_kb_u64(rest);
        } else if free.is_none()
            && let Some(rest) = l.strip_prefix("SwapFree:")
        {
            free = parse_meminfo_kb_u64(rest);
        }
        if total.is_some() && free.is_some() {
            break;
        }
    }
    Some(total?.saturating_sub(free?).saturating_mul(1024))
}

/// `/proc/stat`'s aggregate `cpu` line as (all jiffies, idle jiffies). Idle counts
/// `idle` and `iowait`; `guest` and `guest_nice` are already inside `user` and `nice`.
pub fn parse_proc_stat_cpu(text: &str) -> Option<(u64, u64)> {
    let line = text.lines().find(|l| l.split_whitespace().next() == Some("cpu"))?;
    let mut total = 0u64;
    let mut idle = 0u64;
    let mut count = 0usize;
    for w in line.split_whitespace().skip(1) {
        let Ok(v) = w.parse::<u64>() else { break };
        if count < 8 {
            total = total.saturating_add(v);
        }
        if count == 3 || count == 4 {
            idle = idle.saturating_add(v);
        }
        count = count.saturating_add(1);
        if count >= 8 {
            break;
        }
    }
    (count >= 4).then_some((total, idle))
}

/// The share of all CPUs busy between two [`parse_proc_stat_cpu`] readings (0..1).
pub fn cpu_busy(before: (u64, u64), after: (u64, u64)) -> Option<f64> {
    let total = after.0.checked_sub(before.0).filter(|t| *t > 0)?;
    let idle = after.1.saturating_sub(before.1).min(total);
    Some(total.saturating_sub(idle) as f64 / total as f64)
}

/// macOS `host_cpu_load_info` ticks as `[user, system, idle, nice]`: the share busy
/// between two readings (0..1). The counters are 32-bit and wrap, so the
/// differences wrap too. None when no tick passed.
#[cfg(any(target_os = "macos", test))]
pub fn cpu_busy_ticks(before: [u32; 4], after: [u32; 4]) -> Option<f64> {
    let [b0, b1, b2, b3] = before;
    let [a0, a1, a2, a3] = after;
    let d0 = u64::from(a0.wrapping_sub(b0));
    let d1 = u64::from(a1.wrapping_sub(b1));
    let idle = u64::from(a2.wrapping_sub(b2));
    let d3 = u64::from(a3.wrapping_sub(b3));
    let total = d0.saturating_add(d1).saturating_add(idle).saturating_add(d3);
    (total > 0).then(|| total.saturating_sub(idle) as f64 / total as f64)
}

/// The word for macOS's `com.apple.system.thermalpressurelevel` state
/// (`OSThermalNotification.h`): 0 nominal, 1 moderate, 2 heavy, 3 trapping,
/// 4 sleeping, else unknown.
pub fn thermal_pressure_word(level: u32) -> &'static str {
    match level {
        0 => "nominal",
        1 => "moderate",
        2 => "heavy",
        3 => "trapping",
        4 => "sleeping",
        _ => "unknown",
    }
}

/// `/sys/class/thermal/thermal_zone*/temp` files' text (millidegrees C): the
/// hottest zone in degrees. A zone reading 0 or under, or over 200 C, is a sensor
/// that says nothing and is left out.
pub fn parse_thermal_millic_max<'a>(temps: impl IntoIterator<Item = &'a str>) -> Option<f64> {
    temps
        .into_iter()
        .filter_map(|t| t.trim().parse::<i64>().ok())
        .filter(|m| (1..=200_000).contains(m))
        .max()
        .map(|m| m as f64 / 1000.0)
}

/// IORegistry's `HIDIdleTime` (nanoseconds) as seconds; a negative one is none.
#[cfg(any(target_os = "macos", test))]
pub fn hid_idle_seconds(nanos: i64) -> Option<f64> {
    (nanos >= 0).then(|| nanos as f64 / 1e9)
}

/// Seconds since the owner's last keyboard or pointer input on this machine, read now
/// (macOS `HIDIdleTime`). None where it cannot be read (not macOS, or IOKit refused): a caller
/// that gates on the owner being away treats None as not away.
pub fn owner_idle_seconds() -> Option<f64> {
    #[cfg(target_os = "macos")]
    {
        platform::hid_idle()
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}

#[cfg(test)]
#[path = "probe_tests.rs"]
mod tests;

#[cfg(target_os = "macos")]
mod platform {
    use super::Sample;
    use std::ffi::{CStr, CString};

    pub(super) fn sample(logical_cpus: u32) -> Sample {
        // The core counts never change while the daemon runs.
        static CORES: std::sync::OnceLock<(Option<u32>, Option<u32>)> = std::sync::OnceLock::new();
        let (performance_cores, physical_cores) =
            *CORES.get_or_init(|| (perf_level_cores(), count(c"hw.physicalcpu")));
        Sample {
            performance_cores,
            physical_cores,
            logical_cpus,
            vm_pressure_level: count(c"kern.memorystatus_vm_pressure_level"),
            psi_some_avg10: None,
            // The "System-wide memory free percentage" memory_pressure prints.
            available_ram_fraction: sysctl_i32(c"kern.memorystatus_level")
                .map(|p| f64::from(p) / 100.0),
            swapout_bytes: swapout_bytes(),
            swap_used_bytes: swap_used_bytes(),
            cpu_busy: cpu_busy_since_last(),
            thermal_pressure_level: thermal_level(),
            hid_idle_seconds: hid_idle(),
            ..Sample::default()
        }
    }

    /// The host's mach port, one send right for the daemon's life.
    fn host_port() -> libc::mach_port_t {
        static HOST: std::sync::OnceLock<libc::mach_port_t> = std::sync::OnceLock::new();
        // SAFETY: no arguments; returns this host's name port.
        #[allow(deprecated)]
        *HOST.get_or_init(|| unsafe { libc::mach_host_self() })
    }

    /// The CPUs' busy share since the last call (`host_statistics64` HOST_CPU_LOAD_INFO,
    /// two readings); none on the first.
    fn cpu_busy_since_last() -> Option<f64> {
        static LAST: std::sync::Mutex<Option<[u32; 4]>> = std::sync::Mutex::new(None);
        // SAFETY: an all-zero host_cpu_load_info is a valid value of this plain C struct.
        let mut info: libc::host_cpu_load_info = unsafe { std::mem::zeroed() };
        let mut count = libc::HOST_CPU_LOAD_INFO_COUNT;
        // SAFETY: `info` is HOST_CPU_LOAD_INFO_COUNT integers of writable storage, as `count` says.
        let rc = unsafe {
            libc::host_statistics64(
                host_port(),
                libc::HOST_CPU_LOAD_INFO,
                (&raw mut info).cast(),
                &raw mut count,
            )
        };
        if rc != libc::KERN_SUCCESS {
            return None;
        }
        let now = info.cpu_ticks;
        let mut last = LAST.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let busy = last.and_then(|before| super::cpu_busy_ticks(before, now));
        *last = Some(now);
        busy
    }

    unsafe extern "C" {
        fn notify_register_check(name: *const libc::c_char, token: *mut libc::c_int) -> u32;
        fn notify_get_state(token: libc::c_int, state: *mut u64) -> u32;
    }

    /// `com.apple.system.thermalpressurelevel`'s state ([`super::thermal_pressure_word`]).
    fn thermal_level() -> Option<u32> {
        static TOKEN: std::sync::OnceLock<Option<libc::c_int>> = std::sync::OnceLock::new();
        let token = (*TOKEN.get_or_init(|| {
            let mut token: libc::c_int = 0;
            // SAFETY: a NUL-terminated name and a valid out pointer.
            let rc = unsafe {
                notify_register_check(
                    c"com.apple.system.thermalpressurelevel".as_ptr(),
                    &raw mut token,
                )
            };
            (rc == 0).then_some(token)
        }))?;
        let mut state: u64 = 0;
        // SAFETY: a token from notify_register_check and a valid out pointer.
        let rc = unsafe { notify_get_state(token, &raw mut state) };
        (rc == 0).then(|| u32::try_from(state).ok()).flatten()
    }

    mod iokit {
        use std::ffi::c_void;
        #[link(name = "IOKit", kind = "framework")]
        unsafe extern "C" {
            pub fn IOServiceMatching(name: *const libc::c_char) -> *mut c_void;
            pub fn IOServiceGetMatchingService(main_port: u32, matching: *mut c_void) -> u32;
            pub fn IORegistryEntryCreateCFProperty(
                entry: u32,
                key: *const c_void,
                allocator: *const c_void,
                options: u32,
            ) -> *const c_void;
            pub fn IOObjectRelease(object: u32) -> i32;
        }
        #[link(name = "CoreFoundation", kind = "framework")]
        unsafe extern "C" {
            pub fn CFStringCreateWithCString(
                allocator: *const c_void,
                c_str: *const libc::c_char,
                encoding: u32,
            ) -> *const c_void;
            pub fn CFGetTypeID(cf: *const c_void) -> usize;
            pub fn CFNumberGetTypeID() -> usize;
            pub fn CFNumberGetValue(number: *const c_void, kind: i32, out: *mut c_void) -> u8;
            pub fn CFRelease(cf: *const c_void);
        }
    }

    /// Seconds since the last keyboard or pointer input: `HIDIdleTime` (nanoseconds) of
    /// the IORegistry's `IOHIDSystem`.
    pub(super) fn hid_idle() -> Option<f64> {
        const UTF8: u32 = 0x0800_0100;
        const SINT64: i32 = 4;
        // SAFETY: IOKit and CoreFoundation calls with NUL-terminated names and valid out
        // pointers; every object created is released, and the matching dictionary is
        // consumed by IOServiceGetMatchingService.
        unsafe {
            let matching = iokit::IOServiceMatching(c"IOHIDSystem".as_ptr());
            if matching.is_null() {
                return None;
            }
            let entry = iokit::IOServiceGetMatchingService(0, matching);
            if entry == 0 {
                return None;
            }
            let key =
                iokit::CFStringCreateWithCString(std::ptr::null(), c"HIDIdleTime".as_ptr(), UTF8);
            let mut nanos: i64 = -1;
            if !key.is_null() {
                let value = iokit::IORegistryEntryCreateCFProperty(entry, key, std::ptr::null(), 0);
                if !value.is_null() {
                    if iokit::CFGetTypeID(value) == iokit::CFNumberGetTypeID() {
                        let ok = iokit::CFNumberGetValue(value, SINT64, (&raw mut nanos).cast());
                        if ok == 0 {
                            nanos = -1;
                        }
                    }
                    iokit::CFRelease(value);
                }
                iokit::CFRelease(key);
            }
            iokit::IOObjectRelease(entry);
            super::hid_idle_seconds(nanos)
        }
    }

    fn count(name: &CStr) -> Option<u32> {
        sysctl_i32(name).and_then(|n| u32::try_from(n).ok()).filter(|n| *n > 0)
    }

    /// [`super::performance_cores`] of this Mac's perf levels.
    fn perf_level_cores() -> Option<u32> {
        let levels = count(c"hw.nperflevels")?;
        let mut found = Vec::new();
        for i in 0..levels.min(8) {
            let name = CString::new(format!("hw.perflevel{i}.name")).ok()?;
            let cores = CString::new(format!("hw.perflevel{i}.physicalcpu")).ok()?;
            found.push((sysctl_string(&name)?, count(&cores)?));
        }
        super::performance_cores(&found)
    }

    fn sysctl_i32(name: &CStr) -> Option<i32> {
        let mut value: libc::c_int = 0;
        let mut size = size_of::<libc::c_int>();
        // SAFETY: the name is NUL-terminated and `value`/`size` describe valid storage.
        let ok = unsafe {
            libc::sysctlbyname(
                name.as_ptr(),
                (&raw mut value).cast(),
                &raw mut size,
                std::ptr::null_mut(),
                0,
            )
        } == 0;
        ok.then_some(value)
    }

    fn sysctl_string(name: &CStr) -> Option<String> {
        let mut buf = [0u8; 64];
        let mut size = buf.len();
        // SAFETY: the name is NUL-terminated and `buf`/`size` describe valid storage; the
        // kernel writes at most `size` bytes and sets `size` to what it wrote.
        let ok = unsafe {
            libc::sysctlbyname(
                name.as_ptr(),
                buf.as_mut_ptr().cast(),
                &raw mut size,
                std::ptr::null_mut(),
                0,
            )
        } == 0;
        let bytes = buf.get(..size.min(buf.len())).filter(|_| ok)?;
        let end = bytes.iter().position(|b| *b == 0).unwrap_or(bytes.len());
        Some(String::from_utf8_lossy(bytes.get(..end).unwrap_or(bytes)).into_owned())
    }

    /// `vm.swapusage`'s used bytes.
    fn swap_used_bytes() -> Option<u64> {
        // SAFETY: an all-zero xsw_usage is a valid value of this plain C struct.
        let mut usage: libc::xsw_usage = unsafe { std::mem::zeroed() };
        let mut size = size_of::<libc::xsw_usage>();
        // SAFETY: the name is NUL-terminated and `usage`/`size` describe valid storage.
        let ok = unsafe {
            libc::sysctlbyname(
                c"vm.swapusage".as_ptr(),
                (&raw mut usage).cast(),
                &raw mut size,
                std::ptr::null_mut(),
                0,
            )
        } == 0;
        (ok && size == size_of::<libc::xsw_usage>()).then_some(usage.xsu_used)
    }

    /// `vm_stat`'s Swapouts (pages) in bytes.
    fn swapout_bytes() -> Option<u64> {
        // One send right for the daemon's life, not one per sample.
        static HOST: std::sync::OnceLock<libc::mach_port_t> = std::sync::OnceLock::new();
        // SAFETY: no arguments; returns this host's name port.
        #[allow(deprecated)]
        let host = *HOST.get_or_init(|| unsafe { libc::mach_host_self() });
        // SAFETY: an all-zero vm_statistics64 is a valid value of this plain C struct.
        let mut stats: libc::vm_statistics64 = unsafe { std::mem::zeroed() };
        let mut count = libc::HOST_VM_INFO64_COUNT;
        // SAFETY: `stats` is HOST_VM_INFO64_COUNT integers of writable storage, as `count` says.
        let rc = unsafe {
            libc::host_statistics64(
                host,
                libc::HOST_VM_INFO64,
                (&raw mut stats).cast(),
                &raw mut count,
            )
        };
        // SAFETY: sysconf has no preconditions.
        let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
        (rc == libc::KERN_SUCCESS && page > 0).then(|| stats.swapouts.saturating_mul(page as u64))
    }
}

#[cfg(target_os = "linux")]
mod platform {
    use super::Sample;
    use std::io::Read as _;

    /// Reads a small `/proc` or `/sys` file into a stack buffer with a single `read()`
    /// syscall (avoiding `std::fs::read_to_string`'s `statx` + 32B-doubling growth loop on
    /// `st_size == 0` virtual files). Falls back to full read only if `buf` filled completely.
    fn read_small_proc<const N: usize, T>(
        path: &str,
        buf: &mut [u8; N],
        parse: impl FnOnce(&str) -> Option<T>,
    ) -> Option<T> {
        let mut file = std::fs::File::open(path).ok()?;
        let n = file.read(buf).ok()?;
        if n < N {
            let text = std::str::from_utf8(buf.get(..n)?).ok()?;
            return parse(text);
        }
        let mut rest = Vec::with_capacity(N * 2);
        rest.extend_from_slice(buf);
        file.read_to_end(&mut rest).ok()?;
        let text = std::str::from_utf8(&rest).ok()?;
        parse(text)
    }

    /// Reads the first line of `/proc/stat` into a 512-byte stack buffer (avoids reading
    /// 15-30 KB of per-CPU and interrupt lines on multi-core hosts).
    fn read_proc_stat_head() -> Option<(u64, u64)> {
        let mut file = std::fs::File::open("/proc/stat").ok()?;
        let mut buf = [0u8; 512];
        let n = file.read(&mut buf).ok()?;
        if let Some(slice) = buf.get(..n)
            && slice.contains(&b'\n')
            && let Ok(text) = std::str::from_utf8(slice)
            && let Some(parsed) = super::parse_proc_stat_cpu(text)
        {
            return Some(parsed);
        }
        let mut full = Vec::with_capacity(4096);
        if let Some(slice) = buf.get(..n) {
            full.extend_from_slice(slice);
        }
        file.read_to_end(&mut full).ok()?;
        let text = std::str::from_utf8(&full).ok()?;
        super::parse_proc_stat_cpu(text)
    }

    /// Reads `/proc/vmstat` into a pre-sized buffer (typically 12-18 KB) in 1-2 `read()` calls.
    pub(crate) fn read_proc_into(path: &str, buf: &mut Vec<u8>) -> Option<()> {
        let mut file = std::fs::File::open(path).ok()?;
        buf.clear();
        let cap = buf.capacity().max(24 * 1024);
        if buf.capacity() < cap {
            buf.reserve(cap - buf.capacity());
        }
        file.read_to_end(buf).ok()?;
        Some(())
    }

    pub(super) fn sample(logical_cpus: u32) -> Sample {
        // Page size never changes while the process runs.
        static PAGE_SIZE: std::sync::OnceLock<i64> = std::sync::OnceLock::new();
        // SAFETY: sysconf has no preconditions.
        let page = *PAGE_SIZE.get_or_init(|| unsafe { libc::sysconf(libc::_SC_PAGESIZE) });

        let mut vmstat_buf = Vec::with_capacity(24 * 1024);
        let swapout_bytes = read_proc_into("/proc/vmstat", &mut vmstat_buf)
            .and_then(|()| std::str::from_utf8(&vmstat_buf).ok())
            .and_then(super::parse_vmstat_pswpout)
            .filter(|_| page > 0)
            .map(|pages| pages.saturating_mul(page as u64));

        let mut psi_buf = [0u8; 512];
        let psi_some_avg10 =
            read_small_proc("/proc/pressure/memory", &mut psi_buf, super::parse_psi_some_avg10);

        // Single open+read+parse of `/proc/meminfo` for both RAM and swap readings.
        let mut mem_buf = [0u8; 4096];
        let (available_ram_fraction, swap_used_bytes) =
            read_small_proc("/proc/meminfo", &mut mem_buf, |s| {
                Some(super::parse_meminfo_ram_and_swap(s))
            })
            .unwrap_or((None, None));

        Sample {
            performance_cores: None,
            physical_cores: None,
            logical_cpus,
            vm_pressure_level: None,
            psi_some_avg10,
            available_ram_fraction,
            swapout_bytes,
            swap_used_bytes,
            cpu_busy: read_proc_stat_head().and_then(busy_since_last),
            thermal_max_c: thermal_max_c(),
            ..Sample::default()
        }
    }

    /// The busy share since the last call (two `/proc/stat` readings); none on the first.
    fn busy_since_last(now: (u64, u64)) -> Option<f64> {
        static LAST: std::sync::Mutex<Option<(u64, u64)>> = std::sync::Mutex::new(None);
        let mut last = LAST.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let busy = last.and_then(|before| super::cpu_busy(before, now));
        *last = Some(now);
        busy
    }

    /// The hottest `/sys/class/thermal` zone, in degrees C. Hardware thermal zone paths
    /// under `/sys/class/thermal` are discovered once and read into a 64-byte stack buffer
    /// (zero repeated `read_dir`/`getdents64` walks, zero heap `String` per zone).
    fn thermal_max_c() -> Option<f64> {
        static ZONE_PATHS: std::sync::OnceLock<Vec<std::path::PathBuf>> =
            std::sync::OnceLock::new();
        let paths = ZONE_PATHS.get_or_init(|| {
            let Ok(zones) = std::fs::read_dir("/sys/class/thermal") else {
                return Vec::new();
            };
            zones
                .flatten()
                .filter(|e| e.file_name().as_encoded_bytes().starts_with(b"thermal_zone"))
                .map(|e| e.path().join("temp"))
                .collect()
        });
        if paths.is_empty() {
            return None;
        }
        let mut max_millic: Option<i64> = None;
        let mut buf = [0u8; 64];
        for path in paths {
            let Ok(mut file) = std::fs::File::open(path) else {
                continue;
            };
            let Ok(n) = file.read(&mut buf) else { continue };
            let Some(slice) = buf.get(..n) else { continue };
            let Ok(text) = std::str::from_utf8(slice) else { continue };
            if let Ok(m) = text.trim().parse::<i64>()
                && (1..=200_000).contains(&m)
            {
                max_millic = Some(max_millic.map_or(m, |cur| cur.max(m)));
            }
        }
        max_millic.map(|m| m as f64 / 1000.0)
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
mod platform {
    use super::Sample;

    pub(super) fn sample(logical_cpus: u32) -> Sample {
        Sample { logical_cpus, ..Sample::default() }
    }
}
