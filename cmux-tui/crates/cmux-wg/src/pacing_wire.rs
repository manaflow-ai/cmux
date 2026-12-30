//! TCP wire helpers for the [`super::Pacer`]: where a packet's TCP header starts, a pure ACK
//! built from a template packet, and one's-complement checksum updates.

use super::TCP;

#[inline]
fn add_ones_complement(a: u64, b: u64) -> u64 {
    let (sum, carry) = a.overflowing_add(b);
    sum.wrapping_add(u64::from(carry))
}

#[inline]
fn checksum_add_u64(mut sum: u64, bytes: &[u8]) -> u64 {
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

/// The one's-complement checksum of a 64-bit accumulated sum of 16-bit words.
#[inline]
fn fold_u64(mut sum: u64) -> u16 {
    sum = (sum & 0xFFFF_FFFF).wrapping_add(sum >> 32);
    while sum > 0xFFFF {
        sum = (sum & 0xFFFF).wrapping_add(sum >> 16);
    }
    !u16::try_from(sum).unwrap_or(0)
}

/// Where the TCP header of a packet [`super::segment`] parses starts.
pub(super) fn tcp_offset(packet: &[u8]) -> Option<usize> {
    let first = *packet.first()?;
    let offset = match first >> 4 {
        4 => usize::from(first & 0x0F).checked_mul(4)?,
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
    let (ip_hdr, tcp) = packet.split_at_mut_checked(ip)?;
    let mut sum = 0u64;
    if (*ip_hdr.first()? >> 4) == 4 {
        let total = u16::try_from(total_len).ok()?;
        ip_hdr.get_mut(2..4)?.copy_from_slice(&total.to_be_bytes());
        ip_hdr.get_mut(10..12)?.fill(0);
        let header = checksum_add_u64(0, ip_hdr);
        ip_hdr.get_mut(10..12)?.copy_from_slice(&fold_u64(header).to_be_bytes());
        sum = checksum_add_u64(sum, ip_hdr.get(12..20)?);
    } else {
        ip_hdr.get_mut(4..6)?.copy_from_slice(&20u16.to_be_bytes());
        sum = checksum_add_u64(sum, ip_hdr.get(8..40)?);
    }
    sum = add_ones_complement(sum, u64::from(TCP).wrapping_add(20));
    tcp.get_mut(4..8)?.copy_from_slice(&seq.to_be_bytes());
    tcp.get_mut(8..12)?.copy_from_slice(&ack.to_be_bytes());
    *tcp.get_mut(12)? = 5 << 4;
    *tcp.get_mut(13)? = 0x10;
    tcp.get_mut(14..16)?.copy_from_slice(&window.to_be_bytes());
    tcp.get_mut(16..20)?.fill(0);
    sum = checksum_add_u64(sum, tcp);
    tcp.get_mut(16..18)?.copy_from_slice(&fold_u64(sum).to_be_bytes());
    Some(packet)
}

/// A one's-complement checksum after 16-bit words changed from `old` to
/// `new` (RFC 1624, eqn. 3).
pub(super) fn checksum_replace(checksum: u16, old: &[u16], new: &[u16]) -> u16 {
    let mut sum = u32::from(!checksum);
    for (old, new) in old.iter().zip(new) {
        sum = sum.wrapping_add(u32::from(!*old).wrapping_add(u32::from(*new)));
    }
    while sum > 0xFFFF {
        sum = (sum & 0xFFFF).wrapping_add(sum >> 16);
    }
    !u16::try_from(sum).unwrap_or(0)
}
