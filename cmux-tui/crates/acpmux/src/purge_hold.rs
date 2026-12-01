//! Keeps mimalloc's freed pages for a moment while chat pages load, and gives them back at once
//! the rest of the time.
//!
//! The daemon's mimalloc purges a freed page as soon as it is freed (`purge_delay` 0, `main.rs`,
//! RFD 0156: its default kept 176 MB where musl kept 79 MB). While many chat pages (re)connect at
//! once, after an app restart, each page's `_acpmux/status`, list and `_acpmux/attach` allocate and
//! free the same kind of buffers side by side, and every page freed is purged and faulted back in by
//! the next: at 60 pages on a warm daemon 84% of the daemon's CPU samples were the kernel's page
//! faults under `mi_page_free_list_extend` (perf, 9,448 samples, 2026-12-01), and a page's
//! `_acpmux/status` took about 1 s of its 1 s budget.
//!
//! A page-load request ([`page_load`]) holds a [`Hold`]; while one is held, freed pages wait
//! [`LOADING_PURGE_DELAY_MS`] (times mimalloc's `arena_purge_mult`, 10: 100 ms) before they go back,
//! so the next page reuses them; when the last hold drops the delay is 0 again and what waited is
//! purged by the next collect. Between page loads the daemon's memory is what RFD 0156 measured.
//! The options are mimalloc's own: nothing is set until the binary that linked mimalloc as its
//! allocator calls [`arm`].

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};

/// mimalloc's `purge_delay` (ms) while a page loads: its own default.
pub const LOADING_PURGE_DELAY_MS: i64 = 10;
/// mimalloc's `purge_delay` (ms) the rest of the time, as `main.rs` sets it.
pub const IDLE_PURGE_DELAY_MS: i64 = 0;

static ARMED: AtomicBool = AtomicBool::new(false);
/// Holds alive. A lock, not an atomic count: the option follows the count's 0 and 1 in the order
/// the holds came and went, so a hold never runs with the idle delay.
static HOLDS: Mutex<usize> = Mutex::new(0);

/// The methods a chat page sends as it (re)connects (webviews direct.ts `open`), each its own
/// burst of allocations: the status, the list's first page and the chat's newest page.
fn loads_a_page(method: &str) -> bool {
    use crate::rpc::method::{MUX_ATTACH, MUX_SESSIONS, MUX_STATUS, MUX_WATCH, SESSION_LIST};
    [MUX_ATTACH, MUX_STATUS, MUX_WATCH, MUX_SESSIONS, SESSION_LIST].contains(&method)
}

/// Called once by a binary whose global allocator is mimalloc, after it set `purge_delay` to
/// [`IDLE_PURGE_DELAY_MS`].
pub fn arm() {
    ARMED.store(true, Ordering::Relaxed);
}

/// A hold for `method`'s request when it loads a page; dropped when the reply is sent.
pub(crate) fn page_load(method: &str) -> Option<Hold> {
    loads_a_page(method).then(Hold::take)
}

/// Freed pages wait while one is alive.
pub(crate) struct Hold(());

impl Hold {
    fn take() -> Self {
        let mut n = HOLDS.lock().unwrap_or_else(|e| e.into_inner());
        if *n == 0 {
            set_purge_delay(LOADING_PURGE_DELAY_MS);
        }
        *n += 1;
        Hold(())
    }
}

impl Drop for Hold {
    fn drop(&mut self) {
        let mut n = HOLDS.lock().unwrap_or_else(|e| e.into_inner());
        *n = n.saturating_sub(1);
        if *n == 0 {
            set_purge_delay(IDLE_PURGE_DELAY_MS);
        }
    }
}

#[cfg(test)]
static SET: std::sync::atomic::AtomicI64 = std::sync::atomic::AtomicI64::new(IDLE_PURGE_DELAY_MS);

/// The delay the last transition set: a test's view of the option.
#[cfg(test)]
pub(crate) fn purge_delay_set() -> i64 {
    SET.load(Ordering::Relaxed)
}

fn set_purge_delay(ms: i64) {
    #[cfg(test)]
    SET.store(ms, Ordering::Relaxed);
    if !ARMED.load(Ordering::Relaxed) {
        return;
    }
    #[cfg(target_os = "linux")]
    {
        const MI_OPTION_PURGE_DELAY: std::ffi::c_int = 15;
        unsafe extern "C" {
            fn mi_option_set(option: std::ffi::c_int, value: std::ffi::c_long);
        }
        // SAFETY: a plain integer option of the linked mimalloc (libmimalloc-sys 0.1.49, v3), read
        // at each purge it schedules (`arena.c` `mi_arena_purge_delay`); `arm` is only called by
        // a binary that links it.
        unsafe { mi_option_set(MI_OPTION_PURGE_DELAY, ms as std::ffi::c_long) };
    }
    #[cfg(not(target_os = "linux"))]
    let _ = ms;
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "purge_hold_tests.rs"]
mod tests;
