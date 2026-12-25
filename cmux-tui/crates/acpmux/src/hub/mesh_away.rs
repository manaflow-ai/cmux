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

use crate::mesh::BookAsleep;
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
    /// The newest read's machines, by `daemonId`, to their host.
    listed: BTreeMap<String, String>,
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
    /// Takes a read: `listed` is what it lists as live and `asleep` as sleeping, `seen` and
    /// `cloud` say what the read before it said of a host, and `skip` names the hosts listed some
    /// other way (ssh peers).
    pub(super) fn read(
        &mut self,
        user: &str,
        listed: BTreeMap<String, String>,
        asleep: Option<&[BookAsleep]>,
        seen: impl Fn(&str) -> Option<u64>,
        cloud: impl Fn(&str) -> bool,
        skip: impl Fn(&str) -> bool,
    ) {
        if self.user != user {
            *self = Self { user: user.to_owned(), ..Self::default() };
        }
        let before = std::mem::replace(&mut self.listed, listed);
        for (id, host) in before {
            if let Some(seen) = seen(&host) {
                let cloud = cloud(&host);
                self.machines.insert(id, Machine { host, seen, cloud });
            }
        }
        if let Some(asleep) = asleep {
            let ids: HashSet<&str> = asleep.iter().map(|a| a.daemon_id.as_str()).collect();
            self.machines.retain(|id, m| ids.contains(id.as_str()) || !(m.cloud || joined(id)));
            self.forgotten.retain(|id| ids.contains(id.as_str()));
            for a in asleep.iter().filter(|a| a.user == user) {
                let machine =
                    Machine { host: a.host.clone(), seen: a.last_seen_at, cloud: a.cloud };
                self.machines.insert(a.daemon_id.clone(), machine);
            }
        } else {
            self.machines.retain(|_, m| !m.cloud);
        }
        self.forgotten.retain(|id| !self.listed.contains_key(id));
        // One installed again has a new id on its old host.
        let hosts: HashSet<&String> = self.listed.values().collect();
        self.machines.retain(|id, m| {
            !self.listed.contains_key(id)
                && !self.forgotten.contains(id)
                && !hosts.contains(&m.host)
                && !skip(&m.host)
        });
        while self.machines.len() > MAX_AWAY {
            let oldest = self.machines.iter().min_by_key(|(_, m)| m.seen).map(|(id, _)| id.clone());
            let Some(oldest) = oldest else { break };
            self.machines.remove(&oldest);
        }
    }

    /// When machine `host` was last heard from, if it is one of these.
    pub(super) fn seen(&self, host: &str) -> Option<u64> {
        self.machines.values().find(|m| m.host == host).map(|m| m.seen)
    }

    pub(super) fn hosts(&self) -> BTreeSet<String> {
        self.machines.values().map(|m| m.host.clone()).collect()
    }

    /// Takes machine `host` out until it is live again: whether it was one of these.
    pub(super) fn forget(&mut self, host: &str) -> bool {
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
        !ids.is_empty()
    }

    /// Their `peers` rows, as `mesh_book_hosts` lists a machine that is up; `sessions` counts one's.
    pub(super) fn rows(&self, sessions: impl Fn(&str) -> usize) -> impl Iterator<Item = Value> {
        self.machines.values().map(move |m| {
            let link = if m.cloud { MachineLink::Paused } else { MachineLink::Offline };
            json!({
                "name": m.host,
                "connected": false,
                "state": "offline",
                "link": link.as_str(),
                "via": "hub",
                "where": super::mesh_book::where_of(m.cloud),
                "lastSeen": m.seen,
                "sessions": sessions(&m.host),
            })
        })
    }
}
