use super::*;

impl LocalStore {
    /// `scan_back` (`indexed`: `scan_back_indexed`, whose `skip` passes only [`INDEXED_KINDS`]).
    /// Segments are read newest first; an indexed read takes a segment's copy where it is of that
    /// very file and whole ([`Self::read_kind_index`]): the segment's bytes past the copy back from
    /// the end, then the copy's lines newest first. Anywhere else (no copy yet, a copy a
    /// compaction or an upgrade left stale, a file system with no birth time) it reads the segment
    /// back from its end, as `scan_back` does. A segment with no copy, or [`COPY_AFTER`] bytes
    /// past its copy, gets one first ([`Self::copy_for_read_back`]).
    pub(in crate::store) fn scan_back_in(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        may_match: Option<&dyn Fn(&[u8], &[u8], &[u8]) -> bool>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
        mode: ReadBackMode,
    ) -> Result<()> {
        let done = std::cell::Cell::new(false);
        let blobs = blob_offload::ScanBackBlobs::new(self.dir(id));
        // The kinds of a segment read whole, noted for the next read back (`store/segment_kinds.rs`).
        let noting = std::cell::RefCell::new(None::<super::segment_kinds::Noting>);
        // One line, newest first: false once the read is over (`visit` stopped, or `after`).
        let mut line = |line: &[u8]| {
            let (seq, dir, kind) = super::log_line::line_head_parts(line);
            if let Some(n) = noting.borrow_mut().as_mut() {
                n.line(dir, kind);
            }
            if seq.is_some_and(|s| s >= before) {
                return true;
            }
            if seq.is_some_and(|s| s <= after) {
                done.set(true);
                return false;
            }
            if let (Some(d), Some(k)) = (dir, kind)
                && (skip(d, k) || may_match.is_some_and(|may| !may(line, d, k)))
            {
                return true;
            }
            let Some(rec) = blobs.parse(line, &done) else { return !done.get() };
            if rec.seq >= before {
                return true;
            }
            if rec.seq <= after || !visit(rec) {
                done.set(true);
                return false;
            }
            true
        };
        let segments = self.segments(id)?;
        let end = self.segment_starts.end(id, &segments, before)?;
        for (index, path) in segments.get(..end).unwrap_or(&segments).iter().rev() {
            let index = *index;
            if self.segment_starts.first_seq(id, index, path)?.is_some_and(|first| first >= before)
            {
                continue;
            }
            let mut file = super::cold_segments::open_segment(path)?;
            let stamp = Stamp::of_segment(&file).ok();
            // A segment that holds none of the page's kinds is passed unread; the one that
            // reaches back to `after` ends the read as its lines would have.
            if let Some(stamp) = &stamp
                && self.segment_kinds.all_skipped(id, index, stamp, skip)
            {
                if self
                    .segment_starts
                    .first_seq(id, index, path)?
                    .is_some_and(|first| first <= after)
                {
                    return Ok(());
                }
                continue;
            }
            let copy = match mode {
                ReadBackMode::Raw => None,
                ReadBackMode::Indexed => self.copy_for_read_back(id, index, path, &file, false)?,
                ReadBackMode::Checked => self.copy_for_read_back(id, index, path, &file, true)?,
            };
            match copy {
                // A copy covers the segment's first `from` bytes, whole lines: what was written
                // after them (none in a segment a log load sealed and copied, at most the segment
                // in the one being written) is read from the segment, then the copy. A long tail
                // is first cut at `before`, as `scan_back` cuts the segment; a short one is read
                // whole, which costs less than the seek's probes.
                Some((copied, from)) => {
                    let len = file.len()?;
                    let end = if before != u64::MAX && len.saturating_sub(from) > TAIL_SEEK_BYTES {
                        super::log_line::offset_of_seq_at(&mut file, before)?.max(from)
                    } else {
                        u64::MAX
                    };
                    super::log_line::for_each_line_rev_between_at(&mut file, from, end, &mut line)?;
                    if !done.get() {
                        match copied {
                            ReadBack::Lines(lines) => {
                                for copied in lines.split(|b| *b == b'\n').rev() {
                                    if !copied.is_empty() && !line(copied) {
                                        break;
                                    }
                                }
                            }
                            ReadBack::Window(mut window) => {
                                let (start, end) =
                                    (window.start, window.start.saturating_add(window.lines_len));
                                for_each_line_rev_between(&mut window, start, end, &mut line)?;
                            }
                        }
                    }
                }
                None => {
                    let end = match &mut file {
                        super::cold_segments::SegmentFile::Cold(cold) => {
                            cold.offset_of_seq(before)?
                        }
                        local => self.seek_back(id, index, stamp, local, before)?,
                    };
                    // Read from its end: every line is seen, unless the page ends first.
                    let whole = stamp.filter(|stamp| end >= stamp.len);
                    *noting.borrow_mut() = whole.map(|_| super::segment_kinds::Noting::default());
                    super::log_line::for_each_line_rev_from_at(&mut file, end, &mut line)?;
                    let seen = noting.borrow_mut().take();
                    if let (Some(stamp), Some(seen), false) = (whole, seen, done.get()) {
                        self.segment_kinds.put(id, index, stamp, seen);
                    }
                }
            }
            if done.get() {
                return blobs.finish();
            }
        }
        blobs.finish()
    }

    /// Segment `index`'s copy for an indexed read back, made or brought up to date first when the
    /// segment has none or is [`COPY_AFTER`] bytes past it. Only a log load made copies, so a
    /// chat that ran on since its load had none for the segments written after it: each page of
    /// its prompts (every open and attach asks for one, `turn_opener.rs`) read every such segment
    /// whole, back from its end. A busy chat 16 minutes old read its whole 26 MB log for each
    /// 16-prompt page, and an app asked for that page every few seconds (cmuxterm-hq#13733). The
    /// copy is made by the lines' heads, no line parsed (an adoption reads many chats' logs this
    /// way and parses only what it folds, `hosts_tests.rs`), once per sealed segment and once per
    /// [`COPY_AFTER`] bytes of the one being written. None on a system with no birth time, or when
    /// the copy is of another file than `file` (a compaction renamed it meanwhile).
    ///
    /// A copy whose lines checked as they are now is read back by window, from its end, as far as
    /// the page goes ([`Self::kind_index_window`]): each page read its segment's whole copy and
    /// split it, under 1 MiB at 1 MB of chat and several MiB for a full segment, so
    /// `promptPageUs` rose 1.37x from 1 MB to both 100 MB and 1 GB, a constant step past one
    /// segment (`chat_size_sweep`; found by goal-infinite-chats-a-2). Leo, 2026-11-19: "we need to
    /// be able to have infinite chats, infinitely long chats, that sort of thing on, you know,
    /// current day hardware".
    fn copy_for_read_back(
        &self,
        id: &str,
        index: u32,
        path: &Path,
        file: &super::cold_segments::SegmentFile,
        checked: bool,
    ) -> Result<Option<(ReadBack, u64)>> {
        let stamp = Stamp::of_segment(file)?;
        if let Some(window) = self.kind_index_window(id, index, &stamp)
            && (stamp.id.2 == 0 || stamp.len.saturating_sub(window.len) < COPY_AFTER)
            && (window.parsed || !checked)
        {
            let from = window.len;
            return Ok(Some((ReadBack::Window(window), from)));
        }
        let read = |stamp: &Stamp| {
            self.read_kind_index(id, index, stamp)
                .filter(|c| c.parsed || !checked)
                .map(|c| (ReadBack::Lines(c.lines), c.len))
        };
        let copy = read(&stamp);
        let behind = copy.as_ref().map_or(stamp.len, |(_, from)| stamp.len.saturating_sub(*from));
        if stamp.id.2 == 0 || behind < COPY_AFTER {
            return Ok(copy);
        }
        let scan = Scan {
            kinds: &[],
            copied: true,
            strict: false,
            heads: !checked,
            whole: checked,
            calls: false,
        };
        if let Err(e) = self.scan_segment(id, index, path, &scan, &mut |_| true) {
            tracing::debug!(session = %id, segment = index, "copying a segment for a read back failed: {e}");
            return Ok(copy);
        }
        Ok(read(&Stamp::of_segment(file)?).or(copy))
    }

    pub(in crate::store) fn kind_index_path(&self, id: &str, index: u32) -> PathBuf {
        self.dir(id).join(DIR).join(format!("{index:06}.ndjson"))
    }

    /// `scan_kinds` (`strict`: `scan_kinds_strict`). A scan for the kinds a log load reads takes
    /// each segment's copy of them, then the segment past it, and saves the copy again.
    pub(in crate::store) fn scan_kinds_in(
        &self,
        id: &str,
        kinds: &[&str],
        strict: bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_kinds_from(id, 0, kinds, strict, visit)
    }

    /// [`Self::scan_kinds_in`] of the records past `after` only. The segments before the one
    /// that holds `after + 1` hold no such record (seqs only grow from segment to segment,
    /// `store/segment_starts.rs`), so they are not read, copies or segments: a log load past a
    /// restore point read every segment's copy from the log's start, a share of the whole
    /// history on every daemon start (goal infinite-chats: 69 MB of a 514 MB chat). The visitor
    /// still sees only records past `after`; the segment it starts in is read whole.
    pub(in crate::store) fn scan_kinds_past(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        strict: bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_kinds_from(id, after, kinds, strict, &mut |rec| rec.seq <= after || visit(rec))
    }

    fn scan_kinds_from(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        strict: bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        test_scan_delay();
        // A strict read learns that the log's segments could not be listed (`segments` lists
        // none then), as `scan_strict` does.
        if strict {
            self.rehydrate(id)?;
            std::fs::read_dir(self.dir(id).join("events"))?;
        }
        let copied = kinds.iter().all(|k| INDEXED_KINDS.contains(k));
        let scan = Scan { kinds, copied, strict, heads: false, whole: false, calls: false };
        let segments = self.segments(id)?;
        let start = self.segment_starts.start(id, &segments, after)?;
        for (index, path) in segments.into_iter().skip(start) {
            if !self.scan_segment(id, index, &path, &scan, visit)? {
                break;
            }
        }
        Ok(())
    }

    /// [`Store::scan_adoption_heads`]: the closed segments' copies of [`ADOPTION_KINDS`] and the
    /// tool calls that name a subagent, up to the open segment or `raw_from`, whichever is first,
    /// then every line's head from there on (`scan_heads_from`, with each line's place).
    pub(in crate::store) fn scan_adoption_heads_in(
        &self,
        id: &str,
        raw_from: u64,
        visit: &mut dyn FnMut(&RecordHead<'_>, Option<LinePos>) -> bool,
    ) -> Result<()> {
        test_scan_delay();
        let segments = self.segments(id)?;
        let open_first = match segments.last() {
            Some((index, path)) if segments.len() > 1 => {
                self.segment_starts.first_seq(id, *index, path)?
            }
            _ => None,
        };
        // One segment, or a last one with no readable line yet: every line is read, as before.
        let raw_from = raw_from.min(open_first.unwrap_or(0));
        let scan = Scan {
            kinds: ADOPTION_KINDS,
            copied: true,
            strict: false,
            heads: false,
            whole: false,
            calls: true,
        };
        let mut stopped = false;
        for (index, path) in &segments {
            // Seqs only grow from segment to segment: this one and the rest are read raw.
            if self
                .segment_starts
                .first_seq(id, *index, path)?
                .is_some_and(|first| first >= raw_from)
            {
                break;
            }
            let going = self.scan_segment(id, *index, path, &scan, &mut |rec| {
                if rec.seq >= raw_from {
                    return false;
                }
                stopped = !visit(&RecordHead::parsed(&rec), None);
                !stopped
            })?;
            if !going {
                break;
            }
        }
        if stopped {
            return Ok(());
        }
        Store::scan_heads_from(self, id, raw_from, None, visit)
    }

    /// One segment of [`Self::scan_kinds_in`]; false when `visit` stopped the scan.
    pub(in crate::store) fn scan_segment(
        &self,
        id: &str,
        index: u32,
        path: &Path,
        scan: &Scan<'_>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<bool> {
        let mut file = super::cold_segments::open_segment(path)?;
        // What a copy is of: the file this reads, however its path changes meanwhile.
        let stamp = if scan.copied { Some(Stamp::of_segment(&file)?) } else { None };
        // A copy as the last check saw it, its lines placed: only the lines of the scan's kinds
        // are read (`store/kind_lines.rs`).
        if let Some(stamp) = stamp.as_ref()
            && let Some(window) = self.kind_index_window(id, index, stamp)
            && (window.parsed || !(scan.strict || scan.whole))
            && let Some(held) = self.kind_lines.get(id, index, &window.check)
        {
            return self.scan_placed(id, index, path, file, stamp, window, held, scan, visit);
        }
        let (mut copy, from, mut parsed, copy_hash) =
            match stamp.as_ref().and_then(|s| self.read_kind_index(id, index, s)) {
                Some(c) if c.parsed || !(scan.strict || scan.whole) => {
                    (Some(c.lines), c.len, c.parsed, c.hash)
                }
                _ => (None, 0, true, 0),
            };
        for line in copy.iter().flat_map(|lines| lines.split(|b| *b == b'\n')) {
            if !scan.line(path, line, visit)? {
                return Ok(false);
            }
        }
        if from > 0 {
            std::io::Seek::seek(&mut file, std::io::SeekFrom::Start(from))?;
        }
        let had_copy = copy.is_some();
        let lines = copy.get_or_insert_with(Vec::new);
        // The copy's own lines: an addition writes only the lines past them.
        let copied = lines.len();
        let Some(covered) =
            self.read_past_copy(path, file, scan, stamp.is_some(), &mut parsed, lines, visit)?
        else {
            return Ok(false);
        };
        let Some(stamp) = stamp else { return Ok(true) };
        if !had_copy || covered >= COPY_AFTER {
            let len = from.saturating_add(covered);
            let (old, added) = lines.split_at(copied.min(lines.len()));
            let appended = if had_copy {
                self.append_kind_index(id, index, &stamp, len, parsed, (old.len() as u64, copy_hash), added)
                    .unwrap_or_else(|e| {
                        tracing::debug!(session = %id, segment = index, "adding to the log's kind index failed: {e}");
                        None
                    })
            } else {
                None
            };
            let check = match appended {
                Some(check) => Some(check),
                None => self.write_kind_index(id, index, &stamp, len, parsed, lines).unwrap_or_else(|e| {
                    tracing::warn!(session = %id, segment = index, "saving the log's kind index failed: {e}");
                    None
                }),
            };
            if let Some(check) = check {
                self.kind_index_checks.set(id, index, check);
                self.kind_lines.put_whole(id, index, check, lines);
            }
        } else if let Some(check) = self.kind_index_checks.get(id, index)
            && check.lines_len == copied as u64
            && let Some(old) = lines.get(..copied)
        {
            // The copy as read and checked, unchanged: its lines placed for the next scan.
            self.kind_lines.put_whole(id, index, check, old);
        }
        Ok(true)
    }

    /// [`Self::scan_segment`] of a copy whose lines are placed (`store/kind_lines.rs`): the lines
    /// of the scan's kinds, read where they are, then the segment past the copy, whose new
    /// indexed lines are added to the copy and placed once they reach [`COPY_AFTER`] bytes.
    #[allow(clippy::too_many_arguments)]
    fn scan_placed(
        &self,
        id: &str,
        index: u32,
        path: &Path,
        mut file: super::cold_segments::SegmentFile,
        stamp: &Stamp,
        mut window: Window,
        held: std::sync::Arc<super::kind_lines::Placed>,
        scan: &Scan<'_>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<bool> {
        use std::io::{Read as _, Seek as _, SeekFrom};
        let mut line = Vec::new();
        for (at, len) in held.wanted(scan) {
            window.seek(SeekFrom::Start(window.start.saturating_add(at)))?;
            line.resize(len, 0);
            window.read_exact(&mut line)?;
            if !scan.line(path, &line, visit)? {
                return Ok(false);
            }
        }
        let from = window.len;
        let old = (window.check.lines_len, window.check.lines_hash);
        let mut parsed = window.parsed;
        drop(window);
        file.seek(SeekFrom::Start(from))?;
        let mut added = Vec::new();
        let Some(covered) =
            self.read_past_copy(path, file, scan, true, &mut parsed, &mut added, visit)?
        else {
            return Ok(false);
        };
        if covered >= COPY_AFTER {
            let len = from.saturating_add(covered);
            match self.append_kind_index(id, index, stamp, len, parsed, old, &added) {
                Ok(Some(check)) => {
                    self.kind_index_checks.set(id, index, check);
                    self.kind_lines.put_added(id, index, held, check, &added);
                }
                result => {
                    if let Err(e) = result {
                        tracing::debug!(session = %id, segment = index, "adding to the log's kind index failed: {e}");
                    }
                    // The next scan reads the copy whole and makes it again where it must.
                    self.kind_index_checks.forget_segment(id, index);
                    self.kind_lines.forget_segment(id, index);
                }
            }
        }
        Ok(true)
    }

    /// Reads segment `file` from where it stands to its last whole line, visiting the scan's
    /// records and adding its indexed lines to `lines` when `copying`; the bytes it covered, or
    /// None when `visit` stopped the scan.
    #[allow(clippy::too_many_arguments)]
    fn read_past_copy(
        &self,
        path: &Path,
        file: super::cold_segments::SegmentFile,
        scan: &Scan<'_>,
        copying: bool,
        parsed: &mut bool,
        lines: &mut Vec<u8>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<Option<u64>> {
        // The bytes read up to the end of their last whole line.
        let mut covered = 0u64;
        let mut reader = BufReader::with_capacity(256 * 1024, file);
        let mut line = Vec::new();
        loop {
            line.clear();
            if reader.read_until(b'\n', &mut line)? == 0 {
                break;
            }
            // A line still being written ends the read of this segment: the bytes of it that
            // arrive later are no line of their own, and the copy covers none of it.
            let torn = !line.ends_with(b"\n");
            let blank = line.iter().all(u8::is_ascii_whitespace);
            // A strict scan, and one that makes a copy, reads every line: a copy says whether
            // all of its bytes read, so a strict scan of it fails where one of the segment would.
            // A copy by heads reads none, and says so.
            if scan.heads && !blank && !torn {
                *parsed = false;
            } else if !blank
                && (scan.strict || copying)
                && let Err(e) = record_reads(&line)
            {
                if scan.strict {
                    anyhow::bail!("{}: a record could not be read: {e}", path.display());
                }
                if !torn {
                    *parsed = false;
                }
            }
            if !torn {
                covered = covered.saturating_add(line.len() as u64);
                if copying && indexed(&line) {
                    lines.extend_from_slice(&line);
                }
            }
            if !scan.line(path, &line, visit)? {
                return Ok(None);
            }
            if torn {
                break;
            }
        }
        Ok(Some(covered))
    }

    /// The copied lines of segment `index`, the bytes of it they cover, and whether every line of
    /// those bytes read, when the copy is of the file `segment` (the open segment's stamp) and
    /// [`INDEXED_KINDS`], no longer than it, and whole. A system that names no birth time keeps no
    /// copy: an inode a later file reuses would pass for the same. Of a copy read before, only the
    /// lines added since are hashed ([`Checked`]).
    ///
    /// The header is read first and the lines only for a copy of this segment, into one buffer of
    /// their length: a whole-file `read_to_end` grew its buffer by doubling and the header's split
    /// copied the lines again, 2.3 GB of transient blocks over a 1 GB chat's restart (dhat,
    /// `chat_size_sweep`), churn the allocator kept resident as restart RSS.
    /// [`Self::read_kind_index`] of a copy whose lines need no read to check: the copy file is the
    /// very one, as long and as last modified, that the last read checked ([`Checked`]), so its
    /// header and seal are read and its lines left on disk for the caller to read as far as it
    /// needs. None for any other copy (the caller reads it whole).
    pub(in crate::store) fn kind_index_window(
        &self,
        id: &str,
        index: u32,
        segment: &Stamp,
    ) -> Option<Window> {
        use std::io::Read as _;
        let mut file = crate::config::private_state_file(&self.kind_index_path(id, index)).ok()?;
        let meta = file.metadata().ok()?;
        let mut head = Vec::with_capacity(HEADER_WIDTH);
        (&mut file).take(HEADER_WIDTH as u64).read_to_end(&mut head).ok()?;
        #[cfg(any(test, feature = "test-support"))]
        COPY_BYTES.with(|n| n.set(n.get() + head.len() as u64));
        let end = head.iter().position(|b| *b == b'\n')?;
        let header: Header = serde_json::from_slice(head.get(..end)?).ok()?;
        let file_of = (header.dev, header.ino, header.born_ns);
        let start = u64::try_from(end).unwrap_or(u64::MAX).saturating_add(1);
        let compressed = header.schema == sealed::SCHEMA_ZST;
        let now = Check {
            file: file_id(&file, &meta),
            len: meta.len(),
            mtime: meta.modified().ok(),
            lines_len: header.lines_len,
            lines_hash: header.lines_hash,
        };
        let same = (header.schema == SCHEMA || compressed)
            && header.kinds == kinds()
            && segment.id.2 != 0
            && segment.matches_file_id(file_of)
            && segment.len >= header.len
            && (compressed || now.len >= start.saturating_add(header.lines_len))
            && seal(
                file_of,
                header.len,
                header.kinds,
                header.parsed,
                header.lines_len,
                header.lines_hash,
            ) == header.seal
            && self.kind_index_checks.carried_exact(id, index, now);
        if !same {
            return None;
        }
        // A compressed copy's lines are read as if plain, from the same place.
        let file = if compressed {
            Source::Sealed(Box::new(sealed::Lines::open(file, head, &header)?))
        } else {
            Source::Plain(file)
        };
        Some(Window {
            file,
            start,
            lines_len: header.lines_len,
            len: header.len,
            parsed: header.parsed,
            check: now,
        })
    }

    pub(in crate::store) fn read_kind_index(
        &self,
        id: &str,
        index: u32,
        segment: &Stamp,
    ) -> Option<Copied> {
        use std::io::Read as _;
        let mut file = crate::config::private_state_file(&self.kind_index_path(id, index)).ok()?;
        // The copy file as it was before its bytes were read: an addition meanwhile only grows it.
        let meta = file.metadata().ok()?;
        let now = Check {
            file: file_id(&file, &meta),
            len: meta.len(),
            mtime: meta.modified().ok(),
            lines_len: 0,
            lines_hash: 0,
        };
        let mut head = Vec::with_capacity(HEADER_WIDTH);
        (&mut file).take(HEADER_WIDTH as u64).read_to_end(&mut head).ok()?;
        let end = head.iter().position(|b| *b == b'\n')?;
        let header: Header = serde_json::from_slice(head.get(..end)?).ok()?;
        let file_of = (header.dev, header.ino, header.born_ns);
        let compressed = header.schema == sealed::SCHEMA_ZST;
        let same = (header.schema == SCHEMA || compressed)
            && header.kinds == kinds()
            && segment.id.2 != 0
            && segment.matches_file_id(file_of)
            && segment.len >= header.len;
        if !same {
            #[cfg(any(test, feature = "test-support"))]
            COPY_BYTES.with(|n| n.set(n.get() + head.len() as u64));
            return None;
        }
        let lines = if compressed {
            // A compressed copy, read whole and decoded: the lines the plain copy held.
            let mut bytes = head;
            file.read_to_end(&mut bytes).ok()?;
            sealed::lines_of(&bytes, &header)?
        } else {
            // Bytes past the lines the header covers are an addition a crash cut before its
            // header.
            let want = header.lines_len.min(
                now.len.saturating_sub(u64::try_from(end).unwrap_or(u64::MAX).saturating_add(1)),
            );
            let mut lines = Vec::with_capacity(usize::try_from(want).ok()?);
            lines.extend_from_slice(head.get(end.saturating_add(1)..).unwrap_or_default());
            lines.truncate(usize::try_from(want).ok()?);
            let rest = want.saturating_sub(lines.len() as u64);
            (&mut file).take(rest).read_to_end(&mut lines).ok()?;
            lines
        };
        #[cfg(any(test, feature = "test-support"))]
        COPY_BYTES.with(|n| n.set(n.get() + (end + 1 + lines.len()) as u64));
        let whole = same
            && lines.len() as u64 == header.lines_len
            && seal(
                file_of,
                header.len,
                header.kinds,
                header.parsed,
                header.lines_len,
                header.lines_hash,
            ) == header.seal
            && lines.last().is_none_or(|b| *b == b'\n')
            && self.kind_index_checks.lines_match(id, index, now, &lines, header.lines_hash);
        whole.then_some(Copied {
            lines,
            len: header.len,
            parsed: header.parsed,
            hash: header.lines_hash,
        })
    }

    /// Saves `lines`, the indexed lines of the first `len` bytes of segment `index`, read from a
    /// file with stamp `segment`; `parsed`: every line of those bytes read as a record.
    pub(in crate::store) fn write_kind_index(
        &self,
        id: &str,
        index: u32,
        segment: &Stamp,
        len: u64,
        parsed: bool,
        lines: &[u8],
    ) -> Result<Option<Check>> {
        let (dev, ino, born_ns) = segment.id;
        if born_ns == 0 {
            return Ok(None);
        }
        // Never makes the chat's folder: a scan that outlived a delete leaves none behind. Owner-only
        // whatever the umask: under 002 it would be group-writable, and `private_state_dir`
        // refuses that.
        let dir = self.dir(id).join(DIR);
        if let Err(e) = crate::home_fs::create_dir(&dir, 0o700)
            && e.kind() != std::io::ErrorKind::AlreadyExists
        {
            return Err(e.into());
        }
        crate::config::private_state_dir(&dir)?;
        let header = Header::new(
            (dev, ino, born_ns),
            len,
            parsed,
            lines.len() as u64,
            fnv_on(FNV_START, lines),
        );
        // A cold segment's copy is never added to: it is kept compressed
        // (`store/kind_index_sealed.rs`).
        let compress = dev == COLD_DEV;
        #[cfg(any(test, feature = "test-support"))]
        let compress = compress && !COLD_COPIES_PLAIN.with(std::cell::Cell::get);
        let out = if compress {
            sealed::encode((dev, ino, born_ns), len, parsed, lines)?
        } else {
            let mut out =
                header.line().ok_or_else(|| anyhow::anyhow!("kind index header too long"))?;
            out.extend_from_slice(lines);
            out
        };
        let path = self.kind_index_path(id, index);
        crate::config::write_atomic_unsynced(&path, &out)?;
        // The copy as written, for the caller to place its lines against ([`Check`]); None when it
        // cannot be read back (the next scan reads it whole).
        let Ok(file) = crate::config::private_state_file(&path) else { return Ok(None) };
        let Ok(meta) = file.metadata() else { return Ok(None) };
        Ok(Some(Check {
            file: file_id(&file, &meta),
            len: meta.len(),
            mtime: meta.modified().ok(),
            lines_len: header.lines_len,
            lines_hash: header.lines_hash,
        }))
    }

    /// Adds `new_lines`, the lines read past the copy of segment `index` (`old`: the copy's lines'
    /// length and hash, as the scan read the copy), to that copy, which now covers the segment's
    /// first `len` bytes: the new lines at the end of the copy's lines, then its header again in
    /// place ([module docs](self)). The copy file as it is after, or None (nothing written, or a
    /// copy not written for a segment without a birth time) when the copy on disk is not the one
    /// the scan read, so the caller writes it whole. The copy's lines are not hashed again: the
    /// scan's read checked them against the hash this compares.
    #[allow(clippy::too_many_arguments)]
    pub(in crate::store) fn append_kind_index(
        &self,
        id: &str,
        index: u32,
        segment: &Stamp,
        len: u64,
        parsed: bool,
        old: (u64, u64),
        new_lines: &[u8],
    ) -> Result<Option<Check>> {
        let (copied, copied_hash) = old;
        use std::io::{Read as _, Seek as _, SeekFrom, Write as _};
        if segment.id.2 == 0 {
            return Ok(None);
        }
        let _one = APPENDS.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let path = self.kind_index_path(id, index);
        crate::config::refuse_lost_home(&path)?;
        let mut options = crate::home_fs::OpenOptions::new();
        options.read(true).write(true);
        #[cfg(unix)]
        options.custom_flags(libc::O_NOFOLLOW);
        let mut file = options.open(&path)?;
        let mut head = vec![0u8; HEADER_WIDTH];
        if file.read_exact(&mut head).is_err() || head.last() != Some(&b'\n') {
            return Ok(None);
        }
        let Ok(old) = serde_json::from_slice::<Header>(&head) else { return Ok(None) };
        if old.schema != SCHEMA
            || !segment.matches_file_id((old.dev, old.ino, old.born_ns))
            || old.lines_len != copied
            || old.lines_hash != copied_hash
        {
            return Ok(None);
        }
        let header = Header::new(
            segment.id,
            len,
            old.parsed && parsed,
            copied.saturating_add(new_lines.len() as u64),
            fnv_on(old.lines_hash, new_lines),
        );
        let Some(line) = header.line() else { return Ok(None) };
        let end = (HEADER_WIDTH as u64).saturating_add(old.lines_len);
        // A crash's addition past the header's lines goes first.
        file.set_len(end)?;
        file.seek(SeekFrom::Start(end))?;
        file.write_all(new_lines)?;
        file.seek(SeekFrom::Start(0))?;
        file.write_all(&line)?;
        let meta = file.metadata()?;
        Ok(Some(Check {
            file: file_id(&file, &meta),
            len: meta.len(),
            mtime: meta.modified().ok(),
            lines_len: header.lines_len,
            lines_hash: header.lines_hash,
        }))
    }
}
