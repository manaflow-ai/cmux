//! The `cmux-tui` that `cmux live start --rust` ships on macOS
//! (`CMUX_RUST_LIVE_THIN`). It loads the daemon from libcmux_tui_live.dylib in
//! its own folder and calls it (crates/cmux-tui-live/src/lib.rs). The dylib is found by this
//! executable's real path only, never through a search path.

use std::process::ExitCode;

fn main() -> ExitCode {
    match run() {
        Ok(code) => ExitCode::from(u8::try_from(code).unwrap_or(1)),
        Err(error) => {
            eprintln!("cmux-tui: {error}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(target_os = "macos")]
fn run() -> Result<i32, String> {
    use std::ffi::{CStr, CString};
    use std::os::unix::ffi::OsStrExt;

    const ENTRY: &CStr = c"cmux_tui_live_main";
    type Entry = unsafe extern "C" fn() -> i32;

    let exe = std::env::current_exe()
        .map_err(|error| format!("cannot find the cmux-tui executable path: {error}"))?;
    // The real file: `cmux-tui` can be a link to it under another name.
    let exe = exe.canonicalize().unwrap_or(exe);
    let dir = exe
        .parent()
        .filter(|dir| dir.is_absolute())
        .ok_or_else(|| format!("{} has no absolute folder", exe.display()))?;
    let lib = dir.join("libcmux_tui_live.dylib");
    let path = CString::new(lib.as_os_str().as_bytes())
        .map_err(|_| format!("{} has a NUL byte", lib.display()))?;
    // SAFETY: `path` is a NUL-terminated absolute path.
    let handle = unsafe { libc::dlopen(path.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL) };
    if handle.is_null() {
        // SAFETY: dlerror returns the last dlopen error of this thread, or null.
        let why = unsafe { libc::dlerror() };
        let why = if why.is_null() {
            String::new()
        } else {
            // SAFETY: a non-null dlerror result is a NUL-terminated string.
            unsafe { CStr::from_ptr(why) }.to_string_lossy().into_owned()
        };
        return Err(format!("cannot load {}: {why}", lib.display()));
    }
    // SAFETY: `handle` is a loaded library and ENTRY is NUL-terminated.
    let entry = unsafe { libc::dlsym(handle, ENTRY.as_ptr()) };
    if entry.is_null() {
        return Err(format!("{} has no cmux_tui_live_main", lib.display()));
    }
    // SAFETY: cmux_tui_live_main is `extern "C" fn() -> i32` (crates/cmux-tui-live/src/lib.rs); the
    // library stays loaded until the process exits.
    let entry: Entry = unsafe { std::mem::transmute::<*mut libc::c_void, Entry>(entry) };
    // SAFETY: called once, on the main thread, as the program's entry.
    Ok(unsafe { entry() })
}

#[cfg(not(target_os = "macos"))]
fn run() -> Result<i32, String> {
    Err("the live launcher is for macOS only (crates/cmux-tui-live)".to_owned())
}
