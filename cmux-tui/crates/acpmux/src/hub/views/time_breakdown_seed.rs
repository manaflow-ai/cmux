//! Part of `Hub` views (`hub/views.rs`): background seeding and saving of a chat's
//! time-breakdown fold without rehydrating cold-archived chats.

use super::*;

impl Hub {
    /// Start restoring a chat's time breakdown off the request path, at most one at a time. Until
    /// it is done, Session Info and attach carry no breakdown; the next read after it does. It
    /// restores the saved copy (`time_breakdown::FILE`) and folds only the records past it; a
    /// chat with none is not folded from its log here (see [`Self::start_time_breakdown_backfill`]).
    pub(super) fn start_time_breakdown_seed(&self, session: &Session) {
        self.spawn_time_breakdown_seed(session, false);
    }

    /// The one fold of a chat's whole journal, for a chat with no saved copy (one an older daemon
    /// wrote, or a new one): started by a turn's end, never by an open, so no open of a chat
    /// reads its whole log. It saves the copy, so no later daemon folds that chat again.
    pub(in crate::hub) fn start_time_breakdown_backfill(&self, session: &Session) {
        if self.store.session_path(&session.id).is_some() {
            self.spawn_time_breakdown_seed(session, true);
        }
    }

    fn spawn_time_breakdown_seed(&self, session: &Session, backfill: bool) {
        if session.read_meta(|m| m.cold.is_some()) {
            return;
        }
        {
            let mut state = session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
            if state.initialized {
                return;
            }
            // One seed at a time; a backfill asked of a running one is kept for it to run, not
            // dropped (`seed_time_breakdown` reads it under this lock before it lets go).
            if state.seeding {
                state.backfill_asked |= backfill;
                return;
            }
            state.seeding = true;
        }
        let (Some(hub), Ok(runtime)) = (
            self.hub_ref.get().and_then(std::sync::Weak::upgrade),
            tokio::runtime::Handle::try_current(),
        ) else {
            let mut state = session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
            state.seeding = false;
            state.backfill_asked = false;
            return;
        };
        let id = session.id.clone();
        runtime.spawn_blocking(move || {
            let session = hub.session_get(&id);
            // Gone meanwhile (purged): nothing to seed.
            if let Some(session) = session {
                hub.seed_time_breakdown(&session, backfill);
            }
        });
    }

    /// [`Self::seed_time_breakdown`] for a server test that needs a chat with a breakdown.
    #[cfg(test)]
    pub(crate) fn seed_time_breakdown_for_test(&self, session: &Session) {
        self.seed_time_breakdown(session, false);
    }

    #[cfg(test)]
    pub(crate) fn seed_time_breakdown_backfill_for_test(&self, session: &Session) {
        self.seed_time_breakdown(session, true);
    }

    /// Whether a time-breakdown seed of the chat is running, for a server test that waits out
    /// the one an attach started.
    #[cfg(test)]
    pub(crate) fn time_breakdown_seeding_for_test(&self, session: &Session) -> bool {
        session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner()).seeding
    }

    /// Restore a chat's breakdown from its saved copy and fold the records past it, then keep the
    /// reducer current at the append seam. A chat with no usable copy is folded from its whole
    /// log only when `backfill` says so (or its store holds no files to read): an open never
    /// does. Most of the read runs without the append lock; only the tail written meanwhile is
    /// read under it, so the seed and the next appended record are one ordered view and no record
    /// counts twice.
    ///
    /// The seed lets go (`seeding`) only under the breakdown's lock, after it reads whether a
    /// turn's end asked for the fold while it ran (`backfill_asked`): an open's seed that installs
    /// nothing runs that fold before it ends, so the ask is never lost to the order the two came
    /// in (review of #42481, F2).
    pub(in crate::hub) fn seed_time_breakdown(&self, session: &Session, backfill: bool) {
        let mut backfill = backfill;
        loop {
            self.seed_time_breakdown_once(session, backfill);
            let mut state = session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
            // Asked while this pass ran (a backfill that failed included): one more pass, as the
            // backfill. Bounded by the turns that end meanwhile, each of which asks once.
            if std::mem::take(&mut state.backfill_asked) && !state.initialized {
                backfill = true;
                continue;
            }
            state.seeding = false;
            return;
        }
    }

    fn seed_time_breakdown_once(&self, session: &Session, backfill: bool) {
        use crate::hub::time_breakdown::{FILE, SAVE_EVERY, State};
        if self.session_is_cold(session) {
            return;
        }
        let path = self.store.session_path(&session.id).map(|dir| dir.join(FILE));
        // Only which way to read past the copy: the meta can lag the log (the append seam saves
        // the copy before it counts the record there, and a hard stop or an open before the
        // log's catch-up leaves it behind), so it never decides whether the copy is used.
        let last = session.read_meta(|m| m.last_seq);
        let mut seeded = None;
        if let Some(mut copy) = path
            .as_ref()
            .and_then(|path| std::fs::read(path).ok())
            .and_then(|bytes| State::restore(&bytes))
        {
            // A few records past the copy are read back from the log's end, many forward.
            let few = copy.last_seq() > 0 && last.saturating_sub(copy.last_seq()) <= SAVE_EVERY * 4;
            match self.fold_past(session, &mut copy, few) {
                // The log holds the record the copy ends at: it is this log's copy.
                Ok(true) => seeded = Some(copy),
                // A copy past the log's own end (another log's, or one whose journal lost its
                // tail): not used, whatever the meta says (review of #42481, F1).
                Ok(false) => {}
                Err(_) => return,
            }
        }
        let mut seeded = match seeded {
            Some(state) => state,
            None if backfill || path.is_none() => {
                let mut state = State::default();
                if self.fold_past(session, &mut state, false).is_err() {
                    return;
                }
                state
            }
            None => return,
        };
        let from = seeded.saved_seq;
        let _append = session.append_lock.lock().unwrap_or_else(|e| e.into_inner());
        if self.session_is_cold(session) {
            return;
        }
        let tail = self.fold_past(session, &mut seeded, true);
        let mut state = session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
        let installed = tail.is_ok() && !state.initialized;
        let mut save = None;
        if installed {
            seeded.initialized = true;
            // Saved at once when it was folded from the log, and once enough records passed
            // the copy it restored; the append seam saves it after that.
            if from == 0 || seeded.last_seq() >= from + SAVE_EVERY {
                save = seeded.save();
                seeded.saved_seq = seeded.last_seq();
            }
            // The flags are the running seed's, not the fold's.
            seeded.seeding = state.seeding;
            seeded.backfill_asked = state.backfill_asked;
            *state = seeded;
        }
        drop(state);
        drop(_append);
        if let (Some(path), Some((bytes, seq))) = (path, save) {
            self.write_time_breakdown(session, &path, &bytes, seq);
        }
        // The chat pane and its census row carry the breakdown without waiting for a record.
        if installed {
            self.row_notice(session, "time_breakdown");
        }
    }

    /// Folds the records past `seed` into it, and says whether the log holds the record `seed`
    /// ends at (always, for a fold from nothing): the check that a saved copy is this log's,
    /// made against the log itself. With `back`, they are read from the log's end backwards and
    /// folded in order, which costs only the records past the copy; a forward read past them
    /// reads the whole segment that holds them.
    fn fold_past(
        &self,
        session: &Session,
        seed: &mut crate::hub::time_breakdown::State,
        back: bool,
    ) -> anyhow::Result<bool> {
        let after = seed.last_seq();
        // From the record the fold ends at, one more than it needs: `record` skips it.
        let from = after.saturating_sub(1);
        let mut holds = after == 0;
        if back && after > 0 {
            let mut past = Vec::new();
            self.store.scan_back(&session.id, from, u64::MAX, &|_, _| false, &mut |record| {
                past.push(record);
                true
            })?;
            for record in past.iter().rev() {
                holds |= record.seq == after;
                seed.record(record);
            }
            return Ok(holds);
        }
        self.store.scan(&session.id, from, &mut |record| {
            holds |= record.seq == after;
            seed.record(&record);
            true
        })?;
        Ok(holds)
    }

    /// Saves the fold's bytes beside the chat's log. A cache: the next daemon folds the records
    /// past an older copy when this one fails.
    ///
    /// The path is the chat's id's folder, and the seed and the append seam write after they let
    /// go of the append lock, so a purge and a new chat under the same id can land in between: the
    /// purged chat's fold must not go into the new chat's folder (review of #42481, F3). So the
    /// write runs under the breakdown's lock, which a purge takes to mark the chat purged
    /// (`turns.rs` `kill_held`): a write that sees the chat not purged lands before its folder is
    /// deleted, and none starts after. Callers must not hold that lock.
    pub(in crate::hub) fn write_time_breakdown(
        &self,
        session: &Session,
        path: &std::path::Path,
        bytes: &[u8],
        seq: u64,
    ) {
        let _breakdown = session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
        if session.purged.load(std::sync::atomic::Ordering::SeqCst) {
            tracing::debug!(session = %session.id, seq, "time breakdown not saved: chat purged");
            return;
        }
        match crate::config::write_atomic_unsynced(path, bytes) {
            Ok(()) => {
                tracing::debug!(session = %session.id, seq, "saved the time breakdown");
            }
            Err(e) => tracing::debug!(session = %session.id, "time breakdown not saved: {e:#}"),
        }
    }

    /// Return the breakdown only after a detail/attach read has seeded it. Summary and census
    /// paths must never scan a journal or take the append lock just to decorate a row.
    pub(super) fn cached_time_breakdown(
        &self,
        session: &Session,
    ) -> Option<crate::hub::time_breakdown::TimeBreakdown> {
        let state = session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
        state.initialized.then(|| state.snapshot(crate::store::now_ms()))
    }
}
