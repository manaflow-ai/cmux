//! A restart launched by a CLI or service manager often has ACPMUX_HOME but no
//! ACPMUX_CHIEF_MUX_HOME. Keep one short-lived binding between daemons holding
//! the same lock. The record contains no path or credentials. The replacement
//! derives the only eligible root from its own layout, then checks the binding.
//! Other layouts still require their launcher to name the Chief home.
use super::CHIEF_MUX_HOME_ENV;
use crate::home_fs;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::Duration;

const FILE: &str = "chief-handoff.v1";
// A local Chief waits 20 s for the next daemon (optchat-chief acpmux_daemon::HANDOFF_WAIT).
const MAX_AGE: Duration = Duration::from_secs(30);
static RESTORED: OnceLock<PathBuf> = OnceLock::new();

pub(super) fn restored() -> Option<PathBuf> {
    RESTORED.get().cloned()
}

/// The private daemon lives in <Chief>/acpmux. NIGHTLY uses the app's ~/.acpmux
/// for its default Chief. Never enumerate accounts or take a directory from a preset.
pub(super) fn candidate(home: &Path, user: &Path) -> Option<PathBuf> {
    if !home.is_absolute() || home.components().any(|part| part == std::path::Component::ParentDir)
    {
        return None;
    }
    let root = if home == crate::config::default_home_in(user) {
        cmux_agent_pane_policy::build_identity::chief_homes_root(user).join("default")
    } else if home.file_name()? == "acpmux" {
        home.parent()?.to_owned()
    } else {
        return None;
    };
    (root != user).then_some(root)
}

/// Bind the daemon home, socket and exact directory the previous daemon was
/// launched for. A directory replaced at the same path is a different Chief.
fn binding(home: &Path, socket: &Path, root: &Path) -> Option<blake3::Hash> {
    let meta = std::fs::symlink_metadata(root).ok()?;
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    // The app or CLI can make the parent with the login umask, before
    // optchat-chief creates the private data folder (Paths::create).
    if !meta.is_dir() || meta.uid() != uid || meta.mode() & 0o022 != 0 {
        return None;
    }
    let optchat = root.join("optchat");
    let data = std::fs::symlink_metadata(&optchat).ok()?;
    let daemon = std::fs::symlink_metadata(home).ok()?;
    let private = |m: &std::fs::Metadata| m.is_dir() && m.uid() == uid && m.mode() & 0o077 == 0;
    if !private(&data) || !private(&daemon) {
        return None;
    }
    crate::config::validate_private_state_ancestors(&optchat).ok()?;
    let mut digest = blake3::Hasher::new();
    for path in [home, socket, root] {
        digest.update(path.as_os_str().as_encoded_bytes()).update(&[0]);
    }
    for entry in [meta, data, daemon] {
        digest.update(&entry.dev().to_le_bytes()).update(&entry.ino().to_le_bytes());
    }
    Some(digest.finalize())
}

/// Before releasing daemon.lock, only when hosted agents can survive the stop.
pub(crate) fn leave(home: &Path, socket: &Path) {
    let Some(root) = super::chief_home() else { return };
    let Some(user) = dirs::home_dir() else { return };
    if candidate(home, &user).as_ref() != Some(&root) {
        return;
    }
    // A standalone daemon may use the same directory layout while
    // pinning its own sockets. Its stored routes remain authoritative.
    if restored().is_none() {
        let links = cmux_home_rules::chief_home::acpmux::links(&root.to_string_lossy());
        if !super::app_launch(&root, &super::Context::current().pinned, &links) {
            return;
        }
    }
    if let Some(key) = binding(home, socket, &root)
        && let Err(e) = home_fs::write(home.join(FILE), key.as_bytes())
    {
        tracing::warn!("could not leave Chief restart binding: {e}");
    }
}

/// Consume once while holding daemon.lock. Even an invalid explicit setting
/// supersedes a predecessor. Only a matching, recent binding can fill an omission.
pub(crate) fn restore(home: &Path, socket: &Path) {
    let Some(user) = dirs::home_dir() else { return };
    let configured = std::env::var_os(CHIEF_MUX_HOME_ENV).is_some();
    if let Some(root) = take(home, socket, &user, configured) {
        let _ = RESTORED.set(root);
    }
}

fn take(home: &Path, socket: &Path, user: &Path, configured: bool) -> Option<PathBuf> {
    let path = home.join(FILE);
    let mut file = home_fs::private_state_file(&path).ok()?;
    home_fs::remove_file(&path).ok()?;
    let meta = file.metadata().ok()?;
    let mut bytes = [0; blake3::OUT_LEN];
    if configured
        || meta.len() != blake3::OUT_LEN as u64
        || meta.modified().ok()?.elapsed().ok()? > MAX_AGE
    {
        return None;
    }
    let root = candidate(home, user)?;
    let expected = binding(home, socket, &root)?;
    file.read_exact(&mut bytes).ok()?;
    (expected.as_bytes() == &bytes).then_some(root)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "handoff_tests.rs"]
mod tests;
