//! The version of the npm/PyPI distribution that contains this binary, and
//! the npm version a remote may install (`None`: not published there).
//! Release workflows stamp them independently from the Rust crate's internal
//! version. Only the cmux-tui binary reads them at compile time; cmux-remote takes them
//! as arguments (`SshBootstrapConfig::defaults`), so a new stamp does not
//! recompile it.

/// The stamp, else the crate version. The binary installs the stamp at start
/// (`build_identity::Stamps`): read here with `option_env!`, every commit's
/// new stamp recompiled this whole library.
pub(crate) fn distribution_version() -> &'static str {
    crate::build_identity::stamps().distribution.unwrap_or(env!("CARGO_PKG_VERSION"))
}

pub(crate) fn npm_bootstrap_version() -> Option<&'static str> {
    crate::build_identity::stamps().npm_bootstrap
}
