//! One Mac's `list-personal` reply on the phone, kept current by the change sets its daemon puts
//! on `personal-changed` (capability `personal-deltas-v1`). The rule lives in
//! `cmux_mobile_workspaces_list::personal_follow`; this module only binds it.
//!
//! Before, the phone read `list-personal` whole after every `personal-changed`: 65 to 73 KB on the
//! wire each on a Mac with 1,200 to 1,400 workspaces, 100 times while the Mac added 100 workspaces
//! (3.48 MB, 2026-12-14). Swift keeps the bytes of the reply it draws from and this object; it
//! never patches a reply itself.
//!
//! Threads: one line's `WorkspaceSync` owns a follower and calls it off the main thread, one call
//! at a time; the lock only makes the object `Sync`.

use std::sync::{Arc, Mutex};

use cmux_mobile_workspaces_list::personal_follow::{PersonalFollow, Step};

/// What a `personal-changed` event did to the reply held.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PersonalRowsStep {
    /// The change set is in: `reply` is the reply now, as `list-personal` would answer it.
    Applied { reply: Vec<u8> },
    /// Nothing changed: the event is at or below the revision held.
    Held,
    /// The reply held may not be the Mac's: read `list-personal` again and make a new follower.
    Reread,
}

/// A `list-personal` reply followed by its change sets.
#[derive(uniffi::Object)]
pub struct PersonalRowsFollower {
    follow: Mutex<PersonalFollow>,
}

/// The follower of `reply` (a whole `list-personal` reply), or nil when its rows are not ones a
/// change set applies to: the phone then reads the reply again after each change, as before.
#[uniffi::export]
pub fn personal_rows_follower(reply: Vec<u8>) -> Option<Arc<PersonalRowsFollower>> {
    PersonalFollow::load(&reply).map(|follow| Arc::new(PersonalRowsFollower { follow: Mutex::new(follow) }))
}

#[uniffi::export]
impl PersonalRowsFollower {
    /// The `personal_revision` of the reply held.
    pub fn revision(&self) -> u64 {
        self.follow.lock().unwrap_or_else(std::sync::PoisonError::into_inner).revision()
    }

    /// Takes one `personal-changed` event line.
    pub fn apply(&self, event: Vec<u8>) -> PersonalRowsStep {
        match self.follow.lock().unwrap_or_else(std::sync::PoisonError::into_inner).apply(&event) {
            Step::Applied(reply) => PersonalRowsStep::Applied { reply },
            Step::Held => PersonalRowsStep::Held,
            Step::Reread => PersonalRowsStep::Reread,
        }
    }
}

#[cfg(test)]
#[path = "personal_rows_tests.rs"]
mod tests;
