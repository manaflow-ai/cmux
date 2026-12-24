//! Recover open requests while keeping concurrent permission updates.

use super::*;

impl Hub {
    /// A timed-out first replay may have left a hidden input without a
    /// receipt. Publish uncertainty only after the full drain. Re-read
    /// the durable result before allowing the old host to be retired.
    pub(in crate::hub::hosts) async fn check_drained_replay(
        self: &Arc<Self>,
        session: &Arc<Session>,
        incarnation: String,
    ) -> bool {
        let first = incarnation.clone();
        let Ok(work) = self
            .read_whole_log(session, move |hub, s| {
                hub.catch_up(s);
                hub.fold_open_work(s, &first, Fold::Resume { settled: None }).0
            })
            .await
        else {
            return false;
        };
        if work.receipts_unproven {
            return false;
        }
        // A second read may discover a request and its refusal that had
        // no receiver in the first replay. Settle the exact input once
        // and check the durable state again before retiring this host.
        let mut attempted = work.settle_private_steers(self, session);
        for super::super::open_work::LateSteer(_, prompt, logged, native) in
            work.late_steers.values()
        {
            if let Some(answer) = logged
                && let Some(&(seq, _)) = work.private_steers.get(prompt)
            {
                self.recovered_answer(session, Some(prompt), answer, !*native, Some(seq));
                attempted = true;
            }
        }
        if !attempted {
            return work.can_end_replayed_host();
        }
        self.read_whole_log(session, move |hub, s| {
            hub.catch_up(s);
            hub.fold_open_work(s, &incarnation, Fold::Resume { settled: None })
                .0
                .can_end_replayed_host()
        })
        .await
        .unwrap_or(false)
    }

    pub(in crate::hub::hosts) fn recovery_work(
        &self,
        session: &Session,
        incarnation: &str,
        resume_after: u64,
    ) -> OpenWork {
        // Every record through it is whole: no append was under way. Read (and the log's tail
        // past the saved meta counted) before the permissions lock, which an append may hold
        // the append lock to take.
        self.catch_up(session);
        let settled = self.settled_seq(session);
        // The fold reads the log from the adoption checkpoint (the whole log when there is none)
        // with no lock held. It ran under the chat's permissions lock, which every row of the
        // chat reads (`Session::pending_permissions` in `waiting_cut`): after a restart every
        // runtime worker parked on it, delivering rows, for as long as one log's fold took, and
        // the fold itself waited on the store's shared lock behind a writer (four stall samples of
        // a daemon with ~45 chats, 2026-12-07: 14 or 15 of 15 workers there, 5 to 7 s, no task).
        // A withdrawal, a handler's end or a cancel of every pending ask that lands while the
        // fold runs is kept by the lock's state (`PermissionState::recovering`) and applied below,
        // under the lock, as it would have been had it waited for the lock: a withdrawal either
        // precedes this snapshot in the log or is applied once its recovered request is admitted.
        let epoch = session.permission_epoch.load(Ordering::SeqCst);
        let recovering = RecoveryFold::begin(session);
        let (mut work, checkpoint) =
            self.fold_open_work(session, incarnation, Fold::Resume { settled: Some(settled) });
        #[cfg(test)]
        AFTER_RECOVERY_FOLD.with(|hook| hook.take().map(|hook| hook()));
        // Requests after the resume point were replayed into the live
        // inbound loop and are handled there; only earlier ones were the
        // previous daemon's to answer.
        work.requests.retain(|(_, _, _, h)| h.is_none_or(|h| h <= resume_after));
        let mut state = recovering.end();
        // A cancel of every pending ask (`cancel_pending_permissions`, which bumps the epoch)
        // during the fold would have cleared these after they were admitted.
        let cleared = session.permission_epoch.load(Ordering::SeqCst) != epoch;
        for (id, kind, _, _) in &work.requests {
            if !cleared
                && (kind == method::SESSION_REQUEST_PERMISSION
                    || kind == crate::hub::elicitation::METHOD)
            {
                let key =
                    crate::hub::permission_groups::AgentRequestKey::new(Some(incarnation), id);
                if state.unseen_finished.contains(&key) {
                    continue;
                }
                if state.unseen_withdrawn.contains(&key) {
                    state.cancelled_requests.insert(key.clone());
                }
                state.active_requests.insert(key);
            }
        }
        if state.recovering == 0 {
            state.unseen_withdrawn.clear();
            state.unseen_finished.clear();
        }
        drop(state);
        // The next adoption of this host reads only what follows it. The table it keeps is
        // saved, then moved to the adoption's rebuild (`recover_work`), never copied: a long
        // chat's is its every process (32 MB of a 4 GB chat's checkpoint), and each copy was
        // the restart's peak (cmux#51494).
        if let Some(checkpoint) = self.keep_processes(session, &mut work, checkpoint) {
            work.processes = self.save_adoption_checkpoint(session, checkpoint);
        }
        work
    }
}

/// A recovery's fold of a chat's log under way with the permissions lock let go
/// ([`Hub::recovery_work`]): while one runs, the lock's state keeps the withdrawals and handler
/// ends of requests not yet active (`PermissionState::recovering`). Dropped without
/// [`Self::end`] (a fold that panicked), it still lets go of its count.
struct RecoveryFold<'a> {
    session: &'a Session,
    ended: bool,
}

impl<'a> RecoveryFold<'a> {
    fn begin(session: &'a Session) -> Self {
        session.permissions.lock().unwrap_or_else(|e| e.into_inner()).recovering += 1;
        Self { session, ended: false }
    }

    /// The permissions lock, this fold no longer counted: what it kept is still there for the
    /// caller to apply, and cleared by the caller once no fold runs.
    fn end(
        mut self,
    ) -> parking_lot::MutexGuard<'a, crate::hub::permission_groups::PermissionState> {
        self.ended = true;
        let mut state = self.session.permissions.lock().unwrap_or_else(|e| e.into_inner());
        state.recovering = state.recovering.saturating_sub(1);
        state
    }
}

impl Drop for RecoveryFold<'_> {
    fn drop(&mut self) {
        if self.ended {
            return;
        }
        let mut state = self.session.permissions.lock().unwrap_or_else(|e| e.into_inner());
        state.recovering = state.recovering.saturating_sub(1);
        if state.recovering == 0 {
            state.unseen_withdrawn.clear();
            state.unseen_finished.clear();
        }
    }
}
