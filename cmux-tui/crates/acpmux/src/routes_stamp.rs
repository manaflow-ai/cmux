//! Process-local route mutation epoch, stat-only state stamps, and route storage paths.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

static ROUTES_EPOCH: AtomicU64 = AtomicU64::new(0);

/// Monotonic counter bumped whenever routes or route bindings change in this process.
pub(crate) fn epoch() -> u64 {
    ROUTES_EPOCH.load(Ordering::Acquire)
}

pub(crate) fn bump_epoch() {
    ROUTES_EPOCH.fetch_add(1, Ordering::Release);
}

/// Metadata stamps for the bindings file and routes directory (stat-only, no reads).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct StateStamp {
    pub(crate) bindings: Option<crate::user_settings::Stamp>,
    pub(crate) routes_dir: Option<crate::user_settings::Stamp>,
}

pub(crate) fn state_stamp(dir: Option<&Path>, home: &Path) -> StateStamp {
    let bindings = std::fs::metadata(bindings_path(home))
        .ok()
        .map(|meta| crate::user_settings::Stamp::of(&meta));
    let routes_dir = dir
        .and_then(|d| std::fs::metadata(d).ok())
        .map(|meta| crate::user_settings::Stamp::of(&meta));
    StateStamp { bindings, routes_dir }
}

/// The route folder and acpmux's state folder (bindings, backups, the local
/// router's socket) of a config: the folder its config.json is in, else
/// `ACPMUX_HOME`.
pub fn places(cfg: &crate::config::Config) -> (Option<PathBuf>, PathBuf) {
    let state = cfg
        .path
        .as_ref()
        .and_then(|p| p.parent())
        .map(Path::to_path_buf)
        .unwrap_or_else(crate::config::home);
    // Beside cmux.json when there is one: a DEV build's user harness folder is
    // in its acpmux home (`profiles::build_harness_dir`), its routes are not.
    let sources = &cfg.profile_sources;
    let config_dir = sources.cmux_json.as_deref().and_then(Path::parent);
    let routes = config_dir.map(|d| d.join("routes"));
    (routes.or_else(|| super::routes_dir(sources.user_dir.as_deref())), state)
}

pub(super) fn bindings_path(home: &Path) -> PathBuf {
    home.join("routes").join("bindings.json")
}
