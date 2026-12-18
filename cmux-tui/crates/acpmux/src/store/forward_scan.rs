//! Forward line scans over a chat's NDJSON segments (`LocalStore::scan_lines`, `log_lines`),
//! narrowed by `segment_starts` and `turn_index` so seeks read only the needed bytes.

use super::*;

impl LocalStore {
    /// `Store::scan`, and with `strict` `Store::scan_strict`.
    pub(super) fn scan_lines(
        &self,
        id: &str,
        after: u64,
        strict: bool,
        may_match: Option<&dyn Fn(&[u8]) -> bool>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let session_dir = self.dir(id);
        let mut cache = blob_offload::BlobReadCache::default();
        self.log_lines(id, after, strict, &mut |line, path| {
            if may_match.is_some_and(|may_match| !may_match(line)) {
                return Ok(true);
            }
            let rec =
                match blob_offload::parse_record_hydrated(&session_dir, line, Some(&mut cache)) {
                    blob_offload::ParsedLine::Ok(rec) => rec,
                    blob_offload::ParsedLine::MalformedJson(e) if strict => {
                        anyhow::bail!("{}: a record could not be read: {e}", path.display())
                    }
                    blob_offload::ParsedLine::MalformedJson(_) => return Ok(true),
                    blob_offload::ParsedLine::HydrateErr(e) => {
                        anyhow::bail!("{}: failed to hydrate offloaded blob: {e:#}", path.display())
                    }
                };
            Ok(rec.seq <= after || visit(rec))
        })
    }

    /// Lazy preview scan: parses lines with `seq > after` without hydrating `$acpmuxBlob` refs.
    pub(super) fn scan_preview_lines(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.log_lines(id, after, false, &mut |line, _| {
            let Ok(rec) = parse_record(line) else { return Ok(true) };
            Ok(rec.seq <= after || visit(rec))
        })
    }

    /// The log's lines past `after`, as they are on the disk (no newline, no blank line, none
    /// whose leading `seq` is at or before `after`), in order, until `visit` says stop. Each
    /// comes with the segment it was read from.
    pub(super) fn log_lines(
        &self,
        id: &str,
        after: u64,
        strict: bool,
        visit: &mut dyn FnMut(&[u8], &Path) -> Result<bool>,
    ) -> Result<()> {
        // A strict read learns that the log's segments could not be listed (`segments` lists
        // none then).
        if strict {
            self.rehydrate(id)?;
            std::fs::read_dir(self.dir(id).join("events"))?;
        }
        let segments = self.segments(id)?;
        let mut line = Vec::new();
        let mut pass = crate::perf_watch::LogPass::start(id, after == 0);
        // The segment that holds `after + 1`, found from the segments' kept first seqs: the read
        // opens only the segments it reads (`store/segment_starts.rs`).
        let start = self.segment_starts.start(id, &segments, after)?;
        for (n, (seg_index, path)) in segments.get(start..).unwrap_or_default().iter().enumerate() {
            let mut file = cold_segments::open_segment(path)?;
            // The segment that holds `after + 1` is read from a line at or before it, not from
            // its start: a local one from the turn index's hint (`forward_seek_offset`), a cold
            // one from its index's chunk first seqs (`forward_seek::seek_to_seq`).
            if n == 0 && after > 0 {
                if file.local().is_some() {
                    let from = self.forward_seek_offset(id, *seg_index, &mut file, after)?;
                    std::io::Seek::seek(&mut file, std::io::SeekFrom::Start(from))?;
                } else {
                    forward_seek::seek_to_seq(&mut file, after.saturating_add(1))?;
                }
            }
            let mut reader = BufReader::with_capacity(256 * 1024, file);
            let mut handle_line = |raw: &[u8]| -> Result<bool> {
                crate::perf_watch::LogPass::line(&mut pass, raw.len());
                #[cfg(test)]
                FORWARD_READ_BYTES.with(|n| n.set(n.get() + raw.len() as u64));
                if raw.iter().all(u8::is_ascii_whitespace) {
                    return Ok(true);
                }
                if record_seq(raw).is_some_and(|seq| seq <= after) {
                    return Ok(true);
                }
                let text = raw.strip_suffix(b"\n").unwrap_or(raw);
                visit(text, path)
            };
            loop {
                let buf = reader.fill_buf()?;
                if buf.is_empty() {
                    break;
                }
                let mut consumed = 0usize;
                let mut carry = false;
                while let Some(rest) = buf.get(consumed..).filter(|s| !s.is_empty()) {
                    if let Some(nl) = memchr::memchr(b'\n', rest) {
                        let line_len = nl + 1;
                        let raw = rest.get(..line_len).unwrap_or_default();
                        if !handle_line(raw)? {
                            return Ok(());
                        }
                        consumed += line_len;
                    } else {
                        // Line straddles the 256 KiB buffer boundary: copy prefix and complete it.
                        line.clear();
                        line.extend_from_slice(rest);
                        consumed = buf.len();
                        carry = true;
                        break;
                    }
                }
                reader.consume(consumed);
                if carry {
                    reader.read_until(b'\n', &mut line)?;
                    if !handle_line(&line)? {
                        return Ok(());
                    }
                }
            }
        }
        Ok(())
    }
}

impl LocalStore {
    /// The log's segments, in order. A cut a crash or a failure left halfway
    /// (`store/compact.rs` `finish_cut_locked`) is finished first: no reader ever sees a log
    /// whose segments were cut to different ends (review of #37284 at b7496c3f, F2).
    /// The log's segments, oldest first. A cold-archived chat's log is rehydrated first
    /// (`store/cold.rs`): only a chat with no segment pays for the look, one `lstat` and a second
    /// listing. The listing is taken again whatever `rehydrate` answers: another thread's
    /// rehydrate may have put the log back since the first, and this one then answers false
    /// (review of #39141: an append went on in `000001` of a log that ran on past it).
    pub(super) fn segments(&self, id: &str) -> Result<SegmentList> {
        let (segments, cut_pending) = self.list_segments(id)?;
        if !cut_pending {
            return Ok(segments);
        }
        // A sealed store writes nothing: the next daemon finishes it.
        let Ok(_open) = self.writable() else { return Ok(segments) };
        let mut writers = self.lock_writers();
        self.finish_cut_locked(id, &mut writers)?;
        drop(writers);
        Ok(self.list_segments(id)?.0)
    }

    /// The log's segments, in order, as the folder lists them, and whether a cut's intent
    /// (`store/compact.rs` `CUT`) is beside them: read in the same listing, so it costs nothing.
    /// A cold archive's log is rehydrated first (`store/cold.rs`).
    /// Segments zstd'd in place by a tool outside acpmux are decoded back first
    /// (`store/sealed_segments.rs`): the same listing says whether there are any.
    pub(super) fn list_segments(&self, id: &str) -> Result<(SegmentList, bool)> {
        let (mut segments, mut cut_pending, sealed) = self.listed_files(id)?;
        if sealed {
            match self.thaw_sealed(id) {
                Ok(0) => {}
                Ok(_) => (segments, cut_pending, _) = self.listed_files(id)?,
                Err(e) => tracing::warn!(session = %id, "sealed segments stay sealed: {e:#}"),
            }
        }
        if segments.is_empty() {
            self.rehydrate(id)?;
            let (segments, cut_pending, _) = self.listed_files(id)?;
            return Ok((segments, cut_pending));
        }
        Ok((segments, cut_pending))
    }

    /// The segments on the disk now, never rehydrated.
    pub(super) fn segment_files(&self, id: &str) -> Result<SegmentList> {
        Ok(self.listed_files(id)?.0)
    }

    /// [`Self::segment_files`], whether a cut's intent is beside them, and whether a segment
    /// zstd'd in place with no plain one of its name is (`store/sealed_segments.rs`).
    pub(super) fn listed_files(&self, id: &str) -> Result<(SegmentList, bool, bool)> {
        self.segment_table.list(id, &self.dir(id).join("events"))
    }

    pub(super) fn list_entry(
        &self,
        root: &crate::home_fs::PrivateDir,
        name: &std::ffi::OsStr,
    ) -> Result<Option<SessionMeta>> {
        let entry = match root.entry(name) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            other => other?,
        };
        let session = root.path().join(name);
        anyhow::ensure!(!entry.is_symlink, "session entry {} is a link", session.display());
        if !entry.is_dir {
            return Ok(None);
        }
        let held = self.validate_session_dir(root, name)?;
        let path = session.join("session.json");
        let id = name.to_string_lossy().into_owned();
        let file = match held.private_file(std::ffi::OsStr::new("session.json")) {
            Ok(file) => file,
            Err(error) => {
                if !is_not_found(&error) {
                    self.mark_unlisted(&id, true);
                }
                return Ok(None);
            }
        };
        let mut text = String::new();
        BufReader::new(file).read_to_string(&mut text)?;
        // Only a closed chat can be a purged chat revived by a late save. Open chats need
        // no segment enumeration: that work belongs to their on-demand log read.
        if let Ok(meta) = serde_json::from_str::<StatusOnly>(&text)
            && self.purged_startup_entry(&id, meta.status)?
        {
            return Ok(None);
        }
        match serde_json::from_str::<SessionMeta>(&text) {
            Ok(mut meta) => {
                self.parts.merge_held(&held, text.as_bytes(), &mut meta);
                self.mark_unlisted(&id, false);
                Ok(Some(meta))
            }
            Err(e) => {
                tracing::warn!("skip {}: {e}", path.display());
                self.mark_unlisted(&id, true);
                Ok(None)
            }
        }
    }
}
