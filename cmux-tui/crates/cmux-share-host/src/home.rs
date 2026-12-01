//! The node home the share host keeps its state in (the build's former acpmux home: its machine
//! credential, `share-host/`), set by the caller at every entry point ([`enter`]) and read by the
//! rest of the crate ([`get`]). One process serves one home.

use std::path::{Path, PathBuf};
use std::sync::{PoisonError, RwLock};

static HOME: RwLock<Option<PathBuf>> = RwLock::new(None);

/// Sets the node home this process's share host uses.
pub(crate) fn enter(home: &Path) {
    *HOME.write().unwrap_or_else(PoisonError::into_inner) = Some(home.to_path_buf());
}

/// The node home ([`enter`]); `~/.acpmux` when no entry point set one yet.
pub(crate) fn get() -> PathBuf {
    if let Some(home) = HOME.read().unwrap_or_else(PoisonError::into_inner).clone() {
        return home;
    }
    crate::consent::default_home_in(&dirs::home_dir().unwrap_or_else(|| PathBuf::from(".")))
}
