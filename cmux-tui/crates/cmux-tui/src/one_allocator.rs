//! `cmux-tui __one-allocator`: is every way this program allocates served by one allocator?
//!
//! The Linux packages are static musl builds linked by Zig, and Zig's own `malloc` maps 64 KB slabs
//! it never gives back. mimalloc is the Rust allocator there (src/bin/cmux-tui.rs), and its
//! `override` feature makes it the C one too, for SQLite and libghostty-vt. Without that feature the
//! C half grew for as long as the daemon lived: 1.3 GB on day 40 at 100 items.
//! scripts/smoke-remote-release.sh runs this on every musl build, so the two cannot come apart.

use std::ffi::c_void;

pub(crate) const MODE: &str = "__one-allocator";

/// One block from each way in, by name.
fn blocks() -> Vec<(&'static str, *mut c_void)> {
    let mut aligned = std::ptr::null_mut();
    let layout = std::alloc::Layout::new::<[u64; 32]>();
    // SAFETY: plain allocations; the process ends right after the check, so none is freed.
    unsafe {
        libc::posix_memalign(&mut aligned, 64, 256);
        vec![
            ("Rust", std::alloc::alloc(layout).cast()),
            ("malloc", libc::malloc(256)),
            ("calloc", libc::calloc(4, 64)),
            ("realloc", libc::realloc(libc::malloc(16), 4096)),
            ("posix_memalign", aligned),
            ("strdup", libc::strdup(c"one allocator".as_ptr()).cast()),
            ("SQLite", rusqlite::ffi::sqlite3_malloc(256)),
            ("libghostty-vt", ghostty_vt::sys::ghostty_alloc(std::ptr::null(), 256).cast()),
        ]
    }
}

/// 0: all from mimalloc. 1: some are not, each named. 2: this build has no mimalloc.
pub(crate) fn run() -> i32 {
    let mut strays = Vec::new();
    for (from, block) in blocks() {
        let Some(inside) = in_mimalloc(block) else {
            println!("one allocator: not asked of this build, it keeps the system's malloc");
            return 2;
        };
        println!("{from}: {}", if inside { "mimalloc" } else { "ANOTHER ALLOCATOR" });
        if !inside {
            strays.push(from);
        }
    }
    if strays.is_empty() {
        return 0;
    }
    println!(
        "{} not from mimalloc: is its `override` feature off (cmux-tui/crates/cmux-tui/Cargo.toml)?",
        strays.join(", ")
    );
    1
}

#[cfg(all(target_os = "linux", target_env = "musl", not(feature = "dhat-heap")))]
fn in_mimalloc(block: *mut c_void) -> Option<bool> {
    use mimalloc as _;
    unsafe extern "C" {
        fn mi_is_in_heap_region(block: *const c_void) -> bool;
    }
    // SAFETY: looks the address up in mimalloc's page map and never reads through it.
    Some(!block.is_null() && unsafe { mi_is_in_heap_region(block) })
}

#[cfg(not(all(target_os = "linux", target_env = "musl", not(feature = "dhat-heap"))))]
fn in_mimalloc(_block: *mut c_void) -> Option<bool> {
    None
}
