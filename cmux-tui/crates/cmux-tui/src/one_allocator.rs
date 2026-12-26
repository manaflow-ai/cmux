//! `cmux-tui __one-allocator`: is every way this program allocates served by one allocator?
//!
//! The Linux packages are static musl builds linked by Zig, and Zig's own `malloc` maps 64 KB slabs
//! it never gives back (cmux#47754). mimalloc is the Rust allocator there (src/bin/cmux-tui.rs), and
//! its `override` feature makes it the C one too, for SQLite and libghostty-vt. Without that feature
//! the C half grew for as long as the daemon lived: 1.3 GB on day 40 at 100 items.
//! scripts/smoke-remote-release.sh runs this on every x86_64 package, so the two cannot come apart.
//!
//! First who made each block. Only when mimalloc made them all are they freed, each by another side
//! than the one that made it, on another thread, often enough that a free that frees nothing shows.

use std::alloc::Layout;
use std::ffi::c_void;

pub(crate) const MODE: &str = "__one-allocator";

const SIZE: usize = 256 * 1024;
const LAYOUT: Layout = Layout::new::<[u64; SIZE / 8]>();
/// Blocks per way: 50 MB, were they not freed.
const ROUNDS: usize = 200;
const KEPT_LIMIT: usize = 32 * 1024 * 1024;

struct Way {
    name: &'static str,
    make: fn() -> *mut c_void,
    free: fn(*mut c_void),
}

fn c_free(block: *mut c_void) {
    // SAFETY: `run` frees only what mimalloc made, each block once.
    unsafe { libc::free(block) }
}

fn rust_free(block: *mut c_void) {
    // SAFETY: as above; every block here has at least LAYOUT's size and alignment.
    unsafe { std::alloc::dealloc(block.cast(), LAYOUT) }
}

// SAFETY, for every `make`: an allocation of SIZE bytes, null when there is no memory.
const WAYS: [Way; 8] = [
    Way { name: "Rust", make: || unsafe { std::alloc::alloc(LAYOUT).cast() }, free: c_free },
    Way { name: "malloc", make: || unsafe { libc::malloc(SIZE) }, free: rust_free },
    Way { name: "calloc", make: || unsafe { libc::calloc(SIZE / 8, 8) }, free: rust_free },
    Way {
        name: "realloc",
        // C grows a block Rust made.
        make: || unsafe {
            let small = std::alloc::alloc(Layout::new::<[u64; 4]>());
            libc::realloc(small.cast(), SIZE)
        },
        free: rust_free,
    },
    Way {
        name: "posix_memalign",
        make: || unsafe {
            let mut block = std::ptr::null_mut();
            libc::posix_memalign(&mut block, 64, SIZE);
            block
        },
        free: rust_free,
    },
    Way {
        name: "strndup",
        make: || unsafe {
            let text = [b'a'; SIZE];
            libc::strndup(text.as_ptr().cast(), SIZE - 1).cast()
        },
        free: rust_free,
    },
    // These two may put a header before the block, so each is freed by its own library, through `free`.
    Way {
        name: "SQLite",
        make: || unsafe { rusqlite::ffi::sqlite3_malloc(SIZE as i32) },
        free: |block| unsafe { rusqlite::ffi::sqlite3_free(block) },
    },
    Way {
        name: "libghostty-vt",
        make: || unsafe { ghostty_vt::sys::ghostty_alloc(std::ptr::null(), SIZE).cast() },
        free: |block| unsafe {
            ghostty_vt::sys::ghostty_free(std::ptr::null(), block.cast(), SIZE)
        },
    },
];

/// 0: all from mimalloc, and any side's free gives them back. 1: not so. 2: a build without mimalloc.
pub(crate) fn run() -> i32 {
    let mut strays = Vec::new();
    for way in &WAYS {
        let Some(inside) = in_mimalloc((way.make)()) else {
            println!("one allocator: not asked of this build, it keeps the system's malloc");
            return 2;
        };
        println!("{}: {}", way.name, if inside { "mimalloc" } else { "ANOTHER ALLOCATOR" });
        if !inside {
            strays.push(way.name);
        }
    }
    if !strays.is_empty() {
        println!(
            "{} not from mimalloc: is its `override` feature off (crates/cmux-tui/Cargo.toml)?",
            strays.join(", ")
        );
        return 1;
    }
    let mut leaks = false;
    for way in &WAYS {
        let before = resident_bytes();
        for _ in 0..ROUNDS {
            let block = (way.make)();
            // SAFETY: SIZE bytes of the block just made; touched, so that keeping them shows.
            unsafe { block.cast::<u8>().write_bytes(1, SIZE - 1) };
            // SAFETY of `free`: made by `make`, all by mimalloc (above), freed once.
            let (free, address) = (way.free, block as usize);
            if std::thread::spawn(move || free(address as *mut c_void)).join().is_err() {
                return 1;
            }
        }
        let kept = resident_bytes().saturating_sub(before);
        if kept > KEPT_LIMIT {
            println!("{}: freed by another side, and {} MB stayed", way.name, kept >> 20);
            leaks = true;
        }
    }
    if leaks {
        return 1;
    }
    println!("freed across: {ROUNDS} blocks each, all given back");
    0
}

fn resident_bytes() -> usize {
    let pages = std::fs::read_to_string("/proc/self/statm")
        .ok()
        .and_then(|statm| statm.split_whitespace().nth(1)?.parse::<usize>().ok())
        .unwrap_or(0);
    // SAFETY: asks for a constant.
    pages * usize::try_from(unsafe { libc::sysconf(libc::_SC_PAGESIZE) }).unwrap_or(4096)
}

#[cfg(all(target_env = "musl", not(feature = "dhat-heap")))]
fn in_mimalloc(block: *mut c_void) -> Option<bool> {
    use mimalloc as _;
    unsafe extern "C" {
        fn mi_is_in_heap_region(block: *const c_void) -> bool;
    }
    // SAFETY: looks the address up in mimalloc's page map and never reads through it.
    Some(!block.is_null() && unsafe { mi_is_in_heap_region(block) })
}

#[cfg(not(all(target_env = "musl", not(feature = "dhat-heap"))))]
fn in_mimalloc(_block: *mut c_void) -> Option<bool> {
    None
}
