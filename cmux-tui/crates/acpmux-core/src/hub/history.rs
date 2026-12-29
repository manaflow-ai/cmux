//! Fixed byte storage for list resume. No retained row, per-record allocation,
//! or search by sequence; the entry slot is the offset from the first seq.
use super::{ListItem, SummaryEvent};
use crate::encode::{FastChecksum, is_plain_json_str, push_json_str, push_u64, u64_decimal_bytes};
use acpmux_book::index::Summary;
use serde::{Deserialize, Serialize};
use std::io::{self, Write};
use std::sync::Arc;
#[cfg(test)]
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

#[cfg(test)]
mod replay_tests;

const CREDIT_WINDOW_BYTES: usize = 1024 * 1024;
// Keep ordinary replay spans and their wire envelopes below large-allocation
// sizes. One larger operation may exceed this target, never the wire budget.
const REPLAY_FRAME_TARGET_BYTES: usize = 64 * 1024;
// Every encoded op is longer than 32 bytes, including an empty gone at seq 0.
const MIN_OP_BYTES: usize = 32;
// Stack staging buffer for serde_json streaming into the byte ring.
const APPEND_BUF_BYTES: usize = 4096;

#[inline]
fn ring_wrap(index: usize, cap: usize) -> usize {
    if index >= cap { index.saturating_sub(cap) } else { index }
}

#[derive(Clone, Copy, Default)]
struct Entry {
    seq: u64,
    start: usize,
    len: usize,
    checksum: u64,
}

pub(super) struct History {
    bytes: Box<[u8]>,
    entries: Box<[Entry]>,
    head: usize,
    len: usize,
    first: u64,
    tail: usize,
    used: usize,
    /// While the ring is empty: the ops `(committed, through]` the writer has published and
    /// appends next ([`History::hold`]). Until the index moves past `through`, readers take
    /// `committed` as the newest op, not the published seq, so a read between the publish
    /// and the append waits for the op instead of finding it missing.
    held: Option<(u64, u64)>,
    #[cfg(test)]
    encoded_ops: AtomicUsize,
    #[cfg(test)]
    raw_copies: Arc<AtomicUsize>,
    #[cfg(test)]
    raw_copy_permit: Arc<AtomicBool>,
    #[cfg(test)]
    raw_copy_waiting: Arc<AtomicBool>,
    #[cfg(test)]
    snapshot_open_permit: Arc<AtomicBool>,
    #[cfg(test)]
    snapshot_open_waiting: Arc<AtomicBool>,
}

/// A sparse fixed-size ring for the local rows sent to peer links. Sequence
/// numbers still advance for every index record, but remote-origin records do
/// not allocate bytes here. The peer connection can therefore copy the raw
/// peer projection without decoding or re-encoding the local operation ring.
pub(super) struct PeerHistory {
    bytes: Box<[u8]>,
    entries: Box<[Entry]>,
    head: usize,
    len: usize,
    first: u64,
    floor: u64,
    last: u64,
    tail: usize,
    used: usize,
    /// Ops encoded in peer form: one per local change, whatever the number of peers.
    encodes: u64,
}

/// A comma-separated span of the already encoded operations in the ring.
/// The connection wraps these bytes in the delta envelope without decoding
/// or re-encoding an operation for each subscriber.
pub(crate) struct RawSpan {
    pub(crate) bytes: Vec<u8>,
    pub(crate) last_seq: u64,
    entries: Vec<Entry>,
}

impl RawSpan {
    pub(super) fn folder(bytes: Vec<u8>, last_seq: u64) -> Self {
        Self { bytes, last_seq, entries: Vec::new() }
    }

    /// Check the copied bytes after releasing the ring lock. Entry offsets
    /// address this span, so later ring writes cannot affect validation. The
    /// checksum catches a damaged read before decode; its append-time hashing
    /// is part of the replay-append timing gate.
    pub(super) fn is_valid(&self) -> bool {
        self.entries.iter().all(|entry| {
            let Some(end) = entry.start.checked_add(entry.len) else {
                return false;
            };
            let Some(bytes) = self.bytes.get(entry.start..end) else {
                return false;
            };
            FastChecksum::hash_slice(bytes) == entry.checksum
        })
    }
}

/// Immutable bytes and entry metadata captured when a replay subscription
/// opens. Replay copies use this snapshot without holding the writer's history
/// mutex, so a raw frame cannot stall an append.
pub(super) struct HistorySnapshot {
    bytes: Box<[u8]>,
    entries: Box<[Entry]>,
    len: usize,
    first: u64,
    used: usize,
    #[cfg(test)]
    reserved_bytes: usize,
    #[cfg(test)]
    raw_copies: Arc<AtomicUsize>,
    #[cfg(test)]
    raw_copy_permit: Arc<AtomicBool>,
    #[cfg(test)]
    raw_copy_waiting: Arc<AtomicBool>,
}

impl HistorySnapshot {
    fn empty(first: u64, _history: &History) -> Self {
        Self {
            bytes: Box::new([]),
            entries: Box::new([]),
            len: 0,
            first,
            used: 0,
            #[cfg(test)]
            reserved_bytes: 0,
            #[cfg(test)]
            raw_copies: _history.raw_copies.clone(),
            #[cfg(test)]
            raw_copy_permit: _history.raw_copy_permit.clone(),
            #[cfg(test)]
            raw_copy_waiting: _history.raw_copy_waiting.clone(),
        }
    }

    pub(super) fn first_seq(&self) -> Option<u64> {
        (self.len != 0).then_some(self.first)
    }

    pub(super) fn last_seq(&self) -> Option<u64> {
        let last_offset = (self.len as u64).checked_sub(1)?;
        self.first_seq().and_then(|first| first.checked_add(last_offset))
    }

    pub(super) fn after_frame(
        &self,
        cursor: u64,
        through: u64,
        max_bytes: usize,
    ) -> Option<RawSpan> {
        if cursor >= through {
            return Some(RawSpan { bytes: Vec::new(), last_seq: cursor, entries: Vec::new() });
        }
        let first = cursor.checked_add(1)?;
        let offset = usize::try_from(first.checked_sub(self.first)?).ok()?;
        let available = usize::try_from(through.checked_sub(cursor)?).ok()?;
        let count = available.min(self.len.checked_sub(offset)?);
        if count == 0 {
            return None;
        }
        let slice = self.entries.get(offset..offset.checked_add(count)?)?;
        let first_entry = slice.first()?;
        let max_bytes =
            first_entry.len.max(REPLAY_FRAME_TARGET_BYTES).min(max_bytes.min(256 * 1024));
        #[cfg(test)]
        let _copy_permit = TestPermit::new(&self.raw_copy_permit, &self.raw_copy_waiting);
        let mut out = Vec::with_capacity(max_bytes.min(self.used.saturating_add(count)));
        let mut last_seq = cursor;
        for (index, entry) in slice.iter().enumerate() {
            let separator = usize::from(!out.is_empty());
            if out.len().saturating_add(separator).saturating_add(entry.len) > max_bytes {
                break;
            }
            if separator != 0 {
                out.push(b',');
            }
            let end = entry.start.checked_add(entry.len)?;
            out.extend_from_slice(self.bytes.get(entry.start..end)?);
            #[cfg(test)]
            if index == 0 {
                // A positive observation proves bytes have already copied.
                self.raw_copies.fetch_add(1, Ordering::Release);
            }
            last_seq = first.saturating_add(index as u64);
        }
        (!out.is_empty()).then_some(RawSpan { bytes: out, last_seq, entries: Vec::new() })
    }
}

#[derive(Serialize)]
#[serde(tag = "op", rename_all = "camelCase", rename_all_fields = "camelCase")]
enum Op<'a> {
    Summary {
        seq: u64,
        summary: &'a Summary,
    },
    Origin {
        seq: u64,
        id: &'a str,
        state: crate::wire::OriginState,
        since: u64,
        #[serde(skip_serializing_if = "Option::is_none")]
        extra: Option<&'a serde_json::Value>,
    },
}

impl History {
    pub(super) fn new() -> Self {
        Self::with_capacity(CREDIT_WINDOW_BYTES)
    }

    fn with_capacity(capacity: usize) -> Self {
        Self {
            bytes: vec![0; capacity].into_boxed_slice(),
            entries: vec![Entry::default(); (capacity / MIN_OP_BYTES).max(1)].into_boxed_slice(),
            head: 0,
            len: 0,
            first: 0,
            tail: 0,
            used: 0,
            held: None,
            #[cfg(test)]
            encoded_ops: AtomicUsize::new(0),
            #[cfg(test)]
            raw_copies: Arc::new(AtomicUsize::new(0)),
            #[cfg(test)]
            raw_copy_permit: Arc::new(AtomicBool::new(true)),
            #[cfg(test)]
            raw_copy_waiting: Arc::new(AtomicBool::new(false)),
            #[cfg(test)]
            snapshot_open_permit: Arc::new(AtomicBool::new(true)),
            #[cfg(test)]
            snapshot_open_waiting: Arc::new(AtomicBool::new(false)),
        }
    }

    #[cfg(test)]
    pub(super) fn reset_encoded_ops(&self) {
        self.encoded_ops.store(0, Ordering::Relaxed);
    }

    #[cfg(test)]
    pub(super) fn encoded_ops(&self) -> usize {
        self.encoded_ops.load(Ordering::Relaxed)
    }

    #[cfg(test)]
    pub(super) fn reset_raw_copies(&self) {
        self.raw_copies.store(0, Ordering::Relaxed);
    }

    #[cfg(test)]
    pub(super) fn raw_copies(&self) -> usize {
        self.raw_copies.load(Ordering::Acquire)
    }

    #[cfg(test)]
    pub(super) fn raw_copy_control(&self) -> (Arc<AtomicBool>, Arc<AtomicBool>) {
        (self.raw_copy_permit.clone(), self.raw_copy_waiting.clone())
    }

    #[cfg(test)]
    pub(super) fn snapshot_open_control(&self) -> (Arc<AtomicBool>, Arc<AtomicBool>) {
        (self.snapshot_open_permit.clone(), self.snapshot_open_waiting.clone())
    }

    /// Copy only the retained operations after `cursor`. The copy is made once
    /// while the history lock is held, then replay frames read the compact
    /// immutable suffix without sharing that lock with the writer.
    pub(super) fn snapshot_after(&self, cursor: u64) -> HistorySnapshot {
        #[cfg(test)]
        let _snapshot_permit =
            TestPermit::new(&self.snapshot_open_permit, &self.snapshot_open_waiting);
        let Some(last) = self.last_seq() else {
            return HistorySnapshot::empty(cursor.saturating_add(1), self);
        };
        let first = cursor.saturating_add(1).max(self.first);
        if first > last {
            return HistorySnapshot::empty(first, self);
        }
        let offset = usize::try_from(first.saturating_sub(self.first)).unwrap_or(self.len);
        let count = self.len.saturating_sub(offset);
        let entries_len = self.entries.len();
        let start_slot = ring_wrap(self.head.saturating_add(offset), entries_len);
        let Some(begin) = self.entries.get(start_slot) else {
            return HistorySnapshot::empty(first, self);
        };
        // Retained operations are contiguous in the byte ring. A nonempty
        // suffix with equal endpoints occupies the full capacity.
        let cap = self.bytes.len();
        let suffix_bytes = if self.tail > begin.start {
            self.tail.saturating_sub(begin.start)
        } else {
            cap.saturating_sub(begin.start).saturating_add(self.tail)
        };
        let mut bytes = Vec::with_capacity(suffix_bytes);
        let first_len = suffix_bytes.min(cap.saturating_sub(begin.start));
        let Some(first_slice) = self.bytes.get(begin.start..begin.start.saturating_add(first_len))
        else {
            return HistorySnapshot::empty(first, self);
        };
        bytes.extend_from_slice(first_slice);
        let second_len = suffix_bytes.saturating_sub(first_len);
        if second_len != 0 {
            let Some(second_slice) = self.bytes.get(..second_len) else {
                return HistorySnapshot::empty(first, self);
            };
            bytes.extend_from_slice(second_slice);
        }
        let mut entries = Vec::with_capacity(count);
        let mut start = 0usize;
        let first_entries = count.min(entries_len.saturating_sub(start_slot));
        let Some(head_entries) =
            self.entries.get(start_slot..start_slot.saturating_add(first_entries))
        else {
            return HistorySnapshot::empty(first, self);
        };
        for entry in head_entries {
            entries.push(Entry { start, ..*entry });
            start = start.saturating_add(entry.len);
        }
        let second_entries = count.saturating_sub(first_entries);
        if second_entries != 0 {
            let Some(tail_entries) = self.entries.get(..second_entries) else {
                return HistorySnapshot::empty(first, self);
            };
            for entry in tail_entries {
                entries.push(Entry { start, ..*entry });
                start = start.saturating_add(entry.len);
            }
        }
        let used = bytes.len();
        #[cfg(test)]
        let reserved_bytes = bytes.capacity();
        HistorySnapshot {
            bytes: bytes.into_boxed_slice(),
            entries: entries.into_boxed_slice(),
            len: count,
            first,
            used,
            #[cfg(test)]
            reserved_bytes,
            #[cfg(test)]
            raw_copies: self.raw_copies.clone(),
            #[cfg(test)]
            raw_copy_permit: self.raw_copy_permit.clone(),
            #[cfg(test)]
            raw_copy_waiting: self.raw_copy_waiting.clone(),
        }
    }

    #[cfg(test)]
    pub(super) fn len(&self) -> usize {
        self.len
    }

    #[cfg(all(test, target_os = "linux"))]
    pub(super) fn is_empty(&self) -> bool {
        self.len == 0
    }

    pub(super) fn first_seq(&self) -> Option<u64> {
        (self.len != 0).then_some(self.first)
    }

    pub(super) fn last_seq(&self) -> Option<u64> {
        let last_offset = (self.len as u64).checked_sub(1)?;
        self.first_seq().and_then(|first| first.checked_add(last_offset))
    }

    /// The newest op a reader may take as recorded, with the index published at `published`:
    /// the ring's last; on an empty ring, the op before the held ones while they are what
    /// is published, else `published` (a cursor before it lagged).
    pub(super) fn recorded_through(&self, published: u64) -> u64 {
        self.last_seq().unwrap_or(match self.held {
            Some((committed, through)) if published <= through => committed,
            _ => published,
        })
    }

    /// The writer is about to publish the ops `(committed, through]` and append them next.
    pub(super) fn hold(&mut self, committed: u64, through: u64) {
        self.held = Some((committed, through));
    }

    fn clear(&mut self) {
        self.head = 0;
        self.len = 0;
        self.used = 0;
        self.tail = 0;
    }

    fn pop(&mut self) -> io::Result<()> {
        if self.len == 0 {
            return Err(io::Error::other("list op exceeds history byte capacity"));
        }
        let entry = self.entries.get(self.head).ok_or_else(invalid_entry)?;
        self.used = self.used.saturating_sub(entry.len);
        self.head = ring_wrap(self.head.saturating_add(1), self.entries.len());
        self.len = self.len.saturating_sub(1);
        self.first = self.first.saturating_add(1);
        Ok(())
    }

    pub(super) fn append(&mut self, item: &ListItem) -> serde_json::Result<()> {
        // Appended, or failed and cleared: either way readers stop waiting for the hold.
        self.held = None;
        let seq = match item {
            ListItem::Summary(event) => event.seq,
            ListItem::Gone { seq, .. } | ListItem::Origin { seq, .. } => *seq,
            ListItem::Folders { .. } | ListItem::Lagged { .. } => return Ok(()),
        };
        if self.len != 0 && self.first.checked_add(self.len as u64) != Some(seq) {
            self.clear();
        }
        if self.len == self.entries.len() {
            self.pop().map_err(serde_json::Error::io)?;
        }
        let start = self.tail;
        #[cfg(test)]
        self.encoded_ops.fetch_add(1, Ordering::Relaxed);
        let mut writer = Append {
            history: self,
            written: 0,
            checksum: FastChecksum::new(),
            buf: [0u8; APPEND_BUF_BYTES],
            buf_len: 0,
        };
        let encode_result = match item {
            ListItem::Summary(event) => serde_json::to_writer(
                &mut writer,
                &Op::Summary { seq: event.seq, summary: event.summary.as_ref() },
            ),
            ListItem::Gone { seq, origin, chat_id } => {
                write_gone_op(&mut writer, *seq, origin, chat_id)
            }
            ListItem::Origin { seq, origin } => serde_json::to_writer(
                &mut writer,
                &Op::Origin {
                    seq: *seq,
                    id: origin.id.as_str(),
                    state: origin.state,
                    since: origin.since,
                    extra: origin.extra.as_ref(),
                },
            ),
            ListItem::Folders { .. } | ListItem::Lagged { .. } => Ok(()),
        }
        .and_then(|()| writer.flush_buf().map_err(serde_json::Error::io));
        if let Err(error) = encode_result {
            writer.history.clear();
            return Err(error);
        }
        let len = writer.written;
        let checksum = writer.checksum.finish();
        let slot = ring_wrap(self.head.saturating_add(self.len), self.entries.len());
        let Some(entry) = self.entries.get_mut(slot) else {
            self.clear();
            return Err(serde_json::Error::io(invalid_entry()));
        };
        *entry = Entry { seq, start, len, checksum };
        if self.len == 0 {
            self.first = seq;
        }
        self.len = self.len.saturating_add(1);
        Ok(())
    }

    /// Copy consecutive ops in (cursor, through], or signal a missed cursor.
    /// The caller drops its lock before decoding these concatenated JSON ops.
    pub(super) fn after(&self, cursor: u64, through: u64) -> Option<Vec<u8>> {
        if cursor >= through {
            return Some(Vec::new());
        }
        let first = cursor.checked_add(1)?;
        let offset = usize::try_from(first.checked_sub(self.first)?).ok()?;
        let count = usize::try_from(through.checked_sub(cursor)?).ok()?;
        if offset.checked_add(count)? > self.len {
            return None;
        }
        let entries_len = self.entries.len();
        let begin = self.entries.get(ring_wrap(self.head.saturating_add(offset), entries_len))?;
        let end_off = offset.saturating_add(count).checked_sub(1)?;
        let end = self.entries.get(ring_wrap(self.head.saturating_add(end_off), entries_len))?;
        let capacity = self.bytes.len();
        let end_byte = ring_wrap(end.start.saturating_add(end.len), capacity);
        let length = if end_byte > begin.start {
            end_byte.saturating_sub(begin.start)
        } else {
            capacity.saturating_sub(begin.start).saturating_add(end_byte)
        };
        let mut out = Vec::with_capacity(length);
        let first_len = length.min(capacity.saturating_sub(begin.start));
        out.extend_from_slice(self.bytes.get(begin.start..begin.start.saturating_add(first_len))?);
        let second_len = length.saturating_sub(first_len);
        if second_len != 0 {
            out.extend_from_slice(self.bytes.get(..second_len)?);
        }
        Some(out)
    }

    /// Copy as many complete operations as fit in `max_bytes`, inserting the
    /// commas needed by the delta frame's `ops` array. The caller must hold no
    /// lock while wrapping or offering the returned bytes.
    pub(super) fn after_frame(
        &self,
        cursor: u64,
        through: u64,
        max_bytes: usize,
    ) -> Option<RawSpan> {
        #[cfg(test)]
        let _copy_permit = TestPermit::new(&self.raw_copy_permit, &self.raw_copy_waiting);
        #[cfg(test)]
        self.raw_copies.fetch_add(1, Ordering::Release);
        if cursor >= through {
            return Some(RawSpan { bytes: Vec::new(), last_seq: cursor, entries: Vec::new() });
        }
        let first = cursor.checked_add(1)?;
        let offset = usize::try_from(first.checked_sub(self.first)?).ok()?;
        let available = usize::try_from(through.checked_sub(cursor)?).ok()?;
        let count = available.min(self.len.checked_sub(offset)?);
        if count == 0 {
            return None;
        }
        // One byte-buffer allocation and one metadata-vector allocation under
        // the history lock. Do not allocate a temporary Vec per operation: a
        // full replay can contain thousands of operations.
        let max_bytes = max_bytes.min(256 * 1024);
        let mut out = Vec::with_capacity(max_bytes.min(self.used.saturating_add(count)));
        let mut entries = Vec::with_capacity(count.min(max_bytes / MIN_OP_BYTES));
        let mut last_seq = cursor;
        let entries_len = self.entries.len();
        let mut slot = ring_wrap(self.head.saturating_add(offset), entries_len);
        for index in 0..count {
            let entry = *self.entries.get(slot)?;
            let separator = usize::from(!out.is_empty());
            if out.len().saturating_add(separator).saturating_add(entry.len) > max_bytes {
                break;
            }
            if separator != 0 {
                out.push(b',');
            }
            entries.push(Entry { start: out.len(), ..entry });
            if !copy_entry_into(&self.bytes, entry, &mut out) {
                return None;
            }
            last_seq = first.saturating_add(index as u64);
            slot = ring_wrap(slot.saturating_add(1), entries_len);
        }
        (!out.is_empty()).then_some(RawSpan { bytes: out, last_seq, entries })
    }
}

fn write_gone_op(
    writer: &mut Append<'_>,
    seq: u64,
    origin: &str,
    chat_id: &str,
) -> serde_json::Result<()> {
    let mut seq_buf = [0u8; 20];
    let write_str = |w: &mut Append<'_>, s: &str| -> serde_json::Result<()> {
        if is_plain_json_str(s) {
            w.write_all(b"\"").map_err(serde_json::Error::io)?;
            w.write_all(s.as_bytes()).map_err(serde_json::Error::io)?;
            w.write_all(b"\"").map_err(serde_json::Error::io)
        } else {
            serde_json::to_writer(w, s)
        }
    };
    writer.write_all(br#"{"op":"gone","seq":"#).map_err(serde_json::Error::io)?;
    writer.write_all(u64_decimal_bytes(&mut seq_buf, seq)).map_err(serde_json::Error::io)?;
    writer.write_all(br#","origin":"#).map_err(serde_json::Error::io)?;
    write_str(writer, origin)?;
    writer.write_all(br#","chatId":"#).map_err(serde_json::Error::io)?;
    write_str(writer, chat_id)?;
    writer.write_all(b"}").map_err(serde_json::Error::io)
}

#[inline]
fn copy_entry_into(bytes: &[u8], entry: Entry, out: &mut Vec<u8>) -> bool {
    let capacity = bytes.len();
    let first_len = entry.len.min(capacity.saturating_sub(entry.start));
    let Some(first_end) = entry.start.checked_add(first_len) else {
        return false;
    };
    let Some(first) = bytes.get(entry.start..first_end) else {
        return false;
    };
    out.extend_from_slice(first);
    let second_len = entry.len.saturating_sub(first_len);
    if second_len != 0 {
        let Some(second) = bytes.get(..second_len) else {
            return false;
        };
        out.extend_from_slice(second);
    }
    true
}

#[cfg(test)]
struct TestPermit<'a> {
    waiting: &'a AtomicBool,
}

#[cfg(test)]
impl<'a> TestPermit<'a> {
    fn new(permit: &'a AtomicBool, waiting: &'a AtomicBool) -> Self {
        waiting.store(true, Ordering::Release);
        while !permit.load(Ordering::Acquire) {
            std::thread::yield_now();
        }
        Self { waiting }
    }
}

#[cfg(test)]
impl Drop for TestPermit<'_> {
    fn drop(&mut self) {
        self.waiting.store(false, Ordering::Release);
    }
}

impl PeerHistory {
    pub(super) fn new(start: u64) -> Self {
        Self::with_capacity(start, CREDIT_WINDOW_BYTES)
    }

    fn with_capacity(start: u64, capacity: usize) -> Self {
        Self {
            bytes: vec![0; capacity].into_boxed_slice(),
            entries: vec![Entry::default(); (capacity / MIN_OP_BYTES).max(1)].into_boxed_slice(),
            head: 0,
            len: 0,
            first: 0,
            floor: start,
            last: start,
            tail: 0,
            used: 0,
            encodes: 0,
        }
    }

    pub(super) fn last_seq(&self) -> u64 {
        self.last
    }

    pub(super) fn encodes(&self) -> u64 {
        self.encodes
    }

    pub(super) fn can_resume(&self, cursor: u64) -> bool {
        cursor >= self.floor
    }

    fn append_parts(&mut self, seq: u64, parts: &[&[u8]]) -> serde_json::Result<()> {
        let total = parts.iter().fold(0usize, |acc, p| acc.saturating_add(p.len()));
        if total <= APPEND_BUF_BYTES {
            let mut stack = [0u8; APPEND_BUF_BYTES];
            let mut pos = 0usize;
            for part in parts {
                if let Some(dst) = stack.get_mut(pos..pos.saturating_add(part.len())) {
                    dst.copy_from_slice(part);
                }
                pos = pos.saturating_add(part.len());
            }
            if let Some(slice) = stack.get(..pos) {
                return self.append_bytes(seq, slice).map_err(serde_json::Error::io);
            }
        }
        let mut op = Vec::with_capacity(total);
        for part in parts {
            op.extend_from_slice(part);
        }
        self.append_bytes(seq, &op).map_err(serde_json::Error::io)
    }

    pub(super) fn append(&mut self, seq: u64, summary: Option<&Summary>) -> serde_json::Result<()> {
        self.last = self.last.max(seq);
        let Some(summary) = summary else { return Ok(()) };
        if summary.origin != "local" {
            return Ok(());
        }
        if let Some(peer) = summary.peer_form.as_ref() {
            let mut seq_buf = [0u8; 20];
            let seq_bytes = u64_decimal_bytes(&mut seq_buf, seq);
            return self.append_parts(
                seq,
                &[
                    br#"{"op":"summary","seq":"#,
                    seq_bytes,
                    br#","summary":"#,
                    peer.get().as_bytes(),
                    b"}",
                ],
            );
        }
        let mut op = Vec::with_capacity(256);
        op.extend_from_slice(br#"{"op":"summary","seq":"#);
        push_u64(&mut op, seq);
        op.extend_from_slice(br#","summary":"#);
        serde_json::to_writer(&mut op, summary)?;
        op.push(b'}');
        self.append_bytes(seq, &op).map_err(serde_json::Error::io)
    }

    pub(super) fn append_gone(
        &mut self,
        seq: u64,
        origin: &str,
        chat_id: &str,
    ) -> serde_json::Result<()> {
        self.last = self.last.max(seq);
        if origin != "local" {
            return Ok(());
        }
        if is_plain_json_str(chat_id) {
            let mut seq_buf = [0u8; 20];
            let seq_bytes = u64_decimal_bytes(&mut seq_buf, seq);
            return self.append_parts(
                seq,
                &[
                    br#"{"op":"gone","seq":"#,
                    seq_bytes,
                    br#","origin":"local","chatId":""#,
                    chat_id.as_bytes(),
                    br#""}"#,
                ],
            );
        }
        let mut op = Vec::with_capacity(64usize.saturating_add(chat_id.len()));
        op.extend_from_slice(br#"{"op":"gone","seq":"#);
        push_u64(&mut op, seq);
        op.extend_from_slice(br#","origin":"local","chatId":"#);
        push_json_str(&mut op, chat_id)?;
        op.push(b'}');
        self.append_bytes(seq, &op).map_err(serde_json::Error::io)
    }

    fn append_bytes(&mut self, seq: u64, bytes: &[u8]) -> io::Result<()> {
        self.encodes = self.encodes.saturating_add(1);
        let cap = self.bytes.len();
        if bytes.len() > cap {
            self.clear(self.last);
            return Err(io::Error::other("peer list op exceeds history byte capacity"));
        }
        let entries_len = self.entries.len();
        while self.used.saturating_add(bytes.len()) > cap || self.len == entries_len {
            if self.len == 0 {
                break;
            }
            let entry = *self.entries.get(self.head).ok_or_else(invalid_entry)?;
            self.used = self.used.saturating_sub(entry.len);
            self.head = ring_wrap(self.head.saturating_add(1), entries_len);
            self.len = self.len.saturating_sub(1);
            self.floor = entry.seq;
            self.first = self.entries.get(self.head).map_or(seq, |next| next.seq);
        }
        let start = self.tail;
        let first_len = bytes.len().min(cap.saturating_sub(self.tail));
        self.bytes
            .get_mut(self.tail..self.tail.saturating_add(first_len))
            .ok_or_else(invalid_entry)?
            .copy_from_slice(bytes.get(..first_len).ok_or_else(invalid_entry)?);
        let second_len = bytes.len().saturating_sub(first_len);
        if second_len != 0 {
            self.bytes
                .get_mut(..second_len)
                .ok_or_else(invalid_entry)?
                .copy_from_slice(bytes.get(first_len..).ok_or_else(invalid_entry)?);
        }
        let checksum = FastChecksum::hash_slice(bytes);
        let slot = ring_wrap(self.head.saturating_add(self.len), entries_len);
        *self.entries.get_mut(slot).ok_or_else(invalid_entry)? =
            Entry { seq, start, len: bytes.len(), checksum };
        self.tail = ring_wrap(self.tail.saturating_add(bytes.len()), cap);
        self.used = self.used.saturating_add(bytes.len());
        if self.len == 0 {
            self.first = seq;
        }
        self.len = self.len.saturating_add(1);
        Ok(())
    }

    pub(super) fn after_frame(
        &self,
        cursor: u64,
        through: u64,
        max_bytes: usize,
    ) -> Option<RawSpan> {
        if cursor >= through {
            return Some(RawSpan { bytes: Vec::new(), last_seq: cursor, entries: Vec::new() });
        }
        if cursor < self.floor {
            return None;
        }
        let entries_len = self.entries.len();
        // Binary search the strictly increasing entry seqs for the first entry with seq > cursor.
        let mut lo = 0usize;
        let mut hi = self.len;
        while lo < hi {
            let mid = lo.saturating_add(hi.saturating_sub(lo) / 2);
            let slot = ring_wrap(self.head.saturating_add(mid), entries_len);
            if self.entries.get(slot)?.seq <= cursor {
                lo = mid.saturating_add(1);
            } else {
                hi = mid;
            }
        }
        let remaining = self.len.saturating_sub(lo);
        let mut out = Vec::new();
        let mut entries = Vec::new();
        let mut last_seq = through;
        let mut slot = ring_wrap(self.head.saturating_add(lo), entries_len);
        for _ in 0..remaining {
            let entry = *self.entries.get(slot)?;
            if entry.seq > through {
                break;
            }
            let separator = usize::from(!out.is_empty());
            if out.len().saturating_add(separator).saturating_add(entry.len) > max_bytes {
                last_seq = entry.seq.saturating_sub(1);
                break;
            }
            if out.is_empty() {
                out.reserve(max_bytes.min(self.used.saturating_add(remaining)));
                entries.reserve(remaining.min(max_bytes / MIN_OP_BYTES).max(1));
            } else {
                out.push(b',');
            }
            let start = out.len();
            if !copy_entry_into(&self.bytes, entry, &mut out) {
                return None;
            }
            entries.push(Entry { start, ..entry });
            last_seq = entry.seq;
            slot = ring_wrap(slot.saturating_add(1), entries_len);
        }
        Some(RawSpan { bytes: out, last_seq, entries })
    }

    fn clear(&mut self, floor: u64) {
        self.head = 0;
        self.len = 0;
        self.first = 0;
        self.floor = floor;
        self.last = floor;
        self.tail = 0;
        self.used = 0;
    }
}

struct Append<'a> {
    history: &'a mut History,
    written: usize,
    checksum: FastChecksum,
    buf: [u8; APPEND_BUF_BYTES],
    buf_len: usize,
}

fn invalid_entry() -> io::Error {
    io::Error::other("invalid list history entry")
}

fn write_ring_bytes(
    history: &mut History,
    written: &mut usize,
    checksum: &mut FastChecksum,
    bytes: &[u8],
) -> io::Result<()> {
    checksum.write(bytes);
    let cap = history.bytes.len();
    if bytes.len() > cap.saturating_sub(*written) {
        return Err(io::Error::other("list op exceeds history byte capacity"));
    }
    while history.used.saturating_add(bytes.len()) > cap {
        history.pop()?;
    }
    let first_len = bytes.len().min(cap.saturating_sub(history.tail));
    history
        .bytes
        .get_mut(history.tail..history.tail.saturating_add(first_len))
        .ok_or_else(invalid_entry)?
        .copy_from_slice(bytes.get(..first_len).ok_or_else(invalid_entry)?);
    let second_len = bytes.len().saturating_sub(first_len);
    if second_len != 0 {
        history
            .bytes
            .get_mut(..second_len)
            .ok_or_else(invalid_entry)?
            .copy_from_slice(bytes.get(first_len..).ok_or_else(invalid_entry)?);
    }
    history.tail = ring_wrap(history.tail.saturating_add(bytes.len()), cap);
    history.used = history.used.saturating_add(bytes.len());
    *written = written.saturating_add(bytes.len());
    Ok(())
}

impl Append<'_> {
    fn flush_buf(&mut self) -> io::Result<()> {
        let len = self.buf_len;
        if len == 0 {
            return Ok(());
        }
        self.buf_len = 0;
        let slice = self.buf.get(..len).ok_or_else(invalid_entry)?;
        write_ring_bytes(self.history, &mut self.written, &mut self.checksum, slice)
    }
}

impl Write for Append<'_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let avail = self.buf.len().saturating_sub(self.buf_len);
        if bytes.len() <= avail
            && let Some(dst) =
                self.buf.get_mut(self.buf_len..self.buf_len.saturating_add(bytes.len()))
        {
            dst.copy_from_slice(bytes);
            self.buf_len = self.buf_len.saturating_add(bytes.len());
            return Ok(bytes.len());
        }
        self.flush_buf()?;
        if bytes.len() < self.buf.len()
            && let Some(dst) = self.buf.get_mut(..bytes.len())
        {
            dst.copy_from_slice(bytes);
            self.buf_len = bytes.len();
            return Ok(bytes.len());
        }
        write_ring_bytes(self.history, &mut self.written, &mut self.checksum, bytes)?;
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        self.flush_buf()
    }
}

// A struct decoder lets serde_json pass the opaque RawValue directly to
// Summary. An internally tagged enum would buffer it through serde Content.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReadOp {
    op: String,
    seq: u64,
    summary: Option<Summary>,
    origin: Option<String>,
    chat_id: Option<String>,
    id: Option<String>,
    state: Option<crate::wire::OriginState>,
    since: Option<u64>,
    extra: Option<serde_json::Value>,
}

pub(super) fn decode(bytes: Vec<u8>) -> serde_json::Result<Vec<ListItem>> {
    serde_json::Deserializer::from_slice(&bytes)
        .into_iter::<ReadOp>()
        .map(|op| {
            let op = op?;
            match (op.op.as_str(), op.summary, op.origin, op.chat_id) {
                ("summary", Some(summary), _, _) => {
                    Ok(ListItem::Summary(SummaryEvent { seq: op.seq, summary: Arc::new(summary) }))
                }
                ("gone", None, Some(origin), Some(chat_id)) => {
                    Ok(ListItem::Gone { seq: op.seq, origin, chat_id })
                }
                ("origin", None, _, _) => Ok(ListItem::Origin {
                    seq: op.seq,
                    origin: crate::wire::Origin {
                        id: op.id.ok_or_else(|| serde_json::Error::io(invalid_entry()))?,
                        state: op.state.ok_or_else(|| serde_json::Error::io(invalid_entry()))?,
                        since: op.since.ok_or_else(|| serde_json::Error::io(invalid_entry()))?,
                        extra: op.extra,
                    },
                }),
                _ => Err(serde_json::Error::io(invalid_entry())),
            }
        })
        .collect()
}

#[cfg(test)]
#[path = "history_tests.rs"]
mod tests;
