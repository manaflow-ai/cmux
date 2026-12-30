//! TCP wire helpers for the [`super::Pacer`]: where a packet's TCP header starts, a pure ACK
//! built from a template packet, and one's-complement checksum updates.

use std::net::IpAddr;

use super::TCP;
use crate::udp::{carry_add_u64, checksum_add_u64, checksum_finish_u64};

/// Where the TCP header of a packet [`super::segment`] parses starts.
pub(super) fn tcp_offset(packet: &[u8]) -> Option<usize> {
    let offset = match packet.first()? >> 4 {
        4 => usize::from(packet.first()? & 0x0F).saturating_mul(4),
        6 => 40,
        _ => return None,
    };
    (packet.len() >= offset.checked_add(20)?).then_some(offset)
}

/// A pure ACK (20-byte TCP header, no options) with `template`'s addresses
/// and ports.
pub(super) fn pure_ack(template: &[u8], seq: u32, ack: u32, window: u16) -> Option<Vec<u8>> {
    let ip = tcp_offset(template)?;
    let total_len = ip.checked_add(20)?;
    let mut packet = template.get(..total_len)?.to_vec();
    let is_v4 = packet.first().copied()? >> 4 == 4;
    let mut sum = 0u64;
    if is_v4 {
        let total = u16::try_from(total_len).ok()?;
        packet.get_mut(2..4)?.copy_from_slice(&total.to_be_bytes());
        packet.get_mut(10..12)?.fill(0);
        let header_sum = checksum_finish_u64(checksum_add_u64(0, packet.get(..ip)?));
        packet.get_mut(10..12)?.copy_from_slice(&header_sum.to_be_bytes());
        sum = checksum_add_u64(sum, packet.get(12..20)?);
    } else {
        packet.get_mut(4..6)?.copy_from_slice(&20u16.to_be_bytes());
        sum = checksum_add_u64(sum, packet.get(8..40)?);
    }
    sum = carry_add_u64(sum, u64::from(TCP).saturating_add(20));
    let tcp = packet.get_mut(ip..)?;
    tcp.get_mut(4..8)?.copy_from_slice(&seq.to_be_bytes());
    tcp.get_mut(8..12)?.copy_from_slice(&ack.to_be_bytes());
    *tcp.get_mut(12)? = 5 << 4;
    *tcp.get_mut(13)? = 0x10;
    tcp.get_mut(14..16)?.copy_from_slice(&window.to_be_bytes());
    tcp.get_mut(16..20)?.fill(0);
    sum = checksum_add_u64(sum, tcp);
    let tcp_sum = checksum_finish_u64(sum);
    tcp.get_mut(16..18)?.copy_from_slice(&tcp_sum.to_be_bytes());
    Some(packet)
}

/// A one's-complement checksum after 16-bit words changed from `old` to
/// `new` (RFC 1624, eqn. 3).
#[inline]
pub(super) fn checksum_replace(checksum: u16, old: &[u16], new: &[u16]) -> u16 {
    let mut sum = u32::from(!checksum);
    for (&o, &n) in old.iter().zip(new) {
        sum = sum.wrapping_add(u32::from(!o)).wrapping_add(u32::from(n));
    }
    let s = (sum & 0xFFFF).wrapping_add(sum >> 16);
    let s = (s & 0xFFFF).wrapping_add(s >> 16);
    !u16::try_from(s).unwrap_or(0)
}

/// The parts of a TCP segment the pacer reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Segment {
    pub source: (IpAddr, u16),
    pub destination: (IpAddr, u16),
    pub seq: u32,
    pub ack: Option<u32>,
    /// Sequence space the segment occupies (payload, SYN and FIN).
    pub len: u32,
    pub reset: bool,
    pub syn: bool,
    /// The window field as sent (unscaled).
    pub window: u16,
}

/// Parse the TCP segment in an IPv4 or IPv6 packet.
pub(crate) fn segment(packet: &[u8]) -> Option<Segment> {
    let (source, destination, protocol, header_len, total): (IpAddr, IpAddr, u8, usize, usize) =
        match packet.first()? >> 4 {
            4 if packet.len() >= 20 => {
                let source: [u8; 4] = packet.get(12..16)?.try_into().ok()?;
                let destination: [u8; 4] = packet.get(16..20)?.try_into().ok()?;
                let total = usize::from(be16(packet, 2)?);
                let header_len = usize::from(packet.first()? & 0x0F).saturating_mul(4);
                (source.into(), destination.into(), *packet.get(9)?, header_len, total)
            }
            6 if packet.len() >= 40 => {
                let source: [u8; 16] = packet.get(8..24)?.try_into().ok()?;
                let destination: [u8; 16] = packet.get(24..40)?.try_into().ok()?;
                let total = 40usize.saturating_add(usize::from(be16(packet, 4)?));
                (source.into(), destination.into(), *packet.get(6)?, 40, total)
            }
            _ => return None,
        };
    let tcp = packet.get(header_len..total.min(packet.len()))?;
    if protocol != TCP {
        return None;
    }
    let (header, _) = tcp.split_first_chunk::<20>()?;
    let [s0, s1, d0, d1, q0, q1, q2, q3, a0, a1, a2, a3, offset, flags, w0, w1, ..] = *header;
    let data_offset = usize::from(offset >> 4).saturating_mul(4);
    let payload = tcp.len().checked_sub(data_offset)?;
    let syn_fin = u32::from(flags & 0x02 != 0).saturating_add(u32::from(flags & 0x01 != 0));
    Some(Segment {
        source: (source, u16::from_be_bytes([s0, s1])),
        destination: (destination, u16::from_be_bytes([d0, d1])),
        seq: u32::from_be_bytes([q0, q1, q2, q3]),
        ack: (flags & 0x10 != 0).then(|| u32::from_be_bytes([a0, a1, a2, a3])),
        len: u32::try_from(payload).ok()?.saturating_add(syn_fin),
        reset: flags & 0x04 != 0,
        syn: flags & 0x02 != 0,
        window: u16::from_be_bytes([w0, w1]),
    })
}

/// The big-endian `u16` at `at` in `bytes`, if both bytes are there.
fn be16(bytes: &[u8], at: usize) -> Option<u16> {
    let pair = bytes.get(at..at.checked_add(2)?)?;
    Some(u16::from_be_bytes(pair.try_into().ok()?))
}
