//! One Mac's sidebar document on the phone, kept current by the rows its daemon sends
//! (`sidebar-doc-changed`, capability `sidebar-doc-deltas-v1`). The rule lives in
//! `cmux_mobile_workspaces_list::doc_follow`; this module only binds it.
//!
//! Before, the phone read `sidebar.get` whole after every change of the Mac's tree: 38 to 41 KB on
//! the wire each on a Mac with 1,200 to 1,400 workspaces, 24 to 30 times while the Mac added 100
//! workspaces (2026-12-11). Swift keeps the bytes of the reply it draws from and this object;
//! it never patches a document itself.
//!
//! Threads: one line's `WorkspaceSync` owns a follower and calls it off the main thread, one call
//! at a time; the lock only makes the object `Sync`.

use std::sync::{Arc, Mutex};

use cmux_mobile_workspaces_list::doc_follow::{DocFollow, Step};

/// What a `sidebar-doc-changed` event did to the document held.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum SidebarDocStep {
    /// The rows are in: `document` is the document now, as a `sidebar.get` reply.
    Applied { document: Vec<u8> },
    /// Nothing changed: the event is at or below the revision held.
    Held,
    /// The document held may not be the Mac's: read `sidebar.get` again and make a new follower.
    Reread,
}

/// A `sidebar.get` reply followed by its changed rows.
#[derive(uniffi::Object)]
pub struct SidebarDocFollower {
    follow: Mutex<DocFollow>,
}

/// The follower of the document in `reply` (a whole `sidebar.get` reply), or nil when this build
/// does not read that document whole (a newer Mac's row kind or field): the phone then reads the
/// document again after each change, as before.
#[uniffi::export]
pub fn sidebar_doc_follower(reply: Vec<u8>) -> Option<Arc<SidebarDocFollower>> {
    DocFollow::load(&reply).map(|follow| Arc::new(SidebarDocFollower { follow: Mutex::new(follow) }))
}

#[uniffi::export]
impl SidebarDocFollower {
    /// The revision of the document held.
    pub fn revision(&self) -> u64 {
        self.follow.lock().unwrap_or_else(std::sync::PoisonError::into_inner).revision()
    }

    /// Takes one `sidebar-doc-changed` event line.
    pub fn apply(&self, event: Vec<u8>) -> SidebarDocStep {
        match self.follow.lock().unwrap_or_else(std::sync::PoisonError::into_inner).apply(&event) {
            Step::Applied(document) => SidebarDocStep::Applied { document },
            Step::Held => SidebarDocStep::Held,
            Step::Reread => SidebarDocStep::Reread,
        }
    }
}

#[cfg(test)]
#[path = "sidebar_doc_tests.rs"]
mod tests;
