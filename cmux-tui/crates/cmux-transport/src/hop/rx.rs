//! A leg's receive side: the duplicate window, the gaps it NACKs, the loss
//! it measures and the DATA it keeps for parity recovery.

use std::collections::{BTreeMap, VecDeque};
use std::time::{Duration, Instant};

use super::xor_into;

/// Duplicates are dropped within this many sequence numbers of the highest.
pub(crate) const WINDOW: u64 = 1024;
/// DATA kept for parity recovery, in sequence numbers behind the highest.
pub(crate) const RAW_KEEP: u64 = 128;
/// Power-of-two ring capacity strictly exceeding `RAW_KEEP + 1` (129 live slots).
const RAW_SLOTS: usize = 256;
const RAW_MASK: u64 = (RAW_SLOTS - 1) as u64;
/// Parity groups waiting for more DATA.
const MAX_PARITIES: usize = 64;
/// Loss is sampled over this many expected sequence numbers.
const LOSS_SAMPLE: u64 = 100;
/// After a PARITY, the receiver keeps DATA for recovery this long.
const PARITY_INTEREST: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Seen {
    Fresh,
    Duplicate,
    TooOld,
}

pub(crate) struct Missing {
    pub(crate) next_at: Instant,
    pub(crate) asks: u8,
    /// Counted as lost: still missing after the reorder guard, or recovered
    /// by parity.
    pub(crate) counted: bool,
}

pub(crate) struct PendingParity {
    pub(crate) first: u64,
    pub(crate) count: u8,
    pub(crate) len_xor: u16,
    pub(crate) xor: Vec<u8>,
}

struct RawSlot {
    seq: u64,
    valid: bool,
    data: Vec<u8>,
}

/// O(1) sliding raw-datagram store covering `[floor, highest]` with buffer
/// reuse and a cold map fallback for extreme out-of-order arrivals `< floor`.
pub(crate) struct RawStore {
    slots: Vec<RawSlot>,
    floor: u64,
    cold: BTreeMap<u64, Vec<u8>>,
}

impl RawStore {
    fn new() -> Self {
        Self { slots: Vec::new(), floor: 0, cold: BTreeMap::new() }
    }

    fn init_floor(&mut self, floor: u64) {
        self.floor = floor;
    }

    fn insert(&mut self, seq: u64, datagram: &[u8]) {
        if seq >= self.floor && seq.saturating_sub(self.floor) < RAW_SLOTS as u64 {
            if self.slots.is_empty() {
                self.slots.reserve_exact(RAW_SLOTS);
                for _ in 0..RAW_SLOTS {
                    self.slots.push(RawSlot { seq: 0, valid: false, data: Vec::new() });
                }
            }
            if let Some(slot) =
                self.slots.get_mut(usize::from(u8::try_from(seq & RAW_MASK).unwrap_or(0)))
            {
                slot.data.clear();
                slot.data.extend_from_slice(datagram);
                slot.seq = seq;
                slot.valid = true;
            }
        } else {
            self.cold.insert(seq, datagram.to_vec());
        }
    }

    fn get(&self, seq: u64) -> Option<&[u8]> {
        if seq >= self.floor && seq.saturating_sub(self.floor) < RAW_SLOTS as u64 {
            self.slots
                .get(usize::from(u8::try_from(seq & RAW_MASK).unwrap_or(0)))
                .filter(|slot| slot.valid && slot.seq == seq)
                .map(|slot| slot.data.as_slice())
        } else {
            self.cold.get(&seq).map(Vec::as_slice)
        }
    }

    fn prune(&mut self, new_floor: u64) {
        if new_floor <= self.floor {
            return;
        }
        if !self.slots.is_empty() {
            let advance = new_floor.saturating_sub(self.floor);
            if advance >= RAW_SLOTS as u64 {
                for slot in &mut self.slots {
                    slot.valid = false;
                }
            } else {
                for seq in self.floor..new_floor {
                    if let Some(slot) =
                        self.slots.get_mut(usize::from(u8::try_from(seq & RAW_MASK).unwrap_or(0)))
                        && slot.valid
                        && slot.seq == seq
                    {
                        slot.valid = false;
                    }
                }
            }
        }
        if !self.cold.is_empty() {
            while self.cold.first_key_value().is_some_and(|(&k, _)| k < new_floor) {
                self.cold.pop_first();
            }
        }
        self.floor = new_floor;
    }
}

pub(crate) struct Rx {
    /// Highest extended sequence number seen.
    pub(crate) highest: Option<u64>,
    bits: [u64; (WINDOW / 64) as usize],
    pub(crate) missing: BTreeMap<u64, Missing>,
    raw: RawStore,
    pub(crate) parities: VecDeque<PendingParity>,
    parity_seen_at: Option<Instant>,
    expected: u64,
    lost: u64,
    pub(crate) loss_permille: u16,
}

impl Rx {
    pub(crate) fn new() -> Self {
        Self {
            highest: None,
            bits: [0; (WINDOW / 64) as usize],
            missing: BTreeMap::new(),
            raw: RawStore::new(),
            parities: VecDeque::new(),
            parity_seen_at: None,
            expected: 0,
            lost: 0,
            loss_permille: 0,
        }
    }

    /// Extends a wire sequence number to 64 bits around the highest seen.
    /// The first one seen lands at `2^32 + seq`, so earlier ones still fit.
    pub(crate) fn extend(&self, seq: u32) -> Option<u64> {
        match self.highest {
            None => Some((1u64 << 32).saturating_add(u64::from(seq))),
            Some(highest) => {
                let [b0, b1, b2, b3, ..] = highest.to_le_bytes();
                let delta =
                    i64::from(seq.wrapping_sub(u32::from_le_bytes([b0, b1, b2, b3])) as i32);
                u64::try_from(i64::try_from(highest).ok()?.checked_add(delta)?).ok()
            }
        }
    }

    #[inline]
    fn bit(&self, seq: u64) -> bool {
        let slot = usize::from(u16::try_from(seq & (WINDOW - 1)).unwrap_or(0));
        self.bits.get(slot >> 6).is_some_and(|word| word & (1u64 << (slot & 63)) != 0)
    }

    #[inline]
    fn set_bit(&mut self, seq: u64, on: bool) {
        let slot = usize::from(u16::try_from(seq & (WINDOW - 1)).unwrap_or(0));
        if let Some(word) = self.bits.get_mut(slot >> 6) {
            let mask = 1u64 << (slot & 63);
            if on {
                *word |= mask;
            } else {
                *word &= !mask;
            }
        }
    }

    /// Whether `seq` was received (within the window).
    pub(crate) fn received(&self, seq: u64) -> bool {
        match self.highest {
            Some(highest) if seq <= highest => {
                highest.saturating_sub(seq) < WINDOW && self.bit(seq)
            }
            _ => false,
        }
    }

    /// Records the arrival of `seq`; marks the gap it opens as missing, to
    /// be NACKed after `guard`.
    pub(crate) fn arrive(&mut self, seq: u64, now: Instant, guard: Duration) -> Seen {
        let Some(highest) = self.highest else {
            self.highest = Some(seq);
            self.raw.init_floor(seq.saturating_sub(RAW_KEEP));
            self.set_bit(seq, true);
            self.expected = self.expected.saturating_add(1);
            return Seen::Fresh;
        };
        if seq > highest {
            let gap = seq.saturating_sub(highest);
            if gap > 1 {
                let next_at = now.checked_add(guard).unwrap_or(now);
                let start = highest.saturating_add(1).saturating_add(gap.saturating_sub(WINDOW));
                if gap >= WINDOW {
                    self.bits = [0; (WINDOW / 64) as usize];
                    for skipped in start..seq {
                        self.missing.insert(skipped, Missing { next_at, asks: 0, counted: false });
                    }
                } else {
                    for skipped in start..seq {
                        self.set_bit(skipped, false);
                        self.missing.insert(skipped, Missing { next_at, asks: 0, counted: false });
                    }
                }
            }
            self.set_bit(seq, true);
            self.highest = Some(seq);
            self.note_expected(gap);
            if !self.missing.is_empty() {
                let floor = seq.saturating_sub(WINDOW);
                while self.missing.first_key_value().is_some_and(|(&k, _)| k < floor) {
                    self.missing.pop_first();
                }
            }
            let parity_floor = seq.saturating_sub(RAW_KEEP);
            self.raw.prune(parity_floor);
            if !self.parities.is_empty() {
                self.parities.retain(|p| p.first.saturating_add(u64::from(p.count)) > parity_floor);
            }
            return Seen::Fresh;
        }
        if highest.saturating_sub(seq) >= WINDOW {
            return Seen::TooOld;
        }
        if self.bit(seq) {
            return Seen::Duplicate;
        }
        self.set_bit(seq, true);
        Seen::Fresh
    }

    pub(crate) fn wants_raw(&self, now: Instant) -> bool {
        // The sender adds parity once this side reports loss, so keep DATA
        // from then on, and for a while after the last PARITY seen.
        self.loss_permille > 0
            || self
                .parity_seen_at
                .is_some_and(|at| now.saturating_duration_since(at) < PARITY_INTEREST)
    }

    pub(crate) fn keep_raw(&mut self, seq: u64, datagram: &[u8]) {
        self.raw.insert(seq, datagram);
    }

    pub(crate) fn add_parity(&mut self, parity: PendingParity, now: Instant) {
        self.parity_seen_at = Some(now);
        if self.parities.len() >= MAX_PARITIES {
            self.parities.pop_front();
        }
        self.parities.push_back(parity);
    }

    fn note_expected(&mut self, count: u64) {
        self.expected = self.expected.saturating_add(count);
        if self.expected >= LOSS_SAMPLE {
            let sample = u16::try_from(
                self.lost
                    .min(self.expected)
                    .saturating_mul(1000)
                    .checked_div(self.expected)
                    .unwrap_or(0),
            )
            .unwrap_or(1000);
            self.loss_permille = if self.loss_permille == 0 && self.lost > 0 {
                sample
            } else {
                let ewma = u32::from(self.loss_permille)
                    .saturating_mul(3)
                    .saturating_add(u32::from(sample))
                    >> 2;
                u16::try_from(ewma).unwrap_or(1000)
            };
            self.expected = 0;
            self.lost = 0;
        }
    }

    pub(crate) fn note_lost(&mut self) {
        self.lost = self.lost.saturating_add(1);
    }

    pub(crate) fn note_lost_n(&mut self, count: u64) {
        self.lost = self.lost.saturating_add(count);
    }

    /// Tries every pending parity; returns the recovered DATA datagram of
    /// the first group that is missing exactly one, with its sequence
    /// number. Groups fully received or unrecoverable are dropped.
    pub(crate) fn recover_one(&mut self) -> Option<(u64, Vec<u8>)> {
        let mut index = 0;
        while index < self.parities.len() {
            let Some(parity) = self.parities.get(index) else { break };
            match self.check_parity(parity) {
                ParityCheck::Waiting => index = index.saturating_add(1),
                ParityCheck::Done => {
                    self.parities.remove(index);
                }
                ParityCheck::Recoverable { lost, len } => {
                    let Some(parity) = self.parities.remove(index) else { break };
                    let mut buf = parity.xor;
                    let end = parity.first.saturating_add(u64::from(parity.count));
                    for seq in parity.first..end {
                        if seq == lost {
                            continue;
                        }
                        if let Some(raw) = self.raw.get(seq) {
                            xor_into(&mut buf, raw);
                        }
                    }
                    buf.truncate(len);
                    return Some((lost, buf));
                }
            }
        }
        None
    }

    fn check_parity(&self, parity: &PendingParity) -> ParityCheck {
        let end = parity.first.saturating_add(u64::from(parity.count));
        let mut lost = None;
        for seq in parity.first..end {
            if !self.received(seq) {
                if lost.is_some() {
                    return ParityCheck::Waiting;
                }
                lost = Some(seq);
            }
        }
        let Some(lost) = lost else { return ParityCheck::Done };
        let xor_len = parity.xor.len();
        let mut len = usize::from(parity.len_xor);
        for seq in parity.first..end {
            if seq == lost {
                continue;
            }
            let Some(raw) = self.raw.get(seq) else { return ParityCheck::Done };
            if raw.len() > xor_len {
                return ParityCheck::Done;
            }
            len ^= raw.len();
        }
        if len == 0 || len > xor_len {
            return ParityCheck::Done;
        }
        ParityCheck::Recoverable { lost, len }
    }
}

enum ParityCheck {
    Waiting,
    Done,
    Recoverable { lost: u64, len: usize },
}
