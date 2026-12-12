//! The library's own unit tests run under umask 022, whatever the shell that started them.
//!
//! The daemon refuses a state folder under a group- or other-writable, non-sticky ancestor
//! (`config::validate_private_state_ancestors`). Tests put their state under `tempfile::tempdir()`,
//! which honours the umask: under 002 (lane VMs and other shared hosts) every such folder is
//! group-writable, and 609 tests failed there that passed under 022 (2026-12-01: 742 failed under
//! 002, 163 under 022, same tree). A user's home is not group-writable, so 022 is the case the
//! tests model; a test about writable ancestors makes its own modes (`store/permission_tests.rs`).
//!
//! The integration tests already do this (`tests/support/daemon_env.rs`, umask 077); this is the
//! same fix for the unit-test binary. It only adds 022, the mask the passing run had, so a test
//! that checks a file's mode sees what a default user account gives.
//!
//! Set before `main`, as `test_stack` does, so no test thread exists yet.

#[cfg(all(unix, any(target_os = "linux", target_vendor = "apple")))]
#[used]
#[cfg_attr(target_os = "linux", unsafe(link_section = ".init_array"))]
#[cfg_attr(target_vendor = "apple", unsafe(link_section = "__DATA,__mod_init_func"))]
static TEST_UMASK: extern "C" fn() = {
    extern "C" fn init() {
        // Keeps any stricter bits the shell set (077 stays 077); only adds 022.
        // SAFETY: umask only swaps the process's file-creation mask; it runs before `main`.
        unsafe {
            let previous = libc::umask(0o022);
            libc::umask(previous | 0o022);
        }
    }
    init
};
