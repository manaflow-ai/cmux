//! Prefix and turn-index helpers for `ForkView` (`store/fork_view.rs`).

use super::*;

impl ForkView {
    /// Visits the history `r` shows past `after`, oldest first; false when `visit` stopped.
    pub(super) fn prefix(
        &self,
        r: &HistoryRef,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<bool> {
        let mut going = true;
        if after < r.through_seq {
            self.scan(&r.session, after, &mut |rec| {
                if rec.seq > r.through_seq {
                    return false;
                }
                if is_history(&rec.kind) {
                    going = visit(rec);
                }
                going
            })?;
        }
        Ok(going)
    }

    pub(super) fn turn_offsets_before_fork(
        &self,
        id: &str,
        before: u64,
        max_turns: usize,
    ) -> Result<Vec<TurnOffset>> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.turn_offsets_before(id, before, max_turns);
        }
        super::turn_index::default_turn_offsets_before(self, id, before, max_turns)
    }

    /// A fork's own log has no turn index of its own: only a chat with no fork reference reads
    /// its inner store's warm index.
    pub(super) fn warm_turn_offsets_before_fork(
        &self,
        id: &str,
        before: u64,
        max_turns: usize,
    ) -> Result<Option<Vec<TurnOffset>>> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.warm_turn_offsets_before(id, before, max_turns);
        }
        Ok(None)
    }

    pub(super) fn turn_offset_at_or_before_fork(
        &self,
        id: &str,
        seq: u64,
    ) -> Result<Option<TurnOffset>> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.turn_offset_at_or_before(id, seq);
        }
        Ok(self.turn_offsets_before(id, seq.saturating_add(1), 1)?.pop())
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn scan_from_offset_fork(
        &self,
        id: &str,
        segment: u32,
        offset: u64,
        after: u64,
        before: u64,
        may_match: Option<&dyn Fn(&[u8]) -> bool>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self
                .inner
                .scan_from_offset(id, segment, offset, after, before, may_match, visit);
        }
        super::turn_index::default_scan_from_offset(self, id, after, before, may_match, visit)
    }
}

impl ForkView {
    /// [`ForkView::materialize`] under `dropping`.
    pub(super) fn materialize_locked(&self, id: &str) -> Result<()> {
        // Read under the lock: a write that ran first left none.
        let Some(reference) = self.reference(id)? else { return Ok(()) };
        // A fork reserved and not saved yet has no meta to hold the history's end, and no folder
        // made with it: the history would go nowhere, or into a folder its meta's save then
        // takes as already there. Its first save comes under `dropping` too, so the chat waits
        // for that save (review of #37020).
        let Some(mut meta) = self.inner.load(id)? else {
            return Err(ForkUnsaved.into());
        };
        let Some(mut writer) = self.inner.history_writer(id)? else {
            anyhow::bail!("this store cannot hold a fork's history");
        };
        let mut failed = None;
        // Strict, through every chat the reference passes: a line that does not read stops the
        // write, and the reference stays (review of #37020: a lenient read wrote what it could).
        self.scan_strict(&reference.session, 0, &mut |rec| {
            if rec.seq > reference.through_seq {
                return false;
            }
            if is_history(&rec.kind)
                && let Err(e) = writer.write(&rec)
            {
                failed = Some(e);
                return false;
            }
            true
        })?;
        if let Some(e) = failed {
            return Err(e);
        }
        // From the commit on, the fork's history is its own segment `000000`, each record written
        // again: a line may read differently than the chat's line did. Its count (its own plus
        // its chat's, `log_stamp`) goes past what it was before the write: no read under `dropping`
        // sees it in between, and after the drop it reads its own count alone.
        let shown = self.log_stamp(&reference.session)?;
        self.inner.bump_log_stamp(id, shown.saturating_add(1))?;
        writer.commit()?;
        // The meta first: if its save fails, the reference stands on disk and here, and the next
        // write replaces segment `000000` whole (review of #37020: a failed save left the
        // reference on disk and none here, so the written history was never read).
        meta.history_from = None;
        meta.history_kept_through = Some(reference.through_seq);
        self.inner.save(&meta)?;
        // Durable before the chat may go: a journal store's save only queues its record, and a
        // crash before it is written would bring back the reference to a deleted chat, whose
        // fork then shows none of the history written here (review of #37020 at 82dd442, F1).
        self.inner.flush_session(id)?;
        let mut refs = self.refs.write().unwrap_or_else(|e| e.into_inner());
        refs.dropped.insert(id.to_owned(), reference.through_seq);
        refs.by_fork.remove(id);
        Ok(())
    }

    /// The forks that reference `id`'s history.
    pub(super) fn forks_of(&self, id: &str) -> Result<Vec<String>> {
        if !self.refs.read().unwrap_or_else(|e| e.into_inner()).listed {
            self.list()?;
        }
        // A chat the list left out (its meta did not read) may be a fork of this one: read it
        // again, and refuse while it still does not read (review of #37020: the delete went on
        // without it, and it lost its history).
        for other in self.inner.unlisted() {
            match self.inner.load(&other) {
                Ok(Some(meta)) => self.note(&meta),
                Ok(None) => {}
                Err(e) => {
                    return Err(e.context(format!(
                        "chat {other}'s metadata does not read, and it may be a fork of {id}"
                    )));
                }
            }
        }
        let refs = self.refs.read().unwrap_or_else(|e| e.into_inner());
        Ok(refs.by_fork.iter().filter(|(_, r)| r.session == id).map(|(f, _)| f.clone()).collect())
    }
}

impl ForkView {
    /// `save` through `write`: a save that names no reference must not undo a materialize the
    /// hub's copy of the meta has not heard of, so once dropped, a reference never comes back.
    pub(super) fn save_with(
        &self,
        meta: &SessionMeta,
        write: impl Fn(&SessionMeta) -> Result<()>,
    ) -> Result<()> {
        if meta.history_from.is_none() {
            write(meta)?;
            self.note(meta);
            return Ok(());
        }
        let _dropping = self.exclusive();
        let mut meta = meta.clone();
        let dropped =
            self.refs.read().unwrap_or_else(|e| e.into_inner()).dropped.get(&meta.id).copied();
        if let Some(through) = dropped {
            meta.history_from = None;
            meta.history_kept_through = Some(through);
        } else if let Some(stored) = self.inner.load(&meta.id)?
            && stored.history_from.is_none()
            && stored.history_kept_through.is_some()
        {
            // Written in by another process (an earlier daemon): its meta on disk says so.
            meta.history_from = None;
            meta.history_kept_through = stored.history_kept_through;
        }
        write(&meta)?;
        self.note(&meta);
        Ok(())
    }
}
