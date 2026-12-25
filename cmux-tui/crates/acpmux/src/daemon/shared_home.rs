//! Identify the shared home across restarts and account changes.

use super::*;

/// Use the same home classification for initial launch and CLI restart.
pub(crate) fn uses_shared_home() -> bool {
    is_shared_home(&home())
}

/// Whether `home` is the shared daemon's home (`~/.acpmux`).
pub(crate) fn is_shared_home(home: &std::path::Path) -> bool {
    dirs::home_dir().is_some_and(|h| crate::config::default_home_in(&h) == home)
}
