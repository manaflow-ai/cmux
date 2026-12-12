//! The plain lifecycle state, at the FFI and persistence boundaries.
//!
//! Inside the crate the legal transitions are types (`crate::root`); this enum is what crosses into Swift and into
//! `stamp.json`. Every `match` on it is exhaustive, so a new state is a compile error everywhere it matters.

use serde::{Deserialize, Serialize};

/// Where a profile root is in its lifecycle.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProfileState {
    /// A handle for a root exists; nothing was read or locked yet.
    Created,
    /// Not held by this process (never acquired, or closed and released).
    Closed,
    /// This process holds the root's lock; Chromium has not started on it.
    Locked,
    /// A snapshot was taken and the stores are being moved to a new engine or key; commit or roll back next.
    Migrating,
    /// Chromium runs on the root.
    Open,
    /// Closing: the stores are flushed and the stamp is being written.
    Closing,
    /// A store failed its integrity check after an unclean close, or a migration was interrupted: it is restored
    /// from the newest snapshot before Chromium starts.
    CorruptRecovering,
    /// Another process holds the root's lock.
    HeldElsewhere,
    /// The engine is older than the one that last wrote the root: Chromium runs on a copy; the original is untouched.
    DowngradeCopy,
    /// The os_crypt key changed since the root was written: Chromium starts with encryption unavailable, so it
    /// drops nothing it cannot decrypt.
    Refused,
}

impl ProfileState {
    /// Chromium may run on some profile folder in this state.
    pub fn chromium_running(self) -> bool {
        match self {
            ProfileState::Open | ProfileState::DowngradeCopy | ProfileState::Refused => true,
            ProfileState::Created
            | ProfileState::Closed
            | ProfileState::Locked
            | ProfileState::Migrating
            | ProfileState::Closing
            | ProfileState::CorruptRecovering
            | ProfileState::HeldElsewhere => false,
        }
    }

    /// This process holds the root's lock in this state.
    pub fn holds_lock(self) -> bool {
        match self {
            ProfileState::Locked
            | ProfileState::Migrating
            | ProfileState::Open
            | ProfileState::Closing
            | ProfileState::CorruptRecovering
            | ProfileState::DowngradeCopy
            | ProfileState::Refused => true,
            ProfileState::Created | ProfileState::Closed | ProfileState::HeldElsewhere => false,
        }
    }

    /// The name in `stamp.json` and in the FFI's JSON.
    pub fn name(self) -> &'static str {
        match self {
            ProfileState::Created => "created",
            ProfileState::Closed => "closed",
            ProfileState::Locked => "locked",
            ProfileState::Migrating => "migrating",
            ProfileState::Open => "open",
            ProfileState::Closing => "closing",
            ProfileState::CorruptRecovering => "corrupt_recovering",
            ProfileState::HeldElsewhere => "held_elsewhere",
            ProfileState::DowngradeCopy => "downgrade_copy",
            ProfileState::Refused => "refused",
        }
    }
}
