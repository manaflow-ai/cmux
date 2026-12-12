//! Part of `Hub`, held by the team directory (`hub/team_directory.rs`). RFD 0170's shared documents (`cmux_team_messaging::doc_store`):
//! each document with its suggestions, grants, live room and access requests, answered by
//! `server/team_docs.rs`.
//!
//! In memory only: the documents last as long as the daemon. Presence is a lease, never stored.

use super::*;
use crate::no_panic::LockExt;
use cmux_team_messaging::doc_store::DocStore;

#[derive(Default)]
pub(crate) struct TeamDocsCell {
    store: StdMutex<DocStore>,
}

impl TeamDocsCell {
    /// Run `f` over the store under its lock.
    pub(crate) fn with<T>(&self, f: impl FnOnce(&mut DocStore) -> T) -> T {
        f(&mut self.store.lock_or_recover())
    }
}

impl Hub {
    pub(crate) fn team_docs(&self) -> &TeamDocsCell {
        &self.team_directory.docs
    }
}
