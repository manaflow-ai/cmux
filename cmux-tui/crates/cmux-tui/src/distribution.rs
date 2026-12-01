//! The version of the npm/PyPI distribution that contains this binary, and
//! the npm version a remote may install (`None`: not published there).
//! Release workflows stamp them independently from the Rust crate's internal
//! version. The cmux-tui binary reads them at compile time and installs them
//! (crate::build_stamps); cmux-remote takes them as arguments
//! (`SshBootstrapConfig::defaults`), so a new stamp recompiles neither this
//! library nor cmux-remote.

pub(crate) fn distribution_version() -> &'static str {
    crate::build_stamps::get().distribution_version.unwrap_or(env!("CARGO_PKG_VERSION"))
}

pub(crate) fn npm_bootstrap_version() -> Option<&'static str> {
    crate::build_stamps::get().npm_bootstrap_version
}
