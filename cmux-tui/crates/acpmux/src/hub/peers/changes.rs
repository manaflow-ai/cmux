//! A peer's changed row (`PeerNotice::SessionChanged`, not a purge) in three steps: built before
//! the rows writer lock ([`Hub::session_change_build`]), put in the table under it
//! ([`Hub::session_change_apply`]), then announced once it is released
//! ([`Hub::session_change_announce`]).
//!
//! A peer notice shard puts a run of changed rows under one taking of the writer lock
//! ([`Hub::apply_session_changes`]). Taken once per row, the lock was the round's serial step:
//! 2000 sessions' turns across a dozen peers were 2000 takings of one mutex by 16 shards, each
//! a copy of the table's touched nodes and a publish, and each one found held handed its worker
//! off (`RemoteTable::fence`). The coordinator drained prompts at ~0.85 ms each, 1.6 s for a
//! round's last reply (sessions-2000-attached, coord-sim fanin `FANIN_PERF_ROLE` profiles:
//! 44k off-CPU samples waiting on that lock under `apply_peer_notice_rows`).

use super::*;
use crate::hub::remote_rows::RemoteRows;

/// A run's bound: one writer hold never covers more rows than this.
pub(in crate::hub) const CHANGES_PER_HOLD: usize = 256;

/// One changed row of a peer, built before the rows writer lock.
pub(in crate::hub) struct SessionChange {
    peer: String,
    generation: u64,
    mux_id: String,
    kind: String,
    seq: u64,
    id: String,
    receipt: Option<SessionReceipt>,
    /// The row as it came, its tools kept from `base`.
    summary: Value,
    /// The row as it came when it took `base`'s tools: one built again starts from it.
    plain: Option<Value>,
    /// The row published when this one was built.
    base: Option<Arc<RemoteSession>>,
    row: PeerRow,
    /// The row the table took, announced once the lock is released; None when it took none.
    announced: Option<PeerRow>,
    /// The same session's changes queued ahead of this one in its run (`kind`, `seq`), in the
    /// order they came: announced with this row, never built or put in the table themselves.
    earlier: Vec<(String, u64)>,
}

impl SessionChange {
    pub(in crate::hub) fn peer(&self) -> &str {
        &self.peer
    }
}

impl Hub {
    /// A changed row built (its tools kept, its text written) from the row last published,
    /// before the locks: under them only a check that it is still the row there, else built
    /// again from the one there. Built under the locks, every peer's notices waited on each
    /// row's text (a round of 2000 sessions' turns).
    pub(in crate::hub) fn session_change_build(
        &self,
        peer: &str,
        generation: u64,
        mux_id: String,
        session: Arc<Value>,
        kind: String,
        seq: u64,
    ) -> Option<SessionChange> {
        let summary = Self::remote_summary(peer, Arc::unwrap_or_clone(session));
        let receipt = session_receipt(&summary)?;
        let id = receipt.qualified_id();
        let base = self.remote_sessions.read().find_mux(peer, &mux_id).map(|(_, r)| Arc::clone(r));
        // The tools a row takes from `base` are not its own: one built again starts from the
        // summary as it came.
        let previous = base.as_ref().map(|r| &r.summary);
        let plain = (summary.get("tools").is_none() && previous.is_some_and(|p| p.has_tools()))
            .then(|| summary.clone());
        let summary = Self::retain_summary_tools(summary, previous);
        let row = PeerRow::new(&summary);
        Some(SessionChange {
            peer: peer.to_owned(),
            generation,
            mux_id,
            kind,
            seq,
            id,
            receipt: Some(receipt),
            summary,
            plain,
            base,
            row,
            announced: None,
            earlier: Vec::new(),
        })
    }

    /// Puts a built row in the table, under the rows writer lock (`map` is its copy). False when
    /// its peer instance is gone, and nothing changed.
    pub(in crate::hub) fn session_change_apply(
        &self,
        map: &mut RemoteRows,
        change: &mut SessionChange,
    ) -> bool {
        self.session_change_apply_with(map, change, |peer, mux_id, created| {
            self.peer_snapshots.listed(peer, vec![(mux_id, created)], false);
        })
    }

    fn session_change_apply_with(
        &self,
        map: &mut RemoteRows,
        change: &mut SessionChange,
        on_listed: impl FnOnce(&str, String, Option<u64>),
    ) -> bool {
        let Some(current) =
            self.peers.get(&change.peer).filter(|p| p.generation == change.generation)
        else {
            return false;
        };
        // A closed row not held here that the closed rows' bound would drop at once
        // (`peer_closed_bound.rs`): taken, it went to every watcher whole, then went again as a
        // purge, and the peer's next change of that chat (its cold archive, its time breakdown)
        // did both again. On a Mac linked to 124 machines that was about 600 rows and 600
        // purges a minute, 95 KB/s to each watcher, a phone's chat list among them, for chats
        // no list showed (2026-11-30). Not taken, not announced: the bound keeps the same rows.
        if change.row.closed()
            && map.find_mux(&change.peer, &change.mux_id).is_none()
            && map.closed_past_on_arrival(
                &change.peer,
                change.row.updated_ms(),
                &change.id,
                crate::hub::peer_closed_bound::CLOSED_KEPT,
            )
        {
            return false;
        }
        let Some(receipt) = change.receipt.take() else { return false };
        current.purge_tombstones.changed(&change.mux_id);
        // Under the same key the row is replaced in place by the insert below
        // (`RemoteRows::insert_shared`), so it is not taken out first.
        let previous = match map.find_mux(&change.peer, &change.mux_id) {
            Some((key, existing)) if *key == change.id => Some(Arc::clone(existing)),
            Some((key, _)) => {
                let old_key = key.clone();
                map.take(&old_key)
            }
            None => None,
        };
        if previous.as_ref().map(Arc::as_ptr) != change.base.as_ref().map(Arc::as_ptr) {
            // A writer came between the check and the lock: built here, as before.
            let came = change.plain.take().unwrap_or_else(|| std::mem::take(&mut change.summary));
            change.summary =
                Self::retain_summary_tools(came, previous.as_ref().map(|r| &r.summary));
            change.row = PeerRow::new(&change.summary);
        }
        let row = std::mem::take(&mut change.row);
        // The table's row and the announcement share its text.
        change.announced = Some(row.clone());
        map.insert(
            change.id.clone(),
            RemoteSession {
                peer: change.peer.clone(),
                // The chart it had stays in the copy kept, never in the notice.
                summary: row.keeping_time_breakdown(previous.as_ref().map(|r| &r.summary)),
                receipt,
            },
        );
        let created = change.summary.get("createdAt").and_then(Value::as_u64);
        if self.peer_snapshots.allows(change.generation) {
            on_listed(&change.peer, change.mux_id.clone(), created);
        }
        current
            .remote_purge_fences
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&change.mux_id);
        current.remote_rows_epoch.fetch_add(1, std::sync::atomic::Ordering::Release);
        true
    }

    /// What follows a row the table took, once the writer lock is released: its asks, the
    /// peer's cache, the announcement, the closed rows' bound.
    pub(in crate::hub) fn session_change_announce(&self, change: SessionChange) {
        let SessionChange {
            peer, generation, mux_id, kind, seq, summary, announced, earlier, ..
        } = change;
        let Some(announced) = announced else { return };
        // A change folded into a later one of its session still reaches every client as its own
        // notice, its kind and seq as they came, with the row it led to.
        for (kind, seq) in earlier {
            self.session_change_send(&peer, &mux_id, kind, seq, announced.clone());
        }
        // An ask decided there before the session was listed here never comes back.
        if matches!(kind.as_str(), "permission_decision" | "permission_resolved") {
            self.held_peer_asks.forget(&peer, &mux_id, None);
        }
        self.save_peer_cache(&peer, generation, false);
        self.session_change_send(&peer, &mux_id, kind, seq, announced);
        // The rest of its live asks that came before the session was listed, after the row.
        self.release_held_peer_asks(&peer, generation);
        // A row that closed can put the peer's closed rows past the bound.
        if summary.get("status").and_then(Value::as_str) == Some("closed") {
            self.trim_closed_peer_rows(&peer, generation);
        }
    }

    fn session_change_send(&self, peer: &str, mux_id: &str, kind: String, seq: u64, row: PeerRow) {
        let _ = self.events.send_remote(HubEvent {
            session_id: mux_id.to_owned(),
            record: Arc::new(EventRecord {
                seq,
                at: now_ms(),
                dir: "peer".into(),
                kind,
                msg: Value::Null,
                host_seq: None,
            }),
            remote: Some(RemoteRef { peer: peer.to_owned(), summary: row }),
            update_line: Default::default(),
            event_params: Default::default(),
            row: Default::default(),
            list_seq: 0,
            peer_batch: false,
        });
    }

    /// Whether a change of `kind` may fold into a later change of its session in a run (its row
    /// never built, the later one's announced for it): not a purge, and not an ask's, whose row
    /// is the ask a client is shown (`notify_waiting.rs` reads `permission_request`'s row).
    pub(in crate::hub) fn change_folds(kind: &str) -> bool {
        kind != "purged" && !kind.starts_with("permission")
    }

    /// The session a notice changes when it can join a run under one writer hold: a change
    /// that is not a purge, to a row that is not closed (a closed row's change is counted
    /// against the closed rows' bound, `peer_closed_bound.rs`, one at a time).
    pub(in crate::hub) fn batchable_change<'n>(
        &self,
        peer: &str,
        notice: &'n crate::peer::PeerNotice,
    ) -> Option<&'n str> {
        let crate::peer::PeerNotice::SessionChanged { session, kind, .. } = notice else {
            return None;
        };
        if kind == "purged" {
            return None;
        }
        let mux = session.get("sessionId").and_then(Value::as_str)?;
        let closed = self
            .remote_sessions
            .read()
            .find_mux(peer, mux)
            .is_some_and(|(_, row)| row.summary.closed());
        (!closed).then_some(mux)
    }

    /// A run of changed rows in one taking of the rows writer lock: each built before it, put in
    /// the table under it in the order they came, and announced after it in that order. The
    /// same as applying each alone (`apply_peer_notice`), but the lock is taken once, and a
    /// session's changes that came together (each a whole row, `change_folds`) are one row
    /// built and put in the table, the last: the table it leaves is the same, and each change is
    /// still announced (`SessionChange::earlier`). In a round of 2000 sessions' turns each
    /// prompt was six changed rows of its session (status twice, turn_started, user_message,
    /// turn_result, turn_end), each built, put in the table and its text written, while the
    /// coordinator still had prompts to deliver (sessions-2000-attached, cut 2: about 40% of its
    /// CPU, fanin `FANIN_PERF_ROLE=ctrl` profile of run 46187847264).
    pub(in crate::hub) fn apply_session_changes(
        &self,
        notices: Vec<(String, u64, crate::peer::PeerNotice)>,
    ) -> Vec<SessionChange> {
        let stages = &crate::gauges::peer_notices().stages;
        let building = std::time::Instant::now();
        let mut built: Vec<SessionChange> = Vec::with_capacity(notices.len());
        for (session, earlier) in fold_session_changes(notices) {
            let (peer, generation, notice) = session;
            let crate::peer::PeerNotice::SessionChanged { session, kind, seq } = notice else {
                continue;
            };
            let Some(mux_id) = session.get("sessionId").and_then(Value::as_str).map(str::to_owned)
            else {
                continue;
            };
            // The hub's own copy, only for the row it keeps (`peer_row_patch.rs`).
            if let Some(mut change) =
                self.session_change_build(&peer, generation, mux_id, session, kind, seq)
            {
                change.earlier = earlier;
                built.push(change);
            }
        }
        stages.build.record(building.elapsed());
        if built.is_empty() {
            return built;
        }
        {
            #[cfg(test)]
            self.pause_after_peer_session_projection_for_test();
            let waiting = std::time::Instant::now();
            let mut map = self.remote_sessions.write();
            let holding = std::time::Instant::now();
            stages.lock_wait.record(holding - waiting);
            let mut listed_by_peer: Vec<(String, Vec<(String, Option<u64>)>)> = Vec::new();
            for change in &mut built {
                self.session_change_apply_with(&mut map, change, |peer, mux_id, created| {
                    if let Some((_, rows)) = listed_by_peer.iter_mut().find(|(p, _)| p == peer) {
                        rows.push((mux_id, created));
                    } else {
                        listed_by_peer.push((peer.to_owned(), vec![(mux_id, created)]));
                    }
                });
            }
            for (peer, rows) in listed_by_peer {
                self.peer_snapshots.listed(&peer, rows, false);
            }
            // The hold ends at the publish (the guard's drop), counted with it.
            drop(map);
            stages.lock_hold.record(holding.elapsed());
        }
        built.retain(|c| c.announced.is_some());
        built
    }
}

type Notice = (String, u64, crate::peer::PeerNotice);

/// A run's notices with each session's (peer instance and mux id) changes that fold
/// (`Hub::change_folds`) kept as its last, in its place, and the ones before it as its
/// `earlier` (kind, seq), in the order they came. A change that does not fold ends its
/// session's fold: it and the ones after are kept as they came.
fn fold_session_changes(notices: Vec<Notice>) -> Vec<(Notice, Vec<(String, u64)>)> {
    use std::collections::HashMap;
    let key = |n: &Notice| match &n.2 {
        crate::peer::PeerNotice::SessionChanged { session, kind, .. } => session
            .get("sessionId")
            .and_then(Value::as_str)
            .map(|mux| ((n.0.clone(), n.1, mux.to_owned()), Hub::change_folds(kind))),
        _ => None,
    };
    let mut out: Vec<Option<(Notice, Vec<(String, u64)>)>> = Vec::with_capacity(notices.len());
    // Each session's last kept slot in `out`, while it still folds.
    let mut open: HashMap<(String, u64, String), usize> = HashMap::new();
    for notice in notices {
        let Some((k, folds)) = key(&notice) else {
            out.push(Some((notice, Vec::new())));
            continue;
        };
        let mut earlier = Vec::new();
        if let Some(at) = open.remove(&k)
            && folds
            && let Some((before, mut kinds)) = out.get_mut(at).and_then(Option::take)
        {
            if let crate::peer::PeerNotice::SessionChanged { kind, seq, .. } = before.2 {
                kinds.push((kind, seq));
            }
            earlier = kinds;
        }
        if folds {
            open.insert(k, out.len());
        }
        out.push(Some((notice, earlier)));
    }
    out.into_iter().flatten().collect()
}
