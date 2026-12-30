use super::*;

impl Store for ForkView {
    fn list(&self) -> Result<Vec<SessionMeta>> {
        let metas = self.inner.list()?;
        metas.iter().for_each(|m| self.note(m));
        self.refs.write().unwrap_or_else(|e| e.into_inner()).listed = true;
        Ok(metas)
    }
    fn load(&self, id: &str) -> Result<Option<SessionMeta>> {
        let meta = self.inner.load(id)?;
        if let Some(m) = &meta {
            self.note(m);
        }
        Ok(meta)
    }
    fn load_startup(&self, id: &str) -> Result<Option<SessionMeta>> {
        let meta = self.inner.load_startup(id)?;
        if let Some(m) = &meta {
            self.note(m);
        }
        Ok(meta)
    }
    fn save(&self, meta: &SessionMeta) -> Result<()> {
        self.save_with(meta, |meta| self.inner.save(meta))
    }
    /// A draft or a name (`ShowAfter::Written`): the inner store's own kept save, which waits for
    /// no sync (review of #37020: a draft through the default `save` waited one).
    fn save_kept(&self, meta: &SessionMeta) -> Result<()> {
        self.save_with(meta, |meta| self.inner.save_kept(meta))
    }
    /// The inner store's digest when the metadata goes through as it is; a fork's save may
    /// rewrite its history fields first (`save_with`), so that one gives none.
    fn save_digest(&self, meta: &SessionMeta, keep: ShowAfter) -> Result<Option<MetaDigest>> {
        if meta.history_from.is_some() {
            return match keep {
                ShowAfter::Durable => self.save(meta),
                ShowAfter::Written => self.save_kept(meta),
            }
            .map(|()| None);
        }
        let digest = self.inner.save_digest(meta, keep)?;
        self.note(meta);
        Ok(digest)
    }
    fn append(&self, id: &str, record: &EventRecord) -> Result<()> {
        self.inner.append(id, record)
    }
    fn flush_session(&self, id: &str) -> Result<()> {
        self.inner.flush_session(id)
    }
    /// A journal restore's cut of `id`'s own records past `after` (`hub/journal_restore.rs`):
    /// the forks that show them get them first, as a retention commit does. The trait's own
    /// default stages through this view, which stages nothing for a store with no segments (the
    /// memory store), and the cut never happened.
    fn truncate_after(&self, id: &str, after: u64) -> Result<bool> {
        self.exclusive_awaiting_forks(|| {
            for fork in self.forks_of(id)? {
                self.materialize_locked(&fork)?;
            }
            self.inner.truncate_after(id, after)
        })
    }
    /// The held tool output bodies of a chat (`store/deferred.rs`): the store's own, beside its
    /// log, a fork's beside its own.
    fn keep_held(&self, id: &str, slot: &str, held: Option<&[u8]>) -> Result<()> {
        self.inner.keep_held(id, slot, held)
    }
    fn kept_held(&self, id: &str) -> Result<Vec<(String, Vec<u8>)>> {
        self.inner.kept_held(id)
    }
    /// A fork's lines are its chat's history lines through the seq it was forked through, then
    /// its own, as `scan` shows them. A chunk ends where the history does.
    fn read_log(
        &self,
        id: &str,
        from: u64,
        filter: LogFilter<'_>,
        stamp: u64,
        marks: &mut LogMarks,
        out: &mut Vec<u8>,
    ) -> Result<LogChunk> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else {
            return self.inner.read_log(id, from, filter, stamp, marks, out);
        };
        let mut read = 0;
        if from <= r.through_seq {
            let history = LogFilter {
                through: filter.through.min(r.through_seq),
                kinds: Some(HISTORY_KINDS),
            };
            let chunk = self.read_log(&r.session, from, history, stamp, marks, out)?;
            if !out.is_empty() || !chunk.at_end || filter.through <= r.through_seq {
                return Ok(LogChunk {
                    at_end: chunk.at_end && filter.through <= r.through_seq,
                    ..chunk
                });
            }
            read = chunk.read;
        }
        let from = from.max(r.through_seq.saturating_add(1));
        let chunk = self.inner.read_log(id, from, filter, stamp, marks, out)?;
        Ok(LogChunk { read: chunk.read.saturating_add(read), ..chunk })
    }
    /// A fork by reference reads its own count plus its chat's: a change to either log's lines
    /// changes what the fork shows.
    fn log_stamp(&self, id: &str) -> Result<u64> {
        let _held = self.shared();
        let own = self.inner.log_stamp(id)?;
        match self.reference(id)? {
            Some(r) => Ok(own.saturating_add(self.log_stamp(&r.session)?)),
            None => Ok(own),
        }
    }
    fn sync_log_through(&self, id: &str, seq: u64) -> Result<()> {
        let _held = self.shared();
        if let Some(r) = self.reference(id)?
            && seq <= r.through_seq.saturating_add(1)
        {
            return self.sync_log_through(&r.session, seq);
        }
        self.inner.sync_log_through(id, seq)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else { return self.inner.events(id, after, limit) };
        let mut out = Vec::new();
        if after < r.through_seq && limit > 0 {
            self.scan(&r.session, after, &mut |rec| {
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
            out.extend(self.inner.events(
                id,
                after.max(r.through_seq),
                limit.saturating_sub(out.len()),
            )?);
        }
        Ok(out)
    }
    fn scan(&self, id: &str, after: u64, visit: &mut dyn FnMut(EventRecord) -> bool) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else { return self.inner.scan(id, after, visit) };
        if !self.prefix(&r, after, visit)? {
            return Ok(());
        }
        self.inner.scan(id, after.max(r.through_seq), visit)
    }
    fn scan_preview(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_preview_fork(id, after, visit)
    }
    fn scan_raw(&self, id: &str, after: u64, visit: &mut dyn FnMut(&[u8]) -> bool) -> Result<()> {
        // A fork's own log is read as its lines; one read from its source is read as `scan`
        // reads it, each record serialized.
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.scan_raw(id, after, visit);
        }
        let mut failed = None;
        self.scan(id, after, &mut |rec| match serde_json::to_vec(&rec) {
            Ok(line) => visit(&line),
            Err(e) => {
                failed = Some(e);
                false
            }
        })?;
        match failed {
            Some(e) => Err(e.into()),
            None => Ok(()),
        }
    }
    fn scan_matching(
        &self,
        id: &str,
        after: u64,
        may_match: &dyn Fn(&[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else {
            return self.inner.scan_matching(id, after, may_match, visit);
        };
        // The history a fork reads from its source is read whole, as `scan` reads it.
        if !self.prefix(&r, after, visit)? {
            return Ok(());
        }
        self.inner.scan_matching(id, after.max(r.through_seq), may_match, visit)
    }
    fn scan_strict(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else { return self.inner.scan_strict(id, after, visit) };
        let mut going = true;
        if after < r.through_seq {
            self.scan_strict(&r.session, after, &mut |rec| {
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
        self.inner.scan_strict(id, after.max(r.through_seq), visit)
    }
    fn scan_back(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.back(id, after, before, skip, None, visit, Back::Plain)
    }
    fn scan_back_matching(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        may_match: &dyn Fn(&[u8], &[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.back(id, after, before, skip, Some(may_match), visit, Back::Plain)
    }
    fn scan_back_indexed(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.back(id, after, before, skip, None, visit, Back::Indexed)
    }
    /// A fork's view joins two logs: it keeps no restore point, and its load reads it whole.
    fn restore_point(&self, id: &str) -> Option<Vec<u8>> {
        let _held = self.shared();
        match self.reference(id) {
            Ok(None) => self.inner.restore_point(id),
            _ => None,
        }
    }
    fn save_restore_point(&self, id: &str, bytes: &[u8]) -> Result<()> {
        let _held = self.shared();
        match self.reference(id)? {
            None => self.inner.save_restore_point(id, bytes),
            Some(_) => Ok(()),
        }
    }
    /// A fork's view joins two logs: it keeps no inbox point, and its inbox restore reads it whole.
    fn inbox_point(&self, id: &str) -> Option<Vec<u8>> {
        let _held = self.shared();
        match self.reference(id) {
            Ok(None) => self.inner.inbox_point(id),
            _ => None,
        }
    }
    fn save_inbox_point(&self, id: &str, bytes: &[u8]) -> Result<()> {
        let _held = self.shared();
        match self.reference(id)? {
            None => self.inner.save_inbox_point(id, bytes),
            Some(_) => Ok(()),
        }
    }
    fn tail_after(&self, id: &str, after: u64) -> Result<(u64, u64)> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else { return self.inner.tail_after(id, after) };
        let (mut count, mut last) = (0u64, after);
        self.prefix(&r, after, &mut |rec| {
            count = count.saturating_add(1);
            last = last.max(rec.seq);
            true
        })?;
        let (own, own_last) = self.inner.tail_after(id, after.max(r.through_seq))?;
        Ok((count.saturating_add(own), if own > 0 { own_last } else { last }))
    }
    fn tail_after_cancelled(
        &self,
        id: &str,
        after: u64,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<Option<(u64, u64)>> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else {
            return self.inner.tail_after_cancelled(id, after, cancelled);
        };
        let (mut count, mut last, mut stopped) = (0u64, after, false);
        self.prefix(&r, after, &mut |rec| {
            if cancelled() {
                stopped = true;
                return false;
            }
            count = count.saturating_add(1);
            last = last.max(rec.seq);
            true
        })?;
        if stopped {
            return Ok(None);
        }
        let own = self.inner.tail_after_cancelled(id, after.max(r.through_seq), cancelled)?;
        Ok(own.map(|(own, own_last)| {
            (count.saturating_add(own), if own > 0 { own_last } else { last })
        }))
    }
    /// A fork's own log alone takes its store's read; one that shows its chat's history reads
    /// the joined view back (`scan_back`).
    fn newest_window(&self, id: &str, before: u64, n: u64) -> Result<NewestWindow> {
        {
            let _held = self.shared();
            if self.reference(id)?.is_none() {
                return self.inner.newest_window(id, before, n);
            }
        }
        newest_window_by_scan(self, id, before, n)
    }
    fn scan_kinds(
        &self,
        id: &str,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else { return self.inner.scan_kinds(id, kinds, visit) };
        let shown: Vec<&str> = kinds.iter().copied().filter(|k| is_history(k)).collect();
        let mut going = true;
        if !shown.is_empty() {
            self.scan_kinds(&r.session, &shown, &mut |rec| {
                if rec.seq > r.through_seq {
                    return false;
                }
                going = visit(rec);
                going
            })?;
        }
        if !going {
            return Ok(());
        }
        self.inner.scan_kinds(id, kinds, &mut |rec| rec.seq <= r.through_seq || visit(rec))
    }
    /// `scan_kinds`'s join, `keep` shown the heads of both sides: the parent's past the fork
    /// point and the fork's own before it are shown and never visited, which only keeps more.
    fn scan_kinds_keyed(
        &self,
        id: &str,
        kinds: &[&str],
        keep: &mut dyn FnMut(&super::KindHead<'_>) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else {
            return self.inner.scan_kinds_keyed(id, kinds, keep, visit);
        };
        let shown: Vec<&str> = kinds.iter().copied().filter(|k| is_history(k)).collect();
        let mut going = true;
        if !shown.is_empty() {
            self.scan_kinds_keyed(&r.session, &shown, keep, &mut |rec| {
                if rec.seq > r.through_seq {
                    return false;
                }
                going = visit(rec);
                going
            })?;
        }
        if !going {
            return Ok(());
        }
        self.inner
            .scan_kinds_keyed(id, kinds, keep, &mut |rec| rec.seq <= r.through_seq || visit(rec))
    }
    fn scan_kinds_strict(
        &self,
        id: &str,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else {
            return self.inner.scan_kinds_strict(id, kinds, visit);
        };
        let shown: Vec<&str> = kinds.iter().copied().filter(|k| is_history(k)).collect();
        let mut going = true;
        if !shown.is_empty() {
            self.scan_kinds_strict(&r.session, &shown, &mut |rec| {
                if rec.seq > r.through_seq {
                    return false;
                }
                going = visit(rec);
                going
            })?;
        }
        if !going {
            return Ok(());
        }
        self.inner.scan_kinds_strict(id, kinds, &mut |rec| rec.seq <= r.through_seq || visit(rec))
    }
    /// A fork's view is read whole (it keeps no restore point): its kinds as `scan_kinds` joins
    /// them, past `after`.
    fn scan_kinds_after(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.scan_kinds_after(id, after, kinds, visit);
        }
        self.scan_kinds(id, kinds, &mut |rec| rec.seq <= after || visit(rec))
    }
    fn scan_kinds_after_strict(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.scan_kinds_after_strict(id, after, kinds, visit);
        }
        self.scan_kinds_strict(id, kinds, &mut |rec| rec.seq <= after || visit(rec))
    }
    fn scan_heads(&self, id: &str, visit: &mut dyn FnMut(&RecordHead<'_>) -> bool) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else { return self.inner.scan_heads(id, visit) };
        let mut going = true;
        self.scan_heads(&r.session, &mut |head| {
            if head.seq > r.through_seq {
                return false;
            }
            if is_history(head.kind) {
                going = visit(head);
            }
            going
        })?;
        if !going {
            return Ok(());
        }
        self.inner.scan_heads(id, &mut |head| head.seq <= r.through_seq || visit(head))
    }
    fn search_records(&self, id: &str, visit: &mut dyn FnMut(EventRecord)) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else { return self.inner.search_records(id, visit) };
        self.search_records(&r.session, &mut |rec| {
            if rec.seq <= r.through_seq {
                visit(rec);
            }
        })?;
        self.inner.search_records(id, &mut |rec| {
            if rec.seq > r.through_seq {
                visit(rec);
            }
        })
    }

    fn text_entries(
        &self,
        id: &str,
        visit: &mut dyn FnMut(crate::session_search::Entry),
    ) -> Result<()> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.text_entries(id, visit);
        }
        let mut projector = crate::session_search::Projector::default();
        self.scan_kinds(id, crate::session_search::KINDS, &mut |rec| {
            projector.feed(&rec);
            true
        })?;
        projector.entries.into_iter().for_each(visit);
        Ok(())
    }
    fn flush(&self) -> Result<()> {
        self.inner.flush()
    }
    fn wait_durable(&self, timeout: std::time::Duration) -> Result<bool> {
        self.inner.wait_durable(timeout)
    }
    fn seal(&self) {
        self.inner.seal()
    }
    fn delete(&self, id: &str) -> Result<()> {
        self.exclusive_awaiting_forks(|| {
            for fork in self.forks_of(id)? {
                self.materialize_locked(&fork)?;
            }
            self.inner.delete(id)?;
            self.refs.write().unwrap_or_else(|e| e.into_inner()).by_fork.remove(id);
            Ok(())
        })
    }
    /// Its files as files: a fork's history is in them first. None when it cannot be written
    /// there: a caller that read, moved or removed the files would take a fork without its
    /// history, so it gets no files at all.
    fn session_dir(&self, id: &str) -> Option<PathBuf> {
        if let Err(e) = self.materialize(id) {
            tracing::warn!(session = %id, "fork history not written, so its files are not given: {e}");
            return None;
        }
        self.inner.session_dir(id)
    }
    fn session_path(&self, id: &str) -> Option<PathBuf> {
        self.inner.session_path(id)
    }
    fn peer_cache_dir(&self) -> Option<PathBuf> {
        self.inner.peer_cache_dir()
    }
    fn audit_dir(&self) -> Option<PathBuf> {
        self.inner.audit_dir()
    }
    /// A fork's line at a seq through the one it was forked through is its chat's history line,
    /// read from that chat's log; a later one is its own.
    fn read_log_part(
        &self,
        id: &str,
        seq: u64,
        offset: u64,
        max: usize,
        stamp: u64,
        marks: &mut LogMarks,
        out: &mut Vec<u8>,
    ) -> Result<LogPart> {
        let _held = self.shared();
        match self.reference(id)? {
            Some(r) if seq <= r.through_seq => {
                self.read_log_part(&r.session, seq, offset, max, stamp, marks, out)
            }
            _ => self.inner.read_log_part(id, seq, offset, max, stamp, marks, out),
        }
    }
    fn events_preview(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        self.events_preview_fork(id, after, limit)
    }
    fn turn_offsets_before(
        &self,
        id: &str,
        before: u64,
        max_turns: usize,
    ) -> Result<Vec<TurnOffset>> {
        self.turn_offsets_before_fork(id, before, max_turns)
    }
    fn warm_turn_offsets_before(
        &self,
        id: &str,
        before: u64,
        max_turns: usize,
    ) -> Result<Option<Vec<TurnOffset>>> {
        self.warm_turn_offsets_before_fork(id, before, max_turns)
    }
    fn turn_offset_at_or_before(&self, id: &str, seq: u64) -> Result<Option<TurnOffset>> {
        self.turn_offset_at_or_before_fork(id, seq)
    }
    /// Forwarded, so a load's checked read reaches the inner store, which keeps the copies it
    /// makes (`Store::scan_back_checked`): the trait's default read the view's indexed one.
    fn scan_back_checked(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.back(id, after, before, skip, None, visit, Back::Checked)
    }
    fn scan_back_read(
        &self,
        checked: bool,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let read = if checked { Back::Checked } else { Back::Indexed };
        self.back(id, after, before, skip, None, visit, read)
    }
    fn scan_heads_from(
        &self,
        id: &str,
        from: u64,
        hint: Option<LinePos>,
        visit: &mut dyn FnMut(&RecordHead<'_>, Option<LinePos>) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.scan_heads_from(id, from, hint, visit);
        }
        self.scan_heads(id, &mut |head| head.seq < from || visit(head, None))
    }
    fn conversation_entries(
        &self,
        id: &str,
        visit: &mut dyn FnMut(crate::session_search::Entry),
    ) -> Result<()> {
        // A commit to cold storage or a fork's materialization cannot cross the read.
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.conversation_entries(id, visit);
        }
        crate::session_search::project_records(|feed| self.search_records(id, feed), visit)
    }

    fn scan_from_offset(
        &self,
        id: &str,
        segment: u32,
        offset: u64,
        after: u64,
        before: u64,
        may_match: Option<&dyn Fn(&[u8]) -> bool>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_from_offset_fork(id, segment, offset, after, before, may_match, visit)
    }
    fn scan_adoption_heads(
        &self,
        id: &str,
        raw_from: u64,
        visit: &mut dyn FnMut(&RecordHead<'_>, Option<LinePos>) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.scan_adoption_heads(id, raw_from, visit);
        }
        self.scan_heads(id, &mut |head| visit(head, None))
    }
}
