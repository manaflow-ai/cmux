//! IPv4 and IPv6 packets that carry one UDP datagram, built and parsed by
//! the driver itself (the TCP stack has no UDP sockets): path probes and the
//! datagram service.

use std::net::{IpAddr, SocketAddr};
use std::time::Duration;

#[inline]
pub(crate) fn after_now(d: Duration) -> tokio::time::Instant {
    tokio::time::Instant::now().checked_add(d).unwrap_or_else(tokio::time::Instant::now)
}

pub(crate) const IPV4_HEADER: usize = 20;
pub(crate) const IPV6_HEADER: usize = 40;
pub(crate) const UDP_HEADER: usize = 8;
const UDP: u8 = 17;
const HOP_LIMIT: u8 = 64;

/// Convert a finite non-negative `f64` truncated toward zero into `u64`
/// (clamped to `0..=u64::MAX`) without lossy float-to-int casts.
#[inline]
pub(crate) fn f64_trunc_u64(value: f64) -> u64 {
    if !value.is_finite() || value <= 0.0 {
        return 0;
    }
    let bits = value.to_bits();
    let exp_raw = (bits >> 52) & 0x7ff;
    if exp_raw < 1023 {
        return 0;
    }
    let exp = exp_raw.saturating_sub(1023);
    if exp >= 64 {
        return u64::MAX;
    }
    let mantissa = (bits & ((1_u64 << 52) - 1)) | (1_u64 << 52);
    if exp >= 52 {
        mantissa
            .checked_shl(u32::try_from(exp.saturating_sub(52)).unwrap_or(64))
            .unwrap_or(u64::MAX)
    } else {
        mantissa >> (52_u64.saturating_sub(exp))
    }
}

/// Add a `u64` value into an end-around-carry 64-bit RFC 1071 accumulator.
#[inline]
pub(crate) fn carry_add_u64(sum: u64, word: u64) -> u64 {
    let (next, carry) = sum.overflowing_add(word);
    next.wrapping_add(u64::from(carry))
}

/// Accumulate an even-aligned byte slice into a 64-bit RFC 1071 checksum using
/// 4-lane 32-byte unrolled big-endian `u64` loads to break carry dependency chains.
#[inline]
pub(crate) fn checksum_add_u64(mut sum: u64, bytes: &[u8]) -> u64 {
    let mut blocks = bytes.chunks_exact(32);
    let (mut s0, mut s1, mut s2, mut s3) = (sum, 0u64, 0u64, 0u64);
    for block in &mut blocks {
        if let &[
            b0,
            b1,
            b2,
            b3,
            b4,
            b5,
            b6,
            b7,
            b8,
            b9,
            b10,
            b11,
            b12,
            b13,
            b14,
            b15,
            b16,
            b17,
            b18,
            b19,
            b20,
            b21,
            b22,
            b23,
            b24,
            b25,
            b26,
            b27,
            b28,
            b29,
            b30,
            b31,
        ] = block
        {
            s0 = carry_add_u64(s0, u64::from_be_bytes([b0, b1, b2, b3, b4, b5, b6, b7]));
            s1 = carry_add_u64(s1, u64::from_be_bytes([b8, b9, b10, b11, b12, b13, b14, b15]));
            s2 = carry_add_u64(s2, u64::from_be_bytes([b16, b17, b18, b19, b20, b21, b22, b23]));
            s3 = carry_add_u64(s3, u64::from_be_bytes([b24, b25, b26, b27, b28, b29, b30, b31]));
        }
    }
    sum = carry_add_u64(carry_add_u64(s0, s1), carry_add_u64(s2, s3));
    let mut chunks = blocks.remainder().chunks_exact(8);
    for chunk in &mut chunks {
        if let Ok(arr) = <[u8; 8]>::try_from(chunk) {
            sum = carry_add_u64(sum, u64::from_be_bytes(arr));
        }
    }
    let mut pairs = chunks.remainder().chunks_exact(2);
    for pair in &mut pairs {
        if let [high, low] = *pair {
            sum = carry_add_u64(sum, u64::from(u16::from_be_bytes([high, low])));
        }
    }
    if let Some(&last) = pairs.remainder().first() {
        sum = carry_add_u64(sum, u64::from(last) << 8);
    }
    sum
}

/// Fold a 64-bit end-around-carry accumulator down to a one's-complement `u16`.
#[inline]
pub(crate) fn checksum_finish_u64(sum: u64) -> u16 {
    let [b0, b1, b2, b3, b4, b5, b6, b7] = sum.to_be_bytes();
    let s = u32::from(u16::from_be_bytes([b0, b1]))
        .wrapping_add(u32::from(u16::from_be_bytes([b2, b3])))
        .wrapping_add(u32::from(u16::from_be_bytes([b4, b5])))
        .wrapping_add(u32::from(u16::from_be_bytes([b6, b7])));
    let s = (s & 0xFFFF).wrapping_add(s >> 16);
    let s = (s & 0xFFFF).wrapping_add(s >> 16);
    !u16::try_from(s).unwrap_or(0)
}

/// An IPv4 or IPv6 packet holding one UDP datagram, with valid header and
/// UDP checksums. Empty when the two addresses are of different families.
pub(crate) fn packet(source: SocketAddr, destination: SocketAddr, payload: &[u8]) -> Vec<u8> {
    let udp_len = UDP_HEADER.saturating_add(payload.len());
    let udp_len_u16 = u16::try_from(udp_len).unwrap_or(u16::MAX);
    let udp_len_u32 = u32::try_from(udp_len).unwrap_or(u32::MAX);
    let mut udp_hdr = [0u8; UDP_HEADER];
    udp_hdr[0..2].copy_from_slice(&source.port().to_be_bytes());
    udp_hdr[2..4].copy_from_slice(&destination.port().to_be_bytes());
    udp_hdr[4..6].copy_from_slice(&udp_len_u16.to_be_bytes());

    let payload_sum = checksum_add_u64(checksum_add_u64(0, &udp_hdr), payload);
    match (source.ip(), destination.ip()) {
        (IpAddr::V4(src_ip), IpAddr::V4(dst_ip)) => {
            let total_len = IPV4_HEADER.saturating_add(udp_len);
            let total_u16 = u16::try_from(total_len).unwrap_or(u16::MAX);
            let mut header = [0u8; IPV4_HEADER];
            header[0] = 0x45;
            header[2..4].copy_from_slice(&total_u16.to_be_bytes());
            header[8] = HOP_LIMIT;
            header[9] = UDP;
            header[12..16].copy_from_slice(&src_ip.octets());
            header[16..20].copy_from_slice(&dst_ip.octets());
            let ip_sum = checksum_finish_u64(checksum_add_u64(0, &header));
            header[10..12].copy_from_slice(&ip_sum.to_be_bytes());

            let mut sum = checksum_add_u64(payload_sum, &header[12..20]);
            sum = carry_add_u64(sum, u64::from(UDP).saturating_add(u64::from(udp_len_u32)));
            let udp_sum = match checksum_finish_u64(sum) {
                0 => 0xFFFF,
                s => s,
            };
            udp_hdr[6..8].copy_from_slice(&udp_sum.to_be_bytes());

            let mut out = Vec::with_capacity(total_len);
            out.extend_from_slice(&header);
            out.extend_from_slice(&udp_hdr);
            out.extend_from_slice(payload);
            out
        }
        (IpAddr::V6(src_ip), IpAddr::V6(dst_ip)) => {
            let total_len = IPV6_HEADER.saturating_add(udp_len);
            let mut header = [0u8; IPV6_HEADER];
            header[0] = 0x60;
            header[4..6].copy_from_slice(&udp_len_u16.to_be_bytes());
            header[6] = UDP;
            header[7] = HOP_LIMIT;
            header[8..24].copy_from_slice(&src_ip.octets());
            header[24..40].copy_from_slice(&dst_ip.octets());

            let mut sum = checksum_add_u64(payload_sum, &header[8..40]);
            sum = carry_add_u64(sum, u64::from(UDP).saturating_add(u64::from(udp_len_u32)));
            let udp_sum = match checksum_finish_u64(sum) {
                0 => 0xFFFF,
                s => s,
            };
            udp_hdr[6..8].copy_from_slice(&udp_sum.to_be_bytes());

            let mut out = Vec::with_capacity(total_len);
            out.extend_from_slice(&header);
            out.extend_from_slice(&udp_hdr);
            out.extend_from_slice(payload);
            out
        }
        _ => Vec::new(),
    }
}

/// The source, destination and payload of a UDP datagram in a decrypted
/// IPv4 or IPv6 packet, or `None` for any other packet.
pub(crate) fn parse(packet: &[u8]) -> Option<(SocketAddr, SocketAddr, &[u8])> {
    let (source, destination, udp): (IpAddr, IpAddr, &[u8]) = match packet.first()? >> 4 {
        4 => {
            let header_len = usize::from(packet.first()? & 0x0F).saturating_mul(4);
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

#[cfg(test)]
mod tests {
    use super::*;

    fn scalar_rfc1071(bytes: &[u8]) -> u16 {
        let mut sum = 0u32;
        let pairs = bytes.chunks_exact(2);
        let odd = pairs.remainder().first().map_or(0, |last| u32::from(*last) << 8);
        for pair in pairs {
            sum += u32::from(u16::from_be_bytes([pair[0], pair[1]]));
        }
        sum += odd;
        while sum > 0xFFFF {
            sum = (sum & 0xFFFF) + (sum >> 16);
        }
        !(sum as u16)
    }

    #[test]
    fn checksum_u64_matches_scalar_across_all_lengths_and_carries() {
        for len in 0..=129 {
            let data: Vec<u8> = (0..len).map(|i| ((i * 73 + 19) & 0xff) as u8).collect();
            assert_eq!(checksum_finish_u64(checksum_add_u64(0, &data)), scalar_rfc1071(&data));
        }
        let all_ff = vec![0xffu8; 1400];
        assert_eq!(checksum_finish_u64(checksum_add_u64(0, &all_ff)), scalar_rfc1071(&all_ff));
        let all_zero = vec![0u8; 1400];
        assert_eq!(checksum_finish_u64(checksum_add_u64(0, &all_zero)), scalar_rfc1071(&all_zero));
    }

    #[test]
    fn f64_trunc_u64_handles_edge_cases() {
        assert_eq!(f64_trunc_u64(f64::NAN), 0);
        assert_eq!(f64_trunc_u64(f64::INFINITY), 0);
        assert_eq!(f64_trunc_u64(-10.0), 0);
        assert_eq!(f64_trunc_u64(0.99), 0);
        assert_eq!(f64_trunc_u64(1.0), 1);
        assert_eq!(f64_trunc_u64(65535.9), 65535);
        assert_eq!(f64_trunc_u64(1e30), u64::MAX);
    }
}
