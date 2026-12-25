//! Part of `Hub`; see `hub/mod.rs`. The person's machines the mesh hub listed and lists no more: a
//! computer or VM that sleeps stops its heartbeats, and the hub forgets it 30 s later. It is still
//! that person's machine, so `peers` keeps it as `offline` with when it was last heard from
//! (cmux#86695), and its chats stay listed as last known (`mesh_book.rs`), as an ssh peer's do.
//! A Cloud machine's row says `paused` in `link`, the Cloud list's own word for one that sleeps.
//! No time ends that for a person's own computer. `host rm` takes one out
//! (`Hub::forget_away_machine`).

use crate::protocol::peer_state::MachineLink;
use serde_json::{Value, json};
use std::collections::BTreeMap;

/// The most kept, the longest gone dropped first.
const MAX_AWAY: usize = 64;

/// How long a Cloud machine is kept: a deleted one only falls silent, as a sleeping one does, and
/// the hub does not say which it is.
const CLOUD_KEPT_MS: u64 = 24 * 60 * 60 * 1000;

struct Machine {
    host: String,
    /// Its newest heartbeat (ms since the epoch).
    seen: u64,
    /// When a read first missed it (ms since the epoch).
    since: u64,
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
}

impl Away {
    /// Takes a read: `listed` is what it lists, `seen` and `cloud` say what the read before it
    /// said of a host, and `skip` names the hosts listed some other way (ssh peers).
    pub(super) fn read(
        &mut self,
        user: &str,
        listed: BTreeMap<String, String>,
        seen: impl Fn(&str) -> Option<u64>,
        cloud: impl Fn(&str) -> bool,
        skip: impl Fn(&str) -> bool,
        now: u64,
    ) {
        if self.user != user {
            *self = Self { user: user.to_owned(), ..Self::default() };
        }
        let before = std::mem::replace(&mut self.listed, listed);
        for (id, host) in before {
            if let Some(seen) = seen(&host) {
                let cloud = cloud(&host);
                self.machines.insert(id, Machine { host, seen, since: now, cloud });
            }
        }
        // One installed again has a new id on its old host.
        let hosts: std::collections::HashSet<&String> = self.listed.values().collect();
        self.machines.retain(|id, m| {
            !self.listed.contains_key(id)
                && !hosts.contains(&m.host)
                && !skip(&m.host)
                && !(m.cloud && now.saturating_sub(m.since) > CLOUD_KEPT_MS)
        });
        while self.machines.len() > MAX_AWAY {
            let oldest =
                self.machines.iter().min_by_key(|(_, m)| m.since).map(|(id, _)| id.clone());
            let Some(oldest) = oldest else { break };
            self.machines.remove(&oldest);
        }
    }

    /// When machine `host` was last heard from, if it is one of these.
    pub(super) fn seen(&self, host: &str) -> Option<u64> {
        self.machines.values().find(|m| m.host == host).map(|m| m.seen)
    }

    pub(super) fn hosts(&self) -> std::collections::BTreeSet<String> {
        self.machines.values().map(|m| m.host.clone()).collect()
    }

    /// Takes machine `host` out until the hub lists it again: whether it was one of these.
    pub(super) fn forget(&mut self, host: &str) -> bool {
        let before = self.machines.len();
        self.machines.retain(|_, m| m.host != host);
        self.machines.len() != before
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
