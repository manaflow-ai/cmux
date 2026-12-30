//! Pending frame shard storage, prefix decoding, and RTT estimation helpers
//! extracted from [`crate::reassembly`].

use std::collections::VecDeque;

use cmux_rd_proto::{FRAME_LTR_PREFIX_LEN, FRAME_PREFIX_LEN, FrameBody};

use crate::reassembly::{MAX_PENDING_BYTES, MIN_REPAIR_FRAMES, REPAIR_MARGIN_US, TIMING_SAMPLES};

/// Top bit of `FrameBody`'s encoded `au_len` marking an inline LTR token.
const TOKEN_FLAG: u32 = 1 << 31;

/// Parsed `FrameBody` prefix stripped on shard 0 so `InOrder::buf` holds raw access-unit bytes.
#[derive(Debug, Clone, Copy)]
pub(crate) struct ParsedPrefix {
    pub(crate) raw: [u8; FRAME_LTR_PREFIX_LEN],
    pub(crate) prefix_len: u8,
    pub(crate) au_len: usize,
    pub(crate) t_capture_us: u64,
    pub(crate) ref_frame: u32,
    pub(crate) ltr_token: Option<u64>,
}

/// Storage for a pending frame's received shards.
#[derive(Debug)]
pub(crate) enum ShardStore {
    /// Fast path: data shards `0..prefix_count` arrived strictly in order and live
    /// contiguously in `buf` (with shard 0's prefix stripped into `parsed`), eliminating
    /// per-shard `Vec<u8>` allocations and 240 KiB `copy_within` shifts on completion.
    InOrder { buf: Vec<u8>, prefix_count: u16, parsed: Option<ParsedPrefix> },
    /// General path: out-of-order arrival or parity shard arrived before all data
    /// shards completed. Length is always `total` (`count + fec_count`).
    Sparse(Vec<Option<Vec<u8>>>),
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct NackMark {
    pub(crate) at_us: u64,
    pub(crate) first_us: u64,
    pub(crate) times: u8,
}

#[derive(Debug)]
pub(crate) struct Pending {
    pub(crate) away_base_us: u64,
    pub(crate) first_seen_us: u64,
    pub(crate) last_seen_us: u64,
    pub(crate) complete_us: Option<u64>,
    pub(crate) highest_index: u16,
    /// Lazily allocated on the first NACK emitted for this frame.
    pub(crate) nacked: Vec<Option<NackMark>>,
    /// Lazily allocated on the first out-of-order gap observed for this frame.
    pub(crate) gap_seen_us: Vec<Option<u64>>,
    pub(crate) flags: u8,
    pub(crate) count: u16,
    pub(crate) total: u16,
    pub(crate) blocks: u16,
    pub(crate) shard_len: Option<usize>,
    pub(crate) received_total: u16,
    pub(crate) received_data: u16,
    pub(crate) decodable: bool,
    /// Per-block received counts for multi-block frames (`blocks > 1`); empty when `blocks == 1`.
    pub(crate) block_received: Vec<u16>,
    pub(crate) blocks_ready: u16,
    pub(crate) store: ShardStore,
    pub(crate) held: usize,
    pub(crate) body: Option<Result<FrameBody, ()>>,
}

impl Pending {
    #[inline]
    pub(crate) fn has_shard(&self, i: usize) -> bool {
        match &self.store {
            ShardStore::InOrder { prefix_count, .. } => i < usize::from(*prefix_count),
            ShardStore::Sparse(shards) => shards.get(i).is_some_and(Option::is_some),
        }
    }

    pub(crate) fn insert_shard(&mut self, index: usize, payload: &[u8]) {
        let count = usize::from(self.count);
        let total = usize::from(self.total);
        match &mut self.store {
            ShardStore::InOrder { buf, prefix_count, parsed }
                if index == usize::from(*prefix_count) && index < count =>
            {
                if *prefix_count == 0 {
                    if let Some((plen, au_len, t_capture_us, ref_frame, ltr_token)) =
                        parse_frame_prefix(payload)
                        && let Some(raw_slice) = payload.get(..plen)
                    {
                        let mut raw = [0u8; FRAME_LTR_PREFIX_LEN];
                        if let Some(dst) = raw.get_mut(..plen) {
                            dst.copy_from_slice(raw_slice);
                        }
                        *parsed = Some(ParsedPrefix {
                            raw,
                            prefix_len: u8::try_from(plen).unwrap_or(0),
                            au_len,
                            t_capture_us,
                            ref_frame,
                            ltr_token,
                        });
                        let target = payload
                            .len()
                            .saturating_mul(count)
                            .saturating_sub(plen)
                            .min(MAX_PENDING_BYTES);
                        buf.reserve(target);
                        buf.extend_from_slice(payload.get(plen..).unwrap_or_default());
                    } else {
                        if count > 1 && !payload.is_empty() {
                            buf.reserve(payload.len().saturating_mul(count).min(MAX_PENDING_BYTES));
                        }
                        buf.extend_from_slice(payload);
                    }
                } else {
                    buf.extend_from_slice(payload);
                }
                *prefix_count = prefix_count.saturating_add(1);
            }
            ShardStore::InOrder { buf, prefix_count, parsed } => {
                let mut shards = vec![None; total];
                let existing = usize::from(*prefix_count);
                if existing > 0 {
                    let slen = self.shard_len.unwrap_or(0);
                    if slen == 0 {
                        for slot in shards.iter_mut().take(existing) {
                            *slot = Some(Vec::new());
                        }
                    } else if let Some(p) = *parsed {
                        let plen = usize::from(p.prefix_len);
                        let tail0 = slen.saturating_sub(plen);
                        let mut s0 = Vec::with_capacity(slen);
                        s0.extend_from_slice(p.raw.get(..plen).unwrap_or_default());
                        s0.extend_from_slice(buf.get(..tail0).unwrap_or_default());
                        if let Some(slot0) = shards.first_mut() {
                            *slot0 = Some(s0);
                        }
                        let rest = buf.get(tail0..).unwrap_or_default();
                        for (slot, chunk) in shards
                            .iter_mut()
                            .skip(1)
                            .take(existing.saturating_sub(1))
                            .zip(rest.chunks_exact(slen))
                        {
                            *slot = Some(chunk.to_vec());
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
        self.received_total = self.received_total.saturating_add(1);
        if index < count {
            self.received_data = self.received_data.saturating_add(1);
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
                let block = if index < count {
                    index.checked_rem(blocks).unwrap_or(0)
                } else {
                    index.saturating_sub(count).checked_rem(blocks).unwrap_or(0)
                };
                let needed = if block < count {
                    count
                        .saturating_sub(1)
                        .saturating_sub(block)
                        .checked_div(blocks)
                        .unwrap_or(0)
                        .saturating_add(1)
                } else {
                    0
                };
                if let Some(cnt) = self.block_received.get_mut(block) {
                    *cnt = cnt.saturating_add(1);
                    if usize::from(*cnt) == needed {
                        self.blocks_ready = self.blocks_ready.saturating_add(1);
                    }
                }
                if self.received_data >= self.count || self.blocks_ready >= self.blocks {
                    self.decodable = true;
                }
            }
        }
    }
}

/// A smoothed round trip and its variation, as TCP keeps them (RFC 6298).
#[derive(Debug, Clone, Default)]
pub struct RttEstimator {
    pub(crate) srtt_us: u64,
    pub(crate) rttvar_us: u64,
    pub(crate) samples: u32,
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

pub(crate) fn median_stack(samples: &VecDeque<u64>) -> Option<u64> {
    let n = samples.len();
    if n == 0 {
        return None;
    }
    let mut buf = [0u64; TIMING_SAMPLES];
    let mut len = 0usize;
    for &v in samples {
        if let Some(slot) = buf.get_mut(len) {
            *slot = v;
            len = len.saturating_add(1);
        }
    }
    let slice = buf.get_mut(..len)?;
    slice.sort_unstable();
    slice.get(len / 2).copied()
}

/// Parses the `FrameBody` prefix (16 or 24 bytes) directly from a slice without copying.
#[inline]
pub(crate) fn parse_frame_prefix(bytes: &[u8]) -> Option<(usize, usize, u64, u32, Option<u64>)> {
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
pub(crate) fn decode_from_shards(data_shards: &[Option<Vec<u8>>]) -> Result<FrameBody, ()> {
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
    remaining = remaining.saturating_sub(take);
    for shard in data_shards.iter().skip(1).flatten() {
        if remaining == 0 {
            break;
        }
        let take = shard.len().min(remaining);
        access_unit.extend_from_slice(shard.get(..take).unwrap_or_default());
        remaining = remaining.saturating_sub(take);
    }
    if remaining != 0 {
        return Err(());
    }
    Ok(FrameBody { t_capture_us, ref_frame, ltr_token, access_unit })
}
