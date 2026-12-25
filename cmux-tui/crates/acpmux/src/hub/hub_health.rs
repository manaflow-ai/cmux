//! Part of `Hub`; see `hub/mod.rs`. The health of the machines only the mesh hub reaches
//! (`mesh_book.rs`), so placement weighs them as it weighs a direct peer (`placement.rs`).
//!
//! A direct peer's link asks its health every minute (`peer_health.rs`); a machine only the hub
//! lists has no link, so placement on one read "resources unknown" (a lane VM,
//! 2026-11-24: every fleet host was hub-only, and `machine pick` refused each). Here the asker
//! reads each one through the hub with an `_acpmux/host_health` read (`server/mesh_read.rs`),
//! and keeps the newest answer by machine. Asked only while something places: a placement asks
//! (`server/place.rs`), and for [`INTEREST`] after it a refresh asks again once readings are
//! [`EVERY`] old, so an idle daemon sends the hub nothing. At most one ask per machine is out at
//! a time, [`IN_FLIGHT`] at once, and none more often than [`EVERY`]: with N machines that is N
//! small reads a minute while placing, each answer at most `HEALTH_BYTES`.

use super::*;
use std::collections::{BTreeMap, BTreeSet};

/// How often one machine is asked, as a direct peer's link asks (`peer_health.rs`).
pub(crate) const EVERY_MS: u64 = 60_000;

/// How long after a placement the readings are kept fresh.
pub(crate) const INTEREST_MS: u64 = 15 * 60_000;

/// The most health reads out at once.
pub(crate) const IN_FLIGHT: usize = 8;

/// The most machines kept: as many as the book lists rows (`mesh_book.rs`).
const MAX_HOSTS: usize = 2048;

#[derive(Default)]
pub(crate) struct HubHealth {
    /// Each machine's newest reading and when it came (ms).
    readings: BTreeMap<String, (u64, Value)>,
    /// When each machine was last asked (ms), answered or not.
    asked: BTreeMap<String, u64>,
    /// The machines whose ask is still out.
    out: BTreeSet<String>,
    /// When each machine's newest ask failed (ms), cleared by an answer: a reading older than
    /// it is not believed (`placement/reach.rs`, `healthFailedAt`).
    failed: BTreeMap<String, u64>,
    /// Until when a placement wants fresh readings (ms).
    interest_until: u64,
}

impl HubHealth {
    /// The newest reading of `host` and when it came.
    pub(crate) fn reading(&self, host: &str) -> Option<(u64, Value)> {
        self.readings.get(host).cloned()
    }

    /// Of `hosts`, the ones to ask now at `now`, marked asked: none asked within [`EVERY_MS`],
    /// none whose ask is out, and no more than [`IN_FLIGHT`] out in all.
    pub(crate) fn due(&mut self, hosts: &[String], now: u64) -> Vec<String> {
        let mut due = Vec::new();
        for host in hosts {
            if self.out.len() >= IN_FLIGHT {
                break;
            }
            let recent = self.asked.get(host).is_some_and(|at| now.saturating_sub(*at) < EVERY_MS);
            if recent || self.out.contains(host) {
                continue;
            }
            self.asked.insert(host.clone(), now);
            self.out.insert(host.clone());
            due.push(host.clone());
        }
        due
    }

    /// `host`'s ask ended at `now`: with its reading, or with none (the reading kept as it was,
    /// and the failure's time kept, so placement passes the host over until one answers).
    pub(crate) fn answered(&mut self, host: &str, reading: Option<Value>, now: u64) -> bool {
        self.out.remove(host);
        let Some(v) = reading else {
            if self.failed.contains_key(host) || self.failed.len() < MAX_HOSTS {
                self.failed.insert(host.to_owned(), now);
            }
            return false;
        };
        self.failed.remove(host);
        if self.readings.contains_key(host) || self.readings.len() < MAX_HOSTS {
            self.readings.insert(host.to_owned(), (now, v));
            return true;
        }
        false
    }

    /// When `host`'s newest ask failed, if it did and none answered since.
    pub(crate) fn failed_at(&self, host: &str) -> Option<u64> {
        self.failed.get(host).copied()
    }

    /// Whether `host` currently has a health ask in flight.
    pub(crate) fn in_flight(&self, host: &str) -> bool {
        self.out.contains(host)
    }

    /// Overlay this cache's pulled reading (when newer than any pushed `healthAt`, withholding
    /// expired metrics past `STALE_MS`) and any failed-ask timestamp onto a hub host row.
    pub(crate) fn annotate_row(&self, row: &mut Value, now: u64) {
        let Some(name) = row.get("name").and_then(Value::as_str).map(str::to_owned) else {
            return;
        };
        let failed_at = self.failed_at(&name);
        let pushed_at = row.get("healthAt").and_then(Value::as_u64);
        if let Some((at, reading)) = self.reading(&name)
            && pushed_at.is_none_or(|pushed| at > pushed)
            && let Some(fields) = row.as_object_mut()
        {
            fields.insert("healthAt".into(), json!(at));
            if now.saturating_sub(at) <= crate::placement::reach::STALE_MS {
                fields.insert("health".into(), reading);
            } else {
                fields.remove("health");
            }
        }
        // Its newest read failed: placement passes it over (`placement/reach.rs`).
        if let Some(failed) = failed_at
            && let Some(fields) = row.as_object_mut()
        {
            fields.insert("healthFailedAt".into(), json!(failed));
        }
    }
}

impl Hub {
    /// Hub hosts with a fresh `lastSeen` heartbeat (`<= STALE_MS`) that lack fresh pushed health.
    pub(crate) fn mesh_live_pull_hosts(&self, now: u64) -> Vec<String> {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        book.hosts
            .iter()
            .filter(|(host, seen)| {
                **seen > 0
                    && now.saturating_sub(**seen) <= crate::placement::reach::STALE_MS
                    && book.pushed.get(*host).is_none_or(|(at, _)| {
                        now.saturating_sub(*at) > super::mesh_book::PUSHED_FRESH_MS
                    })
            })
            .map(|(host, _)| host.clone())
            .collect()
    }
}

impl HubHealth {
    /// Only the machines `listed` names are kept.
    pub(crate) fn retain(&mut self, listed: &BTreeSet<String>) {
        self.readings.retain(|h, _| listed.contains(h));
        self.failed.retain(|h, _| listed.contains(h));
        self.asked.retain(|h, _| listed.contains(h) || self.out.contains(h));
    }

    /// A placement at `now`: readings are kept fresh until [`INTEREST_MS`] after it. Whether a
    /// refresh loop was already running (it was wanted until after `now`).
    pub(crate) fn interested(&mut self, now: u64) -> bool {
        let running = self.interest_until > now;
        self.interest_until = now + INTEREST_MS;
        running
    }

    /// Whether a refresh at `now` is still wanted.
    pub(crate) fn wanted(&self, now: u64) -> bool {
        self.interest_until > now
    }
}

/// One address-book snapshot. Fresh pushes suppress pulls but still belong to the cache.
#[derive(Default)]
pub(crate) struct HealthHosts {
    pub(crate) listed: BTreeSet<String>,
    pub(crate) pull: Vec<String>,
}

impl HealthHosts {
    pub(crate) fn due(&self, cache: &mut HubHealth, now: u64) -> Vec<String> {
        cache.retain(&self.listed);
        cache.due(&self.pull, now)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "hub_health_tests.rs"]
mod tests;
