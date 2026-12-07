use crate::command::KernelError;
use crate::model::KernelState;
use cmuxd_proto::{EventRecord, EventSeq};
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::io::{self, BufRead, Write};

/// Point-in-time snapshot written alongside or ahead of the append-only event journal.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SnapshotEnvelope {
    pub head_seq: EventSeq,
    pub state: KernelState,
}

impl SnapshotEnvelope {
    pub fn capture(state: &KernelState) -> Self {
        Self {
            head_seq: state.head_seq,
            state: state.clone(),
        }
    }

    pub fn to_json_bytes(&self) -> Result<Vec<u8>, serde_json::Error> {
        serde_json::to_vec(self)
    }

    pub fn from_json_bytes(bytes: &[u8]) -> Result<Self, serde_json::Error> {
        serde_json::from_slice(bytes)
    }
}

/// Write a single sequenced event as an append-only NDJSON journal line.
pub fn write_journal_record<W: Write>(writer: &mut W, record: &EventRecord) -> io::Result<()> {
    let mut line = serde_json::to_vec(record)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    line.push(b'\n');
    writer.write_all(&line)
}

/// Read all `EventRecord`s from an NDJSON journal stream.
pub fn read_journal_records<R: BufRead>(reader: R) -> io::Result<Vec<EventRecord>> {
    let mut records = Vec::new();
    for line in reader.lines() {
        let line = line?;
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let rec: EventRecord = serde_json::from_str(trimmed)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
        records.push(rec);
    }
    Ok(records)
}

/// Crash-tolerant NDJSON journal reader: discards an incomplete/corrupt *final* line left
/// behind by an abrupt `SIGKILL`/power-loss crash while still rejecting mid-file corruption.
/// Returns `(records, discarded_torn_tail)`.
pub fn read_journal_records_tolerant<R: BufRead>(
    mut reader: R,
) -> io::Result<(Vec<EventRecord>, bool)> {
    let mut raw_lines = Vec::new();
    let mut buf = Vec::new();
    loop {
        buf.clear();
        let n = reader.read_until(b'\n', &mut buf)?;
        if n == 0 {
            break;
        }
        let s = String::from_utf8_lossy(&buf).into_owned();
        if !s.trim().is_empty() {
            raw_lines.push(s);
        }
    }

    let total = raw_lines.len();
    let mut records = Vec::with_capacity(total);
    let mut torn_tail = false;
    for (idx, line) in raw_lines.into_iter().enumerate() {
        let trimmed = line.trim();
        match serde_json::from_str::<EventRecord>(trimmed) {
            Ok(rec) => records.push(rec),
            Err(_) if idx + 1 == total => {
                torn_tail = true;
            }
            Err(e) => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("corrupt journal record at line {}: {e}", idx + 1),
                ));
            }
        }
    }
    Ok((records, torn_tail))
}

/// Reconstruct `KernelState` from an optional snapshot plus journal tail records.
pub fn replay_from_snapshot(
    snapshot: Option<SnapshotEnvelope>,
    records: &[EventRecord],
) -> Result<KernelState, KernelError> {
    let mut state = snapshot.map(|s| s.state).unwrap_or_default();
    let mut legacy_ids = crate::clock::SeqIdGen {
        split: state.max_split_id(),
        ..Default::default()
    };
    state.normalize_split_ids(&mut legacy_ids);
    for rec in records {
        if rec.seq <= state.head_seq {
            continue;
        }
        state.replay(rec)?;
    }
    Ok(state)
}

/// Bounded in-memory event ring buffer supporting replay-from-seq cursors.
#[derive(Debug, Clone)]
pub struct EventLog {
    capacity: usize,
    entries: VecDeque<EventRecord>,
    head_seq: EventSeq,
    oldest_retained_seq: Option<EventSeq>,
}

/// Result of querying `EventLog::events_after`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReplaySlice {
    pub events: Vec<EventRecord>,
    pub head_seq: EventSeq,
    pub truncated: bool,
}

impl EventLog {
    pub fn new(capacity: usize) -> Self {
        Self {
            capacity: capacity.max(1),
            entries: VecDeque::with_capacity(capacity.min(1024)),
            head_seq: EventSeq::ZERO,
            oldest_retained_seq: None,
        }
    }

    pub fn append(&mut self, record: EventRecord) {
        self.head_seq = record.seq;
        if self.entries.len() == self.capacity {
            self.entries.pop_front();
        }
        self.entries.push_back(record);
        self.oldest_retained_seq = self.entries.front().map(|e| e.seq);
    }

    pub fn extend<I: IntoIterator<Item = EventRecord>>(&mut self, iter: I) {
        for rec in iter {
            self.append(rec);
        }
    }

    pub fn head_seq(&self) -> EventSeq {
        self.head_seq
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Return all retained events with `seq > after_seq`, flagging `truncated` if older
    /// events were evicted past `after_seq + 1`.
    pub fn events_after(&self, after_seq: EventSeq) -> ReplaySlice {
        let truncated = match self.oldest_retained_seq {
            Some(oldest) => after_seq.next() < oldest,
            None => false,
        };
        let events = self
            .entries
            .iter()
            .filter(|e| e.seq > after_seq)
            .cloned()
            .collect();
        ReplaySlice {
            events,
            head_seq: self.head_seq,
            truncated,
        }
    }
}
