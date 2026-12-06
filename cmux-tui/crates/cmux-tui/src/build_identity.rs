//! This build's identity (cmux-build-identity's `BUILD_IDENTITY` and
//! `BUILD_TIME`) and compile-time commit/distribution stamps, installed by
//! the binary at start.
//!
//! cmux-build-identity's and acpmux-build-id's build scripts rerun on every
//! commit/source edit, and `option_env!("CMUX_TUI_BUILD_COMMIT")` /
//! `option_env!("CMUX_TUI_DISTRIBUTION_VERSION")` invalidate whichever crate
//! expands them. Keeping all of them in the thin `cmux-tui` binary crate and
//! installing them here at startup ensures a commit/stamp change recompiles
//! only the tiny binary crate and relinks, never the ~600k-LOC `cmux-tui-lib`
//! library or `cmux-browser-host`.

use cmux_tui_support::build_identity_store;
pub use cmux_tui_support::build_identity_store::BuildMeta;

/// Sets this build's identity and commit time. The binary calls it first; a
/// second call keeps the first value.
pub fn install(identity: &'static str, time: u64) {
    build_identity_store::install(identity, time);
}

/// Installs the binary's commit and distribution stamps for runtime lookup by
/// `cmux-tui-lib` and `cmux-browser-host`.
pub fn install_meta(meta: BuildMeta) {
    build_identity_store::install_meta(meta);
    #[cfg(unix)]
    cmux_browser_host::cli::install_build_sha(meta.build_commit);
}

pub(crate) fn register_fallback() {
    build_identity_store::register_fallback(compiled_in);
}

fn installed() -> (&'static str, u64) {
    build_identity_store::get_or_init(compiled_in)
}

fn installed_meta() -> BuildMeta {
    build_identity_store::get_or_init_meta(compiled_in_meta)
}

/// This build's identity. See the module documentation.
pub fn identity() -> &'static str {
    installed().0
}

/// Unix seconds of the commit this binary was built from; 0 when unknown.
pub fn time() -> u64 {
    installed().1
}

/// The git commit SHA stamped into the binary (`CMUX_TUI_BUILD_COMMIT` or `CMUX_MUX_BUILD_COMMIT`).
pub fn build_commit() -> Option<&'static str> {
    installed_meta().build_commit.filter(|commit| !commit.is_empty())
}

/// The Ghostty submodule commit SHA stamped into the binary (`CMUX_TUI_GHOSTTY_COMMIT`).
pub fn ghostty_commit() -> Option<&'static str> {
    installed_meta().ghostty_commit
}

/// The raw distribution stamp (`CMUX_TUI_DISTRIBUTION_VERSION`), if set.
pub fn distribution_stamp() -> Option<&'static str> {
    installed_meta().distribution_stamp
}

/// The npm bootstrap version (`CMUX_TUI_NPM_BOOTSTRAP_VERSION`), if set.
pub fn npm_bootstrap_version() -> Option<&'static str> {
    installed_meta().npm_bootstrap_version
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

#[cfg(any(test, feature = "hotpatch", feature = "windows-thin-exe"))]
fn compiled_in_meta() -> BuildMeta {
    BuildMeta {
        build_commit: option_env!("CMUX_TUI_BUILD_COMMIT").or(option_env!("CMUX_MUX_BUILD_COMMIT")),
        ghostty_commit: option_env!("CMUX_TUI_GHOSTTY_COMMIT"),
        distribution_stamp: option_env!("CMUX_TUI_DISTRIBUTION_VERSION"),
        npm_bootstrap_version: option_env!("CMUX_TUI_NPM_BOOTSTRAP_VERSION"),
    }
}

#[cfg(not(any(test, feature = "hotpatch", feature = "windows-thin-exe")))]
fn compiled_in_meta() -> BuildMeta {
    BuildMeta {
        build_commit: None,
        ghostty_commit: None,
        distribution_stamp: None,
        npm_bootstrap_version: None,
    }
}
