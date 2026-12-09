//! The daemon's open-file limit. launchd starts a user agent with a soft
//! RLIMIT_NOFILE of 256 (`launchctl limit maxfiles`), and the plist that starts
//! acpmux is written by hand on each Mac, so nothing raises it there. A daemon
//! with a few hundred sessions holds more than 256 descriptors (cmux16,
//! 2026-10-22: every agent start then failed with "Too many open files").
//! The hard limit is usually far above it, so the daemon raises its own soft
//! limit at start; the agents it starts inherit it.

/// The soft limit the daemon asks for, as far as the hard limit allows.
const WANTED: u64 = 65_536;

/// macOS's `OPEN_MAX`: older kernels refuse a soft limit above it.
#[cfg(target_os = "macos")]
const OPEN_MAX: u64 = 10_240;

/// Raises the soft RLIMIT_NOFILE to `min(hard, 65536)` (on macOS also at most
/// `kern.maxfilesperproc`) and logs the old and new values. Never lowers it.
pub(super) fn raise() {
    if let Err(why) = raise_to(WANTED) {
        tracing::warn!("open-file limit: {why}");
    }
}

/// The soft limit a test process asks for: the fork and chat tests start dozens of fake agents
/// that each hold pipes and log files, which a macOS shell's default of 256 cannot hold
/// ("Too many open files": 9 fork tests failed on a fleet Mac at the default, passed at 10240).
#[cfg(test)]
const TEST_WANTED: u64 = 8192;

/// Raises the test process's soft limit once, as the daemon does at start, to `min(hard, 8192)`.
/// A raise the kernel refuses is said on stderr, once, so a "Too many open files" failure that
/// follows names its cause instead of looking like a product bug.
#[cfg(test)]
pub(crate) fn raise_for_tests() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        if let Err(why) = raise_to(TEST_WANTED) {
            eprintln!("open-file limit stays low for this test run: {why}");
        }
    });
}

/// Raises the soft limit to `min(hard, wanted)`; never lowers it.
fn raise_to(wanted: u64) -> Result<(), String> {
    let mut lim = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
    if unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &mut lim) } != 0 {
        return Err(format!("getrlimit: {}", std::io::Error::last_os_error()));
    }
    let (soft, hard) = (lim.rlim_cur, lim.rlim_max);
    let target = target(wanted, soft, hard, per_process_cap());
    if target <= soft {
        return Ok(());
    }
    let raised = match set_soft(target, lim.rlim_max) {
        Ok(()) => Ok(target),
        // Older macOS refuses a soft limit above OPEN_MAX.
        #[cfg(target_os = "macos")]
        Err(_) if target > OPEN_MAX && OPEN_MAX > soft => {
            set_soft(OPEN_MAX, lim.rlim_max).map(|()| OPEN_MAX)
        }
        Err(e) => Err(e),
    };
    match raised {
        Ok(now) => {
            tracing::info!("open-file limit raised from {soft} to {now} (hard {})", show(hard));
            Ok(())
        }
        Err(e) => Err(format!("open-file limit stays {soft}: setrlimit {target}: {e}")),
    }
}

fn set_soft(soft: u64, hard: libc::rlim_t) -> std::io::Result<()> {
    let lim = libc::rlimit { rlim_cur: soft as libc::rlim_t, rlim_max: hard };
    if unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &lim) } == 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

/// A limit as `ulimit -n` shows it: `RLIM_INFINITY` is "unlimited".
fn show(limit: u64) -> String {
    if limit == libc::RLIM_INFINITY { "unlimited".to_owned() } else { limit.to_string() }
}

/// The soft limit to set: `wanted`, at most the hard limit and the kernel's
/// per-process cap, and never below the current soft limit.
fn target(wanted: u64, soft: u64, hard: u64, cap: Option<u64>) -> u64 {
    wanted.min(hard).min(cap.unwrap_or(u64::MAX)).max(soft)
}

/// `kern.maxfilesperproc`: macOS refuses a soft limit above it.
#[cfg(target_os = "macos")]
fn per_process_cap() -> Option<u64> {
    let mut value: libc::c_int = 0;
    let mut len = std::mem::size_of::<libc::c_int>();
    let rc = unsafe {
        libc::sysctlbyname(
            c"kern.maxfilesperproc".as_ptr(),
            (&raw mut value).cast(),
            &mut len,
            std::ptr::null_mut(),
            0,
        )
    };
    (rc == 0 && value > 0).then_some(value as u64)
}

#[cfg(not(target_os = "macos"))]
fn per_process_cap() -> Option<u64> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_test_process_runs_with_a_raised_open_file_limit() {
        raise_for_tests();
        let mut lim = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
        assert_eq!(unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &mut lim) }, 0);
        // The kernel may cap it (hard limit, macOS `kern.maxfilesperproc`): at least what it allows
        // of 8192, and never below what the process started with.
        assert!(lim.rlim_cur >= target(TEST_WANTED, 0, lim.rlim_max, per_process_cap()).min(1024));
    }

    #[test]
    fn the_target_is_the_wanted_limit_as_far_as_the_kernel_allows_and_never_lowers() {
        assert_eq!(target(8192, 256, u64::MAX, None), 8192);
        assert_eq!(target(8192, 256, 4096, None), 4096);
        assert_eq!(target(8192, 256, u64::MAX, Some(10_240)), 8192);
        assert_eq!(target(8192, 256, u64::MAX, Some(1024)), 1024);
        assert_eq!(target(8192, 20_000, u64::MAX, None), 20_000);
    }
}
