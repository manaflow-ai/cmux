//! One hop/1 leg, sans-IO (RFD 0142 R4 and R5).
//!
//! Wire format (docs/cmux-next/relay-pop-hop.md):
//!
//! - `DATA`   (1): `[0xC1, 1, seq:u32, records...]`
//!   each record: `[class:u8, flags:u8, (key:u32, key_seq:u32 if flags&1), len:u16, bytes]`
//! - `NACK`   (2): `[0xC1, 2, base:u32, bitmap:u64, highest:u32, loss_permille:u16]`
//!   bit `i` of `bitmap` asks for `base + i`.
//! - `PARITY` (3): `[0xC1, 3, first:u32, count:u8, len_xor:u16, xor_bytes...]`
//!   XOR of the `count` DATA datagrams starting at `first` (whole wire bytes, zero-padded).
//! - `PING`   (6): `[0xC1, 6, nonce:u32, sent_ms:u32]`
//! - `PONG`   (7): `[0xC1, 7, nonce:u32, sent_ms:u32, loss_permille:u16]`
//!
//! Sender priority, highest first: leg control (NACK, PING, PONG), resends,
//! then records by class: 0 control, 2 input, 1 interactive state, 3 bulk and
//! 4 media. A class-1 record replaces a queued class-1 record of its key with
//! a lower key_seq (R5). Queued records pack into one DATA up to the MTU.

use std::collections::{BTreeMap, HashSet, VecDeque};
use std::time::Duration;

use tokio::time::Instant;

use crate::leg_ring::{
    LatestMap, ParityAcc, RecentRing, SeenWindow, Sent, SentRing, xor_slice_into,
};
use crate::wire::MAGIC;

pub const T_DATA: u8 = 1;
pub const T_NACK: u8 = 2;
pub const T_PARITY: u8 = 3;
pub const T_PING: u8 = 6;
pub const T_PONG: u8 = 7;

/// Payload budget of one DATA (a 1280-byte IPv6 minimum path fits it with
/// the 8-byte UDP and 40-byte IPv6 headers to spare).
pub const MTU: usize = 1400;
const KEEP_BYTES: usize = 256 * 1024;
pub(crate) const DEDUP_WINDOW: u32 = 1024;
const MAX_ASKS: u32 = 3;
const PING_EVERY: Duration = Duration::from_secs(1);
/// Per-class queue bounds (mobile-link class_queue.rs): past it a class
/// drops its oldest record.
const CLASS_BYTES: [usize; 5] = [16 * 1024, 64 * 1024, 64 * 1024, 256 * 1024, 256 * 1024];
/// Dequeue order by class index.
const ORDER: [u8; 5] = [0, 2, 1, 3, 4];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Record {
    pub class: u8,
    pub tag: Option<(u32, u32)>,
    pub bytes: Vec<u8>,
}

impl Record {
    fn wire_len(&self) -> usize {
        4usize.saturating_add(self.bytes.len()).saturating_add(if self.tag.is_some() {
            8
        } else {
            0
        })
    }

    fn encode_into(&self, out: &mut Vec<u8>) {
        out.push(self.class);
        out.push(u8::from(self.tag.is_some()));
        if let Some((key, seq)) = self.tag {
            out.extend_from_slice(&key.to_be_bytes());
            out.extend_from_slice(&seq.to_be_bytes());
        }
        let len = u16::try_from(self.bytes.len()).unwrap_or(u16::MAX);
        out.extend_from_slice(&len.to_be_bytes());
        out.extend_from_slice(self.bytes.get(..usize::from(len)).unwrap_or_default());
    }
}

pub fn decode_records(mut body: &[u8]) -> Option<Vec<Record>> {
    let mut out = Vec::with_capacity(if body.is_empty() { 0 } else { 4 });
    while !body.is_empty() {
        let ([class, flags], rest) = body.split_first_chunk::<2>()?;
        let (tag, rest) = if flags & 1 == 1 {
            let (k, rest) = rest.split_first_chunk::<4>()?;
            let (s, rest) = rest.split_first_chunk::<4>()?;
            (Some((u32::from_be_bytes(*k), u32::from_be_bytes(*s))), rest)
        } else {
            (None, rest)
        };
        let (len, rest) = rest.split_first_chunk::<2>()?;
        let len = usize::from(u16::from_be_bytes(*len));
        let bytes = rest.get(..len)?.to_vec();
        body = rest.get(len..)?;
        out.push(Record { class: *class, tag, bytes });
    }
    Some(out)
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct LegStats {
    pub rtt_ms: Option<f64>,
    /// Loss this end measured on what it received.
    pub loss_permille: u16,
    /// Loss the peer reported on what this end sent.
    pub peer_loss_permille: u16,
    pub sent: u64,
    pub resent: u64,
    /// Gaps filled by a resend after this end NACKed them.
    pub repaired: u64,
    pub received: u64,
    pub nacks_sent: u64,
    pub parity_sent: u64,
    /// DATA rebuilt from a PARITY (a subset of `repaired`).
    pub fec_recovered: u64,
    /// Class-1 records replaced in the queue or not resent (R5).
    pub superseded: u64,
    /// Records that rode in a DATA beside another record.
    pub coalesced: u64,
    /// Records dropped by a class's byte bound.
    pub dropped: u64,
    pub queued_bytes: usize,
}

struct Missing {
    next_ask: Instant,
    asks: u32,
}

pub struct HopLeg {
    epoch: Instant,
    // Sender.
    next_seq: u32,
    queues: [VecDeque<Record>; 5],
    queue_bytes: [usize; 5],
    /// Bounded highest key_seq queued or sent per class-1 key.
    latest: LatestMap,
    sent: SentRing,
    resend: VecDeque<u32>,
    control: VecDeque<Vec<u8>>,
    next_ping: Instant,
    ping_nonce: u32,
    /// Running XOR of DATA sent since the last PARITY, and when the newest left.
    parity: ParityAcc,
    last_data_at: Instant,
    // Receiver.
    highest: Option<u32>,
    seen: SeenWindow,
    missing: BTreeMap<u32, Missing>,
    next_missing_ask: Option<Instant>,
    recent: RecentRing,
    loss_ewma: f64,
    srtt: Option<f64>,
    stats: LegStats,
}

/// What a leg needs to go on in a successor process (RFD 0142 M3): the
/// sender's next sequence number, so the peer's receiver sees the stream
/// continue rather than jump to a fresh random base (which it would read as
/// up to 1024 lost DATA, or drop as old), the receiver's highest sequence
/// seen, the smoothed RTT, and the leg's PING clock, so a PONG for a PING the
/// predecessor sent still measures a true RTT. Unacked DATA kept for NACK
/// repair, the receiver's missing set and queued records do not travel: the
/// old process flushes what its rate allows before handing off, and the app's
/// own repair covers the rest.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct LegResume {
    pub next_seq: u32,
    pub highest: Option<u32>,
    pub srtt: Option<f64>,
    pub clock_ms: u32,
}

impl HopLeg {
    pub fn new(now: Instant) -> Self {
        let mut seed = [0_u8; 4];
        let _ = getrandom::fill(&mut seed);
        Self {
            epoch: now,
            next_seq: u32::from_be_bytes(seed),
            queues: Default::default(),
            queue_bytes: [0; 5],
            latest: LatestMap::default(),
            sent: SentRing::default(),
            resend: VecDeque::new(),
            control: VecDeque::new(),
            next_ping: now,
            ping_nonce: 0,
            parity: ParityAcc::default(),
            last_data_at: now,
            highest: None,
            seen: SeenWindow::new(),
            missing: BTreeMap::new(),
            next_missing_ask: None,
            recent: RecentRing::default(),
            loss_ewma: 0.0,
            srtt: None,
            stats: LegStats::default(),
        }
    }

    /// A leg that goes on from `resume`, as handed over by a predecessor.
    pub fn resumed(now: Instant, resume: LegResume) -> Self {
        let mut leg = Self::new(now);
        leg.next_seq = resume.next_seq;
        leg.highest = resume.highest;
        leg.srtt = resume.srtt;
        if let Some(epoch) = now.checked_sub(Duration::from_millis(u64::from(resume.clock_ms))) {
            leg.epoch = epoch;
        }
        leg
    }

    /// This leg's [`LegResume`], for a handoff.
    pub fn resume_point(&self, now: Instant) -> LegResume {
        LegResume {
            next_seq: self.next_seq,
            highest: self.highest,
            srtt: self.srtt,
            clock_ms: self.ms(now),
        }
    }

    fn rtt(&self) -> Duration {
        Duration::from_secs_f64(self.srtt.unwrap_or(100.0) / 1000.0)
    }

    fn ms(&self, now: Instant) -> u32 {
        u32::try_from(now.saturating_duration_since(self.epoch).as_millis() % (1 << 32))
            .unwrap_or(0)
    }

    /// Queues a record for the peer (R5 applies to class 1).
    pub fn push(&mut self, class: u8, tag: Option<(u32, u32)>, bytes: &[u8], now: Instant) {
        if class == 1
            && let Some((key, seq)) = tag
            && self.latest.get(key).is_some_and(|l| seq_lt(seq, l))
        {
            self.stats.superseded = self.stats.superseded.saturating_add(1);
            return;
        }
        self.push_record(Record { class, tag, bytes: bytes.to_vec() }, now);
    }

    /// Queues an owned [`Record`] without cloning its payload buffer (R5 applies to class 1).
    pub fn push_record(&mut self, record: Record, now: Instant) {
        let idx = usize::from(record.class.min(4));
        if record.class == 1
            && let Some((key, seq)) = record.tag
        {
            let prev = self.latest.get(key);
            if prev.is_some_and(|l| seq_lt(seq, l)) {
                self.stats.superseded = self.stats.superseded.saturating_add(1);
                return;
            }
            self.latest.insert(key, seq, now);
            if self.latest.needs_prune(now) {
                self.prune_latest(now, key);
            }
            if prev.is_some()
                && let Some(queue) = self.queues.get_mut(idx)
                && !queue.is_empty()
            {
                let before = queue.len();
                let mut freed = 0usize;
                queue.retain(|r| {
                    let stale = r.tag.is_some_and(|(k, s)| k == key && seq_lt(s, seq));
                    if stale {
                        freed = freed.saturating_add(r.wire_len());
                    }
                    !stale
                });
                self.stats.superseded =
                    self.stats.superseded.saturating_add(before.saturating_sub(queue.len()) as u64);
                if let Some(b) = self.queue_bytes.get_mut(idx) {
                    *b = b.saturating_sub(freed);
                }
            }
        }
        let len = record.wire_len();
        let bound = CLASS_BYTES.get(idx).copied().unwrap_or(0);
        if let (Some(queue), Some(bytes)) =
            (self.queues.get_mut(idx), self.queue_bytes.get_mut(idx))
        {
            queue.push_back(record);
            *bytes = bytes.saturating_add(len);
            while *bytes > bound {
                let Some(old) = queue.pop_front() else { break };
                *bytes = bytes.saturating_sub(old.wire_len());
                self.stats.dropped = self.stats.dropped.saturating_add(1);
            }
        }
    }

    fn prune_latest(&mut self, now: Instant, current_key: u32) {
        let cap = self.queues.get(1).map_or(0, VecDeque::len).saturating_add(16);
        let mut live = HashSet::with_capacity(cap);
        live.insert(current_key);
        if let Some(queue) = self.queues.get(1) {
            for r in queue {
                if let Some((key, _)) = r.tag {
                    live.insert(key);
                }
            }
        }
        self.sent.collect_tag_keys(&mut live);
        self.latest.prune(now, &live);
    }

    pub fn has_pending(&self) -> bool {
        !self.control.is_empty()
            || !self.resend.is_empty()
            || self.queue_bytes.iter().any(|&b| b > 0)
    }

    /// One received datagram; returns the records it delivers.
    pub fn handle(&mut self, datagram: &[u8], now: Instant) -> Vec<Record> {
        let [MAGIC, kind, body @ ..] = datagram else { return Vec::new() };
        match *kind {
            T_DATA => self.on_data(datagram, now),
            T_PARITY => self.on_parity(body, now),
            T_NACK => {
                self.on_nack(body, now);
                Vec::new()
            }
            T_PING => {
                if let Some((head, _)) = body.split_first_chunk::<8>() {
                    let mut pong = self.sent.take_buf(12);
                    pong.push(MAGIC);
                    pong.push(T_PONG);
                    pong.extend_from_slice(head);
                    pong.extend_from_slice(&self.loss_permille().to_be_bytes());
                    self.control.push_back(pong);
                }
                Vec::new()
            }
            T_PONG => {
                if let Some((_nonce, rest)) = body.split_first_chunk::<4>()
                    && let Some((sent_ms, rest)) = rest.split_first_chunk::<4>()
                {
                    let sent_ms = u32::from_be_bytes(*sent_ms);
                    let rtt = f64::from(self.ms(now).wrapping_sub(sent_ms));
                    if rtt < 60_000.0 {
                        self.srtt = Some(self.srtt.map_or(rtt, |s| 0.875 * s + 0.125 * rtt));
                    }
                    if let Some((loss, _)) = rest.split_first_chunk::<2>() {
                        self.stats.peer_loss_permille = u16::from_be_bytes(*loss);
                    }
                }
                Vec::new()
            }
            _ => Vec::new(),
        }
    }

    fn loss_permille(&self) -> u16 {
        let clamped = (self.loss_ewma * 1000.0).round().clamp(0.0, 1000.0);
        if !clamped.is_finite() || clamped <= 0.0 {
            return 0;
        }
        let bits = clamped.to_bits();
        let exp = (bits >> 52) & 0x7ff;
        let Some(shift_exp) = exp.checked_sub(1023) else {
            return 0;
        };
        if shift_exp >= 16 {
            return 1000;
        }
        let mantissa = (bits & 0x000f_ffff_ffff_ffff_u64) | (1u64 << 52);
        let val = mantissa >> 52u64.saturating_sub(shift_exp);
        u16::try_from(val).unwrap_or(1000).min(1000)
    }

    /// PARITY group size for the loss the peer reports; 0: none.
    fn parity_k(&self) -> usize {
        match self.stats.peer_loss_permille {
            0 => 0,
            1..=10 => 16,
            11..=30 => 8,
            31..=100 => 4,
            _ => 2,
        }
    }

    fn tail_delay(&self) -> Duration {
        self.rtt().div_f64(8.0).max(Duration::from_millis(5))
    }

    fn close_group(&mut self) {
        let next_buf = self.sent.take_buf(MTU + 16);
        let Some(out) = self.parity.finish(next_buf) else { return };
        self.control.push_back(out);
        self.stats.parity_sent = self.stats.parity_sent.saturating_add(1);
    }

    #[inline]
    fn seen_contains(&self, seq: u32) -> bool {
        self.highest.is_some_and(|h| {
            !seq_lt(h, seq) && h.wrapping_sub(seq) <= DEDUP_WINDOW && self.seen.contains(seq)
        })
    }

    fn on_parity(&mut self, body: &[u8], now: Instant) -> Vec<Record> {
        let Some((first, rest)) = body.split_first_chunk::<4>() else { return Vec::new() };
        let Some(([count], rest)) = rest.split_first_chunk::<1>() else { return Vec::new() };
        let Some((len_xor, xor)) = rest.split_first_chunk::<2>() else { return Vec::new() };
        let first = u32::from_be_bytes(*first);
        let mut lost = None;
        let mut out = xor.to_vec();
        let mut len = u16::from_be_bytes(*len_xor);
        for i in 0..u32::from(*count) {
            let seq = first.wrapping_add(i);
            match self.recent.get(seq) {
                Some(d) => {
                    len ^= u16::try_from(d.len()).unwrap_or(u16::MAX);
                    xor_slice_into(&mut out, d);
                }
                None if lost.is_none() => lost = Some(seq),
                // Two missing: this PARITY cannot help.
                None => return Vec::new(),
            }
        }
        let Some(seq) = lost else { return Vec::new() };
        let within_window = self.highest.is_none_or(|h| !seq_lt(seq, h.wrapping_sub(DEDUP_WINDOW)));
        if self.seen_contains(seq) || !within_window {
            return Vec::new();
        }
        out.truncate(usize::from(len));
        let ok = matches!(out.as_slice(), [MAGIC, T_DATA, _, _, _, _, ..])
            && out.get(2..6).is_some_and(|s| s == seq.to_be_bytes());
        if !ok {
            return Vec::new();
        }
        let gap = self.missing.contains_key(&seq);
        let records = self.on_data(&out, now);
        self.stats.fec_recovered = self.stats.fec_recovered.saturating_add(1);
        if !gap {
            // A tail loss: never seen as a gap, so on_data did not count it.
            self.stats.repaired = self.stats.repaired.saturating_add(1);
        }
        records
    }

    fn on_data(&mut self, datagram: &[u8], now: Instant) -> Vec<Record> {
        let Some(body) = datagram.get(2..) else { return Vec::new() };
        let Some((seq_bytes, records_bytes)) = body.split_first_chunk::<4>() else {
            return Vec::new();
        };
        let seq = u32::from_be_bytes(*seq_bytes);
        // Reject duplicates and out-of-window packets in O(1) before decoding records.
        if let Some(highest) = self.highest
            && !seq_lt(highest, seq)
            && !self.missing.contains_key(&seq)
            && (self.seen.contains(seq) || seq_lt(seq, highest.wrapping_sub(DEDUP_WINDOW)))
        {
            return Vec::new();
        }
        let Some(records) = decode_records(records_bytes) else { return Vec::new() };
        match self.highest {
            None => {
                self.highest = Some(seq);
            }
            Some(highest) if seq_lt(highest, seq) => {
                let gap = seq.wrapping_sub(highest).saturating_sub(1).min(DEDUP_WINDOW);
                if gap > 0 {
                    let delay = self.rtt().div_f64(8.0).max(Duration::from_millis(3));
                    let ask_at = now.checked_add(delay).unwrap_or(now);
                    for i in 1..=gap {
                        let s = highest.wrapping_add(i);
                        self.missing.insert(s, Missing { next_ask: ask_at, asks: 0 });
                        self.loss_ewma = 0.99 * self.loss_ewma + 0.01;
                    }
                    self.next_missing_ask =
                        Some(self.next_missing_ask.map_or(ask_at, |cur| cur.min(ask_at)));
                }
                self.seen.advance(highest, seq);
                self.highest = Some(seq);
            }
            Some(_) => {}
        }
        if let Some(m) = self.missing.remove(&seq) {
            if m.asks > 0 {
                self.stats.repaired = self.stats.repaired.saturating_add(1);
            }
            if self.missing.is_empty() {
                self.next_missing_ask = None;
            } else if self.next_missing_ask == Some(m.next_ask) {
                self.next_missing_ask = self.missing.values().map(|entry| entry.next_ask).min();
            }
        }
        self.loss_ewma *= 0.99;
        // Keep out-of-window repairs out of `SeenWindow` so their mod-2048 bit cannot alias an
        // unseen sequence inside `[highest - DEDUP_WINDOW, highest]`. Once removed from `missing`,
        // duplicates of such sequences are already rejected by the `DEDUP_WINDOW` age check.
        if self.highest.is_none_or(|h| !seq_lt(seq, h.wrapping_sub(DEDUP_WINDOW))) {
            self.seen.insert(seq);
        }
        self.recent.insert(seq, datagram);
        self.stats.received = self.stats.received.saturating_add(1);
        records
    }

    fn on_nack(&mut self, body: &[u8], now: Instant) {
        let Some((base, rest)) = body.split_first_chunk::<4>() else { return };
        let Some((bitmap, rest)) = rest.split_first_chunk::<8>() else { return };
        let Some((_highest, rest)) = rest.split_first_chunk::<4>() else { return };
        if let Some((loss, _)) = rest.split_first_chunk::<2>() {
            self.stats.peer_loss_permille = u16::from_be_bytes(*loss);
        }
        let base = u32::from_be_bytes(*base);
        let mut bits = u64::from_be_bytes(*bitmap);
        self.expire(now);
        while bits != 0 {
            let i = bits.trailing_zeros();
            bits &= bits.wrapping_sub(1);
            let seq = base.wrapping_add(i);
            let Some(sent) = self.sent.get(seq) else { continue };
            let all_superseded = !sent.untagged
                && sent
                    .tags
                    .iter()
                    .all(|(k, s)| self.latest.get(*k).is_some_and(|l| seq_lt(*s, l)));
            if all_superseded {
                self.stats.superseded = self.stats.superseded.saturating_add(1);
            } else if !self.resend.contains(&seq) {
                self.resend.push_back(seq);
            }
        }
    }

    fn expire(&mut self, now: Instant) {
        let keep = self.rtt().saturating_mul(2).max(Duration::from_millis(50));
        self.sent.expire(now, keep, KEEP_BYTES);
    }

    pub fn poll_timeout(&self) -> Option<Instant> {
        let mut wake = self.next_ping;
        if let Some(ask) = self.next_missing_ask {
            wake = wake.min(ask);
        }
        if !self.parity.is_empty() {
            let tail_at =
                self.last_data_at.checked_add(self.tail_delay()).unwrap_or(self.last_data_at);
            wake = wake.min(tail_at);
        }
        Some(wake)
    }

    pub fn on_timeout(&mut self, now: Instant) {
        if now >= self.next_ping {
            let mut ping = self.sent.take_buf(10);
            ping.push(MAGIC);
            ping.push(T_PING);
            self.ping_nonce = self.ping_nonce.wrapping_add(1);
            ping.extend_from_slice(&self.ping_nonce.to_be_bytes());
            ping.extend_from_slice(&self.ms(now).to_be_bytes());
            self.control.push_back(ping);
            self.next_ping = now.checked_add(PING_EVERY).unwrap_or(now);
        }
        if !self.parity.is_empty()
            && now >= self.last_data_at.checked_add(self.tail_delay()).unwrap_or(self.last_data_at)
        {
            self.close_group();
        }
        if self.missing.is_empty() || self.next_missing_ask.is_none_or(|at| now < at) {
            return;
        }
        let reask = self.rtt().mul_f64(1.5);
        let mut due: Vec<u32> = Vec::new();
        let mut next_ask: Option<Instant> = None;
        self.missing.retain(|&seq, m| {
            if now < m.next_ask {
                next_ask = Some(next_ask.map_or(m.next_ask, |cur| cur.min(m.next_ask)));
                return true;
            }
            if m.asks >= MAX_ASKS {
                return false;
            }
            m.asks = m.asks.saturating_add(1);
            m.next_ask = now.checked_add(reask).unwrap_or(now);
            next_ask = Some(next_ask.map_or(m.next_ask, |cur| cur.min(m.next_ask)));
            due.push(seq);
            true
        });
        self.next_missing_ask = next_ask;
        if due.is_empty() {
            return;
        }
        due.sort_unstable_by_key(|&s| s.wrapping_sub(self.highest.unwrap_or(0)));
        let mut i = 0usize;
        while let Some(&base) = due.get(i) {
            let mut bitmap = 0_u64;
            while let Some(&s) = due.get(i) {
                let off = s.wrapping_sub(base);
                if off >= 64 {
                    break;
                }
                bitmap |= 1 << off;
                i = i.saturating_add(1);
            }
            let mut nack = self.sent.take_buf(20);
            nack.push(MAGIC);
            nack.push(T_NACK);
            nack.extend_from_slice(&base.to_be_bytes());
            nack.extend_from_slice(&bitmap.to_be_bytes());
            nack.extend_from_slice(&self.highest.unwrap_or(0).to_be_bytes());
            nack.extend_from_slice(&self.loss_permille().to_be_bytes());
            self.control.push_back(nack);
            self.stats.nacks_sent = self.stats.nacks_sent.saturating_add(1);
        }
    }

    fn build_next_data(&mut self, now: Instant) -> Option<&[u8]> {
        if self.queue_bytes.iter().all(|&b| b == 0) {
            return None;
        }
        let seq = self.next_seq;
        let mut out = self.sent.take_buf(MTU + 16);
        out.push(MAGIC);
        out.push(T_DATA);
        out.extend_from_slice(&seq.to_be_bytes());
        let mut tags = Vec::new();
        let mut untagged = false;
        let mut count = 0_u64;
        for class in ORDER {
            let idx = usize::from(class);
            let (Some(queue), Some(qb)) = (self.queues.get_mut(idx), self.queue_bytes.get_mut(idx))
            else {
                continue;
            };
            while let Some(front) = queue.front() {
                if count > 0 && out.len().saturating_add(front.wire_len()) > MTU {
                    break;
                }
                let Some(r) = queue.pop_front() else { break };
                *qb = qb.saturating_sub(r.wire_len());
                r.encode_into(&mut out);
                match (r.class, r.tag) {
                    (1, Some(tag)) => tags.push(tag),
                    _ => untagged = true,
                }
                count = count.saturating_add(1);
            }
            if count > 0 && queue.front().is_some() {
                break;
            }
        }
        self.next_seq = seq.wrapping_add(1);
        self.stats.sent = self.stats.sent.saturating_add(1);
        self.stats.coalesced = self.stats.coalesced.saturating_add(count.saturating_sub(1));
        self.last_data_at = now;
        let k = self.parity_k();
        if k == 0 {
            self.parity.clear();
        } else {
            self.parity.push(seq, &out);
            if self.parity.len() >= k {
                self.close_group();
            }
        }
        self.sent.push(seq, Sent { at: now, datagram: out, tags, untagged });
        self.sent.back_datagram()
    }

    /// The next datagram to send, if any.
    pub fn poll_transmit(&mut self, now: Instant) -> Option<Vec<u8>> {
        if let Some(c) = self.control.pop_front() {
            return Some(c);
        }
        self.expire(now);
        while let Some(seq) = self.resend.pop_front() {
            if let Some(sent) = self.sent.get(seq) {
                self.stats.resent = self.stats.resent.saturating_add(1);
                return Some(sent.datagram.clone());
            }
        }
        self.build_next_data(now).map(<[u8]>::to_vec)
    }

    /// Writes the next datagram to send into `dst`, reusing `dst`'s capacity to avoid
    /// per-datagram heap allocations in the relay loop.
    pub(crate) fn poll_transmit_into(&mut self, now: Instant, dst: &mut Vec<u8>) -> bool {
        if let Some(c) = self.control.pop_front() {
            dst.clear();
            dst.extend_from_slice(&c);
            self.sent.recycle_buf(c);
            return true;
        }
        self.expire(now);
        while let Some(seq) = self.resend.pop_front() {
            if let Some(sent) = self.sent.get(seq) {
                self.stats.resent = self.stats.resent.saturating_add(1);
                dst.clear();
                dst.extend_from_slice(&sent.datagram);
                return true;
            }
        }
        let Some(wire) = self.build_next_data(now) else { return false };
        dst.clear();
        dst.extend_from_slice(wire);
        true
    }

    pub fn stats(&self) -> LegStats {
        LegStats {
            rtt_ms: self.srtt.map(|r| (r * 10.0).round() / 10.0),
            loss_permille: self.loss_permille(),
            queued_bytes: self.queue_bytes.iter().sum(),
            ..self.stats.clone()
        }
    }

    #[cfg(test)]
    pub(crate) fn latest_len(&self) -> usize {
        self.latest.len()
    }
}

/// Serial-number order (RFC 1982) on u32 sequence numbers.
pub fn seq_lt(a: u32, b: u32) -> bool {
    a != b && b.wrapping_sub(a) < 1 << 31
}

#[cfg(test)]
#[path = "leg_tests.rs"]
mod tests;
