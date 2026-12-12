//! The daemon's supervision files in a home and its owner record (`daemon/supervision.rs` writes
//! them and re-exports these). In base so a client reads who owns a home (RFD 0280).

use std::path::Path;

use cmux_supervise_core::{Files, OwnerRecord, record};

/// Faults (deaths, self-stops) a day before the daemon reads `restart-budget-exceeded`. A daemon
/// that never crashes and never stops itself spends none (leo-workspace `daemon_stops.py` keeps
/// 0 outside installs); a few are a bad day, more is a loop.
pub(crate) const BUDGET_PER_DAY: u32 = 3;

/// This daemon's files in `home`.
pub(crate) fn files(home: &Path) -> Files {
    Files::new(home, "daemon", BUDGET_PER_DAY)
}

/// The owner record in `home`, if any.
pub(crate) fn owner(home: &Path) -> Option<OwnerRecord> {
    record::load(&files(home).owner).record().cloned()
}
