//! The folder an `acpmux new` session runs in (LAUNCH-NO-TCC-PROMPTS).

use anyhow::Result;
use std::path::PathBuf;

/// The folder for `acpmux new`. On a peer (`--host`) the folder is a remote
/// path: with none named the request carries no folder, and the peer runs the
/// session in a scratch folder of its own named after the session
/// (`server/remote_guard.rs` `peer_scratch`), never in a home folder
/// (LAUNCH-NO-TCC-PROMPTS). Locally the folder defaults to the current
/// directory.
pub(crate) fn new_session_cwd(host: Option<&str>, cwd: Option<PathBuf>) -> Result<Option<PathBuf>> {
    match (host, cwd) {
        (_, Some(c)) => Ok(Some(c)),
        (Some(_), None) => Ok(None),
        (None, None) => Ok(Some(implicit_cwd(std::env::current_dir()?, &crate::config::home())?)),
    }
}

/// The current folder as a session's folder when none is named, refused when it is in acpmux's
/// own state directory: no session works there, and one that did showed a trust card asking to
/// trust `~/.acpmux` (Leo 2026-11-29, "this weird thing happened"). A command run by the daemon,
/// whose folder that is, names the chat's folder instead (`tool_env::caller_cwd`).
pub(crate) fn implicit_cwd(current: PathBuf, acpmux_home: &std::path::Path) -> Result<PathBuf> {
    let canon = |p: &std::path::Path| std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf());
    let state = canon(acpmux_home);
    if canon(&current).starts_with(&state) {
        anyhow::bail!(
            "{} is acpmux's own state folder, not a place for a session: name its folder with --cwd",
            current.display()
        );
    }
    Ok(current)
}

/// The line `acpmux new` prints once the session exists: on a peer, the machine and the
/// folder the session runs in there (with no --cwd, the one the peer picked).
pub(crate) fn created_line(name: &str, id: &str, host: Option<&str>, cwd: Option<&str>) -> String {
    let mut line = format!("created {name} ({})", id.get(..8).unwrap_or(id));
    if let Some(host) = host {
        line.push_str(&format!(" on {host}"));
        if let Some(cwd) = cwd.filter(|c| !c.is_empty()) {
            line.push_str(&format!(" in {cwd}"));
        }
    }
    line
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_folder_tests.rs"]
mod tests;
