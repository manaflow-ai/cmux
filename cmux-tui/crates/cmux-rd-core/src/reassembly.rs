//! Viewer-side frame reassembly. Collects shards, rebuilds lost data shards
//! from parity, drops frames that miss their deadline, and releases a frame
//! only when its reference frame was released (so a frame that predicts from
//! a lost frame is never decoded and shown corrupted).
//!
//! Nothing waits on a timer: a frame goes out in the call that completes it.
//! A complete frame that depends on no waiting older frame (a keyframe, a
//! tile, or one whose reference is already released) goes out at once and
//! drops the older incomplete frames, which could never be shown after it.
//! A complete frame whose reference still waits for repair waits with it, up
//! to the deadline: skipping it would break the chain and cost a recovery
//! round trip, longer than the repair.

use std::collections::{BTreeMap, VecDeque};

use cmux_rd_proto::{
    DatagramHeader, DatagramKind, FRAME_LTR_PREFIX_LEN, FRAME_PREFIX_LEN, FrameBody,
    MAX_NACK_FRAMES, MAX_NACK_INDEXES, Nack, REF_NONE, fec_blocks, flags,
};

use crate::cc::{OUTAGE_FREEZE_MAX_US, outage_threshold_us};
use crate::fec;
use crate::link::ViewerLinkState;

/// Top bit of `FrameBody`'s encoded `au_len` marking an inline LTR token.
const TOKEN_FLAG: u32 = 1 << 31;

/// A frame ready to decode.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CompleteFrame {
    pub frame: u32,
    pub flags: u8,
    pub body: FrameBody,
    /// When the frame's first shard arrived (the caller's clock, as passed to `push`).
    pub first_shard_us: u64,
    /// When the shard that made it decodable arrived (its last needed shard).
    pub last_shard_us: u64,
    /// When it was released to the decoder: later than `last_shard_us` while it
    /// waited for an older frame.
    pub released_us: u64,
}

/// What [`Reassembler`] reports for a frame that will never be released.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameLoss {
    /// Shards still missing at the deadline.
    Incomplete { frame: u32 },
    /// Complete, but its reference frame was never released.
    BrokenReference { frame: u32, ref_frame: u32 },
}

/// The NACK schedule's intervals, read once per call.
struct Timing {
    nack_after_us: u64,
    gap_grace: bool,
    deadline_us: u64,
    window_us: u64,
    outage_us: u64,
    away_us: u64,
}

/// Storage for a pending frame's received shards.
#[derive(Debug)]
enum ShardStore {
    /// Fast path: data shards `0..prefix_count` arrived strictly in order and live
    /// contiguously in `buf`, eliminating per-shard `Vec<u8>` allocations and
    /// allowing zero-copy `FrameBody` extraction on completion.
    InOrder { buf: Vec<u8>, prefix_count: u16 },
    /// General path: out-of-order arrival or parity shard arrived before all data
    /// shards completed. Length is always `total` (`count + fec_count`).
    Sparse(Vec<Option<Vec<u8>>>),
}

#[derive(Debug)]
struct Pending {
    away_base_us: u64,
    first_seen_us: u64,
    last_seen_us: u64,
    complete_us: Option<u64>,
    highest_index: u16,
    /// Lazily allocated on the first NACK emitted for this frame.
    nacked: Vec<Option<NackMark>>,
    /// Lazily allocated on the first out-of-order gap observed for this frame.
    gap_seen_us: Vec<Option<u64>>,
    flags: u8,
    count: u16,
    total: u16,
    blocks: u16,
    shard_len: Option<usize>,
    received_total: u16,
    received_data: u16,
    decodable: bool,
    /// Per-block received counts for multi-block frames (`blocks > 1`); empty when `blocks == 1`.
    block_received: Vec<u16>,
    blocks_ready: u16,
    store: ShardStore,
    held: usize,
    body: Option<Result<FrameBody, ()>>,
}

impl Pending {
    #[inline]
    fn has_shard(&self, i: usize) -> bool {
        match &self.store {
            ShardStore::InOrder { prefix_count, .. } => i < usize::from(*prefix_count),
            ShardStore::Sparse(shards) => shards.get(i).is_some_and(Option::is_some),
        }
    }

    fn insert_shard(&mut self, index: usize, payload: &[u8]) {
        let count = usize::from(self.count);
        let total = usize::from(self.total);
        match &mut self.store {
            ShardStore::InOrder { buf, prefix_count }
                if index == usize::from(*prefix_count) && index < count =>
            {
                if *prefix_count == 0 && count > 1 && !payload.is_empty() {
                    buf.reserve(payload.len().saturating_mul(count.min(32)));
                }
                buf.extend_from_slice(payload);
                *prefix_count += 1;
            }
            ShardStore::InOrder { buf, prefix_count } => {
                let mut shards = vec![None; total];
                let existing = usize::from(*prefix_count);
                if existing > 0 {
                    let slen = self.shard_len.unwrap_or(0);
                    if slen == 0 {
                        for slot in shards.iter_mut().take(existing) {
                            *slot = Some(Vec::new());
                        }
                    } else {
                        for (slot, chunk) in
                            shards.iter_mut().take(existing).zip(buf.chunks_exact(slen))
                        {
                            *slot = Some(chunk.to_vec());
                        }
                    }
                }
                if let Some(slot) = shards.get_mut(index) {
                    *slot = Some(payload.to_vec());
                }
                self.store = ShardStore::Sparse(shards);
            }
            ShardStore::Sparse(shards) => {
                if let Some(slot) = shards.get_mut(index) {
                    *slot = Some(payload.to_vec());
                }
            }
        }
        self.received_total += 1;
        if index < count {
            self.received_data += 1;
        }
        if !self.decodable {
            if self.blocks == 1 {
                if self.received_total >= self.count {
                    self.decodable = true;
                }
            } else {
                let blocks = usize::from(self.blocks);
                if self.block_received.is_empty() {
                    self.block_received = vec![0u16; blocks];
                }
                let block = if index < count { index % blocks } else { (index - count) % blocks };
                let needed = if block < count { (count - 1 - block) / blocks + 1 } else { 0 };
                if let Some(cnt) = self.block_received.get_mut(block) {
                    *cnt += 1;
                    if usize::from(*cnt) == needed {
                        self.blocks_ready += 1;
                    }
                }
                if self.received_data >= self.count || self.blocks_ready >= self.blocks {
                    self.decodable = true;
                }
            }
        }
    }
}

#[derive(Debug, Clone, Copy)]
struct NackMark {
    at_us: u64,
    first_us: u64,
    times: u8,
}

/// The shortest RTT-derived NACK retry ([`Reassembler::set_rtt_nack_retry`]),
/// whatever the measured repair round trip.
pub const NACK_RETRY_FLOOR_US: u64 = 5_000;

/// Reassembly state for one display stream.
#[derive(Debug)]
pub struct Reassembler {
    deadline_us: u64,
    nack_after_us: u64,
    gap_grace: bool,
    rtt_retry: bool,
    path_rtt_us: Option<u64>,
    repair_rtt: RttEstimator,
    frame_gaps: VecDeque<u64>,
    cached_frame_interval_us: u64,
    newest_started: Option<(u32, u64)>,
    pending: BTreeMap<u32, Pending>,
    last_released: u32,
    finished_through: u32,
    losses: Vec<FrameLoss>,
    need_recovery: bool,
    pending_bytes: usize,
    released_recent: VecDeque<u32>,
    link: ViewerLinkState,
}

/// Most payload bytes held for incomplete frames; shards beyond it are ignored.
pub const MAX_PENDING_BYTES: usize = 32 << 20;

/// Most frames waiting for shards at once; datagrams of further frames are ignored.
pub const MAX_PENDING_FRAMES: usize = 64;

/// How far ahead of the newest finished frame a frame number may be.
pub const MAX_FRAME_LEAD: u32 = 4096;

/// Released frames a recovery frame may reference.
pub const RECOVERY_WINDOW: usize = 64;

/// The reorder grace before a gap is NACKed, unless the caller sets another.
pub const NACK_AFTER_US: u64 = 5_000;

/// What the repair window adds to the round trip for the host's turnaround
/// and jitter (design D6: give up after RTT + 10 ms).
pub const REPAIR_MARGIN_US: u64 = 10_000;

/// Frame intervals the repair window never goes under.
pub const MIN_REPAIR_FRAMES: u64 = 2;

/// Repair windows a frame waits after its newest gap was first requested.
pub const REPAIR_WINDOWS: u64 = 2;

/// The frame interval assumed until frames arrive (60 fps).
pub const DEFAULT_FRAME_INTERVAL_US: u64 = 16_667;
const MIN_FRAME_INTERVAL_US: u64 = 8_333;
const MAX_FRAME_INTERVAL_US: u64 = 33_333;

/// Samples kept for the repair round trip and the frame interval.
const TIMING_SAMPLES: usize = 16;

/// Repair samples needed before they count toward the round trip.
const MIN_REPAIR_SAMPLES: u32 = 3;

/// A smoothed round trip and its variation, as TCP keeps them (RFC 6298).
#[derive(Debug, Clone, Default)]
pub struct RttEstimator {
    srtt_us: u64,
    rttvar_us: u64,
    samples: u32,
}

impl RttEstimator {
    /// Adds one round-trip sample.
    pub fn sample(&mut self, rtt_us: u64) {
        if self.samples == 0 {
            self.srtt_us = rtt_us;
            self.rttvar_us = rtt_us / 2;
        } else {
            let err = self.srtt_us.abs_diff(rtt_us);
            self.rttvar_us = (self.rttvar_us.saturating_mul(3).saturating_add(err)) / 4;
            self.srtt_us = (self.srtt_us.saturating_mul(7).saturating_add(rtt_us)) / 8;
        }
        self.samples = self.samples.saturating_add(1);
    }

    /// The smoothed round trip (SRTT), once a sample arrived.
    pub fn smoothed_us(&self) -> Option<u64> {
        (self.samples > 0).then_some(self.srtt_us)
    }

    /// SRTT + 4 RTTVAR, once at least `min_samples` samples arrived.
    pub fn estimate_us(&self, min_samples: u32) -> Option<u64> {
        (self.samples >= min_samples.max(1))
            .then(|| self.srtt_us.saturating_add(self.rttvar_us.saturating_mul(4)))
    }
}

/// The repair window for a path with round trip `rtt_us`.
pub fn repair_window_us(rtt_us: Option<u64>, frame_interval_us: u64, ceiling_us: u64) -> u64 {
    let floor = frame_interval_us.saturating_mul(MIN_REPAIR_FRAMES).min(ceiling_us);
    rtt_us.map_or(ceiling_us, |rtt| rtt.saturating_add(REPAIR_MARGIN_US).clamp(floor, ceiling_us))
}

fn median_stack(samples: &VecDeque<u64>) -> Option<u64> {
    let n = samples.len();
    if n == 0 {
        return None;
    }
    let mut buf = [0u64; TIMING_SAMPLES];
    let mut len = 0usize;
    for &v in samples {
        if let Some(slot) = buf.get_mut(len) {
            *slot = v;
            len += 1;
        }
    }
    let slice = buf.get_mut(..len)?;
    slice.sort_unstable();
    slice.get(len / 2).copied()
}

/// Parses the `FrameBody` prefix (16 or 24 bytes) directly from a slice without copying.
#[inline]
fn parse_frame_prefix(bytes: &[u8]) -> Option<(usize, usize, u64, u32, Option<u64>)> {
    let raw_len = u32::from_le_bytes(bytes.get(0..4)?.try_into().ok()?);
    let au_len = (raw_len & !TOKEN_FLAG) as usize;
    let t_capture_us = u64::from_le_bytes(bytes.get(4..12)?.try_into().ok()?);
    let ref_frame = u32::from_le_bytes(bytes.get(12..16)?.try_into().ok()?);
    let (prefix_len, ltr_token) = if raw_len & TOKEN_FLAG != 0 {
        let token = u64::from_le_bytes(bytes.get(16..24)?.try_into().ok()?);
        (FRAME_LTR_PREFIX_LEN, Some(token))
    } else {
        (FRAME_PREFIX_LEN, None)
    };
    Some((prefix_len, au_len, t_capture_us, ref_frame, ltr_token))
}

/// Decodes a `FrameBody` directly from `data_shards` in a single allocation and copy.
fn decode_from_shards(data_shards: &[Option<Vec<u8>>]) -> Result<FrameBody, ()> {
    if data_shards.len() == 1 {
        let first = data_shards.first().and_then(Option::as_deref).unwrap_or(&[]);
        return FrameBody::decode(first).map_err(|_| ());
    }
    let first = data_shards.first().and_then(Option::as_deref).ok_or(())?;
    if first.len() < FRAME_LTR_PREFIX_LEN {
        let total_len: usize = data_shards.iter().flatten().map(Vec::len).sum();
        let mut bytes = Vec::with_capacity(total_len);
        for shard in data_shards.iter().flatten() {
            bytes.extend_from_slice(shard);
        }
        return FrameBody::decode(&bytes).map_err(|_| ());
    }
    let (prefix_len, au_len, t_capture_us, ref_frame, ltr_token) =
        parse_frame_prefix(first).ok_or(())?;
    let total_len: usize = data_shards.iter().flatten().map(Vec::len).sum();
    if total_len.checked_sub(prefix_len).is_none_or(|avail| avail < au_len) {
        return Err(());
    }
    let mut access_unit = Vec::with_capacity(au_len);
    let mut remaining = au_len;
    let first_tail = first.get(prefix_len..).unwrap_or_default();
    let take = first_tail.len().min(remaining);
    access_unit.extend_from_slice(first_tail.get(..take).unwrap_or_default());
    remaining -= take;
    for shard in data_shards.iter().skip(1).flatten() {
        if remaining == 0 {
            break;
        }
        let take = shard.len().min(remaining);
        access_unit.extend_from_slice(shard.get(..take).unwrap_or_default());
        remaining -= take;
    }
    if remaining != 0 {
        return Err(());
    }
    Ok(FrameBody { t_capture_us, ref_frame, ltr_token, access_unit })
}

impl Reassembler {
    /// Creates a reassembler with default reorder grace [`NACK_AFTER_US`].
    pub fn new(deadline_us: u64) -> Self {
        Self::with_nack_after(deadline_us, NACK_AFTER_US)
    }

    /// As [`Self::new`], with a reorder grace of `nack_after_us` before a gap is NACKed.
    pub fn with_nack_after(deadline_us: u64, nack_after_us: u64) -> Self {
        Self {
            deadline_us,
            nack_after_us,
            gap_grace: false,
            rtt_retry: false,
            path_rtt_us: None,
            repair_rtt: RttEstimator::default(),
            frame_gaps: VecDeque::with_capacity(TIMING_SAMPLES),
            cached_frame_interval_us: DEFAULT_FRAME_INTERVAL_US,
            newest_started: None,
            pending: BTreeMap::new(),
            last_released: 0,
            finished_through: 0,
            losses: Vec::new(),
            need_recovery: false,
            pending_bytes: 0,
            released_recent: VecDeque::new(),
            link: ViewerLinkState::default(),
        }
    }

    fn record_frame_gap(&mut self, gap: u64) {
        if self.frame_gaps.len() >= TIMING_SAMPLES {
            self.frame_gaps.pop_front();
        }
        self.frame_gaps.push_back(gap);
        self.cached_frame_interval_us = median_stack(&self.frame_gaps)
            .unwrap_or(DEFAULT_FRAME_INTERVAL_US)
            .clamp(MIN_FRAME_INTERVAL_US, MAX_FRAME_INTERVAL_US);
    }

    /// Records that a datagram of any kind arrived on the link at `now_us`.
    pub fn note_datagram(&mut self, now_us: u64) {
        let rtt = self.rtt_us();
        self.link.on_arrival(now_us, rtt);
    }

    /// True while the link is away (silent past [`crate::cc::outage_threshold_us`]).
    pub fn link_away(&self, now_us: u64) -> bool {
        self.link.is_away(now_us, self.rtt_us())
    }

    /// The session's round trip as measured outside reassembly.
    pub fn set_path_rtt_us(&mut self, rtt_us: Option<u64>) {
        self.path_rtt_us = rtt_us;
    }

    /// The round trip a repair takes.
    pub fn rtt_us(&self) -> Option<u64> {
        let repair = self.repair_rtt.estimate_us(MIN_REPAIR_SAMPLES);
        match (self.path_rtt_us, repair) {
            (Some(a), Some(b)) => Some(a.max(b)),
            (a, b) => a.or(b),
        }
    }

    /// The interval between frames, from recent first-shard arrivals.
    pub fn frame_interval_us(&self) -> u64 {
        self.cached_frame_interval_us
    }

    /// How long a frame waits for its NACKed shards before it is given up.
    pub fn repair_window_us(&self) -> u64 {
        repair_window_us(self.rtt_us(), self.cached_frame_interval_us, self.deadline_us)
    }

    /// Counts each gap's reorder grace from when the gap is first seen.
    pub fn set_gap_grace(&mut self, on: bool) {
        self.gap_grace = on;
    }

    /// Retries NACKs every `max(2 x smoothed repair RTT + 4 x its deviation, NACK_RETRY_FLOOR_US)`.
    pub fn set_rtt_nack_retry(&mut self, on: bool) {
        self.rtt_retry = on;
    }

    /// The smoothed round trip from a NACK to its repaired shard, once measured.
    pub fn repair_rtt_us(&self) -> Option<u64> {
        self.repair_rtt.smoothed_us()
    }

    /// The NACK retry interval in force for a caller cadence of `retry_us`.
    pub fn nack_retry_us(&self, retry_us: u64) -> u64 {
        let retry_us = retry_us.max(1);
        match self.repair_rtt.smoothed_us() {
            Some(srtt) if self.rtt_retry => srtt
                .saturating_mul(2)
                .saturating_add(self.repair_rtt.rttvar_us.saturating_mul(4))
                .max(NACK_RETRY_FLOOR_US)
                .min(retry_us),
            _ => retry_us,
        }
    }

    /// Newest frame released to the decoder (the feedback `acked_frame`).
    pub fn last_released(&self) -> u32 {
        self.last_released
    }

    /// True after a loss until a keyframe or a frame that references [`Self::last_released`].
    pub fn need_recovery(&self) -> bool {
        self.need_recovery
    }

    /// Takes the losses recorded since the last call.
    pub fn take_losses(&mut self) -> Vec<FrameLoss> {
        std::mem::take(&mut self.losses)
    }

    /// Adds one video or parity datagram received at `now_us`. Returns the
    /// frames that became ready, oldest first.
    pub fn push(
        &mut self,
        header: &DatagramHeader,
        payload: &[u8],
        now_us: u64,
    ) -> Vec<CompleteFrame> {
        self.note_datagram(now_us);
        self.expire(now_us);
        let too_far = self.finished_through != 0
            && header.frame > self.finished_through.saturating_add(MAX_FRAME_LEAD);
        let no_room =
            self.pending.len() >= MAX_PENDING_FRAMES && !self.pending.contains_key(&header.frame);
        if !matches!(header.kind, DatagramKind::Video | DatagramKind::Fec | DatagramKind::UpMedia)
            || header.frame <= self.finished_through
            || too_far
            || no_room
        {
            return self.release_ready(now_us);
        }
        let total = usize::from(header.count) + usize::from(header.fec_count);
        let prev_interval = self.cached_frame_interval_us;
        match self.newest_started {
            Some((frame, _)) if header.frame <= frame => {}
            Some((_, at)) => {
                if now_us > at {
                    self.record_frame_gap(now_us - at);
                }
                self.newest_started = Some((header.frame, now_us));
            }
            None => self.newest_started = Some((header.frame, now_us)),
        }

        // Fast path: standalone single-shard frame with no older pending frames.
        // Decodes straight from the borrowed payload with zero BTreeMap or Vec allocations.
        if total == 1
            && header.count == 1
            && header.index == 0
            && self.pending.is_empty()
            && payload.len() <= MAX_PENDING_BYTES
        {
            return match FrameBody::decode(payload) {
                Ok(body) => {
                    let mut out = Vec::new();
                    self.release_body(
                        header.frame,
                        header.flags,
                        now_us,
                        now_us,
                        now_us,
                        body,
                        &mut out,
                    );
                    out
                }
                Err(_) => {
                    self.lose(header.frame);
                    Vec::new()
                }
            };
        }

        let away_base_us = self.link.away_total_us();
        let entry = self.pending.entry(header.frame).or_insert_with(|| {
            let blocks = fec_blocks(header.count, header.fec_count) as u16;
            Pending {
                away_base_us,
                first_seen_us: now_us,
                last_seen_us: now_us,
                complete_us: None,
                highest_index: header.index,
                nacked: Vec::new(),
                gap_seen_us: Vec::new(),
                flags: header.flags,
                count: header.count,
                total: total as u16,
                blocks,
                shard_len: None,
                received_total: 0,
                received_data: 0,
                decodable: false,
                block_received: Vec::new(),
                blocks_ready: 0,
                store: ShardStore::InOrder { buf: Vec::new(), prefix_count: 0 },
                held: 0,
                body: None,
            }
        });
        let prev_last_seen = entry.last_seen_us;
        let shard_len_ok = entry.shard_len.is_none_or(|l| l == payload.len());
        let index = usize::from(header.index);
        let mut repair_sample = None;
        if usize::from(entry.total) == total
            && entry.count == header.count
            && shard_len_ok
            && self.pending_bytes + payload.len() <= MAX_PENDING_BYTES
            && index < total
            && !entry.has_shard(index)
        {
            entry.shard_len = Some(payload.len());
            if let Some(Some(mark)) = entry.nacked.get(index)
                && mark.times == 1
            {
                repair_sample = Some(now_us.saturating_sub(mark.at_us));
            }
            entry.last_seen_us = now_us;
            let from = if entry.held == 0 { 0 } else { usize::from(entry.highest_index) + 1 };
            let to = index.min(usize::from(entry.count));
            if from < to {
                for j in from..to {
                    if !entry.has_shard(j) {
                        if entry.gap_seen_us.is_empty() {
                            entry.gap_seen_us.resize(usize::from(entry.count), None);
                        }
                        if let Some(seen) = entry.gap_seen_us.get_mut(j) {
                            seen.get_or_insert(now_us);
                        }
                    }
                }
            }
            entry.highest_index = entry.highest_index.max(header.index);
            self.pending_bytes += payload.len();
            entry.held += payload.len();
            entry.insert_shard(index, payload);
            if entry.complete_us.is_none() && entry.decodable {
                entry.complete_us = Some(now_us);
            }
        }
        let entry_decodable = entry.decodable;
        if let Some(sample) = repair_sample {
            self.repair_rtt.sample(sample);
        }
        if prev_interval != self.cached_frame_interval_us
            || repair_sample.is_some()
            || now_us < prev_last_seen
            || self.deadline_us == 0
        {
            self.expire(now_us);
        }
        if !entry_decodable && self.pending.len() == 1 {
            return Vec::new();
        }
        self.release_ready(now_us)
    }

    /// Advances time with no new datagram: drops frames past their deadline.
    pub fn tick(&mut self, now_us: u64) -> Vec<CompleteFrame> {
        self.expire(now_us);
        self.release_ready(now_us)
    }

    /// Missing data shard indexes of incomplete frames that waited at least
    /// `after_us`, for NACKs.
    pub fn missing(&self, now_us: u64, after_us: u64) -> Vec<(u32, Vec<u16>)> {
        self.pending
            .iter()
            .filter(|(_, p)| now_us.saturating_sub(p.first_seen_us) >= after_us && !p.decodable)
            .map(|(&frame, p)| {
                let missing = (0..p.count).filter(|&i| !p.has_shard(usize::from(i))).collect();
                (frame, missing)
            })
            .collect()
    }

    /// The next missing-shard request: first after the reorder grace, then
    /// at the retry cadence.
    pub fn next_nack_us(&self, after_us: u64, retry_us: u64) -> Option<u64> {
        let retry_us = self.nack_retry_us(retry_us);
        let grace = self.gap_grace;
        self.pending
            .values()
            .filter(|p| !p.decodable)
            .filter_map(|p| Self::nack_at(p, after_us, retry_us, grace))
            .min()
    }

    fn timing_with_away(&self, rtt: Option<u64>, away_us: u64) -> Timing {
        Timing {
            nack_after_us: self.nack_after_us,
            gap_grace: self.gap_grace,
            deadline_us: self.deadline_us,
            window_us: repair_window_us(rtt, self.cached_frame_interval_us, self.deadline_us),
            outage_us: outage_threshold_us(rtt),
            away_us,
        }
    }

    fn timing(&self) -> Timing {
        self.timing_with_away(self.rtt_us(), self.link.away_total_us())
    }

    fn timing_at(&self, now_us: u64) -> Timing {
        let rtt = self.rtt_us();
        self.timing_with_away(rtt, self.link.away_total_us_at(now_us, rtt))
    }

    /// When the earliest missing data shard of `p` is due for a request.
    fn nack_at(p: &Pending, after_us: u64, retry_us: u64, grace: bool) -> Option<u64> {
        (0..usize::from(p.count))
            .filter(|&i| !p.has_shard(i))
            .map(|i| Self::shard_nack_at(p, i, after_us, retry_us, grace))
            .min()
    }

    fn shard_nack_at(p: &Pending, i: usize, after_us: u64, retry_us: u64, grace: bool) -> u64 {
        match p.nacked.get(i).copied().flatten() {
            Some(mark) => mark.at_us.saturating_add(retry_us),
            None => Self::first_request_due(p, i, after_us, grace),
        }
    }

    fn first_request_due(p: &Pending, i: usize, after_us: u64, grace: bool) -> u64 {
        if i >= Self::observed_data(p) {
            return p.last_seen_us.saturating_add(after_us);
        }
        let seen = if grace { p.gap_seen_us.get(i).copied().flatten() } else { None };
        seen.unwrap_or(p.first_seen_us).saturating_add(after_us)
    }

    fn observed_data(p: &Pending) -> usize {
        (usize::from(p.highest_index) + 1).min(usize::from(p.count))
    }

    /// Takes the due NACKs that fit in one feedback packet.
    pub fn take_nacks(&mut self, now_us: u64, after_us: u64, retry_us: u64) -> Vec<Nack> {
        let retry_us = self.nack_retry_us(retry_us);
        let grace = self.gap_grace;
        self.pending
            .iter_mut()
            .filter(|(_, p)| {
                !p.decodable
                    && Self::nack_at(p, after_us, retry_us, grace).is_some_and(|at| now_us >= at)
            })
            .take(MAX_NACK_FRAMES)
            .map(|(&frame, p)| {
                let indexes: Vec<u16> = (0..usize::from(p.count))
                    .filter(|&i| {
                        !p.has_shard(i)
                            && now_us >= Self::shard_nack_at(p, i, after_us, retry_us, grace)
                    })
                    .take(MAX_NACK_INDEXES)
                    .map(|i| i as u16)
                    .collect();
                if !indexes.is_empty() && p.nacked.is_empty() {
                    p.nacked.resize(usize::from(p.count), None);
                }
                for &i in &indexes {
                    if let Some(slot) = p.nacked.get_mut(usize::from(i)) {
                        let (first_us, times) = slot.map_or((now_us, 0), |m| (m.first_us, m.times));
                        *slot = Some(NackMark {
                            at_us: now_us,
                            first_us,
                            times: times.saturating_add(1),
                        });
                    }
                }
                Nack { frame, indexes }
            })
            .collect()
    }

    /// The earliest time at which [`Self::tick`] drops an incomplete frame,
    /// or `None` when no frame waits.
    pub fn next_expiry_us(&self) -> Option<u64> {
        let t = self.timing();
        let last_arrival = self.link.last_arrival_us();
        self.pending
            .values()
            .filter(|p| !p.decodable)
            .map(|p| {
                let unpaused = Self::give_up_unpaused_at(p, &t);
                let at = Self::give_up_at(p, &t).saturating_add(1);
                match last_arrival {
                    Some(last) if at > last => {
                        unpaused.saturating_add(OUTAGE_FREEZE_MAX_US).saturating_add(1)
                    }
                    _ => at,
                }
            })
            .min()
    }

    fn give_up_at(p: &Pending, t: &Timing) -> u64 {
        let paused = t.away_us.saturating_sub(p.away_base_us).min(OUTAGE_FREEZE_MAX_US);
        Self::give_up_unpaused_at(p, t).saturating_add(paused)
    }

    fn give_up_unpaused_at(p: &Pending, t: &Timing) -> u64 {
        let tail_nack = p.last_seen_us.saturating_add(t.nack_after_us);
        // Fast O(1) path: when no shard has been NACKed and no out-of-order gap timestamps
        // exist with monotonic arrival times, every `first_request_due` is <= `tail_nack`.
        let from = if p.nacked.is_empty()
            && (p.gap_seen_us.is_empty() || !t.gap_grace)
            && p.first_seen_us <= p.last_seen_us
        {
            tail_nack
        } else {
            let mut newest_first_request: Option<u64> = None;
            let mut first_request: Option<u64> = None;
            for i in 0..usize::from(p.count) {
                if p.has_shard(i) {
                    continue;
                }
                match p.nacked.get(i).copied().flatten() {
                    Some(mark) => {
                        newest_first_request = Some(
                            newest_first_request.map_or(mark.first_us, |v| v.max(mark.first_us)),
                        );
                    }
                    None => {
                        let due = Self::first_request_due(p, i, t.nack_after_us, t.gap_grace);
                        first_request = Some(first_request.map_or(due, |v| v.min(due)));
                    }
                }
            }
            let mut m = tail_nack;
            if let Some(v) = newest_first_request {
                m = m.max(v);
            }
            if let Some(v) = first_request {
                m = m.max(v);
            }
            m
        };
        from.saturating_add(t.window_us.saturating_mul(REPAIR_WINDOWS))
            .max(p.first_seen_us.saturating_add(t.outage_us))
            .min(p.first_seen_us.saturating_add(t.deadline_us))
    }

    fn silence_may_be_outage(&self, at: u64, now_us: u64) -> bool {
        let rtt = self.rtt_us();
        match (self.link.last_arrival_us(), self.link.away_from_us(rtt)) {
            (Some(last), Some(from)) => at > last && now_us <= from,
            _ => false,
        }
    }

    fn expire(&mut self, now_us: u64) {
        if self.pending.is_empty() {
            return;
        }
        let t = self.timing_at(now_us);
        let mut expired: Option<Vec<u32>> = None;
        for (&f, p) in &self.pending {
            if !p.decodable {
                let at = Self::give_up_at(p, &t);
                if now_us > at && !self.silence_may_be_outage(at, now_us) {
                    expired.get_or_insert_with(Vec::new).push(f);
                }
            }
        }
        if let Some(expired) = expired {
            for frame in expired {
                self.take_pending(&frame);
                self.lose(frame);
            }
        }
        // Frames older than a finished frame can never be released in order.
        while let Some((&f, _)) = self.pending.first_key_value() {
            if f > self.finished_through {
                break;
            }
            self.take_pending(&f);
            self.lose(f);
        }
    }

    /// The frame to try next.
    fn next_candidate(&mut self) -> Option<u32> {
        let (&oldest, p) = self.pending.iter().next()?;
        if p.decodable {
            return Some(oldest);
        }
        let (last_released, recent) = (self.last_released, &self.released_recent);
        for (&frame, p) in self.pending.iter_mut().skip(1) {
            if !p.decodable {
                continue;
            }
            if p.flags & (flags::KEYFRAME | flags::TILE) != 0 {
                return Some(frame);
            }
            let recovery = p.flags & flags::RECOVERY != 0;
            let Ok(body) = Self::assemble(p) else { continue };
            if body.ref_frame == REF_NONE
                || (last_released != 0 && body.ref_frame == last_released)
                || (recovery && recent.contains(&body.ref_frame))
            {
                return Some(frame);
            }
        }
        None
    }

    /// Rebuilds and parses a decodable frame's body, once.
    fn assemble(p: &mut Pending) -> &Result<FrameBody, ()> {
        let count = usize::from(p.count);
        let blocks = usize::from(p.blocks);
        let needs_fec = p.received_data < p.count;
        let store = &mut p.store;
        p.body.get_or_insert_with(|| match store {
            ShardStore::InOrder { buf, .. } => {
                let (prefix_len, au_len, t_capture_us, ref_frame, ltr_token) =
                    parse_frame_prefix(buf).ok_or(())?;
                if buf.len().checked_sub(prefix_len).is_none_or(|avail| avail < au_len) {
                    return Err(());
                }
                let mut access_unit = std::mem::take(buf);
                access_unit.copy_within(prefix_len..prefix_len + au_len, 0);
                access_unit.truncate(au_len);
                Ok(FrameBody { t_capture_us, ref_frame, ltr_token, access_unit })
            }
            ShardStore::Sparse(shards) => {
                if needs_fec {
                    fec::reconstruct_blocks(shards, count, blocks).map_err(|_| ())?;
                }
                decode_from_shards(shards.get(..count).unwrap_or_default())
            }
        })
    }

    /// Removes a pending frame and releases its bytes from the budget.
    fn take_pending(&mut self, frame: &u32) -> Option<Pending> {
        let p = self.pending.remove(frame)?;
        self.pending_bytes = self.pending_bytes.saturating_sub(p.held);
        Some(p)
    }

    fn lose(&mut self, frame: u32) {
        self.losses.push(FrameLoss::Incomplete { frame });
        self.need_recovery = true;
        self.finished_through = self.finished_through.max(frame);
    }

    #[allow(clippy::too_many_arguments)]
    fn release_body(
        &mut self,
        frame: u32,
        frame_flags: u8,
        first_shard_us: u64,
        last_shard_us: u64,
        now_us: u64,
        body: FrameBody,
        out: &mut Vec<CompleteFrame>,
    ) {
        self.finished_through = self.finished_through.max(frame);
        let tile = frame_flags & flags::TILE != 0;
        let keyframe = !tile && (frame_flags & flags::KEYFRAME != 0 || body.ref_frame == REF_NONE);
        let referenced = !tile && self.last_released != 0 && body.ref_frame == self.last_released;
        let recovers = !tile
            && frame_flags & flags::RECOVERY != 0
            && self.released_recent.contains(&body.ref_frame);
        if tile || keyframe || referenced || recovers {
            self.last_released = frame;
            if !tile {
                if keyframe {
                    self.released_recent.clear();
                }
                if self.released_recent.len() >= RECOVERY_WINDOW {
                    self.released_recent.pop_front();
                }
                self.released_recent.push_back(frame);
            }
            self.need_recovery = false;
            out.push(CompleteFrame {
                frame,
                flags: frame_flags,
                body,
                first_shard_us,
                last_shard_us,
                released_us: now_us,
            });
        } else {
            self.losses.push(FrameLoss::BrokenReference { frame, ref_frame: body.ref_frame });
            self.need_recovery = true;
        }
    }

    fn release_ready(&mut self, now_us: u64) -> Vec<CompleteFrame> {
        let mut out = Vec::new();
        while let Some(frame) = self.next_candidate() {
            while let Some((&f, _)) = self.pending.first_key_value() {
                if f >= frame {
                    break;
                }
                self.take_pending(&f);
                self.lose(f);
            }
            let Some(mut p) = self.take_pending(&frame) else { break };
            Self::assemble(&mut p);
            let Some(Ok(body)) = p.body.take() else {
                self.lose(frame);
                continue;
            };
            self.release_body(
                frame,
                p.flags,
                p.first_seen_us,
                p.complete_us.unwrap_or(p.last_seen_us),
                now_us,
                body,
                &mut out,
            );
        }
        out
    }
}
