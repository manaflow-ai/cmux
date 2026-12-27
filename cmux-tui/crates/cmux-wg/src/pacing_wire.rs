//! TCP wire helpers for the [`super::Pacer`]: where a packet's TCP header starts, a pure ACK
//! built from a template packet, and one's-complement checksum updates.

use super::TCP;

/// Where the TCP header of a packet [`super::segment`] parses starts.
pub(super) fn tcp_offset(packet: &[u8]) -> Option<usize> {
    let offset = match packet.first()? >> 4 {
        4 => usize::from(packet.first()? & 0x0F) * 4,
        6 => 40,
        _ => return None,
    };
    (packet.len() >= offset.checked_add(20)?).then_some(offset)
}

/// A pure ACK (20-byte TCP header, no options) with `template`'s addresses
/// and ports.
pub(super) fn pure_ack(template: &[u8], seq: u32, ack: u32, window: u16) -> Option<Vec<u8>> {
    let ip = tcp_offset(template)?;
    let mut packet = template.get(..ip + 20)?.to_vec();
    let mut sum = 0u32;
    let add = |sum: &mut u32, bytes: &[u8]| {
        for pair in bytes.chunks(2) {
            *sum += u32::from(u16::from_be_bytes([pair[0], *pair.get(1).unwrap_or(&0)]));
        }
    };
    if packet[0] >> 4 == 4 {
        let total = u16::try_from(ip + 20).ok()?;
        packet[2..4].copy_from_slice(&total.to_be_bytes());
        packet[10..12].fill(0);
        let mut header = 0u32;
        add(&mut header, &packet[..ip]);
        packet[10..12].copy_from_slice(&fold(header).to_be_bytes());
        add(&mut sum, &packet[12..20]);
    } else {
        packet[4..6].copy_from_slice(&20u16.to_be_bytes());
        add(&mut sum, &packet[8..40]);
    }
    sum += u32::from(TCP) + 20;
    let tcp = &mut packet[ip..];
    tcp[4..8].copy_from_slice(&seq.to_be_bytes());
    tcp[8..12].copy_from_slice(&ack.to_be_bytes());
    tcp[12] = 5 << 4;
    tcp[13] = 0x10;
    tcp[14..16].copy_from_slice(&window.to_be_bytes());
    tcp[16..20].fill(0);
    add(&mut sum, tcp);
    tcp[16..18].copy_from_slice(&fold(sum).to_be_bytes());
    Some(packet)
}

/// The one's-complement checksum of a 32-bit sum of 16-bit words.
fn fold(mut sum: u32) -> u16 {
    while sum > 0xFFFF {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    !(sum as u16)
}

/// A one's-complement checksum after 16-bit words changed from `old` to
/// `new` (RFC 1624, eqn. 3).
pub(super) fn checksum_replace(checksum: u16, old: &[u16], new: &[u16]) -> u16 {
    let mut sum = u32::from(!checksum);
    for (old, new) in old.iter().zip(new) {
        sum += u32::from(!*old) + u32::from(*new);
    }
    while sum > 0xFFFF {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    !(sum as u16)
}
