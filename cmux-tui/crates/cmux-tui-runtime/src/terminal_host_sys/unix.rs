//! Unix OS primitives for terminal hosts (leases, listeners, barriers, readiness, wakers).

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

pub mod barrier_sync;
pub mod lease;
pub mod listener;
pub mod process;
pub mod pty_readiness;
pub mod spawned_host;
pub mod waker;

pub fn prepare_private_dir(path: &Path) -> anyhow::Result<()> {
    fs::create_dir_all(path)?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    Ok(())
}
