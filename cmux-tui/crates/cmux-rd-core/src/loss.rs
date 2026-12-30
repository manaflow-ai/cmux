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

use crate::seq_map::SeqMap;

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

#[derive(Debug)]
struct Sent {
    settle_due_us: u64,
    seq: u16,
    has_due: bool,
    arrived: bool,
    repaired: bool,
    /// Receipts of this sequence; an original and its copy are two.
    receipts: u8,
    /// Copies sent by `on_resent`.
    resends: u8,
    /// Never sent after all (`forget`): settles as neither received nor lost.
    retired: bool,
}

#[derive(Debug)]
pub struct LossMeter {
    order: VecDeque<Sent>,
    ordinals: SeqMap<u64>,
    /// True while `order[i].seq == first_seq.wrapping_add(i as u16)` for every entry in `order`,
    /// enabling O(1) direct indexing without `SeqMap` hashing or deletion.
    contiguous: bool,
    first_seq: u16,
    next_ordinal: u64,
    exposed_through: Option<u64>,
    sample_started_us: Option<u64>,
    sample_received: u64,
    sample_lost: u64,
}

impl Default for LossMeter {
    fn default() -> Self {
        Self {
            order: VecDeque::new(),
            ordinals: SeqMap::new(),
            contiguous: true,
            first_seq: 0,
            next_ordinal: 0,
            exposed_through: None,
            sample_started_us: None,
            sample_received: 0,
            sample_lost: 0,
        }
    }
}

impl LossMeter {
    /// A path change discards both pending old-path receipts and their sample.
    pub fn reset_congestion_window(&mut self) {
        self.order.clear();
        self.ordinals.clear();
        self.contiguous = true;
        self.first_seq = 0;
        self.exposed_through = None;
        self.sample_started_us = None;
        self.sample_received = 0;
        self.sample_lost = 0;
    }

    /// Materializes `self.ordinals` on the rare transition from contiguous to arbitrary sequences.
    #[cold]
    fn materialize_ordinals(&mut self) {
        let first_ordinal = self.next_ordinal.saturating_sub(self.order.len() as u64);
        self.ordinals.clear();
        for (i, packet) in self.order.iter().enumerate() {
            if !packet.retired {
                self.ordinals.insert(packet.seq, first_ordinal.saturating_add(i as u64));
            }
        }
        self.contiguous = false;
    }

    pub fn on_sent(&mut self, seq: u16) {
        if self.order.is_empty() {
            self.contiguous = true;
            self.first_seq = seq;
            self.ordinals.clear();
        } else if self.contiguous {
            let expected =
                self.first_seq.wrapping_add(u16::try_from(self.order.len()).unwrap_or(0));
            if seq != expected {
                self.materialize_ordinals();
                self.ordinals.insert(seq, self.next_ordinal);
            }
        } else {
            self.ordinals.insert(seq, self.next_ordinal);
        }
        self.next_ordinal = self.next_ordinal.saturating_add(1);
        self.order.push_back(Sent {
            settle_due_us: 0,
            seq,
            has_due: false,
            arrived: false,
            repaired: false,
            receipts: 0,
            resends: 0,
            retired: false,
        });
        while self.order.len() > MAX_TRACKED {
            self.pop_front(); // Eviction is unknown evidence, not network loss.
        }
    }

    #[inline(always)]
    fn lookup_index(&self, seq: u16, first_ordinal: u64) -> Option<(usize, u64)> {
        if self.contiguous {
            let idx = usize::from(seq.wrapping_sub(self.first_seq));
            let packet = self.order.get(idx)?;
            if packet.retired {
                return None;
            }
            Some((idx, first_ordinal.saturating_add(idx as u64)))
        } else {
            let &ordinal = self.ordinals.get(seq)?;
            let idx = ordinal.checked_sub(first_ordinal).and_then(|d| usize::try_from(d).ok())?;
            Some((idx, ordinal))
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
        let first_ordinal = self.next_ordinal.saturating_sub(self.order.len() as u64);
        let Some((idx, _)) = self.lookup_index(seq, first_ordinal) else { return };
        if let Some(packet) = self.order.get_mut(idx) {
            packet.resends = packet.resends.saturating_add(1);
            if !packet.arrived {
                packet.repaired = true;
                let wait =
                    rtt_us.unwrap_or(0).saturating_add(REPAIR_FEEDBACK_US).min(MAX_REPAIR_WAIT_US);
                let due = now_us.saturating_add(wait);
                packet.settle_due_us =
                    if packet.has_due { packet.settle_due_us.max(due) } else { due };
                packet.has_due = true;
            }
        }
    }

    /// A datagram recorded by `on_sent` was dropped before it left (a pacer
    /// queue emptied after an outage, D12): its missing receipt is not loss.
    pub fn forget(&mut self, seq: u16) {
        let first_ordinal = self.next_ordinal.saturating_sub(self.order.len() as u64);
        let idx = if self.contiguous {
            usize::from(seq.wrapping_sub(self.first_seq))
        } else {
            let Some(ordinal) = self.ordinals.remove(seq) else { return };
            let Some(i) = ordinal.checked_sub(first_ordinal).and_then(|d| usize::try_from(d).ok())
            else {
                return;
            };
            i
        };
        if let Some(packet) = self.order.get_mut(idx) {
            packet.retired = true;
        }
    }

    fn pop_front(&mut self) -> Option<Sent> {
        let ordinal = self.next_ordinal.saturating_sub(self.order.len() as u64);
        let packet = self.order.pop_front()?;
        if self.contiguous {
            self.first_seq = self.first_seq.wrapping_add(1);
        } else {
            self.ordinals.remove_if_eq(packet.seq, ordinal);
            if self.order.is_empty() {
                self.contiguous = true;
                self.ordinals.clear();
            }
        }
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
        let first_ordinal = self.next_ordinal.saturating_sub(self.order.len() as u64);
        let mut newest = self.exposed_through;
        if self.contiguous {
            let first_seq = self.first_seq;
            for seq in seqs {
                let idx = usize::from(seq.wrapping_sub(first_seq));
                let Some(packet) = self.order.get_mut(idx) else { continue };
                if packet.retired {
                    continue;
                }
                packet.arrived = true;
                packet.receipts = packet.receipts.saturating_add(1);
                if packet.repaired && packet.receipts > packet.resends {
                    packet.repaired = false;
                }
                let ordinal = first_ordinal.saturating_add(idx as u64);
                newest = Some(newest.map_or(ordinal, |last| last.max(ordinal)));
            }
        } else {
            for seq in seqs {
                let Some(&ordinal) = self.ordinals.get(seq) else { continue };
                let Some(idx) =
                    ordinal.checked_sub(first_ordinal).and_then(|d| usize::try_from(d).ok())
                else {
                    continue;
                };
                let Some(packet) = self.order.get_mut(idx) else {
                    continue;
                };
                packet.arrived = true;
                packet.receipts = packet.receipts.saturating_add(1);
                if packet.repaired && packet.receipts > packet.resends {
                    packet.repaired = false; // the original arrived too: the repair was spurious
                }
                newest = Some(newest.map_or(ordinal, |last| last.max(ordinal)));
            }
        }
        if let Some(newest) = newest {
            let first_unexposed = self
                .exposed_through
                .map_or(first_ordinal, |last| last.saturating_add(1))
                .max(first_ordinal);
            if newest >= first_unexposed {
                let offset = usize::try_from(first_unexposed.saturating_sub(first_ordinal))
                    .unwrap_or(self.order.len());
                let count =
                    usize::try_from(newest.saturating_sub(first_unexposed).saturating_add(1))
                        .unwrap_or(0);
                let end = offset.saturating_add(count).min(self.order.len());
                if offset < end {
                    let due = now_us.saturating_add(REORDER_GRACE_US);
                    for packet in self.order.range_mut(offset..end) {
                        packet.settle_due_us = due;
                        packet.has_due = true;
                    }
                }
                self.exposed_through = Some(newest);
            }
        }
        let (mut received, mut lost, mut repaired) = (0u64, 0u64, 0u64);
        while self.order.front().is_some_and(|p| p.has_due && now_us >= p.settle_due_us) {
            let Some(packet) = self.pop_front() else { break };
            if packet.retired {
                continue;
            }
            match (packet.arrived, packet.repaired) {
                (true, false) => received = received.saturating_add(1),
                (true, true) => repaired = repaired.saturating_add(1),
                (false, _) => lost = lost.saturating_add(1),
            }
        }
        // Congestion: a repaired packet was delivered.
        self.sample_received =
            self.sample_received.saturating_add(received.saturating_add(repaired));
        self.sample_lost = self.sample_lost.saturating_add(lost);
        // Path loss: a repaired packet was lost first.
        let path_lost = lost.saturating_add(repaired);
        let total = received.saturating_add(path_lost);
        (total > 0).then(|| path_lost as f64 / total as f64)
    }
}

#[cfg(test)]
#[path = "loss_tests.rs"]
mod tests;
