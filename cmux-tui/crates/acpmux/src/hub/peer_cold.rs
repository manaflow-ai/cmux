//! Part of `Hub`; see `hub/mod.rs`. A peer whose link has been down
//! [`crate::peer_link::COLD_AFTER_MS`] goes cold: its rows leave memory for its cache file
//! (`peers/<name>.json`, `peer_cache.rs`), and a list, a watch, a lookup and a cache save no longer
//! walk them. Its retries are hourly by then (`Link::retry_delay`).
//!
//! Leo, 2026-12-04, asked why the daemon tracks 983 chats that are not running. On
//! one Mac that morning the NIGHTLY's daemon held 8,284 rows, 6,626 of them the last-known
//! chats of 99 machines whose links were down (91 of them for 18 to 22 hours), and every
//! `_acpmux/sessions`, `bg/list`, `info` and `status` walked or copied them: 3.5 cores and
//! 1.4 to 2.3 GB resident. A dead machine's chats are not running; this daemon keeps only what it
//! needs to answer for them (the refusal `peer_unreachable`, `peer_down_for`), not the rows.
//!
//! - Cold when: the peer's link is down and its outage is older than `COLD_AFTER_MS`, nothing used
//!   it in [`WARM_FOR`] (`Peer::unused_for`), no client is attached to one of its chats and no
//!   delivery waits for one (`Hub::keeps_peer`), it is not leased, and none of its rows was a chat
//!   working or asking a person when the link went (`peer_idle::live`).
//! - The rows go as a purge does (watchers hear `purged`), after one last save of the cache file
//!   that succeeded; the peer's list position is dropped, so its next link reads its whole list.
//! - Cold, the cache is never saved over (it would write an empty list): `save_peer_cache_now`
//!   skips the peer, and a restart that finds its saved outage past the bound leaves the rows on
//!   disk too (`load_peer_cache`).
//! - Warm again when the peer lists again (a link that comes back, `apply_peer_notice`), or on
//!   demand: a list that names the peer (`_acpmux/sessions {peer}`) reads its rows back from disk,
//!   last-known as at a start, and they stay [`WARM_FOR`] before the sweep may take them again.
//!
//! The sweep runs each [`SWEEP_EVERY`] on the hub's scope ([`Hub::peer_cold_worker`]) and ends
//! with it.

use super::*;
use std::time::{Duration, Instant};

/// How often the sweep looks for peers that went cold.
pub(super) const SWEEP_EVERY: Duration = Duration::from_secs(60);

/// How long a peer used, or read back on demand, stays warm before the sweep may take its rows
/// (none in a test, which seeds the outage's age instead).
pub(super) const WARM_FOR: Duration =
    if cfg!(test) { Duration::ZERO } else { Duration::from_secs(10 * 60) };

impl Hub {
    /// Whether peer `name`'s rows are on disk only.
    pub(crate) fn is_cold_peer(&self, name: &str) -> bool {
        matches!(self.cold_peers.lock().unwrap_or_else(|e| e.into_inner()).get(name), Some(None))
    }

    /// Peer `name` listed again (or left): it is no longer cold.
    pub(super) fn peer_warmed(&self, name: &str) {
        self.cold_peers.lock().unwrap_or_else(|e| e.into_inner()).remove(name);
    }

    /// Marks peer `name` cold (its rows on disk only).
    pub(super) fn mark_peer_cold(&self, name: &str) {
        self.cold_peers.lock().unwrap_or_else(|e| e.into_inner()).insert(name.to_owned(), None);
    }

    /// Whether a saved outage that started at `down_since` is past the bound at `now`.
    pub(super) fn outage_is_cold(down_since: Option<u64>, now: u64) -> bool {
        down_since.is_some_and(|at| now.saturating_sub(at) >= crate::peer_link::COLD_AFTER_MS)
    }

    /// Whether `peer`'s rows may leave memory now (module docs).
    fn cold_due(&self, peer: &crate::peer::Peer, now: u64) -> bool {
        use std::sync::atomic::Ordering::SeqCst;
        if peer.leased || peer.connected.load(SeqCst) || !peer.link().cold(now) {
            return false;
        }
        if peer.unused_for() < WARM_FOR {
            return false;
        }
        match self.cold_peers.lock().unwrap_or_else(|e| e.into_inner()).get(&peer.name) {
            Some(None) => return false,
            Some(Some(read_at)) if read_at.elapsed() < WARM_FOR => return false,
            _ => {}
        }
        if self.peer_leases.lock().unwrap_or_else(|e| e.into_inner()).contains_key(&peer.name) {
            return false;
        }
        !self.keeps_peer(peer)
    }

    /// One pass: every peer that is due goes cold. Answers how many rows left memory.
    pub(crate) fn sweep_cold_peers(&self) -> usize {
        let now = now_ms();
        let peers: Vec<Arc<crate::peer::Peer>> = self.peers.load().values().cloned().collect();
        let mut gone = 0;
        for peer in peers {
            if self.shutting_down() {
                break;
            }
            if !self.remote_sessions.read().has_peer(&peer.name) || !self.cold_due(&peer, now) {
                continue;
            }
            gone += self.make_peer_cold(&peer);
        }
        if gone > 0 {
            tracing::info!(rows = gone, "peers down past the cold bound: their rows left memory");
        }
        gone
    }

    /// Takes `peer`'s rows out of memory once its cache file holds them (module docs). Answers
    /// how many went; none when the save failed, the peer came back, or a row is live.
    fn make_peer_cold(&self, peer: &Arc<crate::peer::Peer>) -> usize {
        use std::sync::atomic::Ordering;
        if self.store.peer_cache_dir().is_none() {
            return 0;
        }
        // The disk copy first, current to the rows held now. A failed save leaves the rows.
        self.save_peer_cache_now(&peer.name, peer.generation, true);
        if peer.cache_flushed_seq.load(Ordering::Acquire)
            < peer.cache_dirty_seq.load(Ordering::SeqCst)
        {
            return 0;
        }
        let writer = self.peer_cache_writer(&peer.name);
        let gone = {
            let _writer = writer.lock().unwrap_or_else(|e| e.into_inner());
            let mut map = self.remote_sessions.write();
            let current = self.peer(&peer.name).is_some_and(|p| p.generation == peer.generation);
            if !current || peer.connected.load(Ordering::SeqCst) {
                return 0;
            }
            // A row changed since the save: the next pass saves and takes them.
            if peer.cache_flushed_seq.load(Ordering::Acquire)
                < peer.cache_dirty_seq.load(Ordering::SeqCst)
            {
                return 0;
            }
            if map.of_peer(&peer.name).any(|(_, r)| super::peer_idle::live(&r.summary.value())) {
                return 0;
            }
            let gone: Vec<Value> =
                map.take_peer(&peer.name).into_iter().map(|(_, r)| r.summary.value()).collect();
            self.mark_peer_cold(&peer.name);
            peer.remote_rows_epoch.fetch_add(1, Ordering::Release);
            gone
        };
        // Its next link reads the whole list: a follow from this position would build on rows
        // that are not here.
        peer.forget_list_cursor();
        let n = gone.len();
        self.announce_remote_rows(&peer.name, gone.into_iter().map(|s| (s, "purged")));
        n
    }

    /// A list that names peer `name` while it is cold reads its rows back from its cache file,
    /// last-known as at a start (`load_peer_cache`); they stay [`WARM_FOR`]. Answers whether it
    /// read them.
    pub(crate) fn read_cold_peer(&self, name: &str) -> bool {
        if !self.is_cold_peer(name) {
            return false;
        }
        let Some(peer) = self.peer(name) else {
            self.peer_warmed(name);
            return false;
        };
        self.cold_peers
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(name.to_owned(), Some(Instant::now()));
        self.load_peer_rows(&peer, true);
        true
    }

    /// Starts the sweep (module docs) on the hub's scope. Parks with no timer when no peers exist.
    pub fn peer_cold_worker(self: &Arc<Self>) -> tokio::task::JoinHandle<Option<()>> {
        let weak = Arc::downgrade(self);
        self.scope.spawn_until_cancelled("peer-cold", async move {
            loop {
                let Some(hub) = weak.upgrade() else { return };
                if hub.shutting_down() {
                    return;
                }
                if hub.peers.load().is_empty() {
                    let wake = hub.peers.added_notify();
                    let notified = wake.notified();
                    tokio::pin!(notified);
                    notified.as_mut().enable();
                    if hub.peers.load().is_empty() {
                        drop(hub);
                        notified.await;
                        continue;
                    }
                }
                drop(hub);
                tokio::time::sleep(SWEEP_EVERY).await;
                let Some(hub) = weak.upgrade() else { return };
                if hub.shutting_down() {
                    return;
                }
                if hub.peers.load().is_empty() {
                    continue;
                }
                // Off the runtime's workers: a save and a walk of a peer's rows.
                let sweep = hub.clone();
                let _ = tokio::task::spawn_blocking(move || sweep.sweep_cold_peers()).await;
            }
        })
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "peer_cold_tests.rs"]
mod tests;
