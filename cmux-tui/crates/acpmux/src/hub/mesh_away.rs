//! Part of `Hub`; see `hub/mod.rs`. The person's machines the mesh hub lists no more as live: a
//! computer or VM that sleeps stops its heartbeats, and 30 s later the hub drops it. It is still
//! that person's machine, so `peers` keeps it with when it was last heard from (cmux#86695), and
//! its chats stay listed as last known (`mesh_book.rs`), as an ssh peer's do. A Cloud machine's
//! row says `paused` in `link`, the Cloud list's own word for one that sleeps.
//!
//! The hub says which joined machines sleep (`AddressBook::asleep`): one in neither of its lists
//! was deleted and is gone at once. Without that word a Cloud machine is dropped when it falls
//! silent, since a deleted one would look the same, and a person's own computer is kept.
//! `host rm` takes one out (`Hub::forget_away_machine`).
//!
//! Two computers can have one host name (an old and a new Mac). A machine is told by its hub
//! `daemonId`, never by its name: `peers`, keyed by host, hides one that sleeps while its
//! namesake is up, and keeps it and its chats.

use super::mesh_book::{MAX_BOOK_ROWS, is_mine, where_of};
use crate::mesh::AddressBook;
use crate::protocol::peer_state::MachineLink;
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet, HashSet};

/// The most kept, the longest silent dropped first: as many as the hub lists.
const MAX_AWAY: usize = 1024;

struct Machine {
    host: String,
    /// Its newest heartbeat (ms since the epoch).
    seen: u64,
    cloud: bool,
}

/// The machines gone from the book, by hub `daemonId`: a renamed machine is the same one.
#[derive(Default)]
pub(super) struct Away {
    /// Whose machines these are: another person's sign-in starts empty.
    user: String,
    /// The newest read's live machines, by `daemonId`.
    listed: BTreeMap<String, Machine>,
    machines: BTreeMap<String, Machine>,
    /// Taken out by the person while asleep: they stay out until they are live again.
    forgotten: BTreeSet<String>,
}

/// Whether hub daemon `id` is a joined machine's, which is the WireGuard key it joined with (32
/// bytes in base64). Any other id is an install signed in as its person, and the hub never lists
/// one of those as asleep.
fn joined(id: &str) -> bool {
    id.len() == 44
        && id.strip_suffix('=').is_some_and(|key| {
            key.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/'))
        })
}

impl Away {
    /// Takes a read of the hub by `own_user` on `own_daemon`; `skip` names the hosts listed some
    /// other way (ssh peers).
    pub(super) fn read(
        &mut self,
        book: &AddressBook,
        own_user: &str,
        own_daemon: Option<&str>,
        skip: &dyn Fn(&str) -> bool,
    ) {
        if self.user != own_user {
            *self = Self { user: own_user.to_owned(), ..Self::default() };
        }
        let listed = book
            .daemons
            .iter()
            .filter(|d| !d.daemon_id.is_empty() && is_mine(d, own_user, own_daemon, skip))
            .take(MAX_BOOK_ROWS)
            .map(|d| {
                let machine =
                    Machine { host: d.host.clone(), seen: d.last_seen_at, cloud: d.cloud };
                (d.daemon_id.clone(), machine)
            })
            .collect();
        self.machines.extend(std::mem::replace(&mut self.listed, listed));
        if let Some(asleep) = &book.asleep {
            let ids: HashSet<&str> = asleep.iter().map(|a| a.daemon_id.as_str()).collect();
            self.machines.retain(|id, m| ids.contains(id.as_str()) || !(m.cloud || joined(id)));
            self.forgotten.retain(|id| ids.contains(id.as_str()));
            let mine = asleep.iter().filter(|a| {
                a.user == own_user
                    && own_daemon != Some(a.daemon_id.as_str())
                    && !super::mesh_rows::is_own_host(&a.host)
            });
            for a in mine {
                let machine =
                    Machine { host: a.host.clone(), seen: a.last_seen_at, cloud: a.cloud };
                self.machines.insert(a.daemon_id.clone(), machine);
            }
        } else {
            self.machines.retain(|_, m| !m.cloud);
        }
        self.forgotten.retain(|id| !self.listed.contains_key(id));
        self.machines.retain(|id, m| {
            !self.listed.contains_key(id) && !self.forgotten.contains(id) && !skip(&m.host)
        });
        while self.machines.len() > MAX_AWAY {
            let oldest = self.machines.iter().min_by_key(|(_, m)| m.seen).map(|(id, _)| id.clone());
            let Some(oldest) = oldest else { break };
            self.machines.remove(&oldest);
        }
    }

    /// When machine `id` was last heard from, if it is one of these.
    pub(super) fn seen(&self, id: &str) -> Option<u64> {
        self.machines.get(id).map(|m| m.seen)
    }

    /// The machines a list keyed by host shows: the newest of each name, and none whose namesake
    /// is up.
    fn shown(&self) -> BTreeMap<&str, &Machine> {
        let up: HashSet<&str> = self.listed.values().map(|m| m.host.as_str()).collect();
        let mut shown: BTreeMap<&str, &Machine> = BTreeMap::new();
        for m in self.machines.values().filter(|m| !up.contains(m.host.as_str())) {
            let newest = shown.entry(m.host.as_str()).or_insert(m);
            if m.seen > newest.seen {
                *newest = m;
            }
        }
        shown
    }

    pub(super) fn hosts(&self) -> BTreeSet<String> {
        self.shown().into_keys().map(str::to_owned).collect()
    }

    /// Takes the sleeping machines named `host` out until they are live again: their ids.
    pub(super) fn forget(&mut self, host: &str) -> Vec<String> {
        let ids: Vec<String> = self
            .machines
            .iter()
            .filter(|(_, m)| m.host == host)
            .map(|(id, _)| id.clone())
            .collect();
        for id in &ids {
            self.machines.remove(id);
            self.forgotten.insert(id.clone());
        }
        ids
    }

    /// Their `peers` rows, as `mesh_book_hosts` lists a machine that is up; `sessions` counts one's.
    pub(super) fn rows(&self, sessions: impl Fn(&str) -> usize) -> Vec<Value> {
        let row = |(host, m): (&str, &Machine)| {
            let link = if m.cloud { MachineLink::Paused } else { MachineLink::Offline };
            json!({
                "name": host,
                "connected": false,
                "state": "offline",
                "link": link.as_str(),
                "via": "hub",
                "where": where_of(m.cloud),
                "lastSeen": m.seen,
                "sessions": sessions(host),
            })
        };
        self.shown().into_iter().map(row).collect()
    }
}

impl super::Hub {
    /// A Cloud machine was deleted from this computer: the hub's lists are read now, not at the
    /// next heartbeat, so it leaves at once. Again a little later, as the platform takes the
    /// machine off the hub just after it answers the delete.
    pub(crate) fn cloud_machine_deleted(self: &std::sync::Arc<Self>) {
        let hub = self.clone();
        self.scope.spawn_until_cancelled("cloud-machine-deleted", async move {
            for wait_ms in [0, 1_000, 3_000] {
                tokio::time::sleep(std::time::Duration::from_millis(wait_ms)).await;
                if !hub.list_on_mesh_now(std::time::Duration::from_secs(2)).await {
                    return;
                }
            }
        });
    }
}
