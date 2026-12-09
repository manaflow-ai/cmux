//! Rules, drafts, history reads, tmp sweeps, and writing a session's status.
//! Moved out of `hub/mod.rs` unchanged (only visibility kept equal: `pub(super)` there is `pub(crate)` here).

use super::*;

impl Hub {
    pub fn set_rules(&self, session: &Session, rules: Option<Value>) {
        // A failed save is logged there; no request waits for this one.
        let _ = self.set_rules_answered(session, rules);
    }

    /// [`Hub::set_rules`] for `_acpmux/set_rules`: answered only once the rules are saved
    /// (`meta_save.rs`).
    pub(crate) fn set_rules_answered(
        &self,
        session: &Session,
        rules: Option<Value>,
    ) -> Result<(), RpcError> {
        self.permission_policy_changed(session, |m| m.permission_rules = rules.clone());
        // The line first, then the metadata (R-DURABILITY S3b, as `set_tags_answered`).
        self.append(session, "mux", "rules", json!({"rules": rules}));
        self.save_meta_answered(session)
    }

    /// Store the unsent composer text without adding it to the transcript.
    /// Whitespace-only input clears the draft while preserving whitespace in a
    /// non-empty draft exactly as typed.
    pub fn set_composer_draft(
        &self,
        session: &Session,
        text: &str,
    ) -> Result<Option<String>, RpcError> {
        if session.moving().is_some() {
            return Err(RpcError::invalid_params(queue::moving_error(session).message));
        }
        let draft = (!text.trim().is_empty()).then(|| text.to_owned());
        {
            let mut meta = session.meta.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            meta.composer_draft = draft.clone();
            meta.updated_at = now_ms();
        }
        // It dates the chat with no record: told now, so a peer following this list hears it
        // (`row_changed_told`), and placed again in the list's order (`list_order.rs`).
        self.events.row_changed_told(session);
        self.chat_activity_cache.note(
            &session.id,
            "composer_draft",
            session.status() == SessionStatus::Closed,
        );
        // Answered once the draft is saved: "the one durable shared draft". A kept change: saved
        // when written, synced with the next acked change or within a second (`meta_save.rs`).
        self.save_meta_kept(session)?;
        // One edit of the person's synced draft (`hub/synced.rs`); the value already there (a
        // remote winner applied through here) is none.
        self.synced_record(
            synced::draft_key(&session.id),
            draft.clone().map_or(serde_json::Value::Null, serde_json::Value::String),
        );
        Ok(draft)
    }

    /// `_acpmux/session_search`: the session's messages that match `query`, newest first.
    pub fn session_search(
        &self,
        id: &str,
        query: &crate::session_search::Query,
    ) -> Result<Value, RpcError> {
        crate::session_search::search(self.store.as_ref(), id, query)
            .map_err(|e| RpcError::internal(format!("the session's log could not be read: {e}")))
    }

    /// Turn-by-turn summary from the event log (`history_fold.rs`): the records since the
    /// chat's last read, folded onto what that read kept.
    pub fn history(&self, session: &Session, limit: usize) -> Vec<Value> {
        self.history_folded(session, limit)
    }

    /// Lists the temporary folders of sessions this daemon no longer has
    /// (`agent/session_tmp.rs`) and removes them on a thread of their own.
    /// The daemon calls it after metadata loads and before startup releases spawns.
    #[cfg(unix)]
    pub fn sweep_session_tmp(&self) {
        let mut metas: Vec<(String, SessionStatus)> = self
            .sessions()
            .iter()
            .map(|session| session.read_meta(|m| (m.id.clone(), m.status)))
            .collect();
        // An evicted chat keeps its folder as it did in memory (`evict.rs`).
        metas.extend(self.evicted.rows().iter().map(|row| (row.keys.id.clone(), row.keys.status)));
        let known: std::collections::HashSet<&str> =
            metas.iter().map(|(id, _)| id.as_str()).collect();
        let closed: std::collections::HashSet<&str> = metas
            .iter()
            .filter(|(_, status)| *status == SessionStatus::Closed)
            .map(|(id, _)| id.as_str())
            .collect();
        // A session whose record did not list still has its folder.
        let stored = |id: &str| {
            known.contains(id) || self.store.session_path(id).is_some_and(|d| d.exists())
        };
        // The index is still loading and new spawns have yet to be released. A durable host
        // can outlive this process, so keep its launch files until it exits.
        if let Some(live) = Self::read_live_host_sessions() {
            crate::agent::copilot_auth::sweep_inactive(&live);
        }
        let stale = crate::agent::session_tmp::stale_for_daemon(&stored, &|id| closed.contains(id));
        if stale.is_empty() {
            return;
        }
        tracing::info!(count = stale.len(), "removing temporary folders of forgotten sessions");
        std::thread::spawn(move || crate::agent::session_tmp::remove_all(&stale));
    }

    /// Sets `session`'s status. A stopped (closed) session stays closed: only a close writes
    /// Closed, and only [`Self::reopen`] leaves it. `acpmux session stop` cancels the turn and its
    /// asks and closes the session while that turn's task, its asks and an agent start are still
    /// ending; each of them read the session as open before it waited, and its write came after
    /// the close: a stopped session listed as ready again (ergo-walk2, 2026-10-25: "session stop
    /// says closed but acpmux ls still shows it ready"). The check and the write are one lock.
    ///
    /// Every status but Waiting ([`NotWaiting`]): a chat waits only through [`Self::set_waiting`],
    /// with what it waits for, so no Waiting is ever bare.
    pub(crate) fn set_status(&self, session: &Session, status: NotWaiting) {
        self.write_status(session, status.into(), None, None);
    }

    /// Sets `session` Waiting on the person for `reason`, the summary's `waitingOn` while no
    /// open ask says more (`subsession_send.rs` `waiting_on`). The only way into Waiting.
    pub(crate) fn set_waiting(&self, session: &Session, reason: WaitReason) {
        self.write_status(session, SessionStatus::Waiting, Some(reason), None);
    }

    #[cfg(test)]
    pub(crate) fn test_reopen(&self, id: &str) -> bool {
        let Ok(session) = self.resolve(id) else { return false };
        let stops = session.stops.load(Ordering::SeqCst);
        self.reopen(&session, stops)
    }

    /// A stopped session starts again, for a request that came after its last stop: `stops` is
    /// [`Session::stops`] when the request came. Its status leaves Closed for Idle, logged
    /// `reopened`. False when it was not closed, or was stopped again since: it stays closed.
    pub(crate) fn reopen(&self, session: &Session, stops: u64) -> bool {
        // A chat being deleted stays closed (`Session::purging`).
        if session.purging.load(Ordering::SeqCst) {
            return false;
        }
        let reopened = self.write_status(session, SessionStatus::Idle, None, Some(stops));
        if reopened {
            self.append(session, "mux", "reopened", json!({}));
        }
        reopened
    }

    /// `reopen` is the stop count a reopen is for ([`Self::reopen`]), checked under the meta lock,
    /// which `kill`'s close takes after it counts the stop.
    /// `reason` is what a Waiting waits for, and only a Waiting has one ([`Self::set_waiting`]).
    pub(super) fn write_status(
        &self,
        session: &Session,
        status: SessionStatus,
        reason: Option<WaitReason>,
        reopen: Option<u64>,
    ) -> bool {
        debug_assert_eq!(status == SessionStatus::Waiting, reason.is_some());
        // From before the status is set to after it is logged.
        session.status_writes.fetch_add(1, Ordering::SeqCst);
        struct Done<'a>(&'a AtomicU64);
        impl Drop for Done<'_> {
            fn drop(&mut self) {
                self.0.fetch_sub(1, Ordering::SeqCst);
            }
        }
        let _done = Done(&session.status_writes);
        let (was, link) = {
            let mut m = session.meta.lock().unwrap();
            let was = m.status;
            let reopens = reopen.is_some_and(|stops| session.stops.load(Ordering::SeqCst) == stops);
            if (was == SessionStatus::Closed && status != SessionStatus::Closed && !reopens)
                || (reopen.is_some() && was != SessionStatus::Closed)
            {
                return false;
            }
            m.status = status;
            // Under the meta lock with the status, so no read sees Waiting without its reason.
            *session.wait_reason.lock().unwrap_or_else(|e| e.into_inner()) = reason;
            if was != status {
                session.status_changes.fetch_add(1, Ordering::SeqCst);
            }
            // Only a change dates the chat: stopping a closed chat again logs nothing and leaves
            // it as old as it was, or a chat stopped every day would never be old enough for log
            // retention (`retention.rs`) and would move up the lists that sort by it.
            if was != status {
                m.updated_at = now_ms();
            }
            // The parent's slot follows the status under the same lock, so
            // concurrent status writes and the index never disagree (the
            // index is a leaf lock, `subsessions.rs`).
            if let Some(link) = &m.subsession {
                self.subsessions.note_status(&link.started_by, &session.id, status);
            }
            (was, m.subsession.clone())
        };
        self.update_live_session_index(session);
        if was != status {
            // Its inbound loop parks once the chat closes, and a reopen starts it again.
            session.closed.send_replace(status == SessionStatus::Closed);
            // A closed snapshot partitions sessions by status. Invalidate on both sides of a
            // closed transition, including reopen before its `reopened` record is appended, so a
            // build that observed the old partition cannot publish it after the transition.
            if was == SessionStatus::Closed || status == SessionStatus::Closed {
                self.chat_activity_cache.invalidate();
            }
            if let Some(link) = &link {
                self.subsession_status(&session.id, link, was, status);
            }
            session.mark_waiting(status == SessionStatus::Waiting);
            self.hosts_follow_status(session, was, status);
            self.append(session, "mux", "status", json!({"status": status.to_string()}));
            self.save_meta(session);
            self.care_status(status);
            self.lock_bridge_wake();
            // A sub-session that starts or ends a turn, or closes, changes its parent's work.
            self.refresh_parent_work_below(session);
            // One that starts or stops waiting on the person changes its parent's asks below.
            self.refresh_parent_asks_below(session);
            if status == SessionStatus::Closed {
                self.retention_wake();
                self.lifecycle_wake();
            }
        }
        true
    }
}
