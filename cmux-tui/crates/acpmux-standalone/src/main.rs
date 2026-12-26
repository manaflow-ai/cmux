//! The standalone acpmux binary the packages ship (staged as `acpmux`).
//!
//! The same program as the acpmux package's own `acpmux` binary, but the
//! acpmux lib is built without its `build-id` feature and this binary installs
//! the build id at start, as cmux-tui does. So the per-commit stamp
//! (acpmux-build-id) is a dependency of this binary only, and a commit that
//! leaves acpmux's sources alone does not recompile the acpmux lib: on a warm
//! Linux musl leg that recompile was 209 s of the acpmux group's 213 s (run
//! 43497362002).

// mimalloc on musl Linux (RFD 0156). The Linux packages are static musl builds, and musl's malloc
// never handed freed pages back: a daemon up 12 h on a lane VM held 2.5 GB in 9,818 anonymous
// regions, its live heap flat. mimalloc purges freed pages itself, at once with `tune_allocator`.
// A gnu build keeps glibc's malloc: at n=1,000 chats with the resident cap, mimalloc v3 held
// about 2.5x the live heap resident where glibc held 164 MB against mimalloc's 234 (cmux#57621),
// and malloc_quiet_trim.rs and malloc_arenas.rs tune glibc for the daemon.
// Each is wrapped in the sampled heap profile (acpmux's `heap_sample.rs`), off until
// `acpmux daemon heap-dump --start`: one relaxed load per call.
#[cfg(all(target_os = "linux", target_env = "musl"))]
#[global_allocator]
static ALLOC: acpmux::heap_sample::Sampled<mimalloc::MiMalloc> =
    acpmux::heap_sample::Sampled(mimalloc::MiMalloc);

#[cfg(not(all(target_os = "linux", target_env = "musl")))]
#[global_allocator]
static ALLOC: acpmux::heap_sample::Sampled<std::alloc::System> =
    acpmux::heap_sample::Sampled(std::alloc::System);

/// mimalloc's options for a long-lived daemon, as measured (RFD 0156): freed pages go back at
/// once (`purge_delay` 0, its default 10 ms kept 176 MB where musl kept 79 MB on the replay), and
/// arenas commit only what they touch. Less is kept (goal infinite-items-flat, musl: 1000 chats,
/// 64 resident, 248 MB of acpmux PSS against 256; streaming, 28 MB a chat against 35): a thread
/// heap keeps no free small pages for reuse (`page_full_retain` 0, default 2 per size class),
/// collects itself every 1000 generic calls
/// (`generic_collect`, default 10000), and arenas reserve 64 MiB at a time (`arena_reserve`, in KiB;
/// default 1 GiB). A thread heap reads `page_full_retain` when it starts: the runtime's workers start
/// after this. Ids from mimalloc.h's `mi_option_e` (libmimalloc-sys 0.1.49, v3).
///
/// Transparent huge pages off for the process (`prctl(PR_SET_THP_DISABLE)`, what mimalloc's own
/// `allow_thp` 0 does, but that option is read at load, before `main`). With the kernel's THP on
/// `always` (most distros, our lane VMs), the first touch of each 2 MiB of a 64 MiB arena faults in
/// a whole huge page, and khugepaged folds purged 4 KiB holes back into huge pages, so freed memory
/// stays resident: acpmux at 1000 items held 140 MB anonymous against a live heap near 50 MB
/// (dhat peak at n=300). The flag is per process and inherited by the agents and hosts the daemon
/// starts, which keep it across exec.
#[cfg(all(target_os = "linux", target_env = "musl"))]
fn tune_allocator() {
    const MI_OPTION_ARENA_EAGER_COMMIT: std::ffi::c_int = 4;
    const MI_OPTION_PURGE_DELAY: std::ffi::c_int = 15;
    const MI_OPTION_ARENA_RESERVE: std::ffi::c_int = 23;
    const MI_OPTION_GENERIC_COLLECT: std::ffi::c_int = 34;
    const MI_OPTION_PAGE_FULL_RETAIN: std::ffi::c_int = 36;
    unsafe extern "C" {
        fn mi_option_set(option: std::ffi::c_int, value: std::ffi::c_long);
        fn prctl(option: std::ffi::c_int, ...) -> std::ffi::c_int;
    }
    const PR_SET_THP_DISABLE: std::ffi::c_int = 41;
    // SAFETY: plain integer options of the linked mimalloc (libmimalloc-sys); read at each purge,
    // collect, arena reservation or thread heap start.
    unsafe {
        mi_option_set(MI_OPTION_PURGE_DELAY, 0);
        mi_option_set(MI_OPTION_ARENA_EAGER_COMMIT, 0);
        mi_option_set(MI_OPTION_PAGE_FULL_RETAIN, 0);
        mi_option_set(MI_OPTION_GENERIC_COLLECT, 1000);
        mi_option_set(MI_OPTION_ARENA_RESERVE, 64 * 1024);
    }
    // SAFETY: a plain flag on this process's memory map; no pointer is passed. An older kernel
    // without it answers EINVAL, and THP stays as it was.
    unsafe {
        let (on, unused): (std::ffi::c_ulong, std::ffi::c_ulong) = (1, 0);
        prctl(PR_SET_THP_DISABLE, on, unused, unused, unused);
    }
}

fn main() -> anyhow::Result<()> {
    #[cfg(all(target_os = "linux", target_env = "musl"))]
    tune_allocator();
    // Before anything reads `acpmux::hub::build()`. It only sets a OnceLock:
    // still one thread when `process_main` runs.
    acpmux::hub::install_build(acpmux_build_id::build());
    // `acpmux task-wait ARGS` execs the standalone tool before anything else starts
    // (`cli/task_wait.rs`).
    if let Some(args) = acpmux::cli::task_wait::forwarded_args(std::env::args_os()) {
        return acpmux::cli::task_wait::run(args);
    }
    // SAFETY: no other thread runs yet (the lines above start none).
    unsafe { acpmux::cli::entry::process_main() }
}
