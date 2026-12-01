//! The node home: the folder that holds this machine's WireGuard node key (`node.wg.key`) and
//! its key lock (`cmux_link::key_holder`), which the cmux link adopts and serves. It is the
//! build's former acpmux home, unchanged, so a link set up by an older build keeps its key and
//! `cmux keys` keeps the account of its OS store items. Moved out of `acp.rs`
//! (`key_lock_home`) when acpmux was removed.

use std::path::{Path, PathBuf};

/// `ACPMUX_HOME` (outside another app's terminal), else this process's app build's home. `None`
/// outside any cmux app and without `ACPMUX_HOME` (a test binary, a hand-run `cmux-tui`).
pub(crate) fn path() -> Option<PathBuf> {
    if let Some(home) = env_value("ACPMUX_HOME")
        && !crate::app_identity::this_process_in_other_apps_terminal()
    {
        return Some(PathBuf::from(home));
    }
    let identity = crate::app_identity::AppIdentity::detect(
        |name| std::env::var(name).ok(),
        std::env::current_exe().ok().as_deref(),
    )?;
    Some(identity.build().acpmux_home(Path::new(&env_value("HOME")?)))
}

fn env_value(name: &str) -> Option<String> {
    std::env::var(name).ok().filter(|value| !value.is_empty())
}
