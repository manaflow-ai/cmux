//! What a person types at a command they run on another machine.

use crate::client::WorkspaceClient;

impl WorkspaceClient {
    /// A person types BYTES at a command they run here, before they are sent
    /// ([`crate::connection::ClientConnection::person_acts`]). What their terminal writes by itself
    /// is none of it.
    pub fn person_types(&self, bytes: &[u8]) {
        if !crate::person_acts::only_reports(bytes) {
            self.multiplexer.person_acts();
        }
    }
}
