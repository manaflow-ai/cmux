//! The packaged build's stamps (`CMUX_TUI_BUILD_COMMIT`, `CMUX_MUX_BUILD_COMMIT`,
//! `CMUX_TUI_GHOSTTY_COMMIT`, `CMUX_TUI_DISTRIBUTION_VERSION`,
//! `CMUX_TUI_NPM_BOOTSTRAP_VERSION`), installed by the binary at start, as
//! [`crate::build_identity`] is.
//!
//! Release and channel builds set a new value for every commit, and Cargo
//! recompiles any crate whose `option_env!` reads one. The library (the
//! cmux-tui-lib package, the whole program) used to read them itself, so every
//! machine channel build recompiled it from scratch even when no source under
//! cmux-tui changed: 350 s of the x86_64 leg's 362 s cargo group (run
//! 46572819220, job 142390038774, delta base cad11d20 with no cmux-tui diff to
//! c422a934). The cmux-tui binary expands [`compiled_stamps!`] instead, so the
//! reads compile in that small crate, and calls [`install`] before
//! [`crate::main`]. Builds with no such binary (the Windows DLL, the
//! `hotpatch` binary, the library's unit tests) compile the reads in here.

use std::sync::OnceLock;

/// The stamps a packaged build sets; `None` for an unstamped (local) build.
#[derive(Clone, Copy, Debug, Default)]
pub struct Stamps {
    pub build_commit: Option<&'static str>,
    pub mux_build_commit: Option<&'static str>,
    pub ghostty_commit: Option<&'static str>,
    pub distribution_version: Option<&'static str>,
    pub npm_bootstrap_version: Option<&'static str>,
}

/// The stamps as compiled into the crate that expands this: the cmux-tui
/// binary, so a new stamp recompiles it and not the library.
#[macro_export]
macro_rules! compiled_stamps {
    () => {
        $crate::build_stamps::Stamps {
            build_commit: option_env!("CMUX_TUI_BUILD_COMMIT"),
            mux_build_commit: option_env!("CMUX_MUX_BUILD_COMMIT"),
            ghostty_commit: option_env!("CMUX_TUI_GHOSTTY_COMMIT"),
            distribution_version: option_env!("CMUX_TUI_DISTRIBUTION_VERSION"),
            npm_bootstrap_version: option_env!("CMUX_TUI_NPM_BOOTSTRAP_VERSION"),
        }
    };
}

static INSTALLED: OnceLock<Stamps> = OnceLock::new();

/// Sets this build's stamps. The binary calls it first; a second call keeps
/// the first value.
pub fn install(stamps: Stamps) {
    let _ = INSTALLED.set(stamps);
}

/// This build's stamps. See the module documentation.
pub fn get() -> Stamps {
    *INSTALLED.get_or_init(compiled_in)
}

#[cfg(any(test, feature = "hotpatch", feature = "windows-thin-exe"))]
fn compiled_in() -> Stamps {
    crate::compiled_stamps!()
}

/// A binary that links the library and never called [`install`] reports an
/// unstamped build: no commit, the workspace version. Its `--version` then
/// names no commit, which artifact validation rejects for a packaged build.
#[cfg(not(any(test, feature = "hotpatch", feature = "windows-thin-exe")))]
fn compiled_in() -> Stamps {
    Stamps::default()
}
