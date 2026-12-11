//! The gh-quota shim stays first on PATH for this process and everything it starts.
//!
//! Every daemon start names a PATH with `~/.local/bin` first (the launchd plist and systemd units
//! in `cli/hosts.rs`, `host_auto_update.rs`, the app's `daemon/login_session.rs`). Where that
//! directory holds the real gh, each `gh` the daemon or its agents ran skipped an installed
//! gh-quota shim (`~/.local/lib/gh-quota/bin/gh`), so its calls were neither budgeted nor logged,
//! and `daemon restart` kept the same PATH.
//!
//! When the shim is installed, a directory that holds only a `gh` link to it
//! (`~/.local/lib/gh-quota/gh-only`) goes first on this process's PATH, before any thread starts.
//! Only `gh` moves: no other name in the shim directory is put in front. The shim drops that
//! directory from PATH before it runs the real gh, as it drops its own. With no shim installed
//! nothing changes. `ACPMUX_GH_SHIM_PATH=0` turns it off.

use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};

/// The gh-quota shim's directory under the home (tools/host-baseline installs it).
pub const SHIM_DIR: &str = ".local/lib/gh-quota/bin";
/// A directory holding only `gh`, a link to the shim's.
pub const GH_ONLY_DIR: &str = ".local/lib/gh-quota/gh-only";
/// `0` keeps PATH as it came.
pub const OFF_ENV: &str = "ACPMUX_GH_SHIM_PATH";

/// `path` with `gh_only` first (and nowhere else), or `None` when it already leads.
pub fn path_with_gh_only(path: Option<&OsStr>, gh_only: &Path) -> Option<OsString> {
    let entries: Vec<PathBuf> =
        path.map(|p| std::env::split_paths(p).collect()).unwrap_or_default();
    if entries.first().is_some_and(|d| d == gh_only) {
        return None;
    }
    let rest = entries.into_iter().filter(|d| d != gh_only);
    std::env::join_paths(std::iter::once(gh_only.to_path_buf()).chain(rest)).ok()
}

#[cfg(unix)]
fn same_file(a: &Path, b: &Path) -> bool {
    use std::os::unix::fs::MetadataExt as _;
    match (std::fs::metadata(a), std::fs::metadata(b)) {
        (Ok(x), Ok(y)) => x.dev() == y.dev() && x.ino() == y.ino(),
        _ => false,
    }
}

#[cfg(unix)]
fn is_executable(p: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt as _;
    std::fs::metadata(p).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

/// Makes `gh_only/gh` a link to `shim_gh` (a new link is renamed into place, so a reader never
/// sees a half-made one); true when it resolves to the shim.
#[cfg(unix)]
pub fn ensure_link(shim_gh: &Path, gh_only: &Path) -> bool {
    let link = gh_only.join("gh");
    if same_file(&link, shim_gh) {
        return true;
    }
    if std::fs::create_dir_all(gh_only).is_err() {
        return false;
    }
    let made = gh_only.join(format!(".gh.{}", std::process::id()));
    if std::os::unix::fs::symlink(shim_gh, &made).is_err() {
        return false;
    }
    if std::fs::rename(&made, &link).is_err() {
        let _ = std::fs::remove_file(&made);
        return false;
    }
    same_file(&link, shim_gh)
}

/// The PATH this process should run with, or `None` to keep it: `home`'s shim installed and
/// linked, and its gh-only dir not already first.
#[cfg(unix)]
pub fn wanted_path(home: &Path, path: Option<&OsStr>, off: Option<&OsStr>) -> Option<OsString> {
    if off.is_some_and(|v| v == "0") {
        return None;
    }
    let shim_gh = home.join(SHIM_DIR).join("gh");
    if !is_executable(&shim_gh) {
        return None;
    }
    let gh_only = home.join(GH_ONLY_DIR);
    if !ensure_link(&shim_gh, &gh_only) {
        return None;
    }
    path_with_gh_only(path, &gh_only)
}

/// Puts the gh-only dir first on this process's PATH (see the module note).
///
/// # Safety
/// No other thread may run: it sets an environment variable.
#[cfg(unix)]
pub unsafe fn put_first() {
    let Some(home) = std::env::var_os("HOME").filter(|h| !h.is_empty()).map(PathBuf::from) else {
        return;
    };
    let path = std::env::var_os("PATH");
    let off = std::env::var_os(OFF_ENV);
    if let Some(new) = wanted_path(&home, path.as_deref(), off.as_deref()) {
        // SAFETY: the caller's contract: no other thread runs yet.
        unsafe { std::env::set_var("PATH", new) };
    }
}

#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "gh_shim_path_tests.rs"]
mod tests;
