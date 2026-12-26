//! Which senders of a hub control or read are target only: this person's other machines control
//! them, and they control none of this person's machines (`hub_carrier_target_only.rs` has the
//! same rule for circuits). The platform refuses such a sender too; this machine does not rely on
//! that, as one hacked Cloud machine would otherwise start, stop and read chats here.
//!
//! Three sources, each enough: the hub's mark on the message (`Sender::cloud_machine`), the
//! carrier's list (`CarrierAnswer::target_peers`), and the address book (`BookDaemon::cloud`).
//! The last two are kept by key for as long as this process runs: an answer or a book that is
//! older, empty or missing takes no machine off. With none of the three (an older platform and a
//! machine it does not know as a Cloud machine, or a restart before the first answer and book)
//! `controlFrom` alone decides, as before.

use super::Hub;
use crate::mesh::{AddressBook, Sender};

impl Hub {
    /// Whether `from`, as the hub stamped it, is target only.
    pub(crate) fn mesh_target_only_sender(&self, from: &Sender) -> bool {
        from.cloud_machine
            || from.daemon_id.as_deref().is_some_and(|key| self.mesh_target_only(key))
    }

    /// Whether the machine whose hub `daemonId` is `key` is target only.
    pub(crate) fn mesh_target_only(&self, key: &str) -> bool {
        #[cfg(feature = "hub-carrier")]
        if self.hub_carrier.get().is_some_and(|carrier| carrier.names_target_only(key)) {
            return true;
        }
        self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).cloud_daemons.contains(key)
    }

    /// Keep the Cloud machines `book` names, by `daemonId`: a host name is not proof, and the
    /// person's own Mac may have the same one.
    pub(super) fn keep_cloud_daemons(&self, book: &AddressBook) {
        let cloud = book.daemons.iter().filter(|d| d.cloud).map(|d| d.daemon_id.clone());
        self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).cloud_daemons.extend(cloud);
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_target_only_tests.rs"]
mod tests;
