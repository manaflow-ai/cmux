//! The `cmux-tui` executable. The program is the `cmux_tui` library
//! (src/main.rs).
//!
//! Windows with the `windows-thin-exe` feature (cx-w0uha): this executable is
//! a thin launcher that loads `cmux_tui.dll` from its own folder and calls its
//! entry point. Windows Defender scans every large executable image in a new
//! PowerShell 7 process's lineage, and the 41 MB daemon is the ancestor of
//! every terminal's shell (measured on the GPUI Windows VM: daemon -> host ->
//! pwsh 515 ms with a 41 MB daemon exe, 30 ms with a small exe that loads the
//! same code as a DLL). The DLL is loaded only by its full path in this
//! executable's folder, with the DLL's folder and System32 as its dependency
//! search path, never the default search order (no current directory, no
//! PATH).

// The daemon's `identify` reply: a leaf of the build, so editing it rebuilds this
// crate and the link only (cmux-tui-core server/identify_reply.rs).
#[cfg(not(all(windows, feature = "windows-thin-exe")))]
#[path = "cmux-tui/identify.rs"]
mod identify;

// mimalloc on musl Linux, as acpmux-standalone (RFD 0156). The Linux packages are static musl
// builds, and musl's malloc keeps freed pages: on the shipped musl build at 1,000 items
// (infinite-items-linux.sh musl=1, run 46246245739) this daemon held 631 MB PSS, 545 MB of it
// anonymous heap, and grew 153 MB over one day of the freeing clock. A measurement build's dhat
// allocator (`dhat-heap`, heap_profile.rs) takes its place. On macOS only with the bench-only
// `mimalloc-mac` feature (scripts/measure/chat-size-daemon-alloc-ab.sh); the shipped Mac build keeps
// the system allocator.
#[cfg(all(
    any(
        all(target_os = "linux", target_env = "musl"),
        all(target_os = "macos", feature = "mimalloc-mac")
    ),
    not(feature = "dhat-heap")
))]
#[global_allocator]
static ALLOC: acpmux::heap_sample::Sampled<mimalloc::MiMalloc> =
    acpmux::heap_sample::Sampled(mimalloc::MiMalloc);

// Every other build keeps the system's allocator, wrapped in the sampled heap profile
// (`acpmux daemon heap-dump`), off until started: one relaxed load per call. The macOS app ships
// this executable as `acpmux` (a symlink), so without the wrapper the heap-dump of Leo's daemon
// read 0 B after 20 minutes: the profile was compiled in but nothing fed it.
#[cfg(all(
    not(feature = "dhat-heap"),
    not(all(target_os = "linux", target_env = "musl")),
    not(all(windows, feature = "windows-thin-exe"))
))]
#[global_allocator]
static ALLOC: acpmux::heap_sample::Sampled<std::alloc::System> =
    acpmux::heap_sample::Sampled(std::alloc::System);

/// mimalloc's options for a long-lived daemon, acpmux-standalone's (RFD 0156, measured there):
/// freed pages go back at once (`purge_delay` 0), arenas commit only what they touch, a thread heap
/// keeps no free small pages (`page_full_retain` 0), collects every 1000 generic calls, and arenas
/// reserve 64 MiB at a time. Ids from mimalloc.h's `mi_option_e` (libmimalloc-sys 0.1.49, v3).
#[cfg(all(
    any(
        all(target_os = "linux", target_env = "musl"),
        all(target_os = "macos", feature = "mimalloc-mac")
    ),
    not(feature = "dhat-heap")
))]
fn tune_allocator() {
    const MI_OPTION_ARENA_EAGER_COMMIT: std::ffi::c_int = 4;
    const MI_OPTION_PURGE_DELAY: std::ffi::c_int = 15;
    const MI_OPTION_ARENA_RESERVE: std::ffi::c_int = 23;
    const MI_OPTION_GENERIC_COLLECT: std::ffi::c_int = 34;
    const MI_OPTION_PAGE_FULL_RETAIN: std::ffi::c_int = 36;
    unsafe extern "C" {
        fn mi_option_set(option: std::ffi::c_int, value: std::ffi::c_long);
    }
    // SAFETY: plain integer options of the linked mimalloc (libmimalloc-sys); read at each purge,
    // collect, arena reservation or thread heap start.
    unsafe {
        mi_option_set(MI_OPTION_PURGE_DELAY, 0);
        mi_option_set(MI_OPTION_ARENA_EAGER_COMMIT, 0);
        mi_option_set(MI_OPTION_PAGE_FULL_RETAIN, 0);
        mi_option_set(MI_OPTION_GENERIC_COLLECT, 1000);
        mi_option_set(MI_OPTION_ARENA_RESERVE, 64 * 1024);
    }
}

#[cfg(not(all(windows, feature = "windows-thin-exe")))]
fn main() -> std::process::ExitCode {
    // ACPMUX_HEAP_SAMPLE_BYTES at start, before any thread (acpmux's heap_profile::start).
    // SAFETY: first in `main`, no other thread runs.
    unsafe { acpmux::heap_sample::start_from_env() };
    // Before any thread starts, so every thread heap reads `page_full_retain`.
    #[cfg(all(
        any(
            all(target_os = "linux", target_env = "musl"),
            all(target_os = "macos", feature = "mimalloc-mac")
        ),
        not(feature = "dhat-heap")
    ))]
    tune_allocator();
    // The library reads the build identity at run time: cmux-build-identity's
    // build script reruns on every source edit, so only this crate and the
    // link rebuild, not the library (cmux-tui-lib src/build_identity.rs).
    cmux_tui::build_identity::install(build_identity(), cmux_build_identity::BUILD_TIME);
    // The per-commit stamps, read here so a new stamp relinks this binary only.
    cmux_tui::build_identity::install_stamps(cmux_tui::build_identity::Stamps {
        tui_commit: option_env!("CMUX_TUI_BUILD_COMMIT"),
        mux_commit: option_env!("CMUX_MUX_BUILD_COMMIT"),
        ghostty_commit: option_env!("CMUX_TUI_GHOSTTY_COMMIT"),
        build_sha: option_env!("CMUX_BUILD_SHA"),
        distribution: option_env!("CMUX_TUI_DISTRIBUTION_VERSION"),
        npm_bootstrap: option_env!("CMUX_TUI_NPM_BOOTSTRAP_VERSION"),
    });
    // acpmux's build id, here and not in the library: acpmux-build-id's build script reruns on
    // every commit, and a crate that depends on it recompiles with it (acpmux-build-id docs).
    acpmux::hub::install_build(acpmux_build_id::build());
    cmux_tui_core::server::install_identify(identify::identify);
    cmux_tui::main()
}

/// `cmux live start --rust` hands each build a fresh identity here, read by
/// this crate (which every live build recompiles anyway), not by
/// cmux-build-identity's build script, so that crate stays built
/// (cmux-build-identity build.rs, `CMUX_TUI_BUILD_IDENTITY_LIVE_HEAD`).
#[cfg(not(all(windows, feature = "windows-thin-exe")))]
fn build_identity() -> &'static str {
    match option_env!("CMUX_TUI_BUILD_IDENTITY_LIVE") {
        Some(live) if !live.is_empty() => live,
        _ => cmux_build_identity::BUILD_IDENTITY,
    }
}

#[cfg(all(windows, feature = "windows-thin-exe"))]
fn main() -> std::process::ExitCode {
    match thin::run() {
        Ok(code) => std::process::ExitCode::from(u8::try_from(code).unwrap_or(1)),
        Err(error) => {
            eprintln!("cmux-tui: {error}");
            std::process::ExitCode::FAILURE
        }
    }
}

#[cfg(all(windows, feature = "windows-thin-exe"))]
mod thin {
    use std::os::windows::ffi::OsStrExt;
    use std::path::{Path, PathBuf};

    use windows_sys::Win32::System::LibraryLoader::{
        GetProcAddress, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR, LOAD_LIBRARY_SEARCH_SYSTEM32,
        LoadLibraryExW,
    };

    /// The library file name `cargo rustc -p cmux-tui-lib --lib --crate-type
    /// cdylib` writes; packaging ships it under this name beside the exe.
    const DLL_NAME: &str = "cmux_tui.dll";
    const ENTRY: &[u8] = b"cmux_tui_dll_main\0";

    type Entry = unsafe extern "C" fn() -> i32;

    pub(crate) fn run() -> Result<i32, String> {
        let dll = dll_path()?;
        let wide: Vec<u16> = dll.as_os_str().encode_wide().chain(Some(0)).collect();
        // SAFETY: `wide` is a NUL-terminated absolute path. The flags restrict
        // the DLL's dependency search to its own folder and System32.
        let module = unsafe {
            LoadLibraryExW(
                wide.as_ptr(),
                std::ptr::null_mut(),
                LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32,
            )
        };
        if module.is_null() {
            return Err(format!(
                "cannot load {} ({}); reinstall cmux-tui",
                dll.display(),
                std::io::Error::last_os_error()
            ));
        }
        // SAFETY: `module` is a loaded module and ENTRY is NUL-terminated.
        let Some(entry) = (unsafe { GetProcAddress(module, ENTRY.as_ptr()) }) else {
            return Err(format!(
                "{} has no cmux_tui_dll_main ({}); reinstall cmux-tui",
                dll.display(),
                std::io::Error::last_os_error()
            ));
        };
        // SAFETY: cmux_tui_dll_main is `extern "C" fn() -> i32` in the
        // cmux_tui library (src/main.rs). The module stays loaded until exit.
        let entry: Entry = unsafe { std::mem::transmute::<_, Entry>(entry) };
        // SAFETY: called once, on the main thread, as the program's entry.
        Ok(unsafe { entry() })
    }

    fn dll_path() -> Result<PathBuf, String> {
        let exe = std::env::current_exe()
            .map_err(|error| format!("cannot find the cmux-tui executable path: {error}"))?;
        let dir = exe
            .parent()
            .filter(|dir| dir.is_absolute())
            .ok_or_else(|| format!("{} has no absolute folder", exe.display()))?;
        Ok(Path::new(dir).join(DLL_NAME))
    }
}
