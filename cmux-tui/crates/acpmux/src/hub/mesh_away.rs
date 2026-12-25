//! Part of `Hub`; see `hub/mod.rs`. The person's machines the mesh hub listed and lists no more: a
//! computer or VM that sleeps stops its heartbeats, and the hub forgets it 30 s later. It is still
//! that person's machine, so `peers` keeps it as `offline` with when it was last heard from
//! (cmux#86695), as an ssh peer that does not answer is kept.

use serde_json::{Value, json};
use std::collections::BTreeMap;

/// The most kept, the longest gone dropped first.
const MAX_AWAY: usize = 64;

/// How long a Cloud machine is kept: the Cloud list has each one, asleep or not, until it is
/// deleted, and nothing tells this daemon of a delete.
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

    /// Their `peers` rows, as `mesh_book_hosts` lists a machine that is up.
    pub(super) fn rows(&self) -> impl Iterator<Item = Value> + '_ {
        self.machines.values().map(|m| {
            json!({
                "name": m.host,
                "connected": false,
                "state": "offline",
                "via": "hub",
                "where": super::mesh_book::where_of(m.cloud),
                "lastSeen": m.seen,
                "sessions": 0,
            })
        })
    }
}
