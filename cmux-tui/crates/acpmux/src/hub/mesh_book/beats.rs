//! Part of `hub/mesh_book.rs`: when each machine the address book lists last said it runs.

use super::is_mine;
use crate::mesh::AddressBook;
use std::collections::BTreeMap;

/// Each of this person's machines the book lists, ssh peers included, with its newest heartbeat.
pub(crate) fn beats(
    book: &AddressBook,
    own_user: &str,
    own_daemon: Option<&str>,
) -> BTreeMap<String, u64> {
    let mut out = BTreeMap::new();
    for d in book.daemons.iter().filter(|d| is_mine(d, own_user, own_daemon, &|_| false)) {
        let seen = out.entry(d.host.clone()).or_insert(0);
        *seen = (*seen).max(d.last_seen_at);
    }
    out
}

/// Each of this person's machines the book lists, by its node key, with its last heartbeat (ms).
#[cfg(feature = "hub-carrier")]
pub(super) fn beats_by_key(
    book: &AddressBook,
    own_user: &str,
    own_daemon: Option<&str>,
) -> BTreeMap<String, u64> {
    book.daemons
        .iter()
        .filter(|d| !d.daemon_id.is_empty() && is_mine(d, own_user, own_daemon, &|_| false))
        .map(|d| (d.daemon_id.clone(), d.last_seen_at))
        .collect()
}
