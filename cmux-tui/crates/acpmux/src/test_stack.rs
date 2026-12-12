//! The library's own unit tests run their threads at the daemon's worker stack
//! (`cli::entry::WORKER_STACK_BYTES`), as the integration tests do (`tests/support/daemon_env.rs`).
//!
//! libtest starts each test on a thread of std's 2 MiB, or `RUST_MIN_STACK`. The daemon polls
//! the same code on 8 MiB runtime workers, so a unit test on 2 MiB fails on a stack the daemon
//! never has. That happened with no acpmux change (2026-10-31): #27603 linked the `cmux-vm`
//! crate into cmux-tui, whose workspace asks for clap's `env` feature; cargo unifies it into
//! this crate's clap, and the larger clap types put the unoptimized `cli` parse tests
//! (`cli::command::help_contract_tests`, `cli::help_examples`, ...) past 2 MiB.
//!
//! Before `main` (no thread exists yet), `RUST_MIN_STACK` is set to that size unless the
//! environment already names one, and the umask is set to 077 so a test's temporary folders
//! pass the private-store checks whatever umask the caller has.

#[cfg(all(unix, any(target_os = "linux", target_vendor = "apple")))]
#[used]
#[cfg_attr(target_os = "linux", unsafe(link_section = ".init_array"))]
#[cfg_attr(target_vendor = "apple", unsafe(link_section = "__DATA,__mod_init_func"))]
static TEST_THREAD_STACK: extern "C" fn() = {
    extern "C" fn init() {
        // The private-store checks (`config.rs`) refuse a folder that group or others may write,
        // so a unit test's `tempfile::tempdir()` is owner-only whatever umask its caller has (a
        // lane VM's shell has 002), as the integration tests' `daemon_env::enter` makes theirs.
        // SAFETY: `umask` only swaps this process's file mode mask; no thread has started yet.
        unsafe { libc::umask(0o077) };
        if std::env::var_os("RUST_MIN_STACK").is_none() {
            // SAFETY: runs from the loader before `main`, when this process has one thread and
            // nothing reads the environment concurrently.
            unsafe {
                std::env::set_var(
                    "RUST_MIN_STACK",
                    crate::cli::entry::WORKER_STACK_BYTES.to_string(),
                );
            }
        }
    }
    init
};

#[cfg(all(test, acpmux_tests_rest))]
#[path = "test_stack_tests.rs"]
mod tests;
