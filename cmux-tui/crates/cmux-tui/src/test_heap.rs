//! The test binary's allocator: it counts the heap bytes held, on one thread ([`thread_start`])
//! or in the whole process ([`process_start`], with its peak), so a probe can hold code to what it
//! keeps. A probe runs alone in a fresh copy of the test binary ([`probe`]), so no other test
//! allocates meanwhile and no earlier one filled a cache first.

use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;
use std::sync::atomic::{AtomicBool, AtomicIsize, Ordering};

thread_local! {
    /// Bytes this thread holds while its counting is on (`Some`).
    static THREAD_LIVE: Cell<Option<isize>> = const { Cell::new(None) };
}

/// Whether the whole process is counted, and its bytes held and their peak since
/// [`process_start`].
static PROCESS_ON: AtomicBool = AtomicBool::new(false);
static PROCESS_LIVE: AtomicIsize = AtomicIsize::new(0);
static PROCESS_PEAK: AtomicIsize = AtomicIsize::new(0);

fn count(delta: isize) {
    let _ = THREAD_LIVE.try_with(|live| {
        if let Some(value) = live.get() {
            live.set(Some(value.saturating_add(delta)));
        }
    });
    if PROCESS_ON.load(Ordering::Relaxed) {
        let now = PROCESS_LIVE.fetch_add(delta, Ordering::Relaxed).saturating_add(delta);
        if delta > 0 {
            PROCESS_PEAK.fetch_max(now, Ordering::Relaxed);
        }
    }
}

struct Counting;

// SAFETY: every call goes to `System` with the caller's own arguments; counting only reads sizes.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        count(layout.size() as isize);
        unsafe { System.alloc(layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        count(layout.size() as isize);
        unsafe { System.alloc_zeroed(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        count(-(layout.size() as isize));
        unsafe { System.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        count(size as isize - layout.size() as isize);
        unsafe { System.realloc(ptr, layout, size) }
    }
}

#[global_allocator]
static ALLOCATOR: Counting = Counting;

/// Counts this thread's allocations from zero.
pub(crate) fn thread_start() {
    THREAD_LIVE.with(|live| live.set(Some(0)));
}

/// The bytes this thread allocated and still holds since [`thread_start`]; counting stops.
pub(crate) fn thread_stop() -> isize {
    THREAD_LIVE.with(|live| live.replace(None)).unwrap_or_default()
}

/// Counts every thread's allocations from zero, and their peak.
pub(crate) fn process_start() {
    PROCESS_LIVE.store(0, Ordering::Relaxed);
    PROCESS_PEAK.store(0, Ordering::Relaxed);
    PROCESS_ON.store(true, Ordering::Relaxed);
}

/// The bytes held now and at most since [`process_start`] (counting goes on).
pub(crate) fn process_now() -> (isize, isize) {
    (PROCESS_LIVE.load(Ordering::Relaxed), PROCESS_PEAK.load(Ordering::Relaxed))
}

/// Runs test `name` (its module path, as `module_path!()` gives it) alone in a fresh copy of this
/// test binary with `env` set, and returns the numbers it printed after `line`.
pub(crate) fn probe(name: &str, env: &str, line: &str) -> Vec<isize> {
    // The harness names a test by its module path without the crate's name.
    let name = name.split_once("::").map_or(name, |(_, rest)| rest);
    let output = std::process::Command::new(std::env::current_exe().expect("test binary"))
        .args([name, "--exact", "--nocapture", "--test-threads=1"])
        .env(env, "1")
        .output()
        .expect("probe ran");
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        output.status.success(),
        "probe failed: {stdout}{}",
        String::from_utf8_lossy(&output.stderr)
    );
    stdout
        .lines()
        // libtest prints `test <name> ... ` on the line the probe's output follows.
        .find_map(|found| found.split_once(line).map(|(_, rest)| rest))
        .map(|rest| rest.split_whitespace().map_while(|word| word.parse().ok()).collect())
        .unwrap_or_else(|| panic!("no probe result in: {stdout}"))
}
