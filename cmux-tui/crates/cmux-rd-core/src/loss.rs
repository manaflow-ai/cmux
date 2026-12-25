//! Packet-weighted transport loss with bounded tolerance for reordered feedback.
//! A later receipt exposes a possible gap, but does not prove that gap is lost.
//!
//! Two readings settle from the same receipts. Path loss counts a packet the
//! viewer NACKed and the host repaired as lost, because the repair reuses its
//! transport sequence and is reported as an arrival; it is what the stats show
//! and what sizes FEC. Congestion loss counts only packets never reported:
//! a repaired random loss is not a sign of a full queue.
//!
//! A repair the path did not need is not loss. Reordering longer than the
//! viewer's NACK grace makes it ask for shards that are only late; the late
//! original and the copy then both arrive and both are reported under the
//! same sequence. More receipts than sends is the duplicate (DSACK, RFC 2883
//! and RFC 3708) that undoes the repair, so path loss and the FEC it sizes
//! track what the path dropped, not how much it reorders.

use std::collections::VecDeque;

const MAX_TRACKED: usize = 8192;
// Feedback is emitted every 50 ms. Allow that cadence plus up to 25 ms of
// packet spread on each leg before settling a gap. This is independent of
// the shorter receiver-side NACK grace: requesting repair is not proof of loss.
const REORDER_GRACE_US: u64 = 100_000;
// A repaired packet waits for its copy's receipt (a round trip plus the
// feedback cadence) before it settles, so a late original reported first is
// not settled as repaired before the duplicate that proves it arrived.
const REPAIR_FEEDBACK_US: u64 = 60_000;
const MAX_REPAIR_WAIT_US: u64 = 400_000;

/// Compact open-addressed `u16 -> u64` table with Fibonacci hashing and backward-shift
/// deletion (zero SipHash, zero tombstones). Stores `ordinal + 1` so `0` marks an empty slot.
#[derive(Debug, Default)]
struct OrdinalMap {
    keys: Vec<u16>,
    vals: Vec<u64>,
    len: usize,
    shift: u32,
}

impl OrdinalMap {
    #[inline]
    fn slot_for(&self, seq: u16) -> usize {
        let mask = self.vals.len().saturating_sub(1);
        ((usize::from(seq).wrapping_mul(0x9e37_79b9)) >> self.shift) & mask
    }

    #[cfg(test)]
    fn is_empty(&self) -> bool {
        self.len == 0
    }

    #[cfg(test)]
    fn len(&self) -> usize {
        self.len
    }

    fn clear(&mut self) {
        if self.len > 0 {
            self.vals.fill(0);
            self.len = 0;
        }
    }

    fn grow(&mut self, new_cap: usize) {
        let new_cap = new_cap.max(64).next_power_of_two();
        let new_bits = new_cap.trailing_zeros();
        let old_keys = std::mem::replace(&mut self.keys, vec![0u16; new_cap]);
        let old_vals = std::mem::replace(&mut self.vals, vec![0u64; new_cap]);
        self.shift = 32u32.saturating_sub(new_bits);
        self.len = 0;
        for (k, v) in old_keys.into_iter().zip(old_vals) {
            if v != 0 {
                self.insert_raw(k, v);
            }
        }
    }

    fn insert_raw(&mut self, seq: u16, encoded: u64) {
        let mask = self.vals.len().saturating_sub(1);
        let mut idx = self.slot_for(seq);
        loop {
            let v = self.vals.get(idx).copied().unwrap_or(0);
            if v == 0 {
                if let Some(ks) = self.keys.get_mut(idx) {
                    *ks = seq;
                }
                if let Some(vs) = self.vals.get_mut(idx) {
                    *vs = encoded;
                }
                self.len += 1;
                return;
            }
            if self.keys.get(idx).copied() == Some(seq) {
                if let Some(vs) = self.vals.get_mut(idx) {
                    *vs = encoded;
                }
                return;
            }
            idx = (idx + 1) & mask;
        }
    }

    fn insert(&mut self, seq: u16, ordinal: u64) {
        let cap = self.vals.len();
        if cap == 0 || (self.len + 1) * 2 > cap {
            self.grow(cap.saturating_mul(2).max(64));
        }
        self.insert_raw(seq, ordinal.wrapping_add(1));
    }

    #[inline]
    fn get(&self, seq: u16) -> Option<u64> {
        let cap = self.vals.len();
        if cap == 0 {
            return None;
        }
        let mask = cap - 1;
        let mut idx = self.slot_for(seq);
        loop {
            let v = self.vals.get(idx).copied().unwrap_or(0);
            if v == 0 {
                return None;
            }
            if self.keys.get(idx).copied() == Some(seq) {
                return Some(v.wrapping_sub(1));
            }
            idx = (idx + 1) & mask;
        }
    }

    fn delete_at(&mut self, mut hole: usize) {
        let mask = self.vals.len().saturating_sub(1);
        self.len = self.len.saturating_sub(1);
        let mut cur = (hole + 1) & mask;
        loop {
            let cv = self.vals.get(cur).copied().unwrap_or(0);
            if cv == 0 {
                if let Some(vs) = self.vals.get_mut(hole) {
                    *vs = 0;
                }
                break;
            }
            let ck = self.keys.get(cur).copied().unwrap_or(0);
            let home = self.slot_for(ck);
            if (hole.wrapping_sub(home) & mask) < (cur.wrapping_sub(home) & mask) {
                if let Some(ks) = self.keys.get_mut(hole) {
                    *ks = ck;
                }
                if let Some(vs) = self.vals.get_mut(hole) {
                    *vs = cv;
                }
                hole = cur;
            }
            cur = (cur + 1) & mask;
        }
    }

    fn remove(&mut self, seq: u16) -> Option<u64> {
        let cap = self.vals.len();
        if cap == 0 {
            return None;
        }
        let mask = cap - 1;
        let mut idx = self.slot_for(seq);
        loop {
            let v = self.vals.get(idx).copied().unwrap_or(0);
            if v == 0 {
                return None;
            }
            if self.keys.get(idx).copied() == Some(seq) {
                self.delete_at(idx);
                return Some(v.wrapping_sub(1));
            }
            idx = (idx + 1) & mask;
        }
    }

    fn remove_if_eq(&mut self, seq: u16, expected_ordinal: u64) {
        let cap = self.vals.len();
        if cap == 0 {
            return;
        }
        let expected = expected_ordinal.wrapping_add(1);
        let mask = cap - 1;
        let mut idx = self.slot_for(seq);
        loop {
            let v = self.vals.get(idx).copied().unwrap_or(0);
            if v == 0 {
                return;
            }
            if self.keys.get(idx).copied() == Some(seq) {
                if v == expected {
                    self.delete_at(idx);
                }
                return;
            }
            idx = (idx + 1) & mask;
        }
    }
}

#[derive(Debug)]
struct Sent {
    seq: u16,
    arrived: bool,
    repaired: bool,
    /// Receipts of this sequence; an original and its copy are two.
    receipts: u8,
    /// Copies sent by `on_resent`.
    resends: u8,
    /// Never sent after all (`forget`): settles as neither received nor lost.
    retired: bool,
    settle_due_us: Option<u64>,
}

#[derive(Debug, Default)]
pub struct LossMeter {
    order: VecDeque<Sent>,
    ordinals: OrdinalMap,
    next_ordinal: u64,
    exposed_through: Option<u64>,
    sample_started_us: Option<u64>,
    sample_received: u64,
    sample_lost: u64,
}

impl LossMeter {
    /// A path change discards both pending old-path receipts and their sample.
    pub fn reset_congestion_window(&mut self) {
        self.order.clear();
        self.ordinals.clear();
        self.exposed_through = None;
        self.sample_started_us = None;
        self.sample_received = 0;
        self.sample_lost = 0;
    }

    pub fn on_sent(&mut self, seq: u16) {
        self.ordinals.insert(seq, self.next_ordinal);
        self.next_ordinal += 1;
        self.order.push_back(Sent {
            seq,
            arrived: false,
            repaired: false,
            receipts: 0,
            resends: 0,
            retired: false,
            settle_due_us: None,
        });
        while self.order.len() > MAX_TRACKED {
            self.pop_front(); // Eviction is unknown evidence, not network loss.
        }
    }

    /// The viewer NACKed this datagram (missing past its NACK grace) and the host
    /// resent the same bytes. Unless a receipt came first, the original was lost
    /// on the path, even though the copy is reported under the same sequence.
    /// Without this a 1 % link drop that NACK repairs reads as 0 % loss.
    /// Tail probes are speculative resends and must not call this.
    /// `rtt_us` is the host's round-trip estimate: the packet settles no
    /// sooner than the copy's receipt can come back, so a late original's
    /// duplicate can still undo the repair.
    pub fn on_resent(&mut self, seq: u16, now_us: u64, rtt_us: Option<u64>) {
        let first_ordinal = self.next_ordinal - self.order.len() as u64;
        let Some(ordinal) = self.ordinals.get(seq) else { return };
        if let Some(packet) = self.order.get_mut((ordinal - first_ordinal) as usize) {
            packet.resends = packet.resends.saturating_add(1);
            if !packet.arrived {
                packet.repaired = true;
                let wait =
                    rtt_us.unwrap_or(0).saturating_add(REPAIR_FEEDBACK_US).min(MAX_REPAIR_WAIT_US);
                let due = now_us.saturating_add(wait);
                packet.settle_due_us = Some(packet.settle_due_us.map_or(due, |d| d.max(due)));
            }
        }
    }

    /// A datagram recorded by `on_sent` was dropped before it left (a pacer
    /// queue emptied after an outage, D12): its missing receipt is not loss.
    pub fn forget(&mut self, seq: u16) {
        let first_ordinal = self.next_ordinal - self.order.len() as u64;
        let Some(ordinal) = self.ordinals.remove(seq) else { return };
        if let Some(packet) = self.order.get_mut((ordinal - first_ordinal) as usize) {
            packet.retired = true;
        }
    }

    fn pop_front(&mut self) -> Option<Sent> {
        let ordinal = self.next_ordinal - self.order.len() as u64;
        let packet = self.order.pop_front()?;
        self.ordinals.remove_if_eq(packet.seq, ordinal);
        Some(packet)
    }

    /// Consume a packet-weighted observation window at most once per 500 ms,
    /// after at least 20 packets settle. Settlement itself happens only in
    /// `on_arrivals`, so FEC and congestion observe the same receipts; this
    /// window leaves out repaired packets (see the module comment).
    pub fn take_congestion_loss(&mut self, now_us: u64) -> Option<f64> {
        let total = self.sample_received.saturating_add(self.sample_lost);
        if total == 0 {
            return None;
        }
        let started = self.sample_started_us.get_or_insert(now_us);
        if now_us.saturating_sub(*started) < 500_000 || total < 20 {
            return None;
        }
        let loss = self.sample_lost as f64 / total as f64;
        self.sample_started_us = None;
        self.sample_received = 0;
        self.sample_lost = 0;
        Some(loss)
    }

    /// Record all known receipts before settling expired gaps. Each exposed
    /// packet gets one fixed deadline; continuing traffic cannot extend it.
    /// Empty feedback can settle old gaps but cannot expose an unseen tail.
    /// Work is amortized O(sent packets + receipts), with bounded storage.
    pub fn on_arrivals(&mut self, seqs: impl IntoIterator<Item = u16>, now_us: u64) -> Option<f64> {
        let first_ordinal = self.next_ordinal - self.order.len() as u64;
        let mut newest = self.exposed_through;
        for seq in seqs {
            let Some(ordinal) = self.ordinals.get(seq) else { continue };
            let Some(packet) = self.order.get_mut((ordinal - first_ordinal) as usize) else {
                continue;
            };
            packet.arrived = true;
            packet.receipts = packet.receipts.saturating_add(1);
            if packet.repaired && packet.receipts > packet.resends {
                packet.repaired = false; // the original arrived too: the repair was spurious
            }
            newest = Some(newest.map_or(ordinal, |last| last.max(ordinal)));
        }
        if let Some(newest) = newest {
            let first_unexposed =
                self.exposed_through.map_or(first_ordinal, |last| last + 1).max(first_ordinal);
            if newest >= first_unexposed {
                let offset = (first_unexposed - first_ordinal) as usize;
                let end = offset + (newest - first_unexposed + 1) as usize;
                let due = Some(now_us.saturating_add(REORDER_GRACE_US));
                for packet in self.order.range_mut(offset..end) {
                    packet.settle_due_us = due;
                }
                self.exposed_through = Some(newest);
            }
        }
        let (mut received, mut lost, mut repaired) = (0u64, 0u64, 0u64);
        while self.order.front().is_some_and(|p| p.settle_due_us.is_some_and(|due| now_us >= due)) {
            let Some(packet) = self.pop_front() else { break };
            if packet.retired {
                continue;
            }
            match (packet.arrived, packet.repaired) {
                (true, false) => received += 1,
                (true, true) => repaired += 1,
                (false, _) => lost += 1,
            }
        }
        // Congestion: a repaired packet was delivered.
        self.sample_received = self.sample_received.saturating_add(received + repaired);
        self.sample_lost = self.sample_lost.saturating_add(lost);
        // Path loss: a repaired packet was lost first.
        let path_lost = lost + repaired;
        let total = received + path_lost;
        (total > 0).then(|| path_lost as f64 / total as f64)
    }
}

#[cfg(test)]
#[path = "loss_tests.rs"]
mod tests;
