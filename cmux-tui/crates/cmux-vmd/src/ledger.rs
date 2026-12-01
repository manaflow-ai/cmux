//! The fleet's memory between placements (schema `vmd-ledger/v1`): starts it placed that no host record
//! shows yet, and start limits hosts taught by refusing. See [`crate::place`] for how placement reads it.

use serde::{Deserialize, Serialize};

use crate::place::{Class, HostCapacity};

pub const LEDGER_SCHEMA: &str = "vmd-ledger/v1";

/// A placed start nobody reported is dropped from the ledger after this long (a caller that died).
pub const PENDING_TTL_MS: u64 = 5 * 60 * 1000;
/// A learned start limit is forgotten this long after its last refusal.
pub const LEARNED_TTL_MS: u64 = 30 * 60 * 1000;

/// A start the fleet placed and nobody has reported back yet.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Pending {
    pub id: String,
    pub host: String,
    pub vcpus: u32,
    pub mem_mib: u64,
    pub at_unix_ms: u64,
}

/// A start limit a host taught us by refusing.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Learned {
    pub host: String,
    /// Starts the host takes at once.
    pub start_limit: u32,
    pub refusals: u32,
    /// Starts taken since the limit last moved; at `start_limit` of them it grows by one.
    #[serde(default)]
    pub taken: u32,
    pub last_refusal_unix_ms: u64,
    pub reason: String,
}

/// Starts in flight and learned limits, kept between `cmux-vmd fleet` runs (schema `vmd-ledger/v1`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Ledger {
    pub schema: String,
    #[serde(default)]
    pub pending: Vec<Pending>,
    #[serde(default)]
    pub learned: Vec<Learned>,
}

impl Default for Ledger {
    fn default() -> Self {
        Self { schema: LEDGER_SCHEMA.to_owned(), pending: Vec::new(), learned: Vec::new() }
    }
}

impl Ledger {
    /// Drops starts nobody reported within [`PENDING_TTL_MS`] and limits past [`LEARNED_TTL_MS`].
    pub fn expire(&mut self, now_ms: u64) {
        self.pending.retain(|p| now_ms.saturating_sub(p.at_unix_ms) <= PENDING_TTL_MS);
        self.learned.retain(|l| now_ms.saturating_sub(l.last_refusal_unix_ms) <= LEARNED_TTL_MS);
    }

    /// Counts on each record the starts placed after it was read, and sets each learned start limit.
    pub fn apply(&self, hosts: &mut [HostCapacity]) {
        for h in hosts.iter_mut() {
            for p in self.pending.iter().filter(|p| p.host == h.host && p.at_unix_ms > h.at_unix_ms)
            {
                h.committed_mib += p.mem_mib;
                h.vcpus_committed = h.vcpus_committed.saturating_add(p.vcpus);
                h.net_slots_free = h.net_slots_free.saturating_sub(1);
                h.starts_in_flight = h.starts_in_flight.saturating_add(1);
            }
            if let Some(l) = self.learned.iter().find(|l| l.host == h.host) {
                h.start_limit = Some(l.start_limit.max(1));
            }
        }
    }

    /// Records a start [`crate::place::place`] sent to `host`.
    pub fn placed(&mut self, id: &str, host: &str, class: &Class, now_ms: u64) {
        self.pending.push(Pending {
            id: id.to_owned(),
            host: host.to_owned(),
            vcpus: class.vcpus,
            mem_mib: class.mem_mib,
            at_unix_ms: now_ms,
        });
    }

    fn take(&mut self, host: &str, id: Option<&str>) -> Option<Pending> {
        let i = match id {
            Some(id) => self.pending.iter().position(|p| p.id == id && p.host == host),
            None => self.pending.iter().position(|p| p.host == host),
        }?;
        Some(self.pending.remove(i))
    }

    /// `host` started the machine: it leaves the ledger, and a learned limit grows by one after
    /// `start_limit` starts taken in a row.
    pub fn started(&mut self, host: &str, id: Option<&str>) {
        self.take(host, id);
        if let Some(l) = self.learned.iter_mut().find(|l| l.host == host) {
            l.taken += 1;
            if l.taken >= l.start_limit {
                l.start_limit += 1;
                l.taken = 0;
            }
        }
    }

    /// The start failed for a reason that is not capacity: it leaves the ledger, nothing is learned.
    pub fn failed(&mut self, host: &str, id: Option<&str>) {
        self.take(host, id);
    }

    /// `host` refused a start for capacity (a 429, a 409 placement memory, a full host): the limit it
    /// taught is the starts it held at once besides this one, at least 1, and never more than one known.
    /// Returns that limit.
    pub fn refused(&mut self, host: &str, id: Option<&str>, reason: &str, now_ms: u64) -> u32 {
        self.take(host, id);
        let held = u32::try_from(self.pending.iter().filter(|p| p.host == host).count())
            .unwrap_or(u32::MAX)
            .max(1);
        match self.learned.iter_mut().find(|l| l.host == host) {
            Some(l) => {
                l.start_limit = l.start_limit.min(held);
                l.refusals += 1;
                l.taken = 0;
                l.last_refusal_unix_ms = now_ms;
                reason.clone_into(&mut l.reason);
                l.start_limit
            }
            None => {
                self.learned.push(Learned {
                    host: host.to_owned(),
                    start_limit: held,
                    refusals: 1,
                    taken: 0,
                    last_refusal_unix_ms: now_ms,
                    reason: reason.to_owned(),
                });
                held
            }
        }
    }
}

#[cfg(test)]
#[path = "ledger_tests.rs"]
mod tests;
