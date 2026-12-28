//! Per-stream state, compact frame history ring, flat sorted stream map, and upstream receiver.
//!
//! Replaces per-frame `BTreeMap` churn (`history`, `sent_at_us`, `departed_at_us`) and
//! `BTreeMap<u16, _>` lookups (bounded to `MAX_STREAMS = 16`) with cache-friendly
//! contiguous collections and in-place datagram buffer recycling.

use std::collections::VecDeque;

use cmux_rd_core::flow::{FlowAction, FrameGate, Rect};
use cmux_rd_core::profile::EncodeProfile;
use cmux_rd_core::reassembly::{CompleteFrame, Reassembler};
use cmux_rd_core::resolution::{Picture, ResolutionLadder};
use cmux_rd_proto::{
    Arrival, DatagramHeader, DatagramKind, Feedback, HEADER_LEN, MAX_ARRIVALS, MAX_DATAGRAM_VPC,
};

use crate::{
    EncodeRequest, HISTORY_FRAMES, IdrReason, MIN_POPUP_KBPS, POPUP_SHARE_PERCENT,
    TAIL_PROBE_MIN_US, TAIL_PROBE_US,
};

/// Upstream feedback interval while upstream media flows.
const UPSTREAM_FEEDBACK_US: u64 = 50_000;
/// How long an upstream frame may wait for missing shards.
const UPSTREAM_DEADLINE_US: u64 = 200_000;
/// How long before an upstream frame's gaps are NACKed.
const UPSTREAM_NACK_AFTER_US: u64 = 5_000;

/// Cap on retained capacity per recycled datagram buffer so oversized frames do not bloat RAM.
const MAX_RECYCLED_DGRAM_CAP: usize = MAX_DATAGRAM_VPC + 64;
/// Cap on retained outer `Vec<Vec<u8>>` capacity after a giant keyframe is evicted.
const MAX_RECYCLED_FRAME_SLOTS: usize = 64;

/// Compact sorted map keyed by `u16` stream id (bounded to `MAX_STREAMS = 16`).
///
/// Preserves `BTreeMap` ascending key iteration order with zero tree-node allocations
/// and single-comparison lookup for the common 1-stream session.
#[derive(Debug)]
pub(crate) struct StreamMap<V> {
    entries: Vec<(u16, V)>,
}

impl<V> Default for StreamMap<V> {
    fn default() -> Self {
        Self { entries: Vec::new() }
    }
}

impl<V> StreamMap<V> {
    #[inline]
    pub(crate) fn len(&self) -> usize {
        self.entries.len()
    }

    #[inline]
    pub(crate) fn contains_key(&self, key: &u16) -> bool {
        self.entries.iter().any(|(k, _)| k == key)
    }

    #[inline]
    pub(crate) fn get(&self, key: &u16) -> Option<&V> {
        self.entries.iter().find(|(k, _)| k == key).map(|(_, v)| v)
    }

    #[inline]
    pub(crate) fn get_mut(&mut self, key: &u16) -> Option<&mut V> {
        self.entries.iter_mut().find(|(k, _)| k == key).map(|(_, v)| v)
    }

    pub(crate) fn insert(&mut self, key: u16, value: V) -> Option<V> {
        match self.entries.binary_search_by_key(&key, |&(k, _)| k) {
            Ok(idx) => self.entries.get_mut(idx).map(|(_, v)| std::mem::replace(v, value)),
            Err(idx) => {
                self.entries.insert(idx, (key, value));
                None
            }
        }
    }

    pub(crate) fn remove(&mut self, key: &u16) -> Option<V> {
        let idx = self.entries.binary_search_by_key(key, |&(k, _)| k).ok()?;
        Some(self.entries.remove(idx).1)
    }

    #[inline]
    pub(crate) fn values(&self) -> impl Iterator<Item = &V> {
        self.entries.iter().map(|(_, v)| v)
    }

    #[inline]
    pub(crate) fn values_mut(&mut self) -> impl Iterator<Item = &mut V> {
        self.entries.iter_mut().map(|(_, v)| v)
    }

    #[inline]
    pub(crate) fn iter_mut(&mut self) -> impl Iterator<Item = (&u16, &mut V)> {
        self.entries.iter_mut().map(|(k, v)| (&*k, v))
    }
}

/// One retained frame in [`FrameHistory`]: its datagrams, first transport sequence, and timings.
#[derive(Debug)]
pub(crate) struct FrameRecord {
    pub(crate) frame: u32,
    pub(crate) first_transport_seq: u16,
    pub(crate) datagrams: Vec<Vec<u8>>,
    pub(crate) sent_at_us: Option<u64>,
    pub(crate) departed_at_us: Option<u64>,
}

/// Bounded ring of the last [`HISTORY_FRAMES`] encoded frames per stream.
///
/// Unifies NACK datagram storage, `sent_at_us`, and `departed_at_us` into one
/// `VecDeque` (eliminating 3 per-stream `BTreeMap`s) and recycles evicted
/// `Vec<Vec<u8>>` / inner `Vec<u8>` allocations in steady state.
#[derive(Debug, Default)]
pub(crate) struct FrameHistory {
    entries: VecDeque<FrameRecord>,
}

impl FrameHistory {
    /// Stores a newly encoded frame, recycling the evicted frame's datagram buffers when full.
    pub(crate) fn push_frame(
        &mut self,
        frame: u32,
        first_transport_seq: u16,
        src_datagrams: &[Vec<u8>],
        sent_at_us: u64,
    ) {
        // Fast path: strictly ascending frame id (every real session).
        if self.entries.back().is_none_or(|b| b.frame < frame) {
            let mut datagrams = if self.entries.len() >= HISTORY_FRAMES {
                self.entries.pop_front().map_or_else(Vec::new, |old| old.datagrams)
            } else {
                Vec::new()
            };
            copy_datagrams_reusing(&mut datagrams, src_datagrams);
            self.entries.push_back(FrameRecord {
                frame,
                first_transport_seq,
                datagrams,
                sent_at_us: Some(sent_at_us),
                departed_at_us: None,
            });
            return;
        }
        // Overwrite existing frame id in place if already present.
        if let Some(existing) = self.entries.iter_mut().rev().find(|r| r.frame == frame) {
            existing.first_transport_seq = first_transport_seq;
            copy_datagrams_reusing(&mut existing.datagrams, src_datagrams);
            existing.sent_at_us = Some(sent_at_us);
            existing.departed_at_us = None;
            return;
        }
        // Rare out-of-order insert: maintain ascending frame order and HISTORY_FRAMES bound.
        let mut datagrams = if self.entries.len() >= HISTORY_FRAMES {
            self.entries.pop_front().map_or_else(Vec::new, |old| old.datagrams)
        } else {
            Vec::new()
        };
        copy_datagrams_reusing(&mut datagrams, src_datagrams);
        let pos = self.entries.iter().position(|r| r.frame > frame).unwrap_or(self.entries.len());
        self.entries.insert(
            pos,
            FrameRecord {
                frame,
                first_transport_seq,
                datagrams,
                sent_at_us: Some(sent_at_us),
                departed_at_us: None,
            },
        );
    }

    #[inline]
    pub(crate) fn get(&self, frame: u32) -> Option<&FrameRecord> {
        // Reverse scan hits `last_frame` on iteration 0 for tail probes and fresh NACKs.
        self.entries.iter().rev().find(|r| r.frame == frame)
    }

    #[inline]
    pub(crate) fn record_departed(&mut self, frame: u32, now_us: u64) {
        if let Some(record) = self.entries.iter_mut().rev().find(|r| r.frame == frame)
            && record.departed_at_us.is_none()
        {
            record.departed_at_us = Some(now_us);
        }
    }

    #[inline]
    pub(crate) fn clear_departed(&mut self, frame: u32) {
        if let Some(record) = self.entries.iter_mut().rev().find(|r| r.frame == frame) {
            record.departed_at_us = None;
        }
    }

    /// Consumes cumulative ACK timing for `acked_frame`: returns `(sent_at_us, departed_at_us)`
    /// once per frame and clears timings for all `frame <= acked_frame` while keeping datagrams
    /// available for any lagging NACK until evicted.
    pub(crate) fn take_ack_timing(&mut self, acked_frame: u32) -> Option<(u64, Option<u64>)> {
        let mut found = None;
        for record in self.entries.iter_mut().rev() {
            if record.frame == acked_frame {
                if let Some(sent) = record.sent_at_us.take() {
                    let departed = record.departed_at_us.take();
                    found = Some((sent, departed));
                }
                break;
            }
            if record.frame < acked_frame {
                break;
            }
        }
        let timing = found?;
        for record in &mut self.entries {
            if record.frame <= acked_frame {
                record.sent_at_us = None;
                record.departed_at_us = None;
            } else {
                break;
            }
        }
        Some(timing)
    }

    pub(crate) fn remove(&mut self, frame: u32) {
        if let Some(idx) = self.entries.iter().position(|r| r.frame == frame) {
            self.entries.remove(idx);
        }
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.entries.len()
    }
}

fn copy_datagrams_reusing(dst: &mut Vec<Vec<u8>>, src: &[Vec<u8>]) {
    for (i, d) in src.iter().enumerate() {
        if let Some(slot) = dst.get_mut(i) {
            slot.clear();
            slot.extend_from_slice(d);
            if slot.capacity() > MAX_RECYCLED_DGRAM_CAP {
                slot.shrink_to(d.len().max(MAX_RECYCLED_DGRAM_CAP));
            }
        } else {
            dst.push(d.clone());
        }
    }
    dst.truncate(src.len());
    if dst.capacity() > MAX_RECYCLED_FRAME_SLOTS && src.len() <= MAX_RECYCLED_FRAME_SLOTS / 2 {
        dst.shrink_to(MAX_RECYCLED_FRAME_SLOTS);
    }
}

/// One upstream media stream (rd change C4): the host's receiver.
#[derive(Debug)]
pub(crate) struct Upstream {
    pub(crate) reassembler: Reassembler,
    arrivals: VecDeque<Arrival>,
    pub(crate) released_since_feedback: bool,
    last_feedback_us: Option<u64>,
}

impl Upstream {
    pub(crate) fn new() -> Self {
        Self {
            reassembler: Reassembler::with_nack_after(UPSTREAM_DEADLINE_US, UPSTREAM_NACK_AFTER_US),
            arrivals: VecDeque::new(),
            released_since_feedback: false,
            last_feedback_us: None,
        }
    }

    pub(crate) fn push(
        &mut self,
        header: &DatagramHeader,
        payload: &[u8],
        now_us: u64,
    ) -> Vec<CompleteFrame> {
        if self.arrivals.len() >= 8 * MAX_ARRIVALS {
            self.arrivals.pop_front();
        }
        self.arrivals
            .push_back(Arrival { transport_seq: header.transport_seq, arrival_us: now_us as u32 });
        let released = self.reassembler.push(header, payload, now_us);
        self.released_since_feedback |= !released.is_empty();
        released
    }

    fn due(&self, now_us: u64) -> bool {
        let interval_passed = self
            .last_feedback_us
            .is_none_or(|last| now_us.saturating_sub(last) >= UPSTREAM_FEEDBACK_US);
        self.released_since_feedback
            || self
                .reassembler
                .next_nack_us(UPSTREAM_NACK_AFTER_US, UPSTREAM_FEEDBACK_US)
                .is_some_and(|deadline| now_us >= deadline)
            || (interval_passed && (!self.arrivals.is_empty() || self.reassembler.need_recovery()))
    }

    pub(crate) fn feedback(&mut self, stream: u16, now_us: u64) -> Option<Vec<u8>> {
        if !self.due(now_us) {
            return None;
        }
        self.released_since_feedback = false;
        self.last_feedback_us = Some(now_us);
        let take = self.arrivals.len().min(MAX_ARRIVALS);
        let nacks =
            self.reassembler.take_nacks(now_us, UPSTREAM_NACK_AFTER_US, UPSTREAM_FEEDBACK_US);
        let fb = Feedback {
            acked_frame: self.reassembler.last_released(),
            decode_us: 0,
            need_recovery: self.reassembler.need_recovery(),
            acked_ltr_tokens: Vec::new(),
            arrivals: self.arrivals.drain(..take).collect(),
            nacks,
        };
        let encoded = fb.encode();
        let mut d = Vec::with_capacity(HEADER_LEN + encoded.len());
        DatagramHeader {
            flags: 0,
            kind: DatagramKind::Feedback,
            stream,
            frame: 0,
            index: 0,
            count: 0,
            fec_count: 0,
            transport_seq: 0,
        }
        .encode_into(&mut d);
        d.extend_from_slice(&encoded);
        Some(d)
    }

    pub(crate) fn next_deadline_us(&self) -> Option<u64> {
        if self.released_since_feedback {
            return Some(0);
        }
        let feedback = (!self.arrivals.is_empty() || self.reassembler.need_recovery())
            .then(|| self.last_feedback_us.map_or(0, |l| l.saturating_add(UPSTREAM_FEEDBACK_US)));
        [
            feedback,
            self.reassembler.next_expiry_us(),
            self.reassembler.next_nack_us(UPSTREAM_NACK_AFTER_US, UPSTREAM_FEEDBACK_US),
        ]
        .into_iter()
        .flatten()
        .min()
    }
}

/// One display stream: its own frame gate, NACK history and keyframe state.
#[derive(Debug)]
pub(crate) struct StreamState {
    width: u32,
    height: u32,
    pub(crate) gate: FrameGate,
    pub(crate) history: FrameHistory,
    pub(crate) last_frame: u32,
    /// The next frame is a keyframe, and why.
    pub(crate) force_idr: Option<IdrReason>,
    /// Next: P-frame from a viewer-acked LTR.
    pub(crate) force_ltr_refresh: bool,
    /// Unacked LTR refresh (frame, time); a recovery ask after it means keyframe.
    pub(crate) refresh_sent: Option<(u32, u64)>,
    pub(crate) last_acked_frame: u32,
    pub(crate) acknowledged_ltr_tokens: Vec<u64>,
    pub(crate) last_forced_idr_us: Option<u64>,
    /// The first damage covers the whole stream.
    pub(crate) started: bool,
    /// A tile stream's surface stream (rd change C3).
    pub(crate) tile_of: Option<u16>,
    /// Unacked newest frame's send or probe.
    pub(crate) probe_from_us: Option<u64>,
    /// Tail-loss probes sent for the newest frame.
    pub(crate) probes: u32,
    /// Newest unacked frame's encode time: the probe keyframe's base.
    pub(crate) unacked_since_us: Option<u64>,
    /// The newest frame's last datagram: its departure starts the probe wait.
    pub(crate) last_seq: Option<u16>,
    /// Bytes of the stream's last keyframe: what starting over costs (D12).
    pub(crate) last_keyframe_bytes: usize,
    /// The resolution ladder (main stream only, when the session asks for one).
    pub(crate) ladder: Option<ResolutionLadder>,
    /// Ultra: refinement due time, one interval after the last send.
    pub(crate) refine_due_us: Option<u64>,
    /// The gate's pending damage is a refinement (no new damage joined it).
    pub(crate) refine_pending: bool,
}

impl StreamState {
    pub(crate) fn new(width: u32, height: u32, max_fps: u32, frames_in_flight: u32) -> Self {
        Self {
            width,
            height,
            gate: FrameGate::new(frames_in_flight.max(1), max_fps.max(1)),
            history: FrameHistory::default(),
            last_frame: 0,
            force_idr: Some(IdrReason::Start),
            force_ltr_refresh: false,
            refresh_sent: None,
            last_acked_frame: 0,
            acknowledged_ltr_tokens: Vec::new(),
            last_forced_idr_us: None,
            started: false,
            tile_of: None,
            probe_from_us: None,
            probes: 0,
            unacked_since_us: None,
            last_seq: None,
            last_keyframe_bytes: 0,
            refine_due_us: None,
            refine_pending: false,
            ladder: None,
        }
    }

    /// Sets the fps cap; a size change forces a keyframe (new encoder session).
    pub(crate) fn apply_picture(&mut self, before: Picture, after: Picture) {
        self.gate.set_max_fps(after.fps);
        if (after.width, after.height) != (before.width, before.height) {
            self.force_idr.get_or_insert(IdrReason::Resize);
        }
    }

    /// Moves this stream's resolution ladder to `bps` at `now_us`.
    #[inline]
    pub(crate) fn follow_ladder(&mut self, bps: u64, now_us: u64) {
        let Some(ladder) = self.ladder.as_mut() else { return };
        let before = ladder.picture();
        if let Some(after) = ladder.update(bps, now_us) {
            self.apply_picture(before, after);
        }
    }

    /// Ultra: a due refinement sends the whole surface as damage, gated as any frame.
    #[inline]
    pub(crate) fn gate_poll(&mut self, ultra: bool, now_us: u64) -> FlowAction {
        let due = self.refine_due_us.is_some_and(|due| now_us >= due);
        if ultra && due && self.tile_of.is_none() {
            self.refine_due_us = None;
            // Pending damage first; its `encoded` reschedules refinement.
            if self.gate.has_pending() {
                return self.gate.poll(now_us);
            }
            self.refine_pending = true;
            let full = self.full();
            return self.gate.damage(full, now_us);
        }
        self.gate.poll(now_us)
    }

    /// LTR refresh instead of keyframe: LTR on, a viewer-acked ref, self-predicting stream,
    /// no refresh pending.
    pub(crate) fn can_refresh(&self, ltr_enabled: bool) -> bool {
        ltr_enabled
            && self.tile_of.is_none()
            && self.force_idr.is_none()
            && self.last_acked_frame > 0
            && !self.acknowledged_ltr_tokens.is_empty()
            && self.refresh_sent.is_none()
    }

    /// LTR refresh if `refresh`, else keyframe.
    pub(crate) fn restart(&mut self, refresh: bool, reason: IdrReason) {
        if refresh {
            self.force_ltr_refresh = true;
        } else {
            self.force_idr.get_or_insert(reason);
            self.force_ltr_refresh = false;
            self.refresh_sent = None;
        }
    }

    pub(crate) fn full(&self) -> Rect {
        Rect { x: 0, y: 0, width: self.width, height: self.height }
    }
}

pub(crate) fn compute_target_kbps(
    total_bps: u64,
    stream_count: usize,
    main_stream: u16,
    stream: u16,
) -> u32 {
    let total = u32::try_from(total_bps / 1000).unwrap_or(u32::MAX);
    let popups = u32::try_from(stream_count.saturating_sub(1)).unwrap_or(u32::MAX);
    if popups == 0 {
        return total;
    }
    let share = u32::try_from(u64::from(total) * POPUP_SHARE_PERCENT / 100).unwrap_or(u32::MAX);
    let each = (share / popups).max(MIN_POPUP_KBPS).min(total / (popups + 1));
    if stream == main_stream { total.saturating_sub(each * popups) } else { each }
}

pub(crate) fn build_request(
    stream: u16,
    state: &mut StreamState,
    action: FlowAction,
    target_kbps: u32,
    profile: EncodeProfile,
) -> Option<EncodeRequest> {
    match action {
        FlowAction::Encode { damage, frame } => {
            // No refining over new damage or a keyframe.
            let refine = std::mem::take(&mut state.refine_pending)
                && profile.is_ultra()
                && state.force_idr.is_none();
            Some(EncodeRequest {
                stream,
                frame,
                damage,
                force_idr: state.force_idr.is_some(),
                idr_reason: state.force_idr,
                force_ltr_refresh: state.force_ltr_refresh,
                acknowledged_ltr_tokens: state.acknowledged_ltr_tokens.clone(),
                target_kbps,
                picture: state.ladder.as_ref().map(ResolutionLadder::picture),
                profile,
                refine,
            })
        }
        FlowAction::Wait => None,
    }
}

pub(crate) fn tail_probe_due_us_for(
    rtt_tail_probe: bool,
    ack_srtt_us: Option<u64>,
    ack_rttvar_us: u64,
    s: &StreamState,
) -> Option<u64> {
    let from = s.probe_from_us.filter(|_| s.gate.in_flight() > 0)?;
    if !rtt_tail_probe {
        return Some(from.saturating_add(TAIL_PROBE_US));
    }
    let first = ack_srtt_us.map_or(TAIL_PROBE_US, |srtt| {
        srtt.saturating_mul(2)
            .saturating_add(ack_rttvar_us.saturating_mul(4))
            .clamp(TAIL_PROBE_MIN_US, TAIL_PROBE_US)
    });
    let wait = first.saturating_mul(1 << s.probes.min(16)).min(TAIL_PROBE_US);
    let probe = from.saturating_add(wait);
    Some(match s.unacked_since_us {
        Some(since) => probe.min(since.saturating_add(crate::MediaEngine::probe_give_up_us())),
        None => probe,
    })
}

#[cfg(test)]
#[path = "state_tests.rs"]
mod tests;
