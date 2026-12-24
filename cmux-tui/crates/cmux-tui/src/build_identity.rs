//! This build's identity (cmux-build-identity's `BUILD_IDENTITY` and
//! `BUILD_TIME`), installed by the binary at start.
//!
//! cmux-build-identity's build script reruns on every source edit, and Cargo
//! recompiles every crate that depends on a crate whose build script reran.
//! The library (the cmux-tui-lib package) used to read the constants itself,
//! so every edit anywhere recompiled the whole program, about 11 s
//! (dev-loop-ceiling, cmux#59579's A/B). The cmux-tui binary depends on
//! cmux-build-identity instead and calls [`install`] before
//! [`crate::main`] (or [`cmux_tui_dll_install_build_info`] before
//! `cmux_tui_dll_main` under `windows-thin-exe`); the library reads the value
//! through [`identity`] and [`time`]. Only the dev-only `cmux-tui-hotpatch`
//! (`hotpatch`) build, which has no wrapper binary, compiles the constants in;
//! normal builds, unit tests, and `windows-thin-exe` DLL builds have zero
//! compile-time dependency on `cmux-build-identity` or per-commit env vars.

use std::sync::OnceLock;

static INSTALLED: OnceLock<(&'static str, u64)> = OnceLock::new();

/// Sets this build's identity and commit time. The binary calls it first; a
/// second call keeps the first value.
pub fn install(identity: &'static str, time: u64) {
    let _ = INSTALLED.set((identity, time));
}

fn installed() -> (&'static str, u64) {
    *INSTALLED.get_or_init(compiled_in)
}

/// This build's identity. See the module documentation.
pub fn identity() -> &'static str {
    installed().0
}

/// Unix seconds of the commit this binary was built from; 0 when unknown.
pub fn time() -> u64 {
    installed().1
}

/// This build's per-commit stamps, as the compiler saw them (unfiltered):
/// each reader combines them exactly as it did when it read them itself.
/// They change on every commit, so the binary reads them and calls
/// [`install_stamps`] beside [`install`]: read here, each new stamp recompiled
/// this whole library (hq handbook per-commit-stamp-rebuilds-the-library.md).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Stamps {
    /// `CMUX_TUI_BUILD_COMMIT`.
    pub tui_commit: Option<&'static str>,
    /// `CMUX_MUX_BUILD_COMMIT`.
    pub mux_commit: Option<&'static str>,
    /// `CMUX_TUI_GHOSTTY_COMMIT`.
    pub ghostty_commit: Option<&'static str>,
    /// `CMUX_BUILD_SHA` (the browser host's standalone stamp).
    pub build_sha: Option<&'static str>,
    /// `CMUX_TUI_DISTRIBUTION_VERSION` (`0.0.0-r2.sha-<commit>` on a commit
    /// artifact).
    pub distribution: Option<&'static str>,
    /// `CMUX_TUI_NPM_BOOTSTRAP_VERSION`.
    pub npm_bootstrap: Option<&'static str>,
}

static STAMPS: OnceLock<Stamps> = OnceLock::new();

/// Sets this build's stamps. A second call keeps the first.
pub fn install_stamps(stamps: Stamps) {
    let _ = STAMPS.set(stamps);
}

/// This build's stamps. See [`Stamps`].
pub fn stamps() -> Stamps {
    *STAMPS.get_or_init(compiled_in_stamps)
}

/// The commit this build reports: `CMUX_TUI_BUILD_COMMIT`, else
/// `CMUX_MUX_BUILD_COMMIT`. `or` before the filter: a set but empty
/// `CMUX_TUI_BUILD_COMMIT` hides `CMUX_MUX_BUILD_COMMIT` (no stamp).
pub fn commit() -> Option<&'static str> {
    let stamps = stamps();
    stamps.tui_commit.or(stamps.mux_commit).filter(|commit| !commit.is_empty())
}

/// The stamps as compiled into this crate (see `compiled_in`).
/// Runs the folded `cmux-browser-host` (argv0), which reports the commit its
/// own binary would: `CMUX_BUILD_SHA`, else `CMUX_TUI_BUILD_COMMIT`. Here, not
/// in main.rs, which the huge-file rule holds at its size.
#[cfg(unix)]
pub fn run_browser_host(args: Vec<String>) -> i32 {
    let stamps = stamps();
    cmux_browser_host::cli::install_build(stamps.build_sha.or(stamps.tui_commit));
    cmux_browser_host::cli::run(args)
}

/// UTF-8 byte slice passed across the thin-launcher DLL boundary
/// (`cmux_tui_dll_install_build_info`).
#[repr(C)]
#[derive(Clone, Copy)]
pub struct DllStrSlice {
    pub ptr: *const u8,
    pub len: usize,
}

impl DllStrSlice {
    #[cfg(test)]
    fn from_str(value: &str) -> Self {
        Self { ptr: value.as_ptr(), len: value.len() }
    }

    #[cfg(test)]
    fn from_opt(value: Option<&str>) -> Self {
        match value {
            Some(s) => Self::from_str(s),
            None => Self { ptr: std::ptr::null(), len: 0 },
        }
    }

    #[cfg(any(windows, test))]
    unsafe fn decode(self) -> Option<String> {
        if self.len == 0 {
            return Some(String::new());
        }
        if self.ptr.is_null() {
            return None;
        }
        // SAFETY: caller guarantees `ptr` is valid for `len` bytes for the
        // duration of `cmux_tui_dll_install_build_info`.
        let bytes = unsafe { std::slice::from_raw_parts(self.ptr, self.len) };
        std::str::from_utf8(bytes).ok().map(str::to_owned)
    }
}

/// Bit positions in [`DllBuildInfo::present_mask`] so an explicit `Some("")`
/// stamp stays distinguishable from `None` (an empty `CMUX_TUI_BUILD_COMMIT`
/// hides `CMUX_MUX_BUILD_COMMIT`).
pub const DLL_STAMP_TUI_COMMIT: u8 = 1 << 0;
pub const DLL_STAMP_MUX_COMMIT: u8 = 1 << 1;
pub const DLL_STAMP_GHOSTTY_COMMIT: u8 = 1 << 2;
pub const DLL_STAMP_BUILD_SHA: u8 = 1 << 3;
pub const DLL_STAMP_DISTRIBUTION: u8 = 1 << 4;
pub const DLL_STAMP_NPM_BOOTSTRAP: u8 = 1 << 5;
pub const DLL_STAMP_ACPMUX_BUILD: u8 = 1 << 6;

/// C-ABI payload handed by the thin Windows `cmux-tui.exe` launcher to
/// `cmux_tui.dll` via [`cmux_tui_dll_install_build_info`] before
/// `cmux_tui_dll_main`. Keeping the layout identical in `src/bin/cmux-tui.rs`
/// lets the thin launcher stay decoupled from the `cmux_tui` rlib while
/// keeping `cmux_tui.dll` free of per-commit compile-time stamps.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct DllBuildInfo {
    pub identity: DllStrSlice,
    pub build_time: u64,
    pub tui_commit: DllStrSlice,
    pub mux_commit: DllStrSlice,
    pub ghostty_commit: DllStrSlice,
    pub build_sha: DllStrSlice,
    pub distribution: DllStrSlice,
    pub npm_bootstrap: DllStrSlice,
    pub acpmux_build: DllStrSlice,
    pub present_mask: u8,
}

#[cfg(any(windows, test))]
struct DecodedDllBuildInfo {
    identity: String,
    build_time: u64,
    tui_commit: Option<String>,
    mux_commit: Option<String>,
    ghostty_commit: Option<String>,
    build_sha: Option<String>,
    distribution: Option<String>,
    npm_bootstrap: Option<String>,
    acpmux_build: Option<String>,
}

#[cfg(any(windows, test))]
unsafe fn decode_dll_build_info(info: &DllBuildInfo) -> Option<DecodedDllBuildInfo> {
    let opt = |mask: u8, slice: DllStrSlice| -> Option<String> {
        if info.present_mask & mask == 0 {
            return None;
        }
        // SAFETY: caller upholds `DllStrSlice` pointer validity.
        unsafe { slice.decode() }
    };
    // SAFETY: caller upholds `DllStrSlice` pointer validity.
    let identity = unsafe { info.identity.decode() }?;
    Some(DecodedDllBuildInfo {
        identity,
        build_time: info.build_time,
        tui_commit: opt(DLL_STAMP_TUI_COMMIT, info.tui_commit),
        mux_commit: opt(DLL_STAMP_MUX_COMMIT, info.mux_commit),
        ghostty_commit: opt(DLL_STAMP_GHOSTTY_COMMIT, info.ghostty_commit),
        build_sha: opt(DLL_STAMP_BUILD_SHA, info.build_sha),
        distribution: opt(DLL_STAMP_DISTRIBUTION, info.distribution),
        npm_bootstrap: opt(DLL_STAMP_NPM_BOOTSTRAP, info.npm_bootstrap),
        acpmux_build: opt(DLL_STAMP_ACPMUX_BUILD, info.acpmux_build),
    })
}

/// Installs build identity, per-commit stamps, and acpmux build id into
/// `cmux_tui.dll` from the thin Windows launcher executable (`windows-thin-exe`)
/// before `cmux_tui_dll_main` runs.
///
/// # Safety
/// `info` must be null or point to a valid [`DllBuildInfo`] whose non-empty
/// [`DllStrSlice`] pointers remain readable for the duration of this call.
#[cfg(windows)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_tui_dll_install_build_info(info: *const DllBuildInfo) {
    let Some(info) = (unsafe { info.as_ref() }) else {
        return;
    };
    let Some(decoded) = (unsafe { decode_dll_build_info(info) }) else {
        return;
    };
    let leak = |s: String| -> &'static str { Box::leak(s.into_boxed_str()) };
    if !decoded.identity.is_empty() {
        install(leak(decoded.identity), decoded.build_time);
    }
    install_stamps(Stamps {
        tui_commit: decoded.tui_commit.map(leak),
        mux_commit: decoded.mux_commit.map(leak),
        ghostty_commit: decoded.ghostty_commit.map(leak),
        build_sha: decoded.build_sha.map(leak),
        distribution: decoded.distribution.map(leak),
        npm_bootstrap: decoded.npm_bootstrap.map(leak),
    });
    if let Some(acpmux_build) = decoded.acpmux_build.filter(|b| !b.is_empty()) {
        acpmux::hub::install_build(leak(acpmux_build));
    }
}

#[cfg(feature = "hotpatch")]
fn compiled_in_stamps() -> Stamps {
    Stamps {
        tui_commit: option_env!("CMUX_TUI_BUILD_COMMIT"),
        mux_commit: option_env!("CMUX_MUX_BUILD_COMMIT"),
        ghostty_commit: option_env!("CMUX_TUI_GHOSTTY_COMMIT"),
        build_sha: option_env!("CMUX_BUILD_SHA"),
        distribution: option_env!("CMUX_TUI_DISTRIBUTION_VERSION"),
        npm_bootstrap: option_env!("CMUX_TUI_NPM_BOOTSTRAP_VERSION"),
    }
}

#[cfg(not(feature = "hotpatch"))]
fn compiled_in_stamps() -> Stamps {
    Stamps::default()
}

#[cfg(feature = "hotpatch")]
fn compiled_in() -> (&'static str, u64) {
    (cmux_build_identity::BUILD_IDENTITY, cmux_build_identity::BUILD_TIME)
}

/// A binary that links the library calls [`install`] before anything reads
/// the identity (src/bin/cmux-tui.rs does, as main's first statement). One
/// that forgot reports this marker rather than a guessed commit: it never
/// equals a real identity, so skew checks see a different build instead of
/// trusting a wrong one, and `cmux --version` names the mistake.
#[cfg(not(feature = "hotpatch"))]
fn compiled_in() -> (&'static str, u64) {
    ("uninstalled-build-identity", 0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_compiled_in_identity_has_no_per_commit_coupling() {
        assert_eq!(compiled_in(), ("uninstalled-build-identity", 0));
        assert_eq!(compiled_in_stamps(), Stamps::default());
    }

    #[test]
    fn dll_build_info_round_trips_stamps_and_preserves_empty_override() {
        let info = DllBuildInfo {
            identity: DllStrSlice::from_str("0123456789abcdef0123456789abcdef01234567"),
            build_time: 1_760_000_000,
            tui_commit: DllStrSlice::from_opt(Some("")),
            mux_commit: DllStrSlice::from_opt(Some("mux0123")),
            ghostty_commit: DllStrSlice::from_opt(Some("fedcba9876543210")),
            build_sha: DllStrSlice::from_opt(None),
            distribution: DllStrSlice::from_opt(Some("0.14.0")),
            npm_bootstrap: DllStrSlice::from_opt(Some("0.14.0")),
            acpmux_build: DllStrSlice::from_opt(Some("012345678 2026-12-21")),
            present_mask: DLL_STAMP_TUI_COMMIT
                | DLL_STAMP_MUX_COMMIT
                | DLL_STAMP_GHOSTTY_COMMIT
                | DLL_STAMP_DISTRIBUTION
                | DLL_STAMP_NPM_BOOTSTRAP
                | DLL_STAMP_ACPMUX_BUILD,
        };
        // SAFETY: all slices point to live string literals above.
        let decoded = unsafe { decode_dll_build_info(&info) }.expect("valid UTF-8 payload");
        assert_eq!(decoded.identity, "0123456789abcdef0123456789abcdef01234567");
        assert_eq!(decoded.build_time, 1_760_000_000);
        // Empty CMUX_TUI_BUILD_COMMIT stays Some("") so it still hides CMUX_MUX_BUILD_COMMIT.
        assert_eq!(decoded.tui_commit.as_deref(), Some(""));
        assert_eq!(decoded.mux_commit.as_deref(), Some("mux0123"));
        assert_eq!(decoded.ghostty_commit.as_deref(), Some("fedcba9876543210"));
        assert_eq!(decoded.build_sha, None);
        assert_eq!(decoded.distribution.as_deref(), Some("0.14.0"));
        assert_eq!(decoded.npm_bootstrap.as_deref(), Some("0.14.0"));
        assert_eq!(decoded.acpmux_build.as_deref(), Some("012345678 2026-12-21"));
    }
}
