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

impl ForkView {
    /// Held by every read of a fork's history for its whole run: a write of that history and the
    /// delete or compaction of its chat wait for it, so a read never takes a reference and then
    /// reads a chat already gone (review of #37020: an export wrote a fork with no history).
    pub(super) fn shared(&self) -> Held<'_> {
        if HELD.with(|h| h.replace(true)) {
            return Held::Nested;
        }
        Held::Shared(self.dropping.read_held())
    }

    /// `f` under `dropping` ([`Self::exclusive`]), run again while a fork it must write is still
    /// being made ([`ForkUnsaved`]: reserved, its meta not saved yet). That fork saves in moments,
    /// under this same lock, so the lock is let go between tries, for at most
    /// [`FORK_SAVE_WAIT`]. A caller already under the lock (nested) gets one try: waiting there
    /// would hold off the very save it waits for.
    pub(super) fn exclusive_awaiting_forks<T>(
        &self,
        mut f: impl FnMut() -> Result<T>,
    ) -> Result<T> {
        use cmux_tui_util::retry::{Attempt, Patience};
        Patience::new("a fork of this chat to be saved", FORK_SAVE_WAIT)
            .quiet()
            .spaced(std::time::Duration::from_millis(10), std::time::Duration::from_millis(200))
            .run(|| {
                let held = self.exclusive();
                let nested = matches!(held, Held::Nested);
                f().map_err(|e| {
                    if !nested && e.is::<ForkUnsaved>() {
                        Attempt::Retry(e)
                    } else {
                        Attempt::Fail(e)
                    }
                })
            })
    }

    /// [`Self::reserve_reference`]'s wait for a move or delete of the chat (`fenced`) to end.
    pub(super) fn exclusive_unfenced(&self, chat: &str) -> Result<Held<'_>> {
        use cmux_tui_util::retry::{Attempt, Patience};
        Patience::new("a move or delete of the chat to end", FORK_SAVE_WAIT)
            .quiet()
            .spaced(std::time::Duration::from_millis(10), std::time::Duration::from_millis(200))
            .run(|| {
                let held = self.exclusive();
                let nested = matches!(held, Held::Nested);
                let fenced =
                    self.refs.read().unwrap_or_else(|e| e.into_inner()).fenced.contains_key(chat);
                match (fenced, nested) {
                    (false, _) => Ok(held),
                    (true, false) => Err(Attempt::Retry(())),
                    (true, true) => Err(Attempt::Fail(())),
                }
            })
            .map_err(|()| {
                anyhow::anyhow!("the chat is being moved or deleted, so it cannot be forked now")
            })
    }

    pub(super) fn exclusive(&self) -> Held<'_> {
        if HELD.with(|h| h.replace(true)) {
            return Held::Nested;
        }
        #[cfg(test)]
        if self.dropping.write_would_wait() {
            super::super::log_sync::note(&NOTE_DROPPING_WAIT, "waits");
        }
        Held::Exclusive(self.dropping.write_unless_slow().unwrap_or_else(|e| e.into_inner()))
    }

    /// [`Self::exclusive`] if `dropping` is free now, else None: never waits.
    pub(super) fn try_exclusive(&self) -> Option<Held<'_>> {
        if HELD.with(|h| h.replace(true)) {
            return Some(Held::Nested);
        }
        match self.dropping.try_write() {
            Some(guard) => Some(Held::Exclusive(guard)),
            None => {
                HELD.with(|h| h.set(false));
                None
            }
        }
    }

    pub(super) fn events_preview_fork(
        &self,
        id: &str,
        after: u64,
        limit: usize,
    ) -> Result<Vec<EventRecord>> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else {
            return self.inner.events_preview(id, after, limit);
        };
        let mut out = Vec::new();
        if after < r.through_seq && limit > 0 {
            self.scan_preview(&r.session, after, &mut |rec| {
                if rec.seq > r.through_seq {
                    return false;
                }
                if is_history(&rec.kind) {
                    out.push(rec);
                }
                out.len() < limit
            })?;
        }
        if out.len() < limit {
            out.extend(self.inner.events_preview(
                id,
                after.max(r.through_seq),
                limit - out.len(),
            )?);
        }
        Ok(out)
    }

    pub(super) fn scan_preview_fork(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else {
            return self.inner.scan_preview(id, after, visit);
        };
        let mut going = true;
        if after < r.through_seq {
            self.scan_preview(&r.session, after, &mut |rec| {
                if rec.seq > r.through_seq {
                    return false;
                }
                if is_history(&rec.kind) {
                    going = visit(rec);
                }
                going
            })?;
        }
        if !going {
            return Ok(());
        }
        self.inner.scan_preview(id, after.max(r.through_seq), visit)
    }

    pub(super) fn read_blob_fork(&self, id: &str, blake3_hex: &str) -> Result<String> {
        let _held = self.shared();
        match self.inner.read_blob(id, blake3_hex) {
            Ok(text) => Ok(text),
            Err(err) => match self.reference(id)? {
                Some(r) => self.read_blob(&r.session, blake3_hex),
                None => Err(err),
            },
        }
    }

    pub(super) fn hydrate_record_fork(&self, id: &str, record: &mut EventRecord) -> Result<usize> {
        let _held = self.shared();
        if let Some(r) = self.reference(id)?
            && record.seq <= r.through_seq
        {
            return self.hydrate_record(&r.session, record);
        }
        self.inner.hydrate_record(id, record)
    }
}

impl ForkView {
    /// The inner store's `scan_back` (`indexed`: its `scan_back_indexed`).
    fn inner_back(
        &self,
        read: Back,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        may_match: Option<&dyn Fn(&[u8], &[u8], &[u8]) -> bool>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        match may_match {
            _ if read == Back::Checked => {
                self.inner.scan_back_checked(id, after, before, skip, visit)
            }
            _ if read == Back::Indexed => {
                self.inner.scan_back_indexed(id, after, before, skip, visit)
            }
            Some(may_match) => {
                self.inner.scan_back_matching(id, after, before, skip, may_match, visit)
            }
            None => self.inner.scan_back(id, after, before, skip, visit),
        }
    }

    /// `scan_back` (`read`: `scan_back_indexed` or `scan_back_checked`; `may_match`:
    /// `scan_back_matching`): the fork's
    /// own records, then its chat's history before the fork point.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn back(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        may_match: Option<&dyn Fn(&[u8], &[u8], &[u8]) -> bool>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
        read: Back,
    ) -> Result<()> {
        let _held = self.shared();

        let Some(r) = self.reference(id)? else {
            return self.inner_back(read, id, after, before, skip, may_match, visit);
        };
        let mut going = true;
        if before > r.through_seq + 1 {
            self.inner_back(
                read,
                id,
                after.max(r.through_seq),
                before,
                skip,
                may_match,
                &mut |rec| {
                    going = visit(rec);
                    going
                },
            )?;
        }
        if !going || after >= r.through_seq {
            return Ok(());
        }
        let skip_other = |dir: &[u8], kind: &[u8]| {
            skip(dir, kind) || !HISTORY_KINDS.iter().any(|k| k.as_bytes() == kind)
        };
        self.back(
            &r.session,
            after,
            before.min(r.through_seq + 1),
            &skip_other,
            may_match,
            &mut |rec| !is_history(&rec.kind) || visit(rec),
            read,
        )
    }
}

impl ForkView {
    pub(super) fn fork_text_entries(
        &self,
        id: &str,
        stream_only: bool,
        visit: &mut dyn FnMut(crate::session_search::Entry),
    ) -> Result<()> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return if stream_only {
                self.inner.stream_text_entries(id, visit)
            } else {
                self.inner.text_entries(id, visit)
            };
        }
        super::text_index::project_from_store(self, id, visit)
    }
}
