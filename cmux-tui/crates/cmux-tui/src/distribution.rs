//! The version of the npm/PyPI distribution that contains this binary, and
//! the npm version a remote may install (`None`: not published there).
//! Release workflows stamp them in the thin `cmux-tui` binary crate and
//! install them at process start (`build_identity::install_meta`), so a new
//! stamp recompiles neither `cmux-remote` nor `cmux-tui-lib`.

pub(crate) fn distribution_version() -> &'static str {
    crate::build_identity::distribution_stamp().unwrap_or(env!("CARGO_PKG_VERSION"))
}

pub(crate) fn npm_bootstrap_version() -> Option<&'static str> {
    crate::build_identity::npm_bootstrap_version()
}
