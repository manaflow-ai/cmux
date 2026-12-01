//! Part of `Hub`; see `hub/mod.rs`. RFD 0220 B8: the outbox asks for a message's path, not
//! just its host (cmuxterm-hq `docs/rfd/0220-one-router.md`, "Messages").
//!
//! - **Unreachable host.** A target `HOST/KEY` whose machine this daemon has not heard from for
//!   [`UNREACHABLE_MS`] (its peer link down and no mesh heartbeat newer than that) is
//!   unreachable. A delivery to it that has reached no one (`Delivery::reached_no_one`) does
//!   not wait out the day-long retry ladder: when the target session names a starter or lead
//!   (`mux.parent`, `spawnedBy`, `lane.reportsTo`, `parentId`) on a machine that answers, the
//!   message goes there under a `forwarded: HOST unreachable` line (`server/outbox.rs`
//!   `forward_to_successor`). A message with neither keeps its schedule and says why
//!   (`host.unreachable` in its status), so it shows instead of retrying quietly.
//! - **Path by delivery success.** Each attempt's outcome on the peer's link and on the mesh
//!   relay is counted per machine over the last [`WINDOW_MS`] ([`PathBook`]). The link is
//!   skipped for the relay while it failed most of its last attempts to that machine and the
//!   relay did better (`Hub::prefer_relay`). Which carrier the link itself runs on (direct, ssh,
//!   the hub) stays the link's own choice by RTT (`peer_paths.rs`).
//!
//! Memory is constant: [`MAX_HOSTS`] machines, [`SAMPLES`] outcomes each.

use super::*;
use std::collections::{HashMap, VecDeque};

/// No heartbeat and no link for this long: unreachable (RFD 0220, the cell record's "unknown").
pub const UNREACHABLE_MS: u64 = 120_000;

/// The start of a waiting delivery's error while its machine is unreachable and nobody else
/// takes it (`reason: host_unreachable` in its status).
pub const UNREACHABLE_PREFIX: &str = "host.unreachable: ";

/// A message open this long counts in [`Hub::stale_to_unreachable`] (the RFD's 10 min).
pub const STALE_MS: u64 = 10 * 60 * 1000;

/// How far back a path's delivery success counts.
pub const WINDOW_MS: u64 = 60 * 60 * 1000;

/// Outcomes kept per machine and path.
const SAMPLES: usize = 32;

/// Machines kept; the one written longest ago goes first.
const MAX_HOSTS: usize = 512;

/// Link attempts to a machine within the window before its success rate decides anything.
const MIN_LINK_ATTEMPTS: usize = 3;

/// The two ways an outbox attempt reaches a peer's machine.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MsgPath {
    /// The peer's own link (whatever carrier it runs on).
    Link,
    /// The mesh hub's relay (`mesh_send.rs`).
    Relay,
}

#[derive(Debug, Default)]
struct HostPaths {
    link: VecDeque<(u64, bool)>,
    relay: VecDeque<(u64, bool)>,
    written: u64,
}

/// Delivery success per machine and path over the last hour.
#[derive(Debug, Default)]
pub struct PathBook {
    hosts: HashMap<String, HostPaths>,
}

fn push(ring: &mut VecDeque<(u64, bool)>, at: u64, ok: bool) {
    if ring.len() >= SAMPLES {
        ring.pop_front();
    }
    ring.push_back((at, ok));
}

/// (attempts, successes) in `ring` within the window before `now`.
fn tally(ring: &VecDeque<(u64, bool)>, now: u64) -> (usize, usize) {
    ring.iter()
        .filter(|(at, _)| now.saturating_sub(*at) <= WINDOW_MS)
        .fold((0, 0), |(n, ok), (_, good)| (n + 1, ok + usize::from(*good)))
}

impl PathBook {
    /// One attempt to `host` on `path` ended: taken (`ok`) or not.
    pub fn record(&mut self, host: &str, path: MsgPath, ok: bool, now: u64) {
        if !self.hosts.contains_key(host) && self.hosts.len() >= MAX_HOSTS {
            if let Some(oldest) =
                self.hosts.iter().min_by_key(|(_, h)| h.written).map(|(k, _)| k.clone())
            {
                self.hosts.remove(&oldest);
            }
        }
        let h = self.hosts.entry(host.to_owned()).or_default();
        h.written = now;
        match path {
            MsgPath::Link => push(&mut h.link, now, ok),
            MsgPath::Relay => push(&mut h.relay, now, ok),
        }
    }

    /// Whether the relay goes before the link to `host`: the link failed most of at least
    /// [`MIN_LINK_ATTEMPTS`] attempts within the hour, and the relay's success rate is higher
    /// (or the relay has not been tried, so it is the untried better bet).
    pub fn prefer_relay(&self, host: &str, now: u64) -> bool {
        let Some(h) = self.hosts.get(host) else { return false };
        let (n, ok) = tally(&h.link, now);
        if n < MIN_LINK_ATTEMPTS || ok * 2 >= n {
            return false;
        }
        let (rn, rok) = tally(&h.relay, now);
        // ok/n < rok/rn, without division.
        rn == 0 || ok * rn < rok * n
    }

    /// `{host: {link: [attempts, ok], relay: [attempts, ok]}}` within the hour, for status.
    pub fn view(&self, now: u64) -> Value {
        let mut out = serde_json::Map::new();
        for (host, h) in &self.hosts {
            let (n, ok) = tally(&h.link, now);
            let (rn, rok) = tally(&h.relay, now);
            if n + rn > 0 {
                out.insert(host.clone(), json!({"link": [n, ok], "relay": [rn, rok]}));
            }
        }
        Value::Object(out)
    }
}

/// `target`'s machine and session key, for a `HOST/KEY` target.
fn split(target: &str) -> Option<(&str, &str)> {
    target.split_once('/').filter(|(h, k)| !h.is_empty() && !k.is_empty())
}

/// The starter or lead a dead row names, qualified to `HOST/KEY`: a bare id or name is a
/// session of the row's own machine (`lane_reports.rs`: a lane and its parent share a daemon).
pub fn successor_key(row: &Value, host: &str) -> Option<String> {
    let parent = crate::lane_death_watch::parent_of(row)?;
    Some(if parent.contains('/') { parent } else { format!("{host}/{parent}") })
}

impl Hub {
    /// The newest time this daemon heard from machine `host`: its mesh heartbeat, or its peer
    /// link's last answer. None for a machine this daemon does not know.
    fn host_heard_at(&self, host: &str) -> Option<u64> {
        let beat = self.mesh_book_beat(host);
        let seen = self.peer_by_name(host).map(|p| p.link().last_seen.unwrap_or(0));
        if beat.is_none() && seen.is_none() && !self.mesh_book_has_host(host) {
            return None;
        }
        Some(beat.unwrap_or(0).max(seen.unwrap_or(0)))
    }

    /// Whether machine `host` answers: this machine, a peer whose link is up, or one whose mesh
    /// heartbeat is under [`UNREACHABLE_MS`] old.
    pub(crate) fn host_answers(&self, host: &str, now: u64) -> bool {
        if super::own_host::is_own_machine_name(host) || super::mesh_rows::is_own_host(host) {
            return true;
        }
        if self.peer_by_name(host).is_some_and(|p| p.connected.load(Ordering::SeqCst)) {
            return true;
        }
        self.mesh_book_beat(host).is_some_and(|b| now.saturating_sub(b) < UNREACHABLE_MS)
    }

    /// `target`'s machine, when it is unreachable for a delivery made at `created_at`: known to
    /// this daemon, not answering, and silent for [`UNREACHABLE_MS`] counted from the later of
    /// when it was last heard and when the delivery was made (a machine never heard from since
    /// this daemon started is not called dead the moment a send is queued).
    pub(crate) fn unreachable_host(
        &self,
        target: &str,
        created_at: u64,
        now: u64,
    ) -> Option<String> {
        let (host, _) = split(target)?;
        if self.resolve(target).is_ok() || self.host_answers(host, now) {
            return None;
        }
        let heard = self.host_heard_at(host)?;
        (now.saturating_sub(heard.max(created_at)) >= UNREACHABLE_MS).then(|| host.to_owned())
    }

    /// Who takes a message to `target` (`HOST/KEY`) while its machine is unreachable: its starter
    /// or lead (`successor_key`), when that one is on a machine that answers and is not the
    /// target. The row is this daemon's peer row, else the mesh hub's book.
    pub(crate) fn message_successor(&self, target: &str, now: u64) -> Option<String> {
        let (host, _) = split(target)?;
        let row = self
            .resolve_remote(target)
            .map(|(_, _, row)| row)
            .or_else(|| self.mesh_book_row(target).map(|r| r.summary.value()))
            .or_else(|| {
                let id = self.mesh_book_resolve(target)?;
                self.mesh_book_row(&format!("{host}/{id}")).map(|r| r.summary.value())
            })?;
        let to = successor_key(&row, host)?;
        let (to_host, _) = split(&to)?;
        if to == target || to_host == host {
            return None;
        }
        let here =
            super::own_host::is_own_machine_name(to_host) || super::mesh_rows::is_own_host(to_host);
        if here {
            // A starter on this machine: addressed by its own key, which the local resolve takes.
            let key = &to[to_host.len() + 1..];
            return self.resolve(key).is_ok().then(|| key.to_owned());
        }
        self.host_answers(to_host, now).then_some(to)
    }

    /// One outbox attempt to `target`'s machine on `path` ended.
    pub(crate) fn note_message_path(&self, target: &str, path: MsgPath, ok: bool, now: u64) {
        if let Some((host, _)) = split(target) {
            self.message_paths
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .record(host, path, ok, now);
        }
    }

    /// Whether the outbox sends to `target` through the relay first (`PathBook::prefer_relay`).
    pub(crate) fn prefer_relay(&self, target: &str, now: u64) -> bool {
        split(target).is_some_and(|(host, _)| {
            self.message_paths.lock().unwrap_or_else(|e| e.into_inner()).prefer_relay(host, now)
        })
    }

    /// RFD 0220 B8's gauge: open messages older than [`STALE_MS`] to a machine that is
    /// unreachable now (target 0), as (all of them, those the hub may hold). One the hub may hold
    /// is never sent again another way (it would run twice); it lands when its machine is back.
    pub(crate) fn stale_to_unreachable(&self, now: u64) -> (usize, usize) {
        self.outbox
            .open_targets()
            .iter()
            .filter(|(_, made, _)| now.saturating_sub(*made) >= STALE_MS)
            .filter(|(target, made, _)| self.unreachable_host(target, *made, now).is_some())
            .fold((0, 0), |(n, held), (_, _, at_hub)| (n + 1, held + usize::from(*at_hub)))
    }

    /// `send --status --stats`'s `routes`: the gauge above and the path book.
    pub(crate) fn message_routes_view(&self, now: u64) -> Value {
        let paths = self.message_paths.lock().unwrap_or_else(|e| e.into_inner()).view(now);
        let (stale, held) = self.stale_to_unreachable(now);
        json!({"staleToUnreachable": stale, "staleHeldByHub": held, "paths": paths})
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "message_route_tests.rs"]
mod tests;
