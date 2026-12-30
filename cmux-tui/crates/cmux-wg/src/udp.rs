//! IPv4 and IPv6 packets that carry one UDP datagram, built and parsed by
//! the driver itself (the TCP stack has no UDP sockets): path probes and the
//! datagram service.

use std::net::{IpAddr, SocketAddr};

pub(crate) const IPV4_HEADER: usize = 20;
pub(crate) const IPV6_HEADER: usize = 40;
pub(crate) const UDP_HEADER: usize = 8;
const UDP: u8 = 17;
const HOP_LIMIT: u8 = 64;

#[inline]
fn add_ones_complement(a: u64, b: u64) -> u64 {
    let (sum, carry) = a.overflowing_add(b);
    sum.wrapping_add(u64::from(carry))
}

#[inline]
fn checksum_add(mut sum: u64, bytes: &[u8]) -> u64 {
    let (chunks, rem) = bytes.as_chunks::<8>();
    for chunk in chunks {
        let (next, carry) = sum.overflowing_add(u64::from_be_bytes(*chunk));
        sum = next.wrapping_add(u64::from(carry));
    }
    let (pairs, tail) = rem.as_chunks::<2>();
    for pair in pairs {
        let (next, carry) = sum.overflowing_add(u64::from(u16::from_be_bytes(*pair)));
        sum = next.wrapping_add(u64::from(carry));
    }
    if let Some(&last) = tail.first() {
        let (next, carry) = sum.overflowing_add(u64::from(last) << 8);
        sum = next.wrapping_add(u64::from(carry));
    }
    sum
}

#[inline]
fn checksum_finish(mut sum: u64) -> u16 {
    sum = (sum & 0xFFFF_FFFF).wrapping_add(sum >> 32);
    while sum > 0xFFFF {
        sum = (sum & 0xFFFF).wrapping_add(sum >> 16);
    }
    !u16::try_from(sum).unwrap_or(0)
}

/// An IPv4 or IPv6 packet holding one UDP datagram, with valid header and
/// UDP checksums. Empty when the two addresses are of different families.
pub(crate) fn packet(source: SocketAddr, destination: SocketAddr, payload: &[u8]) -> Vec<u8> {
    let udp_len = UDP_HEADER.saturating_add(payload.len());
    let udp_len_u16 = u16::try_from(udp_len & 0xFFFF).unwrap_or(0);
    let udp_len_u32 = u32::try_from(udp_len).unwrap_or(u32::MAX);
    let mut udp_hdr = [0u8; UDP_HEADER];
    udp_hdr[0..2].copy_from_slice(&source.port().to_be_bytes());
    udp_hdr[2..4].copy_from_slice(&destination.port().to_be_bytes());
    udp_hdr[4..6].copy_from_slice(&udp_len_u16.to_be_bytes());
    let mut packet;
    let mut pseudo = 0u64;
    match (source.ip(), destination.ip()) {
        (IpAddr::V4(src_ip), IpAddr::V4(dst_ip)) => {
            packet = Vec::with_capacity(IPV4_HEADER.saturating_add(udp_len));
            let total_u16 =
                u16::try_from(IPV4_HEADER.saturating_add(udp_len) & 0xFFFF).unwrap_or(0);
            let mut header = [0u8; IPV4_HEADER];
            header[0] = 0x45;
            header[2..4].copy_from_slice(&total_u16.to_be_bytes());
            header[8] = HOP_LIMIT;
            header[9] = UDP;
            header[12..16].copy_from_slice(&src_ip.octets());
            header[16..20].copy_from_slice(&dst_ip.octets());
            let sum = checksum_finish(checksum_add(0, &header));
            header[10..12].copy_from_slice(&sum.to_be_bytes());
            pseudo = checksum_add(pseudo, &header[12..20]);
            packet.extend_from_slice(&header);
        }
        (IpAddr::V6(src_ip), IpAddr::V6(dst_ip)) => {
            packet = Vec::with_capacity(IPV6_HEADER.saturating_add(udp_len));
            let mut header = [0u8; IPV6_HEADER];
            header[0] = 0x60;
            header[4..6].copy_from_slice(&udp_len_u16.to_be_bytes());
            header[6] = UDP;
            header[7] = HOP_LIMIT;
            header[8..24].copy_from_slice(&src_ip.octets());
            header[24..40].copy_from_slice(&dst_ip.octets());
            pseudo = checksum_add(pseudo, &header[8..40]);
            packet.extend_from_slice(&header);
        }
        _ => return Vec::new(),
    }
    pseudo = add_ones_complement(pseudo, u64::from(UDP).wrapping_add(u64::from(udp_len_u32)));
    let udp_sum = checksum_add(checksum_add(pseudo, &udp_hdr), payload);
    let sum = match checksum_finish(udp_sum) {
        0 => 0xFFFF,
        sum => sum,
    };
    udp_hdr[6..8].copy_from_slice(&sum.to_be_bytes());
    packet.extend_from_slice(&udp_hdr);
    packet.extend_from_slice(payload);
    packet
}

/// The source, destination and payload of a UDP datagram in a decrypted
/// IPv4 or IPv6 packet, or `None` for any other packet.
pub(crate) fn parse(packet: &[u8]) -> Option<(SocketAddr, SocketAddr, &[u8])> {
    let (source, destination, udp): (IpAddr, IpAddr, &[u8]) = match packet.first()? >> 4 {
        4 => {
            let header_len = usize::from(packet.first()? & 0x0F) * 4;
            if header_len < IPV4_HEADER || packet.len() < header_len || *packet.get(9)? != UDP {
                return None;
            }
            // Fragments (more-fragments set, or a non-zero offset) are not
            // whole datagrams: this stack never reassembles them.
            if be16(packet, 6)? & 0x3FFF != 0 {
                return None;
            }
            let source: [u8; 4] = packet.get(12..16)?.try_into().ok()?;
            let destination: [u8; 4] = packet.get(16..20)?.try_into().ok()?;
            (source.into(), destination.into(), packet.get(header_len..)?)
        }
        6 => {
            if packet.len() < IPV6_HEADER || *packet.get(6)? != UDP {
                return None;
            }
            let source: [u8; 16] = packet.get(8..24)?.try_into().ok()?;
            let destination: [u8; 16] = packet.get(24..40)?.try_into().ok()?;
            (source.into(), destination.into(), packet.get(IPV6_HEADER..)?)
        }
        _ => return None,
    };
    let (&[s0, s1, d0, d1, l0, l1, _, _], _) = udp.split_first_chunk::<UDP_HEADER>()?;
    let length = usize::from(u16::from_be_bytes([l0, l1]));
    if length < UDP_HEADER || length > udp.len() {
        return None;
    }
    let source_port = u16::from_be_bytes([s0, s1]);
    let destination_port = u16::from_be_bytes([d0, d1]);
    Some((
        SocketAddr::new(source, source_port),
        SocketAddr::new(destination, destination_port),
        udp.get(UDP_HEADER..length)?,
    ))
}

/// The big-endian `u16` at `at` in `bytes`, if both bytes are there.
fn be16(bytes: &[u8], at: usize) -> Option<u16> {
    let pair = bytes.get(at..at.checked_add(2)?)?;
    Some(u16::from_be_bytes(pair.try_into().ok()?))
}
