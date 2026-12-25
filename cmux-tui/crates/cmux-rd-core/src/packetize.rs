//! Splits one encoded frame into `cmux.rd/1` datagrams: data shards sized to
//! the session's `max_datagram`, then parity shards of the same size. A frame
//! of one shard without parity is not padded.

use cmux_rd_proto::{
    DatagramHeader, DatagramKind, FRAME_LTR_PREFIX_LEN, FRAME_PREFIX_LEN, FrameBody, HEADER_LEN,
    MAX_FRAME_SHARDS, fec_blocks,
};

use crate::fec::{self, FecError, MAX_SHARDS};

/// Top bit of `FrameBody`'s encoded `au_len` marking an inline LTR token.
const TOKEN_FLAG: u32 = 1 << 31;

/// Packetizer state for one display stream.
#[derive(Debug, Clone)]
pub struct Packetizer {
    stream: u16,
    max_datagram: usize,
    next_transport_seq: u16,
    /// Shards go out as upstream media (rd change C4).
    upstream: bool,
    /// The viewer takes frames over one FEC block in several blocks (cap `fec.blocks`).
    fec_blocks: bool,
}

/// The datagrams of one frame, ready to send in order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PacketizedFrame {
    pub frame: u32,
    pub datagrams: Vec<Vec<u8>>,
    /// Transport sequence number of the first datagram (they are consecutive).
    pub first_transport_seq: u16,
    pub data_shards: u16,
    pub parity_shards: u16,
}

/// Why a frame cannot be packetized.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PacketizeError {
    /// The frame needs more than `MAX_FRAME_SHARDS` shards at this datagram size.
    FrameTooLarge,
    Fec(FecError),
}

impl Packetizer {
    /// `max_datagram` comes from the link (1152 or 1332 bytes); tests may use
    /// smaller values, never below 64.
    pub fn new(stream: u16, max_datagram: usize) -> Self {
        Self {
            stream,
            max_datagram: max_datagram.max(64),
            next_transport_seq: 0,
            upstream: false,
            fec_blocks: false,
        }
    }

    /// Payload bytes per shard.
    pub fn shard_len(&self) -> usize {
        self.max_datagram - HEADER_LEN
    }

    /// Reserves `n` transport sequence numbers for datagrams that are not
    /// frame shards (input acks, cursor, probes) and returns the first.
    pub fn reserve_transport_seq(&mut self, n: u16) -> u16 {
        let first = self.next_transport_seq;
        self.next_transport_seq = self.next_transport_seq.wrapping_add(n);
        first
    }

    /// The display stream the next frames belong to. One packetizer serves
    /// every stream of a peer, so transport sequence numbers stay one space
    /// for transport-wide feedback.
    pub fn set_stream(&mut self, stream: u16) {
        self.stream = stream;
    }

    /// Upstream mode (rd change C4): every shard, data and parity, goes out
    /// as `DatagramKind::UpMedia` (viewer to host media).
    pub fn set_upstream(&mut self, upstream: bool) {
        self.upstream = upstream;
    }

    /// Frames over one FEC block keep their parity, split across interleaved
    /// blocks: only when the viewer offered cap `fec.blocks` (an older viewer
    /// refuses such headers).
    pub fn set_fec_blocks(&mut self, on: bool) {
        self.fec_blocks = on;
    }

    /// Splits `body` into data shards plus `parity` parity shards.
    ///
    /// Writes `FrameBody` header and `access_unit` slices straight into output
    /// datagrams and encodes FEC parity directly into parity datagrams (zero
    /// intermediate `FrameBody::encode` or shard-copy allocations).
    pub fn packetize(
        &mut self,
        frame: u32,
        flags: u8,
        body: &FrameBody,
        parity: usize,
    ) -> Result<PacketizedFrame, PacketizeError> {
        let shard_len = self.shard_len();
        let prefix_len =
            if body.ltr_token.is_some() { FRAME_LTR_PREFIX_LEN } else { FRAME_PREFIX_LEN };
        let encoded_len = prefix_len.saturating_add(body.access_unit.len());
        let data_shards = encoded_len.div_ceil(shard_len).max(1);
        if data_shards > MAX_FRAME_SHARDS as usize {
            return Err(PacketizeError::FrameTooLarge);
        }
        // A frame larger than one FEC block (a big keyframe) is split across interleaved
        // blocks, each with at least one parity shard, when the viewer takes them (design
        // D6); else it keeps the parity that fits its one block (none past 254 data
        // shards) and NACKs and recovery cover the rest.
        let parity = if data_shards + parity <= MAX_SHARDS || parity == 0 {
            parity
        } else if self.fec_blocks {
            let parity = parity.min(data_shards).min(MAX_FRAME_SHARDS as usize);
            let blocks = fec_blocks(data_shards as u16, parity as u16);
            parity.max(blocks).min(data_shards)
        } else {
            MAX_SHARDS.saturating_sub(data_shards)
        };
        let blocks = if parity == 0 { 1 } else { fec_blocks(data_shards as u16, parity as u16) };

        let count = data_shards as u16;
        let fec_count = parity as u16;
        let first_transport_seq = self.reserve_transport_seq(count + fec_count);
        let data_kind = if self.upstream { DatagramKind::UpMedia } else { DatagramKind::Video };
        let parity_kind = if self.upstream { DatagramKind::UpMedia } else { DatagramKind::Fec };
        let pad_last = data_shards > 1 || parity > 0;

        let mut prefix = [0u8; FRAME_LTR_PREFIX_LEN];
        let mut raw_len =
            u32::try_from(body.access_unit.len()).unwrap_or(u32::MAX).min(!TOKEN_FLAG);
        if body.ltr_token.is_some() {
            raw_len |= TOKEN_FLAG;
        }
        if let Some(dst) = prefix.get_mut(0..4) {
            dst.copy_from_slice(&raw_len.to_le_bytes());
        }
        if let Some(dst) = prefix.get_mut(4..12) {
            dst.copy_from_slice(&body.t_capture_us.to_le_bytes());
        }
        if let Some(dst) = prefix.get_mut(12..16) {
            dst.copy_from_slice(&body.ref_frame.to_le_bytes());
        }
        if let Some(token) = body.ltr_token
            && let Some(dst) = prefix.get_mut(16..24)
        {
            dst.copy_from_slice(&token.to_le_bytes());
        }

        let mut datagrams = Vec::with_capacity(data_shards + parity);
        let au = body.access_unit.as_slice();

        // Shard 0 carries the 16/24-byte FrameBody prefix plus the start of `access_unit`.
        // `max_datagram >= 64` guarantees `shard_len >= 48 >= FRAME_LTR_PREFIX_LEN`.
        {
            let header = DatagramHeader {
                flags,
                kind: data_kind,
                stream: self.stream,
                frame,
                index: 0,
                count,
                fec_count,
                transport_seq: first_transport_seq,
            };
            let au_take = shard_len.saturating_sub(prefix_len).min(au.len());
            let used = prefix_len + au_take;
            let payload_len = if pad_last { shard_len } else { used };
            let mut out = Vec::with_capacity(HEADER_LEN + payload_len);
            header.encode_into(&mut out);
            out.extend_from_slice(prefix.get(..prefix_len).unwrap_or_default());
            out.extend_from_slice(au.get(..au_take).unwrap_or_default());
            if pad_last && used < shard_len {
                out.resize(HEADER_LEN + shard_len, 0);
            }
            datagrams.push(out);
        }

        // Remaining data shards slice `access_unit` directly with a single copy per datagram.
        for index in 1..data_shards {
            let header = DatagramHeader {
                flags,
                kind: data_kind,
                stream: self.stream,
                frame,
                index: index as u16,
                count,
                fec_count,
                transport_seq: first_transport_seq.wrapping_add(index as u16),
            };
            let au_start = index * shard_len - prefix_len;
            let au_end = (au_start + shard_len).min(au.len());
            let slice = au.get(au_start..au_end).unwrap_or_default();
            let mut out = Vec::with_capacity(HEADER_LEN + shard_len);
            header.encode_into(&mut out);
            out.extend_from_slice(slice);
            if slice.len() < shard_len {
                out.resize(HEADER_LEN + shard_len, 0);
            }
            datagrams.push(out);
        }

        if parity > 0 {
            for p in 0..parity {
                let index = data_shards + p;
                let header = DatagramHeader {
                    flags,
                    kind: parity_kind,
                    stream: self.stream,
                    frame,
                    index: index as u16,
                    count,
                    fec_count,
                    transport_seq: first_transport_seq.wrapping_add(index as u16),
                };
                let mut out = vec![0u8; HEADER_LEN + shard_len];
                if let Some(dst) = out.get_mut(..HEADER_LEN) {
                    dst.copy_from_slice(&header.encode());
                }
                datagrams.push(out);
            }
            let (data_dgs, parity_dgs) = datagrams.split_at_mut(data_shards);
            let mut data_refs: Vec<&[u8]> = Vec::with_capacity(data_shards);
            for dg in data_dgs.iter() {
                if let Some(payload) = dg.get(HEADER_LEN..) {
                    data_refs.push(payload);
                }
            }
            let mut parity_refs: Vec<&mut [u8]> = Vec::with_capacity(parity);
            for dg in parity_dgs.iter_mut() {
                if let Some(payload) = dg.get_mut(HEADER_LEN..) {
                    parity_refs.push(payload);
                }
            }
            fec::encode_blocks_into(&data_refs, &mut parity_refs, blocks)
                .map_err(PacketizeError::Fec)?;
        }

        Ok(PacketizedFrame {
            frame,
            datagrams,
            first_transport_seq,
            data_shards: count,
            parity_shards: fec_count,
        })
    }
}

/// Parity shards for a frame of `data_shards` shards at a measured loss rate
/// (0.0 to 1.0): none on a clean path, then 10 % to 50 % of the data shards,
/// at least one shard for keyframes and refinement frames on a lossy path. A
/// frame over one FEC block keeps its share: [`Packetizer::packetize`] splits it
/// across interleaved blocks when the viewer takes them (cap `fec.blocks`), else
/// cuts it to what one block holds.
pub fn parity_for(data_shards: usize, loss: f64, important: bool) -> usize {
    if loss <= 0.001 {
        return 0;
    }
    let ratio = (loss * 3.0).clamp(0.10, 0.50);
    let n = (data_shards as f64 * ratio).ceil() as usize;
    let n = if important { n.max(1) } else { n };
    n.min(MAX_FRAME_SHARDS as usize)
}
