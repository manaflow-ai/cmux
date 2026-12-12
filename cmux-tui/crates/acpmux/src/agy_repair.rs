//! Quiet repair of what an earlier, broken Antigravity CLI (`agy`) setup left on this machine
//! (Leo, 2026-12-08: "half of this is inherited from a previous wack state", RFD 0129: setup that
//! just works). Run before an Antigravity install check and before its sign-in, so Settings shows
//! the plain state and never an error about leftovers:
//!
//! - agy's own updater keeps the build it replaced beside it as `agy.<digits>.old` (about 260 MB
//!   each, never run again): removed once the `agy` beside it is a regular executable file.
//! - A token file that holds no sign-in (empty, or not JSON with a `token`): agy then fails its
//!   start instead of asking to sign in, and acpmux counted the file as signed in. Removed, so the
//!   account reads signed out and Connect signs it in again.
//!
//! Nothing here reads a token's value beyond whether it parses; nothing is logged but paths.

use std::path::{Path, PathBuf};

/// What [`repair`] took off.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Repaired {
    pub removed: Vec<PathBuf>,
}

/// The token files under an agy folder (`~/.gemini` or an account's `--gemini-dir`).
pub const TOKEN_FILES: [&str; 2] =
    ["antigravity-cli/antigravity-oauth-token", "antigravity-acp/acp_token.json"];

/// The `agy.<digits>.old` files beside `bin` (the updater's replaced builds), when `bin` itself
/// is a regular executable file.
pub fn stale_binaries(bin: &Path) -> Vec<PathBuf> {
    let (Some(dir), Some(name)) = (bin.parent(), bin.file_name().and_then(|n| n.to_str())) else {
        return Vec::new();
    };
    if !is_executable_file(bin) {
        return Vec::new();
    }
    let Ok(entries) = std::fs::read_dir(dir) else { return Vec::new() };
    let mut out: Vec<PathBuf> = entries
        .flatten()
        .filter(|e| e.file_type().is_ok_and(|t| t.is_file()))
        .filter(|e| {
            e.file_name().to_str().is_some_and(|n| {
                n.strip_prefix(name)
                    .and_then(|rest| rest.strip_prefix('.'))
                    .and_then(|rest| rest.strip_suffix(".old"))
                    .is_some_and(|digits| {
                        !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit())
                    })
            })
        })
        .map(|e| e.path())
        .collect();
    out.sort();
    out
}

/// The token files under `folder` that hold no sign-in (module docs).
pub fn stale_tokens(folder: &Path) -> Vec<PathBuf> {
    TOKEN_FILES
        .iter()
        .map(|name| folder.join(name))
        .filter(|path| {
            let Ok(meta) = std::fs::symlink_metadata(path) else { return false };
            if !meta.is_file() {
                return false;
            }
            let Ok(bytes) = std::fs::read(path).map(zeroize::Zeroizing::new) else {
                return false;
            };
            !holds_sign_in(&bytes)
        })
        .collect()
}

/// Whether a token file's bytes are a sign-in: a JSON object with a non-empty `token` (agy's
/// CLI token), or any non-empty JSON object (the ACP server's `acp_token.json`).
pub fn holds_sign_in(bytes: &[u8]) -> bool {
    match serde_json::from_slice::<serde_json::Value>(bytes) {
        Ok(serde_json::Value::Object(map)) => match map.get("token") {
            Some(token) => !token.is_null() && token.as_str() != Some(""),
            None => !map.is_empty(),
        },
        _ => false,
    }
}

/// Removes [`stale_binaries`] beside `bin` (when given) and [`stale_tokens`] under each of
/// `folders`. A file that cannot be removed is left and not reported.
pub fn repair(bin: Option<&Path>, folders: &[PathBuf]) -> Repaired {
    let mut found: Vec<PathBuf> = bin.map(stale_binaries).unwrap_or_default();
    for folder in folders {
        found.extend(stale_tokens(folder));
    }
    let removed: Vec<PathBuf> =
        found.into_iter().filter(|p| crate::home_fs::remove_file(p).is_ok()).collect();
    if !removed.is_empty() {
        tracing::info!(count = removed.len(), "agy repair: removed stale leftovers");
    }
    Repaired { removed }
}

/// [`repair`] for this machine's agy (`agy` on PATH or in `~/.local/bin`) and its default folder.
pub fn repair_here(extra_folder: Option<&Path>) -> Repaired {
    let home = dirs::home_dir();
    let bin = crate::harness_install::agy_path();
    let mut folders: Vec<PathBuf> = home.iter().map(|h| h.join(".gemini")).collect();
    folders.extend(extra_folder.map(Path::to_path_buf));
    repair(bin.as_deref(), &folders)
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = std::fs::metadata(path) else { return false };
    if !meta.is_file() || meta.len() == 0 {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    true
}

#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "agy_repair_tests.rs"]
mod tests;
