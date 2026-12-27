//! Datagram framing, fragmentation, sender/receiver rings, and scrollback history tracking.

use std::collections::VecDeque;
use std::sync::Arc;

use crate::csi::push_u64_dec;
use crate::style::Style;
use crate::terminal::{Cell, NARROW, Row, SPACER_HEAD, Terminal, WIDE_TAIL};

use super::sync_codec::{Reader, apply, diff_into, put_varint, varint_len};
use super::{
    Fnv, HELD_RING, HELD_RING_BYTES, KIND_ACK, KIND_DIFF, MAGIC, MAX_FRAGMENTS, PARTIALS,
    SENT_RING, SENT_RING_BYTES, ScreenState, usize_to_u64,
};

/// A parsed diff datagram header.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Header {
    pub epoch: u32,
    /// The send's stamp (0: none), set per send by [`stamp_datagram`]; the ack echoes it, so
    /// the host times every datagram's round trip and counts the ones that never came back.
    pub stamp: u32,
    pub seq: u64,
    pub base: u64,
    pub index: u64,
    pub count: u64,
}

/// Parses a diff datagram: its header and its fragment's bytes.
pub fn parse_diff_datagram(datagram: &[u8]) -> Option<(Header, &[u8])> {
    let mut r = Reader::new(datagram);
    if r.array::<2>().ok()? != MAGIC || r.u8().ok()? != KIND_DIFF {
        return None;
    }
    let epoch = u32::from_le_bytes(r.array::<4>().ok()?);
    let stamp = u32::from_le_bytes(r.array::<4>().ok()?);
    let seq = r.varint().ok()?;
    let base = r.varint().ok()?;
    let index = r.varint().ok()?;
    let count = r.varint().ok()?;
    if seq == 0 || base >= seq || count == 0 || count > MAX_FRAGMENTS || index >= count {
        return None;
    }
    let rest = datagram.get(r.pos..)?;
    Some((Header { epoch, stamp, seq, base, index, count }, rest))
}

/// Where a diff datagram's stamp sits: after the magic, the kind and the epoch.
pub const STAMP_OFFSET: usize = 7;

/// Sets a diff datagram's stamp (the sender's per-send number); false for anything else.
pub fn stamp_datagram(datagram: &mut [u8], stamp: u32) -> bool {
    if datagram.get(..3) != Some(&[MAGIC[0], MAGIC[1], KIND_DIFF][..]) {
        return false;
    }
    match datagram.get_mut(STAMP_OFFSET..STAMP_OFFSET.saturating_add(4)) {
        Some(slot) => {
            slot.copy_from_slice(&stamp.to_le_bytes());
            true
        }
        None => false,
    }
}

/// An ack datagram: the sender's epoch and the newest seq the phone holds (stamp 0).
pub fn ack_datagram(epoch: u32, seq: u64) -> Vec<u8> {
    ack_datagram_stamped(epoch, seq, 0)
}

/// An ack datagram echoing the stamp of the diff datagram it answers.
pub fn ack_datagram_stamped(epoch: u32, seq: u64, stamp: u32) -> Vec<u8> {
    let mut out = Vec::with_capacity(20);
    out.extend_from_slice(&MAGIC);
    out.push(KIND_ACK);
    out.extend_from_slice(&epoch.to_le_bytes());
    put_varint(&mut out, seq);
    out.extend_from_slice(&stamp.to_le_bytes());
    out
}

/// Parses an ack datagram: (epoch, seq, stamp).
fn parse_ack(datagram: &[u8]) -> Option<(u32, u64, u32)> {
    let mut r = Reader::new(datagram);
    if r.array::<2>().ok()? != MAGIC || r.u8().ok()? != KIND_ACK {
        return None;
    }
    let epoch = u32::from_le_bytes(r.array::<4>().ok()?);
    let seq = r.varint().ok()?;
    let stamp = u32::from_le_bytes(r.array::<4>().ok()?);
    (r.remaining() == 0).then_some((epoch, seq, stamp))
}

/// Parses an ack datagram: (epoch, seq).
pub fn parse_ack_datagram(datagram: &[u8]) -> Option<(u32, u64)> {
    parse_ack(datagram).map(|(epoch, seq, _)| (epoch, seq))
}

/// The stamp an ack echoes (0: the diff it answers had none).
pub fn parse_ack_stamp(datagram: &[u8]) -> Option<u32> {
    parse_ack(datagram).map(|(_, _, stamp)| stamp)
}

pub(super) fn diff_header(
    out: &mut Vec<u8>,
    epoch: u32,
    seq: u64,
    base: u64,
    index: u64,
    count: u64,
) {
    out.extend_from_slice(&MAGIC);
    out.push(KIND_DIFF);
    out.extend_from_slice(&epoch.to_le_bytes());
    out.extend_from_slice(&0_u32.to_le_bytes());
    put_varint(out, seq);
    put_varint(out, base);
    put_varint(out, index);
    put_varint(out, count);
}

/// Splits a payload into datagrams of at most `max_datagram` bytes.
pub(super) fn fragment(
    payload: &[u8],
    max_datagram: usize,
    epoch: u32,
    seq: u64,
    base: u64,
) -> Vec<Vec<u8>> {
    let bound = usize_to_u64(payload.len()).saturating_add(1);
    let header = 11usize
        .saturating_add(varint_len(seq))
        .saturating_add(varint_len(base))
        .saturating_add(varint_len(bound).saturating_mul(2));
    let chunk = max_datagram.saturating_sub(header).max(1);
    let count = payload.len().div_ceil(chunk).max(1);
    let mut out = Vec::with_capacity(count);
    for index in 0..count {
        let start = index.saturating_mul(chunk);
        let end = index.saturating_add(1).saturating_mul(chunk).min(payload.len());
        let part = payload.get(start..end).unwrap_or_default();
        let mut d = Vec::with_capacity(header.saturating_add(part.len()));
        diff_header(&mut d, epoch, seq, base, usize_to_u64(index), usize_to_u64(count));
        d.extend_from_slice(part);
        out.push(d);
    }
    out
}

/// An epoch for a new sender: differs across host restarts, so a phone
/// holding a seq from an earlier sender takes the new one's keyframe.
fn new_epoch() -> u32 {
    use std::sync::atomic::{AtomicU32, Ordering};
    static COUNTER: AtomicU32 = AtomicU32::new(0);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_nanos() & u128::from(u64::MAX)).unwrap_or(0));
    let mut h = Fnv::default();
    h.u64(nanos);
    h.u64(u64::from(std::process::id()));
    h.u64(u64::from(COUNTER.fetch_add(1, Ordering::Relaxed)));
    h.0
}

/// Host side.
pub struct SyncSender {
    max_datagram: usize,
    epoch: u32,
    latest: Option<Arc<ScreenState>>,
    latest_seq: u64,
    /// States sent and not yet acked, oldest first, with their footprints.
    sent: VecDeque<(u64, Arc<ScreenState>, usize)>,
    sent_bytes: usize,
    acked_seq: u64,
    acked: Option<Arc<ScreenState>>,
    /// The datagrams for (latest seq, acked seq), resent as they are.
    cache: Option<(u64, u64, Vec<Vec<u8>>)>,
    /// The diff's buffer, reused.
    scratch: Vec<u8>,
    last_payload_len: usize,
    datagrams_sent: u64,
    bytes_sent: u64,
}

impl SyncSender {
    pub fn new(max_datagram: usize) -> Self {
        Self::with_epoch(max_datagram, new_epoch())
    }

    /// A sender with a given epoch (tests, or a host that persists one).
    pub fn with_epoch(max_datagram: usize, epoch: u32) -> Self {
        SyncSender {
            max_datagram: max_datagram.max(32),
            epoch,
            latest: None,
            latest_seq: 0,
            sent: VecDeque::new(),
            sent_bytes: 0,
            acked_seq: 0,
            acked: None,
            cache: None,
            scratch: Vec::new(),
            last_payload_len: 0,
            datagrams_sent: 0,
            bytes_sent: 0,
        }
    }

    pub fn epoch(&self) -> u32 {
        self.epoch
    }

    /// A new screen; bumps the seq only if it differs from the latest.
    /// Returns the latest seq.
    pub fn update(&mut self, latest: ScreenState) -> u64 {
        if self.latest.as_deref() != Some(&latest) {
            self.latest = Some(Arc::new(latest));
            self.latest_seq = self.latest_seq.saturating_add(1);
        }
        self.latest_seq
    }

    /// The datagrams for diff(last acked state, latest). Empty when the
    /// phone already acked the latest.
    pub fn datagrams(&mut self) -> Vec<Vec<u8>> {
        let datagrams = self.make_datagrams();
        self.datagrams_sent = self.datagrams_sent.saturating_add(usize_to_u64(datagrams.len()));
        let total_bytes =
            datagrams.iter().fold(0u64, |acc, d| acc.saturating_add(usize_to_u64(d.len())));
        self.bytes_sent = self.bytes_sent.saturating_add(total_bytes);
        datagrams
    }

    fn make_datagrams(&mut self) -> Vec<Vec<u8>> {
        let Some(latest) = &self.latest else { return Vec::new() };
        if self.latest_seq == self.acked_seq {
            return Vec::new();
        }
        if let Some((seq, base, datagrams)) = &self.cache
            && *seq == self.latest_seq
            && *base == self.acked_seq
        {
            return datagrams.clone();
        }
        let base = if self.acked_seq == 0 { None } else { self.acked.as_deref() };
        diff_into(base, latest, &mut self.scratch);
        self.last_payload_len = self.scratch.len();
        let datagrams =
            fragment(&self.scratch, self.max_datagram, self.epoch, self.latest_seq, self.acked_seq);
        if self.sent.back().map(|s| s.0) != Some(self.latest_seq) {
            let footprint = latest.footprint();
            self.sent_bytes = self.sent_bytes.saturating_add(footprint);
            self.sent.push_back((self.latest_seq, Arc::clone(latest), footprint));
            while self.sent.len() > SENT_RING
                || (self.sent_bytes > SENT_RING_BYTES && self.sent.len() > 1)
            {
                if let Some((_, _, bytes)) = self.sent.pop_front() {
                    self.sent_bytes = self.sent_bytes.saturating_sub(bytes);
                }
            }
        }
        self.cache = Some((self.latest_seq, self.acked_seq, datagrams.clone()));
        datagrams
    }

    /// An ack from the phone (the newest seq it holds). Stale and unknown
    /// acks are ignored; an ack of 0 (the phone holds nothing of ours) or of
    /// a state no longer kept starts over from a keyframe.
    pub fn on_ack(&mut self, datagram: &[u8]) {
        let Some((epoch, seq)) = parse_ack_datagram(datagram) else { return };
        if epoch != self.epoch || seq > self.latest_seq {
            return;
        }
        if seq == 0 {
            self.forget_acked();
            return;
        }
        if seq <= self.acked_seq {
            return;
        }
        let state = if seq == self.latest_seq {
            self.sent.clear();
            self.sent_bytes = 0;
            self.latest.clone()
        } else {
            match self.sent.iter().position(|s| s.0 == seq) {
                Some(i) => {
                    self.sent.drain(..i);
                    self.sent.pop_front().map(|(_, state, _)| state)
                }
                None => None,
            }
        };
        if state.is_some() {
            self.sent_bytes = self.sent.iter().fold(0usize, |acc, s| acc.saturating_add(s.2));
        }
        match state {
            Some(state) => {
                self.acked_seq = seq;
                self.acked = Some(state);
            }
            None => self.forget_acked(),
        }
    }

    /// Back to keyframes; the acked state stays kept (an ack of it may still
    /// come, from a phone that holds it).
    fn forget_acked(&mut self) {
        if let Some(state) = self.acked.take()
            && self.sent.front().is_none_or(|s| s.0 > self.acked_seq)
        {
            let footprint = state.footprint();
            self.sent_bytes = self.sent_bytes.saturating_add(footprint);
            self.sent.push_front((self.acked_seq, state, footprint));
        }
        self.acked_seq = 0;
    }

    pub fn latest_seq(&self) -> u64 {
        self.latest_seq
    }

    pub fn acked_seq(&self) -> u64 {
        self.acked_seq
    }

    /// The latest state is not acked yet: the host's resend timer re-sends
    /// [`SyncSender::datagrams`].
    pub fn unacked(&self) -> bool {
        self.latest_seq > self.acked_seq
    }

    /// The length of the last diff payload made (before fragmenting).
    pub fn last_payload_len(&self) -> usize {
        self.last_payload_len
    }

    /// Datagrams returned by [`SyncSender::datagrams`] so far (resends too).
    pub fn datagrams_sent(&self) -> u64 {
        self.datagrams_sent
    }

    /// Bytes of the datagrams returned by [`SyncSender::datagrams`] so far.
    pub fn bytes_sent(&self) -> u64 {
        self.bytes_sent
    }

    /// States kept to diff from once acked.
    pub fn kept(&self) -> usize {
        self.sent.len()
    }
}

pub(super) struct Partial {
    epoch: u32,
    pub(super) seq: u64,
    base: u64,
    frags: Vec<Option<Vec<u8>>>,
    have: usize,
}

/// Phone side.
#[derive(Default)]
pub struct SyncReceiver {
    epoch: Option<u32>,
    seq: u64,
    /// The state held (seq `seq`).
    current: Option<Arc<ScreenState>>,
    /// States a diff may be based on, oldest first, with their footprints:
    /// every one applied since the newest base seen (the held one too).
    held: VecDeque<(u64, Arc<ScreenState>, usize)>,
    held_bytes: usize,
    /// The newest nonzero base of an applied diff; older states are dropped.
    floor: u64,
    pub(super) partials: Vec<Partial>,
}

impl SyncReceiver {
    pub fn new() -> Self {
        Self::default()
    }

    /// Applies a complete diff only if it holds its base and its seq is newer
    /// than the one held (newest wins). Returns the ack to send back (the
    /// newest seq held) for every diff datagram; None for anything else.
    pub fn on_datagram(&mut self, datagram: &[u8]) -> Option<Vec<u8>> {
        let (h, data) = parse_diff_datagram(datagram)?;
        let same_epoch = self.epoch == Some(h.epoch);
        let held_seq = if same_epoch { self.seq } else { 0 };
        let ack = |seq| Some(ack_datagram_stamped(h.epoch, seq, h.stamp));
        if h.seq <= held_seq {
            return ack(held_seq);
        }
        if h.base != 0 && !(same_epoch && self.held.iter().any(|s| s.0 == h.base)) {
            return ack(held_seq);
        }
        let payload: std::borrow::Cow<'_, [u8]> = if h.count == 1 {
            std::borrow::Cow::Borrowed(data)
        } else {
            match self.reassemble(h, data) {
                Some(p) => std::borrow::Cow::Owned(p),
                None => return ack(held_seq),
            }
        };
        let result = if h.base == 0 {
            apply(None, &payload)
        } else if h.base == self.seq {
            apply(self.current.as_deref(), &payload)
        } else {
            let Some(base) = self.held.iter().find(|s| s.0 == h.base).map(|s| &*s.1) else {
                return ack(held_seq);
            };
            apply(Some(base), &payload)
        };
        let Ok(state) = result else { return ack(held_seq) };
        if !same_epoch {
            self.epoch = Some(h.epoch);
            self.held.clear();
            self.held_bytes = 0;
            self.floor = 0;
        }
        self.seq = h.seq;
        let state = Arc::new(state);
        let footprint = state.footprint();
        self.current = Some(Arc::clone(&state));
        self.held_bytes = self.held_bytes.saturating_add(footprint);
        self.held.push_back((h.seq, state, footprint));
        self.floor = self.floor.max(h.base);
        while self.held.len() > 1
            && (self.held.front().is_some_and(|s| s.0 < self.floor)
                || self.held.len() > HELD_RING
                || self.held_bytes > HELD_RING_BYTES)
        {
            if let Some((_, _, bytes)) = self.held.pop_front() {
                self.held_bytes = self.held_bytes.saturating_sub(bytes);
            }
        }
        let (epoch, seq) = (h.epoch, self.seq);
        self.partials.retain(|p| p.epoch != epoch || p.seq > seq);
        ack(self.seq)
    }

    /// States kept that a diff may be based on.
    pub fn kept(&self) -> usize {
        self.held.len()
    }

    /// Adds a fragment; the whole payload once every fragment is in.
    fn reassemble(&mut self, h: Header, data: &[u8]) -> Option<Vec<u8>> {
        let (epoch, seq) = (self.epoch, self.seq);
        self.partials.retain(|p| Some(p.epoch) != epoch || p.seq > seq);
        let found = self.partials.iter().position(|p| {
            p.epoch == h.epoch
                && p.seq == h.seq
                && p.base == h.base
                && usize_to_u64(p.frags.len()) == h.count
        });
        let i = match found {
            Some(i) => i,
            None => {
                self.partials.retain(|p| p.epoch != h.epoch || p.seq != h.seq);
                if self.partials.len() >= PARTIALS {
                    let oldest = self
                        .partials
                        .iter()
                        .enumerate()
                        .min_by_key(|(_, p)| (p.epoch == h.epoch, p.seq))
                        .map(|(i, _)| i)?;
                    let older = self
                        .partials
                        .get(oldest)
                        .is_some_and(|p| p.epoch != h.epoch || p.seq < h.seq);
                    if !older {
                        return None;
                    }
                    self.partials.remove(oldest);
                }
                let frag_count = usize::try_from(h.count).ok()?;
                self.partials.push(Partial {
                    epoch: h.epoch,
                    seq: h.seq,
                    base: h.base,
                    frags: vec![None; frag_count],
                    have: 0,
                });
                self.partials.len().saturating_sub(1)
            }
        };
        let partial = self.partials.get_mut(i)?;
        let frag_idx = usize::try_from(h.index).ok()?;
        let slot = partial.frags.get_mut(frag_idx)?;
        if slot.is_none() {
            *slot = Some(data.to_vec());
            partial.have = partial.have.saturating_add(1);
        }
        if partial.have < partial.frags.len() {
            return None;
        }
        let partial = self.partials.remove(i);
        let total_len: usize =
            partial.frags.iter().flatten().fold(0usize, |acc, frag| acc.saturating_add(frag.len()));
        let mut assembled = Vec::with_capacity(total_len);
        for frag in partial.frags.into_iter().flatten() {
            assembled.extend_from_slice(&frag);
        }
        Some(assembled)
    }

    /// The state held (None before the first keyframe).
    pub fn screen(&self) -> Option<&ScreenState> {
        self.current.as_deref()
    }

    /// The seq held (0: nothing).
    pub fn seq(&self) -> u64 {
        self.seq
    }

    /// The epoch of the sender whose state is held.
    pub fn epoch(&self) -> Option<u32> {
        self.epoch
    }
}

// ---------------------------------------------------------------------------
// History.

/// Rows that left the viewport (scrolled into history) since the last call,
/// as VT bytes for the reliable stream, so the phone's history stays exact.
#[derive(Default)]
pub struct HistoryTracker {
    next: u64,
    last: Option<Row>,
    wrapped: bool,
}

impl HistoryTracker {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn take_new_rows(&mut self, term: &Terminal) -> Vec<u8> {
        let mut out = Vec::new();
        if term.is_alternate() {
            return out;
        }
        let dropped = term.history_dropped;
        let total = dropped.saturating_add(usize_to_u64(term.history.len()));
        let cleared = self.next > total
            || (self.next > dropped
                && self.last.as_ref().is_some_and(|last| {
                    let prev_idx =
                        usize::try_from(self.next.saturating_sub(1).saturating_sub(dropped)).ok();
                    prev_idx.and_then(|idx| term.history.get(idx)) != Some(last)
                }));
        if cleared {
            out.extend_from_slice(b"\x1bc");
            self.next = 0;
            self.wrapped = false;
        }
        let start = self.next.max(dropped);
        let new_rows = usize::try_from(total.saturating_sub(start)).unwrap_or(0);
        if new_rows > 0 {
            out.reserve(new_rows.saturating_mul(term.cols.saturating_add(8)));
        }
        for abs in start..total {
            if let Ok(idx) = usize::try_from(abs.saturating_sub(dropped))
                && let Some(row) = term.history.get(idx)
            {
                write_history_row(term, row, self.wrapped, &mut out);
                self.wrapped = row.wrapped;
            }
        }
        if total > self.next || cleared {
            self.last = term.history.back().cloned();
        }
        self.next = total;
        out
    }
}

fn write_osc8(out: &mut Vec<u8>, link: &str) {
    out.extend_from_slice(b"\x1b]8;");
    if link.is_empty() {
        out.push(b';');
    } else {
        out.extend_from_slice(link.as_bytes());
    }
    out.extend_from_slice(b"\x1b\\");
}

/// One history row. `continuation`: the row before soft-wrapped into this
/// one (the cursor waits at the last column, so its first cell is printed).
fn write_history_row(term: &Terminal, row: &Row, continuation: bool, out: &mut Vec<u8>) {
    let cols = term.cols;
    let mut col = 0usize;
    let mut blanks = 0usize;
    let mut style: Option<u16> = None;
    let mut link = 0u32;
    let mut last_kind = NARROW;
    let reset = |out: &mut Vec<u8>, style: &mut Option<u16>| {
        if *style != Some(0) {
            Style::default().write_sgr(out);
            *style = Some(0);
        }
    };
    for cell in &row.cells {
        last_kind = cell.kind;
        if cell.kind == WIDE_TAIL || cell.kind == SPACER_HEAD {
            continue;
        }
        if *cell == Cell::default() && !(continuation && col == 0) {
            blanks = blanks.saturating_add(1);
            col = col.saturating_add(1);
            continue;
        }
        if blanks > 0 {
            out.extend_from_slice(b"\x1b[");
            push_u64_dec(out, usize_to_u64(blanks));
            out.push(b'C');
            blanks = 0;
        }
        let s = term.styles.get(cell.style);
        if style != Some(cell.style) {
            Style { link: 0, ..s }.write_sgr(out);
            style = Some(cell.style);
        }
        if s.link != link {
            write_osc8(out, if s.link == 0 { "" } else { term.links.get(s.link) });
            link = s.link;
        }
        if cell.ch == 0 {
            out.push(b' ');
        } else {
            term.write_cell(*cell, out);
        }
        col = col.saturating_add(cell.width());
    }
    if link != 0 {
        write_osc8(out, "");
    }
    if row.wrapped {
        let written = col.saturating_sub(blanks);
        if last_kind != SPACER_HEAD && written < cols {
            reset(out, &mut style);
            out.resize(out.len().saturating_add(cols.saturating_sub(written)), b' ');
        }
        if style.is_some() {
            reset(out, &mut style);
        }
    } else {
        reset(out, &mut style);
        out.extend_from_slice(b"\r\n");
    }
}
