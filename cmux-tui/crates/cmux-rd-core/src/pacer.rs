//! Spreads a frame's datagrams across part of the frame interval instead of
//! dumping them into the socket buffer as one burst. Without pacing, a large
//! keyframe saturates the first hop's queue, drops its tail, and causes a
//! feedback-driven rate collapse.
//!
//! Balanced mode runs at 2.5x the target bitrate, or faster when a single
//! frame is larger than what fits in half a frame interval at that rate.
//! Repairs (`push_repair`) jump ahead of queued frames in their own FIFO so
//! a lost shard does not wait behind a large keyframe, while still pacing
//! through the same rate budget. A repair of a shard that has not left yet
//! is skipped so a second copy never delays frames behind it.
//!
//! An ultra sender can opt into [`PacerPolicy::Strict`], which uses one integer
//! token bucket for every media, FEC, repair, and bandwidth-probe datagram.
//! Control traffic has a separate, bounded queue so a handshake, input event,
//! or acknowledgement remains responsive without borrowing media budget.

use std::collections::{HashSet, VecDeque};

use cmux_rd_proto::{DatagramHeader, DatagramKind, HEADER_LEN};

use crate::num::f64_to_u64_clamped;

/// The balanced pacing rate is at least this multiple of the target bitrate.
pub const PACING_FACTOR: f64 = 2.5;
/// What is queued (repairs, frames) leaves within this share of the frame interval
/// at most (the rate rises to fit a large frame: a keyframe).
pub const SPREAD_SHARE: f64 = 0.5;
/// ... and within this many microseconds whatever the frame rate.
pub const MAX_SPREAD_US: f64 = 8_000.0;
/// Burst allowance: what one wakeup may send at once, in microseconds of the rate.
pub const BURST_US: u64 = 2_000;
/// Balanced mode always sends at least this many datagrams per wakeup.
pub const MIN_BURST_DATAGRAMS: usize = 4;

const MICROBITS_PER_BYTE_US: u128 = 8_000_000;
const DEFAULT_BURST_BYTES: usize = 64 * 1024;
const DEFAULT_MAX_QUEUE_BYTES: usize = 4 * 1024 * 1024;
const DEFAULT_MAX_CONTROL_BYTES: usize = 64 * 1024;
const STACK_REPAIR_DEDUP_CAP: usize = 16;

/// The accounting class of a queued datagram.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DatagramClass {
    /// Encoded display or audio media.
    Media,
    /// Forward-error-correction parity for media.
    Fec,
    /// A loss-repair or retransmitted media datagram.
    Repair,
    /// Bandwidth or clock probe padding.
    Probe,
    /// Handshake, input, acknowledgement, or other tiny control traffic.
    Control,
}

impl DatagramClass {
    const fn is_budgeted(self) -> bool {
        !matches!(self, Self::Control)
    }

    /// A frame's own datagram (what `push_frame` queues), as opposed to a repair,
    /// probe or control datagram.
    const fn is_frame(self) -> bool {
        matches!(self, Self::Media | Self::Fec)
    }
}

/// The transport-wide departure identifier carried by `DatagramHeader`.
pub type DepartureId = u16;

/// A datagram released by [`Pacer::due_with_metadata`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PacedDatagram {
    /// Complete wire bytes, including the cmux-rd header.
    pub datagram: Vec<u8>,
    /// The `DatagramHeader::transport_seq` for this departure.
    pub departure_id: DepartureId,
    /// The queue accounting class chosen by the sender.
    pub class: DatagramClass,
}

impl PacedDatagram {
    fn new(datagram: Vec<u8>, departure_id: DepartureId, class: DatagramClass) -> Self {
        Self { datagram, departure_id, class }
    }
}

/// Fixed-rate, bounded accounting for the opt-in ultra profile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StrictWireBudget {
    pub rate_bps: u64,
    pub burst_bytes: usize,
    pub max_queue_bytes: usize,
    pub max_control_bytes: usize,
}

impl StrictWireBudget {
    /// Builds a strict budget with conservative bounded defaults.
    pub const fn new(rate_bps: u64) -> Self {
        Self {
            rate_bps,
            burst_bytes: DEFAULT_BURST_BYTES,
            max_queue_bytes: DEFAULT_MAX_QUEUE_BYTES,
            max_control_bytes: DEFAULT_MAX_CONTROL_BYTES,
        }
    }

    /// Replaces all queue and burst limits while retaining the measured rate.
    pub const fn with_limits(
        rate_bps: u64,
        burst_bytes: usize,
        max_queue_bytes: usize,
        max_control_bytes: usize,
    ) -> Self {
        Self { rate_bps, burst_bytes, max_queue_bytes, max_control_bytes }
    }
}

/// Pacing policy selected by a profile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PacerPolicy {
    /// Existing target-driven 2.5x pacing and burst behavior.
    Balanced,
    /// Fixed measured total-wire budget shared by all media classes.
    Strict(StrictWireBudget),
}

#[derive(Debug, Clone)]
struct QueuedDatagram {
    datagram: Vec<u8>,
    /// Strict mode: the ordinal of the `push_frame` call that queued it (0 for anything
    /// else), so a frame is dropped whole or not at all.
    frame: u64,
    departure_id: DepartureId,
    /// Cached wire shard index (fits in struct padding; avoids heap deref in repair dedup).
    wire_index: u16,
    /// Cached wire kind (`Video` or `Fec`, else `0` for non-shard/malformed).
    wire_kind: u8,
    class: DatagramClass,
}

impl QueuedDatagram {
    fn new(datagram: Vec<u8>, departure_id: DepartureId, class: DatagramClass) -> Self {
        let (wire_index, wire_kind) = wire_shard_tag(&datagram);
        Self { datagram, frame: 0, departure_id, wire_index, wire_kind, class }
    }

    fn with_tag(
        datagram: Vec<u8>,
        departure_id: DepartureId,
        wire_index: u16,
        wire_kind: u8,
        class: DatagramClass,
        frame: u64,
    ) -> Self {
        Self { datagram, frame, departure_id, wire_index, wire_kind, class }
    }

    fn into_public(self) -> PacedDatagram {
        PacedDatagram::new(self.datagram, self.departure_id, self.class)
    }
}

/// A no-I/O pacer. The caller queues datagrams, drains [`Pacer::due`] (or its
/// metadata-preserving sibling), and wakes again at [`Pacer::next_deadline_us`].
#[derive(Debug)]
pub struct Pacer {
    /// Priority FIFO for repairs from [`Pacer::push_repair`]; drains before `queue`
    /// under the same wire budget, avoiding O(Q) mid-deque inserts.
    repairs: VecDeque<QueuedDatagram>,
    /// Budgeted FIFO for frames, probes, and explicitly enqueued datagrams.
    queue: VecDeque<QueuedDatagram>,
    /// Strict-mode bypass queue for small control traffic.
    control_queue: VecDeque<QueuedDatagram>,
    /// Total wire bytes across `repairs` and `queue`.
    queued_bytes: usize,
    control_queued_bytes: usize,
    policy: PacerPolicy,
    /// Frame datagrams (not repairs) `due` returned since the last
    /// [`Pacer::take_frame_datagrams_sent`].
    frame_datagrams_sent: usize,
    /// The stream's frame interval, from the last frame pushed.
    frame_interval_us: u64,

    // Balanced-mode state is intentionally retained for compatibility.
    rate_bytes_per_us: f64,
    budget_bytes: f64,
    last_us: Option<u64>,

    // Strict mode uses integer tokens and a fractional numerator.
    strict_credit_bytes: u64,
    strict_remainder: u64,
    strict_last_us: Option<u64>,
    strict_charged_until_us: u64,
    last_frame: u64,
    started_frame: u64,
    frames_dropped: u64,
    dropped: Vec<Vec<u8>>,
    repairs_already_queued: u64,
}

impl Default for Pacer {
    fn default() -> Self {
        Self {
            repairs: VecDeque::new(),
            queue: VecDeque::new(),
            control_queue: VecDeque::new(),
            queued_bytes: 0,
            control_queued_bytes: 0,
            policy: PacerPolicy::Balanced,
            frame_datagrams_sent: 0,
            frame_interval_us: 0,
            rate_bytes_per_us: 0.0,
            budget_bytes: 0.0,
            last_us: None,
            strict_credit_bytes: 0,
            strict_remainder: 0,
            strict_last_us: None,
            strict_charged_until_us: 0,
            last_frame: 0,
            started_frame: 0,
            frames_dropped: 0,
            dropped: Vec::new(),
            repairs_already_queued: 0,
        }
    }
}

impl Pacer {
    /// Creates the legacy balanced pacer.
    pub fn new() -> Self {
        Self::default()
    }

    /// Creates a pacer with an explicit profile policy.
    pub fn with_policy(policy: PacerPolicy) -> Self {
        Self { policy, ..Self::default() }
    }

    /// Creates a strict pacer for a measured ultra-link rate.
    pub fn strict(budget: StrictWireBudget) -> Self {
        Self::with_policy(PacerPolicy::Strict(budget))
    }

    /// Returns the selected policy.
    pub fn policy(&self) -> PacerPolicy {
        self.policy
    }

    /// Updates the measured rate for a strict budget without disturbing queued
    /// datagrams or the current credit. Balanced pacing ignores this setter.
    pub fn set_rate_bps(&mut self, rate_bps: u64) {
        if let PacerPolicy::Strict(mut config) = self.policy {
            config.rate_bps = rate_bps;
            self.policy = PacerPolicy::Strict(config);
        }
    }

    #[inline]
    fn budgeted_is_empty(&self) -> bool {
        self.repairs.is_empty() && self.queue.is_empty()
    }

    #[inline]
    fn front_budgeted(&self) -> Option<&QueuedDatagram> {
        self.repairs.front().or_else(|| self.queue.front())
    }

    #[inline]
    fn pop_front_budgeted(&mut self) -> Option<(QueuedDatagram, bool)> {
        if let Some(d) = self.repairs.pop_front() {
            return Some((d, true));
        }
        self.queue.pop_front().map(|d| (d, false))
    }

    /// Queues one frame's media datagrams.
    pub fn push_frame(
        &mut self,
        datagrams: Vec<Vec<u8>>,
        target_bps: u64,
        frame_interval_us: u64,
        now_us: u64,
    ) {
        if let PacerPolicy::Strict(config) = self.policy {
            let bytes = datagrams.iter().map(Vec::len).sum::<usize>();
            self.make_room(bytes, config.max_queue_bytes);
            if self.budgeted_is_empty() {
                self.strict_last_us = Some(now_us);
                self.strict_credit_bytes = 0;
                self.strict_remainder = 0;
            }
            self.last_frame = self.last_frame.saturating_add(1);
            self.queue.reserve(datagrams.len());
            for datagram in datagrams {
                let (departure_id, wire_index, wire_kind) = wire_departure_and_tag(&datagram);
                self.queued_bytes = self.queued_bytes.saturating_add(datagram.len());
                self.queue.push_back(QueuedDatagram::with_tag(
                    datagram,
                    departure_id,
                    wire_index,
                    wire_kind,
                    DatagramClass::Media,
                    self.last_frame,
                ));
            }
            return;
        }

        self.frame_interval_us = frame_interval_us;
        self.wake(now_us);
        self.queue.reserve(datagrams.len());
        for datagram in datagrams {
            self.queued_bytes = self.queued_bytes.saturating_add(datagram.len());
            self.queue.push_back(QueuedDatagram::new(datagram, 0, DatagramClass::Media));
        }
        self.set_rate(target_bps);
    }

    /// Queues repairs ahead of any queued frame, after earlier repairs, at the
    /// same rate as frames.
    pub fn push_repair(&mut self, datagrams: Vec<Vec<u8>>, target_bps: u64, now_us: u64) {
        let datagrams = self.without_queued_shards(datagrams);
        if datagrams.is_empty() {
            return;
        }
        if let PacerPolicy::Strict(config) = self.policy {
            for datagram in datagrams {
                let len = datagram.len();
                if len > config.max_queue_bytes
                    || self.queued_bytes > config.max_queue_bytes.saturating_sub(len)
                {
                    continue;
                }
                if self.budgeted_is_empty() {
                    self.strict_last_us = Some(now_us);
                    self.strict_credit_bytes = 0;
                    self.strict_remainder = 0;
                }
                let (departure_id, wire_index, wire_kind) = wire_departure_and_tag(&datagram);
                self.queued_bytes = self.queued_bytes.saturating_add(len);
                self.repairs.push_back(QueuedDatagram::with_tag(
                    datagram,
                    departure_id,
                    wire_index,
                    wire_kind,
                    DatagramClass::Repair,
                    0,
                ));
            }
            return;
        }
        self.wake(now_us);
        for datagram in datagrams {
            self.queued_bytes = self.queued_bytes.saturating_add(datagram.len());
            self.repairs.push_back(QueuedDatagram::new(datagram, 0, DatagramClass::Repair));
        }
        self.set_rate(target_bps);
    }

    /// `repairs` less the video and parity shards already in the queue (or earlier in
    /// `repairs`). Zero-allocation stack path for typical small repair batches.
    fn without_queued_shards(&mut self, mut repairs: Vec<Vec<u8>>) -> Vec<Vec<u8>> {
        if repairs.is_empty() {
            return repairs;
        }
        if repairs.len() <= STACK_REPAIR_DEDUP_CAP {
            let mut active_keys =
                [((0u16, 0u32, 0u16, false), 0u8, 0usize); STACK_REPAIR_DEDUP_CAP];
            let mut keep = [true; STACK_REPAIR_DEDUP_CAP];
            let mut active = 0usize;
            let mut index_mask = 0u64;
            for (i, d) in repairs.iter().enumerate() {
                let Some(key) = shard_key(d) else { continue };
                let dup_in_batch =
                    active_keys.get(..active).is_some_and(|s| s.iter().any(|&(k, _, _)| k == key));
                if dup_in_batch {
                    if let Some(flag) = keep.get_mut(i) {
                        *flag = false;
                    }
                } else if let Some(slot) = active_keys.get_mut(active) {
                    let kind =
                        if key.3 { DatagramKind::Fec as u8 } else { DatagramKind::Video as u8 };
                    *slot = (key, kind, i);
                    index_mask |= 1u64 << (key.2 & 63);
                    active = active.saturating_add(1);
                }
            }
            if active > 0 && !self.budgeted_is_empty() {
                for q in self.repairs.iter().chain(self.queue.iter()) {
                    if q.wire_kind == 0 || ((index_mask >> (q.wire_index & 63)) & 1) == 0 {
                        continue;
                    }
                    let mut matched_pos = None;
                    for pos in 0..active {
                        if let Some(&(key, kind, _)) = active_keys.get(pos)
                            && q.wire_index == key.2
                            && q.wire_kind == kind
                            && shard_key_fast(&q.datagram) == Some(key)
                            && shard_key(&q.datagram) == Some(key)
                        {
                            matched_pos = Some(pos);
                            break;
                        }
                    }
                    if let Some(pos) = matched_pos {
                        if let Some(&(_, _, orig_i)) = active_keys.get(pos)
                            && let Some(flag) = keep.get_mut(orig_i)
                        {
                            *flag = false;
                        }
                        active = active.saturating_sub(1);
                        if pos != active
                            && let Some(&last) = active_keys.get(active)
                            && let Some(dst) = active_keys.get_mut(pos)
                        {
                            *dst = last;
                        }
                        if active == 0 {
                            break;
                        }
                        index_mask = 0;
                        for &(k, _, _) in active_keys.get(..active).unwrap_or_default() {
                            index_mask |= 1u64 << (k.2 & 63);
                        }
                    }
                }
            }
            let mut idx = 0usize;
            let before = repairs.len();
            repairs.retain(|_| {
                let k = keep.get(idx).copied().unwrap_or(true);
                idx = idx.saturating_add(1);
                k
            });
            self.repairs_already_queued = self
                .repairs_already_queued
                .saturating_add(before.saturating_sub(repairs.len()) as u64);
            return repairs;
        }
        if repairs.iter().all(|d| shard_key(d).is_none()) {
            return repairs;
        }
        let mut queued: HashSet<ShardKey> = self
            .repairs
            .iter()
            .chain(self.queue.iter())
            .filter_map(|q| shard_key(&q.datagram))
            .collect();
        let before = repairs.len();
        let kept: Vec<Vec<u8>> = repairs
            .into_iter()
            .filter(|d| shard_key(d).is_none_or(|key| queued.insert(key)))
            .collect();
        self.repairs_already_queued =
            self.repairs_already_queued.saturating_add(before.saturating_sub(kept.len()) as u64);
        kept
    }

    /// Repairs [`Pacer::push_repair`] skipped because the same shard was still queued,
    /// since the pacer began.
    pub fn repairs_already_queued(&self) -> u64 {
        self.repairs_already_queued
    }

    /// Strict mode, D2: drops whole unstarted frames, oldest first, until `incoming`
    /// more bytes fit under `max_queue_bytes` or no unstarted frame is left.
    fn make_room(&mut self, incoming: usize, max_queue_bytes: usize) {
        if self.queued_bytes.saturating_add(incoming) <= max_queue_bytes {
            return;
        }
        let started = self.started_frame;
        let mut rem_bytes = self.queued_bytes;
        let mut cur_frame = 0u64;
        let mut drop_through = 0u64;
        for d in &self.queue {
            if d.frame <= started {
                continue;
            }
            if d.frame != cur_frame {
                if rem_bytes.saturating_add(incoming) <= max_queue_bytes {
                    break;
                }
                cur_frame = d.frame;
                drop_through = cur_frame;
                self.frames_dropped = self.frames_dropped.saturating_add(1);
            }
            rem_bytes = rem_bytes.saturating_sub(d.datagram.len());
        }
        if drop_through == 0 {
            return;
        }
        let mut write = 0usize;
        let len = self.queue.len();
        for read in 0..len {
            let drop_it =
                self.queue.get(read).is_some_and(|d| d.frame > started && d.frame <= drop_through);
            if drop_it {
                if let Some(d) = self.queue.get_mut(read) {
                    self.queued_bytes = self.queued_bytes.saturating_sub(d.datagram.len());
                    self.dropped.push(std::mem::take(&mut d.datagram));
                }
            } else {
                if write != read {
                    self.queue.swap(write, read);
                }
                write = write.saturating_add(1);
            }
        }
        self.queue.truncate(write);
    }

    /// Whole frames the strict queue dropped at its limit (D2), since the pacer began.
    pub fn frames_dropped(&self) -> u64 {
        self.frames_dropped
    }

    /// The datagrams of frames dropped at the strict queue limit since the last call,
    /// never sent: the sender retires them so they are not read as loss.
    pub fn take_dropped(&mut self) -> Vec<Vec<u8>> {
        std::mem::take(&mut self.dropped)
    }

    /// Idle: what is pushed next starts at once.
    fn wake(&mut self, now_us: u64) {
        if self.budgeted_is_empty() {
            self.last_us = Some(now_us);
            self.budget_bytes = 0.0;
        }
    }

    /// `PACING_FACTOR` times the target, or faster when that would hold what is
    /// queued longer than `SPREAD_SHARE` of a frame interval or `MAX_SPREAD_US`.
    fn set_rate(&mut self, target_bps: u64) {
        let interval_us = if self.frame_interval_us == 0 { 16_667 } else { self.frame_interval_us };
        let window_us = (interval_us as f64 * SPREAD_SHARE).clamp(1_000.0, MAX_SPREAD_US);
        let floor = target_bps as f64 * PACING_FACTOR / 8.0 / 1e6;
        let fit = self.queued_bytes as f64 / window_us;
        self.rate_bytes_per_us = floor.max(fit);
        if self.budget_bytes <= 0.0 {
            self.budget_bytes = self.burst_bytes();
        }
    }

    /// Queues a media datagram with its transport-wide departure ID.
    pub fn enqueue_media(
        &mut self,
        datagram: Vec<u8>,
        departure_id: DepartureId,
        now_us: u64,
    ) -> bool {
        self.enqueue_budgeted(datagram, departure_id, DatagramClass::Media, now_us)
    }

    /// Queues an FEC parity datagram against the same strict wire budget.
    pub fn enqueue_fec(
        &mut self,
        datagram: Vec<u8>,
        departure_id: DepartureId,
        now_us: u64,
    ) -> bool {
        self.enqueue_budgeted(datagram, departure_id, DatagramClass::Fec, now_us)
    }

    /// Queues a repair/retransmission datagram against the same strict budget.
    pub fn enqueue_repair(
        &mut self,
        datagram: Vec<u8>,
        departure_id: DepartureId,
        now_us: u64,
    ) -> bool {
        self.enqueue_budgeted(datagram, departure_id, DatagramClass::Repair, now_us)
    }

    /// Queues a bandwidth or clock probe against the same strict budget.
    pub fn enqueue_probe(
        &mut self,
        datagram: Vec<u8>,
        departure_id: DepartureId,
        now_us: u64,
    ) -> bool {
        self.enqueue_budgeted(datagram, departure_id, DatagramClass::Probe, now_us)
    }

    /// Queues a handshake, input, or acknowledgement datagram.
    pub fn enqueue_control(
        &mut self,
        datagram: Vec<u8>,
        departure_id: DepartureId,
        now_us: u64,
    ) -> bool {
        if let PacerPolicy::Strict(config) = self.policy {
            let len = datagram.len();
            if len > config.max_control_bytes
                || self.control_queued_bytes > config.max_control_bytes.saturating_sub(len)
            {
                return false;
            }
            self.control_queued_bytes = self.control_queued_bytes.saturating_add(len);
            self.control_queue.push_back(QueuedDatagram::new(
                datagram,
                departure_id,
                DatagramClass::Control,
            ));
            let _ = now_us;
            return true;
        }

        if self.budgeted_is_empty() {
            self.last_us = Some(now_us);
            self.budget_bytes = 0.0;
        }
        self.queued_bytes = self.queued_bytes.saturating_add(datagram.len());
        self.queue.push_back(QueuedDatagram::new(datagram, departure_id, DatagramClass::Control));
        true
    }

    /// Queues a datagram by class.
    pub fn enqueue_datagram(
        &mut self,
        datagram: Vec<u8>,
        departure_id: DepartureId,
        class: DatagramClass,
        now_us: u64,
    ) -> bool {
        if class.is_budgeted() {
            self.enqueue_budgeted(datagram, departure_id, class, now_us)
        } else {
            self.enqueue_control(datagram, departure_id, now_us)
        }
    }

    fn enqueue_budgeted(
        &mut self,
        datagram: Vec<u8>,
        departure_id: DepartureId,
        class: DatagramClass,
        now_us: u64,
    ) -> bool {
        debug_assert!(class.is_budgeted());
        if let PacerPolicy::Strict(config) = self.policy {
            let len = datagram.len();
            if len > config.max_queue_bytes
                || self.queued_bytes > config.max_queue_bytes.saturating_sub(len)
            {
                return false;
            }
            if self.budgeted_is_empty() {
                self.strict_last_us = Some(now_us);
                self.strict_credit_bytes = 0;
                self.strict_remainder = 0;
            }
        } else if self.budgeted_is_empty() {
            self.last_us = Some(now_us);
            self.budget_bytes = 0.0;
        }
        self.queued_bytes = self.queued_bytes.saturating_add(datagram.len());
        self.queue.push_back(QueuedDatagram::new(datagram, departure_id, class));
        true
    }

    fn burst_bytes(&self) -> f64 {
        let head = self.front_budgeted().map_or(0, |d| d.datagram.len()) as f64;
        (self.rate_bytes_per_us * BURST_US as f64).max(head * MIN_BURST_DATAGRAMS as f64)
    }

    /// The datagrams due now, in FIFO order. Metadata is discarded for this
    /// compatibility API; use [`Pacer::due_with_metadata`] for departure IDs.
    pub fn due(&mut self, now_us: u64) -> Vec<Vec<u8>> {
        let mut out = Vec::new();
        self.drain_due(now_us, |d| out.push(d.datagram));
        out
    }

    /// The datagrams due now, retaining class and departure ID metadata.
    pub fn due_with_metadata(&mut self, now_us: u64) -> Vec<PacedDatagram> {
        let mut out = Vec::new();
        self.drain_due(now_us, |d| out.push(d.into_public()));
        out
    }

    fn drain_due(&mut self, now_us: u64, mut emit: impl FnMut(QueuedDatagram)) {
        if matches!(self.policy, PacerPolicy::Strict(_)) {
            self.drain_due_strict(now_us, emit);
            return;
        }
        if self.budgeted_is_empty() {
            return;
        }
        let last = self.last_us.unwrap_or(now_us);
        let elapsed = now_us.saturating_sub(last) as f64;
        self.last_us = Some(now_us);
        self.budget_bytes = (self.budget_bytes + elapsed * self.rate_bytes_per_us)
            .min(self.burst_bytes().max(self.budget_bytes));
        while self.budget_bytes > 0.0 {
            let Some((datagram, from_repairs)) = self.pop_front_budgeted() else { break };
            self.budget_bytes -= datagram.datagram.len() as f64;
            self.queued_bytes = self.queued_bytes.saturating_sub(datagram.datagram.len());
            if !from_repairs && datagram.class.is_frame() {
                self.frame_datagrams_sent = self.frame_datagrams_sent.saturating_add(1);
            }
            emit(datagram);
        }
        if self.budgeted_is_empty() {
            self.budget_bytes = 0.0;
        }
    }

    fn drain_due_strict(&mut self, now_us: u64, mut emit: impl FnMut(QueuedDatagram)) {
        while let Some(datagram) = self.control_queue.pop_front() {
            self.control_queued_bytes =
                self.control_queued_bytes.saturating_sub(datagram.datagram.len());
            emit(datagram);
        }

        if self.budgeted_is_empty() {
            return;
        }
        let last = self.strict_last_us.unwrap_or(now_us);
        self.refill_strict(now_us, last);
        while let Some(datagram) = self.front_budgeted() {
            let len = datagram.datagram.len() as u64;
            if self.strict_credit_bytes < len {
                break;
            }
            let Some((datagram, from_repairs)) = self.pop_front_budgeted() else {
                break;
            };
            let dg_len = datagram.datagram.len();
            self.strict_credit_bytes = self.strict_credit_bytes.saturating_sub(len);
            self.queued_bytes = self.queued_bytes.saturating_sub(dg_len);
            if !from_repairs && datagram.class.is_frame() {
                self.frame_datagrams_sent = self.frame_datagrams_sent.saturating_add(1);
            }
            self.started_frame = self.started_frame.max(datagram.frame);
            emit(datagram);
        }
        if self.budgeted_is_empty() {
            self.strict_credit_bytes = 0;
            self.strict_remainder = 0;
            self.strict_last_us = None;
        }
    }

    /// Strict only: `bytes` left outside the queue and still count against the one wire budget.
    pub fn charge(&mut self, bytes: usize, now_us: u64) {
        let PacerPolicy::Strict(config) = self.policy else { return };
        if config.rate_bps == 0 || bytes == 0 {
            return;
        }
        if let Some(last) = self.strict_last_us {
            self.refill_strict(now_us, last);
        }
        let bytes_u64 = bytes as u64;
        let paid = self.strict_credit_bytes.min(bytes_u64);
        self.strict_credit_bytes = self.strict_credit_bytes.saturating_sub(paid);
        let owed = u128::from(bytes_u64.saturating_sub(paid));
        if owed == 0 {
            return;
        }
        let wait = owed.saturating_mul(MICROBITS_PER_BYTE_US).div_ceil(u128::from(config.rate_bps));
        let wait = u64::try_from(wait).unwrap_or(u64::MAX);
        self.strict_charged_until_us =
            self.strict_charged_until_us.max(now_us).saturating_add(wait);
    }

    fn refill_strict(&mut self, now_us: u64, last_us: u64) {
        let PacerPolicy::Strict(config) = self.policy else { return };
        let elapsed = now_us.saturating_sub(last_us.max(self.strict_charged_until_us)) as u128;
        if config.rate_bps == 0 || elapsed == 0 {
            return;
        }
        let numerator = elapsed
            .saturating_mul(config.rate_bps as u128)
            .saturating_add(self.strict_remainder as u128);
        let added = numerator / MICROBITS_PER_BYTE_US;
        self.strict_remainder = (numerator % MICROBITS_PER_BYTE_US) as u64;
        let head_len = self.front_budgeted().map_or(0, |d| d.datagram.len());
        let cap = config.burst_bytes.max(head_len) as u128;
        let credit = u128::from(self.strict_credit_bytes).saturating_add(added).min(cap);
        self.strict_credit_bytes = u64::try_from(credit).unwrap_or(u64::MAX);
        self.strict_last_us = Some(now_us);
    }

    /// When the next datagram is due.
    pub fn next_deadline_us(&self) -> Option<u64> {
        if let PacerPolicy::Strict(config) = self.policy {
            if !self.control_queue.is_empty() {
                return Some(self.strict_last_us.unwrap_or(0));
            }
            let head = self.front_budgeted()?.datagram.len() as u64;
            let last = self.strict_last_us?;
            if self.strict_credit_bytes >= head {
                return Some(last);
            }
            if config.rate_bps == 0 {
                return None;
            }
            let last = last.max(self.strict_charged_until_us);
            let need = u128::from(head.saturating_sub(self.strict_credit_bytes));
            let numerator = need
                .saturating_mul(MICROBITS_PER_BYTE_US)
                .saturating_sub(u128::from(self.strict_remainder));
            let rate = u128::from(config.rate_bps);
            let wait = numerator
                .saturating_add(rate.saturating_sub(1))
                .checked_div(rate)
                .unwrap_or(u128::MAX);
            let wait = u64::try_from(wait).unwrap_or(u64::MAX);
            return Some(last.saturating_add(wait.max(1)));
        }

        self.front_budgeted()?;
        let last = self.last_us?;
        if self.budget_bytes > 0.0 {
            return Some(last);
        }
        let need = -self.budget_bytes + 1.0;
        let wait = f64_to_u64_clamped((need / self.rate_bytes_per_us.max(1e-6)).ceil());
        Some(last.saturating_add(wait.max(1)))
    }

    /// Whether all queues are empty.
    pub fn is_empty(&self) -> bool {
        self.repairs.is_empty() && self.queue.is_empty() && self.control_queue.is_empty()
    }

    /// Total queued wire bytes, including bounded control traffic.
    pub fn queued_bytes(&self) -> usize {
        self.queued_bytes.saturating_add(self.control_queued_bytes)
    }

    /// How many of the datagrams `due` returned since the last call were frame
    /// datagrams rather than repairs (for per-frame send times).
    pub fn take_frame_datagrams_sent(&mut self) -> usize {
        std::mem::take(&mut self.frame_datagrams_sent)
    }

    /// Drops everything queued (the session ended).
    pub fn clear(&mut self) {
        self.repairs.clear();
        self.queue.clear();
        self.control_queue.clear();
        self.queued_bytes = 0;
        self.control_queued_bytes = 0;
        self.budget_bytes = 0.0;
        self.strict_credit_bytes = 0;
        self.strict_remainder = 0;
        self.last_us = None;
        self.strict_last_us = None;
        self.strict_charged_until_us = 0;
    }

    /// The queued frame datagrams, in send order (repairs excluded).
    pub fn queued(&self) -> impl Iterator<Item = &[u8]> {
        self.queue.iter().filter(|d| d.class.is_frame()).map(|d| d.datagram.as_slice())
    }

    /// Takes the queued frame datagrams `stale` picks, in order.
    pub fn take_where(&mut self, mut stale: impl FnMut(&[u8]) -> bool) -> Vec<Vec<u8>> {
        let mut taken = Vec::new();
        let mut write = 0usize;
        let len = self.queue.len();
        for read in 0..len {
            let take_it =
                self.queue.get(read).is_some_and(|d| d.class.is_frame() && stale(&d.datagram));
            if take_it {
                if let Some(d) = self.queue.get_mut(read) {
                    self.queued_bytes = self.queued_bytes.saturating_sub(d.datagram.len());
                    taken.push(std::mem::take(&mut d.datagram));
                }
            } else {
                if write != read {
                    self.queue.swap(write, read);
                }
                write = write.saturating_add(1);
            }
        }
        self.queue.truncate(write);
        if self.budgeted_is_empty() {
            self.budget_bytes = 0.0;
            self.strict_credit_bytes = 0;
            self.strict_remainder = 0;
            self.strict_last_us = None;
        }
        taken
    }
}

/// A video or parity shard: (stream, frame, shard index, parity).
type ShardKey = (u16, u32, u16, bool);

/// Fast unvalidated prefilter extracting `(stream, frame, index, parity)` from the
/// 16-byte wire header; matches are confirmed via [`shard_key`].
#[inline]
fn shard_key_fast(datagram: &[u8]) -> Option<ShardKey> {
    let hdr = datagram.get(..HEADER_LEN)?;
    let kind = *hdr.get(1)?;
    let parity = if kind == DatagramKind::Video as u8 {
        false
    } else if kind == DatagramKind::Fec as u8 {
        true
    } else {
        return None;
    };
    let stream = u16::from_le_bytes([*hdr.get(2)?, *hdr.get(3)?]);
    let frame = u32::from_le_bytes([*hdr.get(4)?, *hdr.get(5)?, *hdr.get(6)?, *hdr.get(7)?]);
    let index = u16::from_le_bytes([*hdr.get(8)?, *hdr.get(9)?]);
    Some((stream, frame, index, parity))
}

fn shard_key(datagram: &[u8]) -> Option<ShardKey> {
    let (header, _) = DatagramHeader::decode(datagram).ok()?;
    match header.kind {
        DatagramKind::Video => Some((header.stream, header.frame, header.index, false)),
        DatagramKind::Fec => Some((header.stream, header.frame, header.index, true)),
        _ => None,
    }
}

#[inline]
fn wire_shard_tag(datagram: &[u8]) -> (u16, u8) {
    let Some(hdr) = datagram.get(..HEADER_LEN) else { return (0, 0) };
    let kind = hdr.get(1).copied().unwrap_or(0);
    if kind != DatagramKind::Video as u8 && kind != DatagramKind::Fec as u8 {
        return (0, 0);
    }
    let idx =
        u16::from_le_bytes([hdr.get(8).copied().unwrap_or(0), hdr.get(9).copied().unwrap_or(0)]);
    (idx, kind)
}

#[inline]
fn wire_departure_and_tag(datagram: &[u8]) -> (DepartureId, u16, u8) {
    match DatagramHeader::decode(datagram) {
        Ok((header, _)) => {
            let kind = match header.kind {
                DatagramKind::Video => DatagramKind::Video as u8,
                DatagramKind::Fec => DatagramKind::Fec as u8,
                _ => 0,
            };
            (header.transport_seq, if kind != 0 { header.index } else { 0 }, kind)
        }
        Err(_) => (0, 0, 0),
    }
}

#[cfg(test)]
#[path = "pacer_tests.rs"]
mod tests;
