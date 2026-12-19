//! Whether the daemon takes `dev.faults.set` (server/connection_frame/dev_faults.rs): a DEV
//! build's daemon, or any debug build. Here, outside `server`, so the owner's start can turn it on
//! without the server module exporting its fault layer.

use std::sync::atomic::{AtomicBool, Ordering};

static ALLOWED: AtomicBool = AtomicBool::new(false);

/// Lets `dev.faults.set` take effect: the owner calls it at start in a DEV build.
pub fn allow() {
    ALLOWED.store(true, Ordering::Relaxed);
}

/// Whether `dev.faults.set` takes effect here.
pub fn allowed() -> bool {
    cfg!(debug_assertions) || ALLOWED.load(Ordering::Relaxed)
}
