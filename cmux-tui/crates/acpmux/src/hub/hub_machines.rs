//! The person's other machines the hub lists, by hub id (`daemonId`), for readers that tie a
//! saved peer to one of them (`_acpmux/peers`, `_acpmux/machine_routes`).

use serde_json::{Value, json};

use super::super::Hub;
use super::where_of;

impl Hub {
    /// `hubMachines` of `_acpmux/peers`: every other machine of this person the hub lists now,
    /// `{daemonId, host, where}`, the ones an ssh peer's name hides from `peers` included. A
    /// reader ties an ssh peer to one by its `hubId`, never by its name.
    pub(crate) fn mesh_book_machine_rows(&self) -> Vec<Value> {
        #[cfg(not(feature = "hub-carrier"))]
        return Vec::new();
        #[cfg(feature = "hub-carrier")]
        {
            let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
            book.machines
                .iter()
                .map(|(key, host)| {
                    let cloud = book.cloud_hosts.contains(host);
                    json!({"daemonId": key, "host": host, "where": where_of(cloud)})
                })
                .collect()
        }
    }

    /// `(name, hub daemonId)` of each saved peer named `name` (any case) whose machine is known
    /// (`Peer::hub_machine_id`).
    pub(crate) fn hub_ids_of_peers_named(&self, name: &str) -> Vec<(String, String)> {
        self.peers
            .load()
            .values()
            .filter(|p| p.name.eq_ignore_ascii_case(name))
            .filter_map(|p| Some((p.name.clone(), p.hub_machine_id()?)))
            .collect()
    }
}
