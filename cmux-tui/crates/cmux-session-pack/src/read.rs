//! Reading a pack: a range of lines, one record by `seq`, one blob, or the whole log.

use crate::Result;
use crate::codec::{Blobs, Events};
use crate::manifest::{Manifest, Segment};
use crate::store::{Id, Store, unhex};
use std::collections::{BTreeSet, HashMap, VecDeque};
use std::ops::Range;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

/// `f` of each item, on as many threads as there are items and cores; the results in order.
pub(crate) fn par_map<T: Sync, R: Send>(
    items: &[T],
    f: impl Fn(&T) -> Result<R> + Sync,
) -> Result<Vec<R>> {
    // As many threads as a pack may encode on here (`pack::with_encode_workers`): a background
    // seal's checks and table reads stay on its lowered thread too.
    let workers = crate::pack::encode_workers(items.len());
    if items.len() < 2 || workers == 1 {
        return items.iter().map(f).collect();
    }
    let next = AtomicUsize::new(0);
    let out: Mutex<Vec<Option<Result<R>>>> = Mutex::new(items.iter().map(|_| None).collect());
    std::thread::scope(|scope| {
        for _ in 0..workers {
            scope.spawn(|| {
                loop {
                    let i = next.fetch_add(1, Ordering::Relaxed);
                    let Some(item) = items.get(i) else { break };
                    let r = f(item);
                    if let Ok(mut o) = out.lock()
                        && let Some(slot) = o.get_mut(i)
                    {
                        *slot = Some(r);
                    }
                }
            });
        }
    });
    let out = out.into_inner().map_err(|_| "a read worker panicked")?;
    out.into_iter().map(|r| r.ok_or("a read worker stopped early")?).collect()
}

/// An open pack. It keeps the blob chunks it has read, so a second range that names the same
/// blobs does not read them again.
pub struct Pack {
    store: Store,
    /// The session's manifest.
    pub manifest: Manifest,
    blobs: Mutex<HashMap<usize, Arc<Blobs>>>,
}

impl Pack {
    /// Opens session `name` in `store`.
    pub fn open(store: &Store, name: &str) -> Result<Self> {
        let manifest = Manifest::load(store, name)?
            .ok_or_else(|| format!("{} holds no session {name:?}", store.root().display()))?;
        Ok(Self::with_manifest(store, manifest))
    }

    /// A pack of `manifest`, whose chunks are in `store`.
    pub fn with_manifest(store: &Store, manifest: Manifest) -> Self {
        Self { store: store.clone(), manifest, blobs: Mutex::new(HashMap::new()) }
    }

    fn cached(&self, seg: usize) -> Option<Arc<Blobs>> {
        self.blobs.lock().ok()?.get(&seg).cloned()
    }

    /// Decodes a segment's blobs without inserting into `self.blobs` (keeps streaming scans bounded).
    fn decode_segment_blobs(&self, seg: usize) -> Result<Arc<Blobs>> {
        if let Some(b) = self.cached(seg) {
            return Ok(b);
        }
        let (blobs, table) =
            self.segment(seg)?.blob_chunks.as_ref().ok_or("a segment with no blobs")?;
        Ok(Arc::new(Blobs::decode(
            self.store.get(&unhex(blobs)?)?,
            &self.store.get(&unhex(table)?)?,
        )?))
    }

    fn segment_blobs(&self, seg: usize) -> Result<Arc<Blobs>> {
        if let Some(b) = self.cached(seg) {
            return Ok(b);
        }
        let b = self.decode_segment_blobs(seg)?;
        if let Ok(mut cache) = self.blobs.lock() {
            cache.insert(seg, b.clone());
        }
        Ok(b)
    }

    fn segment(&self, seg: usize) -> Result<&Segment> {
        Ok(self.manifest.segments.get(seg).ok_or_else(|| format!("no segment {seg}"))?)
    }

    /// The segment that was the first to hold blob `n`.
    fn blob_segment(&self, n: u64) -> Result<usize> {
        let segs = &self.manifest.segments;
        let seg = segs.partition_point(|s| s.blob + s.blobs <= n);
        match segs.get(seg) {
            Some(s) if s.blob <= n => Ok(seg),
            _ => Err(format!("no blob {n}").into()),
        }
    }

    fn push_blob(&self, n: u64, out: &mut Vec<u8>) -> Result<()> {
        let seg = self.blob_segment(n)?;
        self.segment_blobs(seg)?.get((n - self.segment(seg)?.blob) as usize, out)
    }

    /// Blob `n`: the string, as the log has it between its quotes.
    pub fn blob(&self, n: u64) -> Result<Vec<u8>> {
        let mut out = Vec::new();
        self.push_blob(n, &mut out)?;
        Ok(out)
    }

    fn events(&self, s: &Segment) -> Result<Events> {
        let e = Events::decode(self.store.get(&unhex(&s.events)?)?)?;
        if e.len() as u64 != s.lines {
            return Err(format!(
                "segment at line {} holds {} lines, not {}",
                s.line,
                e.len(),
                s.lines
            )
            .into());
        }
        Ok(e)
    }

    /// The segments that hold lines of `range`.
    fn covering(&self, range: &Range<u64>) -> &[Segment] {
        let segs = &self.manifest.segments;
        let first = segs.partition_point(|s| s.line + s.lines <= range.start);
        let last = segs.partition_point(|s| s.line < range.end);
        segs.get(first.min(last)..last).unwrap_or_default()
    }

    /// Reads, at once, every blob chunk the lines `range` of `events` name and the cache lacks.
    fn load_blobs(&self, parts: &[(&Segment, Events)], range: &Range<u64>) -> Result<()> {
        let mut refs = Vec::new();
        for (s, e) in parts {
            for l in range.start.max(s.line)..range.end.min(s.line + s.lines) {
                e.blob_refs((l - s.line) as usize, &mut refs);
            }
        }
        let mut segs_needed = BTreeSet::new();
        for n in refs {
            segs_needed.insert(self.blob_segment(n)?);
        }
        let need: Vec<usize> = if let Ok(cache) = self.blobs.lock() {
            segs_needed.into_iter().filter(|seg| !cache.contains_key(seg)).collect()
        } else {
            segs_needed.into_iter().collect()
        };
        par_map(&need, |seg| self.segment_blobs(*seg).map(drop))?;
        Ok(())
    }

    /// The chunks a read of `range` needs that the store lacks. A store that began from a
    /// session's tail ([`crate::ship::bundle_range`]) asks whoever holds the rest for these and
    /// reads again. The answer comes in up to two steps: a segment's events chunk says which
    /// blob chunks its lines name, so while an events chunk is lacking only events chunks are
    /// listed.
    pub fn lacking(&self, range: Range<u64>) -> Result<Vec<Id>> {
        let range = range.start..range.end.min(self.manifest.lines);
        let segs: Vec<&Segment> = self.covering(&range).iter().collect();
        let mut events = Vec::new();
        for s in &segs {
            let id = unhex(&s.events)?;
            if !self.store.has(&id) {
                events.push(id);
            }
        }
        if !events.is_empty() {
            return Ok(events);
        }
        Ok(self.needed(range)?.into_iter().filter(|id| !self.store.has(id)).collect())
    }

    /// Every chunk a read of `range` touches: the events chunks of its segments and the blob
    /// chunks, with their tables, of each segment that first held a string its lines name.
    pub fn needed(&self, range: Range<u64>) -> Result<Vec<Id>> {
        let range = range.start..range.end.min(self.manifest.lines);
        let segs: Vec<&Segment> = self.covering(&range).iter().collect();
        let events = par_map(&segs, |s| self.events(s))?;
        let mut ids = Vec::new();
        let mut refs = Vec::new();
        for (s, e) in segs.iter().zip(&events) {
            ids.push(unhex(&s.events)?);
            for l in range.start.max(s.line)..range.end.min(s.line + s.lines) {
                e.blob_refs((l - s.line) as usize, &mut refs);
            }
        }
        let mut blob_segs = BTreeSet::new();
        for n in refs {
            blob_segs.insert(self.blob_segment(n)?);
        }
        for seg in blob_segs {
            if let Some((blobs, table)) = &self.segment(seg)?.blob_chunks {
                ids.push(unhex(blobs)?);
                ids.push(unhex(table)?);
            }
        }
        Ok(ids)
    }

    /// The lines of `range` (cut to the log's end), each without its newline. The segments and
    /// blob chunks it needs are read and decompressed side by side, one a core.
    pub fn read_lines(&self, range: Range<u64>) -> Result<Vec<Vec<u8>>> {
        let range = range.start..range.end.min(self.manifest.lines);
        let segs: Vec<&Segment> = self.covering(&range).iter().collect();
        let events = par_map(&segs, |s| self.events(s))?;
        let parts: Vec<(&Segment, Events)> = segs.into_iter().zip(events).collect();
        self.load_blobs(&parts, &range)?;
        // Bounded by actual decoded event counts, never by untrusted manifest metadata.
        let total: usize = parts
            .iter()
            .map(|(s, e)| {
                let lo = range.start.max(s.line);
                let hi = range.end.min(s.line + s.lines);
                usize::try_from(hi.saturating_sub(lo)).unwrap_or(0).min(e.len())
            })
            .sum();
        let mut out = Vec::with_capacity(total);
        let mut held: HashMap<usize, Arc<Blobs>> = HashMap::new();
        let mut blob = |n: u64, o: &mut Vec<u8>| {
            let seg = self.blob_segment(n)?;
            let b = match held.get(&seg) {
                Some(b) => b,
                None => held.entry(seg).or_insert(self.segment_blobs(seg)?),
            };
            b.get((n - self.segment(seg)?.blob) as usize, o)
        };
        for (s, e) in &parts {
            for l in range.start.max(s.line)..range.end.min(s.line + s.lines) {
                let mut line = Vec::new();
                e.line((l - s.line) as usize, &mut blob, &mut line)?;
                out.push(line);
            }
        }
        Ok(out)
    }

    /// Writes the lines of `range` (cut to the log's end) to `out`, a newline after each but a
    /// last line the log left unended. Segments are read, decompressed and put back together
    /// side by side, so the whole log comes back in about the time of its largest segment.
    pub fn write_range(&self, range: Range<u64>, out: &mut dyn std::io::Write) -> Result<()> {
        let range = range.start..range.end.min(self.manifest.lines);
        let segs: Vec<&Segment> = self.covering(&range).iter().collect();
        // A few segments a core at a time: the whole log is never held decoded at once.
        let group = std::thread::available_parallelism().map_or(1, usize::from).max(4);
        for segs in segs.chunks(group) {
            let events = par_map(segs, |s| self.events(s))?;
            let parts: Vec<(&Segment, Events)> = segs.iter().copied().zip(events).collect();
            self.load_blobs(&parts, &range)?;
            let texts = par_map(&parts, |(s, e)| {
                // The blob chunks this segment names, held here so no lock is taken a blob.
                let mut held: HashMap<usize, Arc<Blobs>> = HashMap::new();
                let mut blob = |n: u64, o: &mut Vec<u8>| {
                    let seg = self.blob_segment(n)?;
                    let b = match held.get(&seg) {
                        Some(b) => b,
                        None => held.entry(seg).or_insert(self.segment_blobs(seg)?),
                    };
                    b.get((n - self.segment(seg)?.blob) as usize, o)
                };
                let mut text = Vec::new();
                for l in range.start.max(s.line)..range.end.min(s.line + s.lines) {
                    e.line((l - s.line) as usize, &mut blob, &mut text)?;
                    if self.manifest.final_newline || l + 1 < self.manifest.lines {
                        text.push(b'\n');
                    }
                }
                Ok(text)
            })?;
            for t in texts {
                out.write_all(&t)?;
            }
        }
        Ok(())
    }

    /// The lines numbered in `lines` (ascending), each with its long strings left empty, so
    /// only the events chunks are read.
    pub fn skim_lines(&self, lines: &[u64]) -> Result<Vec<Vec<u8>>> {
        self.pick_lines(lines, false)
    }

    /// The lines numbered in `lines` (ascending), whole: unlike [`Pack::read_lines`], only the
    /// blob chunks those lines name are read, not those of the lines between them.
    pub fn lines_at(&self, lines: &[u64]) -> Result<Vec<Vec<u8>>> {
        self.pick_lines(lines, true)
    }

    fn pick_lines(&self, lines: &[u64], whole: bool) -> Result<Vec<Vec<u8>>> {
        let segs = &self.manifest.segments;
        let mut groups: Vec<(&Segment, Vec<u64>)> = Vec::new();
        for l in lines {
            let i = segs.partition_point(|s| s.line + s.lines <= *l);
            let s = segs.get(i).ok_or_else(|| format!("no line {l}"))?;
            match groups.last_mut() {
                Some((g, ls)) if g.line == s.line => ls.push(*l),
                _ => groups.push((s, vec![*l])),
            }
        }
        let parts = par_map(&groups, |(s, ls)| {
            let e = self.events(s)?;
            let mut blob =
                |n: u64, o: &mut Vec<u8>| if whole { self.push_blob(n, o) } else { Ok(()) };
            ls.iter()
                .map(|l| {
                    let mut line = Vec::new();
                    e.line((l - s.line) as usize, &mut blob, &mut line)?;
                    Ok(line)
                })
                .collect::<Result<Vec<_>>>()
        })?;
        Ok(parts.into_iter().flatten().collect())
    }

    /// Scans packed acpmux records whose `seq` falls in `from_seq..=to_seq` (and, when `seqs` is
    /// `Some`, is in `seqs`), optionally filtered by `kinds` before reading any blob chunks.
    /// Calls `visit(seq, line)` in log order and stops as soon as `visit` returns `false`.
    pub fn scan_seqs(
        &self,
        from_seq: u64,
        to_seq: u64,
        seqs: Option<&BTreeSet<u64>>,
        kinds: Option<&[&str]>,
        visit: &mut dyn FnMut(u64, &[u8]) -> bool,
    ) -> Result<()> {
        if from_seq > to_seq {
            return Ok(());
        }
        // Bounded LRU cache of decoded blob segments: never retains the whole chat in RAM and
        // never inserts into `self.blobs`, so a large scan with zero matches stays O(1) memory.
        const MAX_SCAN_BLOB_SEGMENTS: usize = 4;
        let mut held: VecDeque<(usize, Arc<Blobs>)> =
            VecDeque::with_capacity(MAX_SCAN_BLOB_SEGMENTS);
        let mut line = Vec::new();
        for s in &self.manifest.segments {
            let Some((lo, hi)) = s.seq else {
                continue;
            };
            if hi < from_seq || lo > to_seq {
                continue;
            }
            if let Some(wanted) = seqs
                && wanted.range(lo..=hi).next().is_none()
            {
                continue;
            }
            let e = self.events(s)?;
            for (i, seq_opt) in e.seqs.iter().enumerate() {
                let Some(seq) = *seq_opt else {
                    continue;
                };
                if seq < from_seq || seq > to_seq {
                    continue;
                }
                if let Some(wanted) = seqs
                    && !wanted.contains(&seq)
                {
                    continue;
                }
                if let Some(ks) = kinds {
                    let Some(k) = e.kind(i) else {
                        continue;
                    };
                    if !ks.iter().any(|want| want.as_bytes() == k) {
                        continue;
                    }
                }
                line.clear();
                let mut blob = |n: u64, o: &mut Vec<u8>| {
                    let seg = self.blob_segment(n)?;
                    let b = if let Some(entry) =
                        held.iter().position(|(id, _)| *id == seg).and_then(|pos| held.remove(pos))
                    {
                        let arc = entry.1.clone();
                        held.push_back(entry);
                        arc
                    } else {
                        let decoded = self.decode_segment_blobs(seg)?;
                        if held.len() >= MAX_SCAN_BLOB_SEGMENTS {
                            held.pop_front();
                        }
                        held.push_back((seg, decoded.clone()));
                        decoded
                    };
                    b.get((n - self.segment(seg)?.blob) as usize, o)
                };
                e.line(i, &mut blob, &mut line)?;
                if !visit(seq, &line) {
                    return Ok(());
                }
            }
        }
        Ok(())
    }

    /// The acpmux record with this `seq`: its line number and the line.
    pub fn by_seq(&self, seq: u64) -> Result<Option<(u64, Vec<u8>)>> {
        let mut blob = |n: u64, o: &mut Vec<u8>| self.push_blob(n, o);
        for s in &self.manifest.segments {
            if !s.seq.is_some_and(|(lo, hi)| lo <= seq && seq <= hi) {
                continue;
            }
            let e = self.events(s)?;
            if let Some(i) = e.seqs.iter().position(|x| *x == Some(seq)) {
                let mut line = Vec::new();
                e.line(i, &mut blob, &mut line)?;
                return Ok(Some((s.line + i as u64, line)));
            }
        }
        Ok(None)
    }

    /// Writes the whole log to `out`, each segment checked against its hash first.
    pub fn cat(&self, out: &mut dyn std::io::Write) -> Result<()> {
        let mut held: HashMap<usize, Arc<Blobs>> = HashMap::new();
        let mut blob = |n: u64, o: &mut Vec<u8>| {
            let seg = self.blob_segment(n)?;
            let b = match held.get(&seg) {
                Some(b) => b,
                None => held.entry(seg).or_insert(self.segment_blobs(seg)?),
            };
            b.get((n - self.segment(seg)?.blob) as usize, o)
        };
        let segs: Vec<&Segment> = self.manifest.segments.iter().collect();
        let mut raw = Vec::new();
        // A few segments at a time: the whole log is never held decoded at once.
        for group in segs.chunks(4) {
            let events = par_map(group, |s| self.events(s))?;
            let parts: Vec<(&Segment, Events)> = group.iter().copied().zip(events).collect();
            self.load_blobs(&parts, &(0..self.manifest.lines))?;
            for (s, e) in &parts {
                raw.clear();
                for i in 0..e.len() {
                    e.line(i, &mut blob, &mut raw)?;
                    if self.manifest.final_newline || s.line + (i as u64) + 1 < self.manifest.lines
                    {
                        raw.push(b'\n');
                    }
                }
                if blake3::hash(&raw).to_hex().as_str() != s.raw_hash {
                    return Err(format!(
                        "segment at line {} does not read back as it was packed",
                        s.line
                    )
                    .into());
                }
                out.write_all(&raw)?;
            }
        }
        Ok(())
    }

    /// Reads every segment back and checks it against its hash.
    pub fn verify(&self) -> Result<()> {
        self.cat(&mut std::io::sink())
    }
}

#[cfg(test)]
mod scan_tests {
    use super::*;

    #[test]
    fn scan_seqs_does_not_grow_pack_blob_cache_across_many_segments() {
        let dir = tempfile::tempdir().unwrap();
        let mut lines = Vec::new();
        for seq in 1..=30u64 {
            let payload = format!("{seq}-{}", "a".repeat(2048));
            lines.push(format!(
                r#"{{"seq":{seq},"at":{seq},"dir":"in","kind":"tool_call_update","msg":{{"output":"{payload}"}}}}"#
            ));
        }
        let file = dir.path().join("history.ndjson");
        std::fs::write(&file, lines.join("\n") + "\n").unwrap();
        let store = Store::new(dir.path().join("store"));
        let params =
            crate::Params { segment_bytes: 2048, blob_min: 128, ..crate::Params::default() };
        let (manifest, _) = crate::pack(&store, "chat", &[file], &params, false).unwrap();
        assert!(
            manifest.segments.len() >= 8,
            "expected >=8 segments, got {}",
            manifest.segments.len()
        );
        let pack = Pack::with_manifest(&store, manifest);
        let mut seen = 0usize;
        pack.scan_seqs(1, 30, None, None, &mut |_seq, line| {
            assert!(line.len() > 2048);
            seen += 1;
            true
        })
        .unwrap();
        assert_eq!(seen, 30);
        assert!(
            pack.blobs.lock().unwrap().is_empty(),
            "scan_seqs must not retain decoded blob chunks in Pack::blobs"
        );
    }
}
