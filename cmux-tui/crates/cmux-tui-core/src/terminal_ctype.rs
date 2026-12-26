//! The `LC_CTYPE` a terminal child gets when it would start with no locale.
//!
//! A launch can name no locale, and launchd can start the daemon without one.
//! Unless a startup file sets a locale, the child then runs in the C locale,
//! where `pbcopy` garbles or drops non-ASCII text.
//!
//! `LC_CTYPE` and not `LANG`: a startup file that sets `LANG` only when it is
//! empty still does so, and dates, messages and sort order do not change.

use std::ffi::OsString;

/// The `LC_CTYPE` to add to a terminal child whose environment is `child_env`;
/// None when it already names a locale, and on every system but macOS.
pub(crate) fn default_ctype(child_env: impl Fn(&str) -> Option<OsString>) -> Option<&'static str> {
    if !cfg!(target_os = "macos") {
        return None;
    }
    let names_a_locale = ["LC_ALL", "LC_CTYPE", "LANG"]
        .into_iter()
        .any(|key| child_env(key).is_some_and(|value| !value.is_empty()));
    (!names_a_locale).then(utf8_locale)
}

/// [`default_ctype`] for `launch_env` over this process's own environment.
pub(crate) fn default_ctype_over_own_env(launch_env: &[(String, String)]) -> Option<&'static str> {
    default_ctype_over(launch_env, |key| std::env::var_os(key))
}

fn default_ctype_over(
    launch_env: &[(String, String)],
    inherited: impl Fn(&str) -> Option<OsString>,
) -> Option<&'static str> {
    default_ctype(|key| {
        launch_env
            .iter()
            .rev()
            .find(|(name, _)| name == key)
            .map(|(_, value)| OsString::from(value))
            .or_else(|| inherited(key))
    })
}

/// `C.UTF-8`, or `en_US.UTF-8` on a macOS without it.
fn utf8_locale() -> &'static str {
    if std::path::Path::new("/usr/share/locale/C.UTF-8").is_dir() {
        "C.UTF-8"
    } else {
        "en_US.UTF-8"
    }
}

#[cfg(all(test, target_os = "macos"))]
#[path = "terminal_ctype_tests.rs"]
mod tests;
