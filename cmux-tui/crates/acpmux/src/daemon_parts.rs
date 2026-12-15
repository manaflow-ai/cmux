//! Small daemon pieces lower modules use without the daemon itself (`daemon.rs` re-exports
//! them): the host binary's `daemon run` prefix, the first-run
//! dashboard address, and the not-dumpable switch (`daemon/person_key.rs`).

pub use acpmux_sandbox::daemon_parts::{daemon_prefix, set_daemon_prefix};

#[path = "daemon_parts/account_home.rs"]
pub(crate) mod account_home;
#[path = "daemon_parts/load_stretch.rs"]
pub(crate) mod load_stretch;
#[path = "daemon_parts/lock_probe.rs"]
pub(crate) mod lock_probe;

/// The fixed dashboard port belongs to the shared daemon (`~/.acpmux`). Any other home (a
/// tagged dev build's, `ACPMUX_HOME`) listens on a free port and never saves the fixed one,
/// so it can never take the release daemon's port; a home that saved it before is moved off.
/// Returns the address to save: the saved one when it is fine, else the default.
pub(crate) fn first_run_listen(shared_home: bool, saved: Option<&str>) -> &str {
    const SHARED: &str = "127.0.0.1:47811";
    const ANY: &str = "127.0.0.1:0";
    match saved {
        Some(saved) if shared_home || !saved.ends_with(":47811") => saved,
        _ if shared_home => SHARED,
        _ => ANY,
    }
}

/// Makes this process not dumpable before it holds a person key (cx-0q7o):
/// on Linux, a same-uid process (an agent the daemon starts) can then not
/// ptrace it or read its memory through /proc, and the kernel owns its
/// /proc files. Also logs yama's ptrace_scope, the host's other ptrace rule.
#[cfg(target_os = "linux")]
pub(crate) fn not_dumpable() -> std::io::Result<()> {
    // SAFETY: PR_SET_DUMPABLE takes an integer and changes only this
    // process's dumpable flag.
    if unsafe { libc::prctl(libc::PR_SET_DUMPABLE, 0, 0, 0, 0) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: PR_GET_DUMPABLE reads this process's flag.
    if unsafe { libc::prctl(libc::PR_GET_DUMPABLE, 0, 0, 0, 0) } != 0 {
        return Err(std::io::Error::other("PR_GET_DUMPABLE is not 0 after PR_SET_DUMPABLE 0"));
    }
    match std::fs::read_to_string("/proc/sys/kernel/yama/ptrace_scope") {
        Ok(scope) => tracing::info!("person key: not dumpable; yama ptrace_scope {}", scope.trim()),
        Err(_) => tracing::info!("person key: not dumpable; yama is not active"),
    }
    Ok(())
}

/// macOS and other Unix: no dumpable flag. A DEV daemon is unsigned and
/// takes the key at spawn; a Release daemon is hardened-runtime signed,
/// which refuses a debugger without the get-task-allow entitlement, and
/// ignores the key descriptor (it enrolls the signed app instead).
#[cfg(all(unix, not(target_os = "linux")))]
pub(crate) fn not_dumpable() -> std::io::Result<()> {
    Ok(())
}

/// Debug builds and unit tests: the one panic the test triggers raise (below, and the agent host's
/// translator seam, `agent_host/host.rs` `test_translator_panic`).
#[cfg(any(test, debug_assertions))]
#[allow(
    clippy::panic,
    reason = "debug-build and test-build trigger for the acpmux panic log; release builds have no seam"
)]
pub(crate) fn test_panic(message: &str) -> ! {
    // crash-allow: debug-only test trigger for the acpmux panic log
    panic!("{message}");
}

/// Use the same home classification for initial launch and CLI restart.
pub(crate) fn uses_shared_home() -> bool {
    is_shared_home(&crate::config::home())
}

/// Whether `home` is the shared daemon's home (`~/.acpmux`).
pub(crate) fn is_shared_home(home: &std::path::Path) -> bool {
    dirs::home_dir().map(|h| h.join(".acpmux")).as_deref() == Some(home)
}
