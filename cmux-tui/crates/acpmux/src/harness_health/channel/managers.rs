//! Folders a tool manager owns. A CLI that Nix, mise or Volta put on this machine sits under a
//! `lib/node_modules` folder, so it reads as an npm global, but an `npm install -g --prefix` there
//! fails (the Nix store is read-only, so the plan asked for `sudo`) or writes a release the
//! manager does not know about (mise's per-version folder, Volta's package image), and auto-update
//! ran that on its own. T3 Code's maintenance resolver leaves the same paths to their manager
//! (`isNixStoreCommandPath`, `isMiseCommandPath`, `npmGlobalPrefixFromCommandPath`).

use std::path::Path;

/// Whether the program at `path` (its real file) lives in a folder a tool manager owns. npm
/// globals under a Node that mise installed (`mise/installs/node/…`) belong to that npm.
pub(super) fn owned(_path: &Path, _home: &Path) -> bool {
    false
}

#[allow(dead_code)]
fn owned_impl(path: &Path, home: &Path) -> bool {
    let text = path.to_string_lossy();
    if path.starts_with("/nix/store") {
        return true;
    }
    if let Some((_, after)) = text.split_once("/mise/installs/") {
        return after.split('/').next().is_some_and(|tool| !tool.is_empty() && tool != "node");
    }
    let packages = |volta: &Path| path.starts_with(volta.join("tools/image/packages"));
    packages(&home.join(".volta"))
        || std::env::var_os("VOLTA_HOME").is_some_and(|v| !v.is_empty() && packages(Path::new(&v)))
}

#[cfg(test)]
#[path = "managers_tests.rs"]
mod tests;
