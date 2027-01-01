//! Part of `Hub`; see `mesh_book.rs`. The machines of the mesh hub's address book as `peers` lists
//! them: the ones that are up, and the ones that sleep (`mesh_away.rs`).

use super::*;

impl Hub {
    /// The machines the hub lists for this person, as `peers` lists an ssh peer: connected, with
    /// their session count and newest heartbeat; then the ones it stopped listing, offline.
    /// With each one's last health reading through the hub and when it came (`hub_health.rs`),
    /// as a direct peer's row carries its link's (`health`, `healthAt`), so placement weighs it.
    pub(in crate::hub) fn mesh_book_hosts(&self) -> Vec<Value> {
        let now = now_ms();
        let (mut rows, away): (Vec<Value>, Vec<Value>) = {
            let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
            // One walk of the rows for every host, not one per host.
            let mut counts: HashMap<(&str, bool), usize> = HashMap::new();
            for (bare, row) in book.rows.values() {
                *counts.entry((row.peer.as_str(), bare.last_known)).or_default() += 1;
            }
            let up = book
                .hosts
                .iter()
                .map(|(host, seen)| {
                    let count = counts.get(&(host.as_str(), false)).copied().unwrap_or(0);
                    let mut row = json!({
                        "name": host,
                        "connected": true,
                        "state": "connected",
                        "via": "hub",
                        "where": where_of(book.cloud_hosts.contains(host)),
                        "lastSeen": seen,
                        "sessions": count,
                    });
                    // What the machine's own heartbeat carried; a pulled reading newer than it
                    // replaces it below.
                    if let Some((at, reading)) = book.pushed.get(host)
                        && let Some(fields) = row.as_object_mut()
                    {
                        // Keep the time after the metrics expire: placement distinguishes a
                        // machine that has gone stale from one it has never heard from.
                        fields.insert("healthAt".into(), json!(at));
                        if now.saturating_sub(*at) <= PUSHED_FRESH_MS {
                            fields.insert("health".into(), reading.clone());
                        }
                    }
                    row
                })
                .collect();
            let sessions = |host: &str| counts.get(&(host, true)).copied().unwrap_or(0);
            (up, book.away.rows(sessions))
        };
        // Taken after the book's lock is let go: the two are never held together.
        let health = self.hub_health.lock().unwrap_or_else(|e| e.into_inner());
        for row in &mut rows {
            health.annotate_row(row, now);
        }
        rows.extend(away);
        rows
    }

    /// The hosts of the machines kept while they sleep (`mesh_away.rs`).
    pub(in crate::hub) fn mesh_book_down(&self) -> std::collections::BTreeSet<String> {
        self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).away.hosts()
    }

    /// Each peer's link state by its name: what a listed peer row says as `peerState`
    /// ([`listed_remote_row`]).
    pub(in crate::hub) fn peer_link_states(&self) -> HashMap<String, &'static str> {
        let mut states: HashMap<String, &'static str> =
            self.mesh_book_down().into_iter().map(|host| (host, "offline")).collect();
        states.extend(self.peers.load().values().map(|p| (p.name.clone(), p.state().as_str())));
        states
    }

    /// Takes sleeping machine `host` and its chats out of the lists, until the hub lists it again
    /// (`host rm`): whether it was one. A namesake that is up stays, with its own chats.
    pub(in crate::hub) fn forget_away_machine(&self, host: &str) -> bool {
        let (gone, down) = {
            let mut book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
            let ids = book.away.forget(host);
            if ids.is_empty() {
                return false;
            }
            let down = book.down.remove(host);
            let mut gone = Vec::new();
            book.rows.retain(|_, (bare, row)| {
                let keep = !ids.contains(&bare.daemon);
                if !keep {
                    gone.push(row.summary.value());
                }
                keep
            });
            (gone, down)
        };
        self.remote_sessions.write().writes += 1;
        for summary in gone {
            self.announce_remote(host, summary, "purged");
        }
        if down {
            self.events.origin_tee(host, OriginState::Removed, now_ms());
        }
        true
    }

    /// The machines the book lists or keeps and the `(host, id)` of each of its rows, copied under its
    /// lock: what the v2 list's reconcile compares its rows to (`list_tee.rs`).
    pub(in crate::hub) fn mesh_book_keys(
        &self,
    ) -> (Vec<(String, OriginState)>, Vec<(String, String)>) {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        let up = book.hosts.keys().map(|host| (host.clone(), OriginState::Connected));
        let down = book.away.hosts().into_iter().map(|host| (host, OriginState::Down));
        let hosts = up.chain(down).collect();
        let keys = book
            .rows
            .values()
            .map(|(_, r)| (r.peer.clone(), r.receipt.mux_session_id.clone()))
            .collect();
        (hosts, keys)
    }
}
