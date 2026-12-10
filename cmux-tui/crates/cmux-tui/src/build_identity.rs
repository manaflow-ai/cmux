//! This build's identity (cmux-build-identity's `BUILD_IDENTITY` and
//! `BUILD_TIME`), installed by the binary at start.
//!
//! cmux-build-identity's build script reruns on every source edit, and Cargo
//! recompiles every crate that depends on a crate whose build script reran.
//! The library (the cmux-tui-lib package) used to read the constants itself,
//! so every edit anywhere recompiled the whole program, about 11 s
//! (dev-loop-ceiling, cmux#59579's A/B). The cmux-tui binary depends on
//! cmux-build-identity instead and calls [`install`] before
//! [`crate::main`]; the library reads the value through [`identity`] and
//! [`time`]. Builds with no such binary compile the constants in: the Windows
//! DLL (`windows-thin-exe`), `cmux-tui-hotpatch` (`hotpatch`) and the
//! library's unit tests.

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
#[derive(Clone, Copy, Default)]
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

#[cfg(any(test, feature = "hotpatch", feature = "windows-thin-exe"))]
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

#[cfg(not(any(test, feature = "hotpatch", feature = "windows-thin-exe")))]
fn compiled_in_stamps() -> Stamps {
    Stamps::default()
}

#[cfg(any(test, feature = "hotpatch", feature = "windows-thin-exe"))]
fn compiled_in() -> (&'static str, u64) {
    (cmux_build_identity::BUILD_IDENTITY, cmux_build_identity::BUILD_TIME)
}

/// A binary that links the library calls [`install`] before anything reads
/// the identity (src/bin/cmux-tui.rs does, as main's first statement). One
/// that forgot reports this marker rather than a guessed commit: it never
/// equals a real identity, so skew checks see a different build instead of
/// trusting a wrong one, and `cmux --version` names the mistake.
#[cfg(not(any(test, feature = "hotpatch", feature = "windows-thin-exe")))]
fn compiled_in() -> (&'static str, u64) {
    ("uninstalled-build-identity", 0)
}
