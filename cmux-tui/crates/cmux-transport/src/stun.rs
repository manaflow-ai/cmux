//! RFC 5389 binding requests and success responses: just enough STUN to
//! learn this endpoint's reflexive address from the same UDP socket that
//! carries WireGuard.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

use crate::classify::{STUN_HEADER_LEN, STUN_MAGIC_COOKIE};

const BINDING_REQUEST: u16 = 0x0001;
const BINDING_SUCCESS: u16 = 0x0101;
const ATTR_MAPPED_ADDRESS: u16 = 0x0001;
const ATTR_XOR_MAPPED_ADDRESS: u16 = 0x0020;
const FAMILY_V4: u8 = 0x01;
const FAMILY_V6: u8 = 0x02;

pub type TransactionId = [u8; 12];

/// A binding request with no attributes. The caller picks a random
/// transaction id and keeps it to match the answer.
pub fn binding_request(transaction: TransactionId) -> Vec<u8> {
    let mut buf = [0u8; STUN_HEADER_LEN];
    buf[0..2].copy_from_slice(&BINDING_REQUEST.to_be_bytes());
    buf[4..8].copy_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
    buf[8..20].copy_from_slice(&transaction);
    buf.to_vec()
}

/// The transaction id of a binding request, for a server answering it
/// (the relay PoP's reflexive-address answer, RFD 0223 regional broker).
/// Attributes a client adds (SOFTWARE, FINGERPRINT) are ignored; anything
/// that is not a binding request is `None`.
pub fn parse_binding_request(datagram: &[u8]) -> Option<TransactionId> {
    if crate::classify::classify(datagram) != crate::classify::DatagramClass::Stun {
        return None;
    }
    let (header, _) = datagram.split_first_chunk::<STUN_HEADER_LEN>()?;
    let [type0, type1, _, _, _, _, _, _, transaction @ ..] = header;
    (u16::from_be_bytes([*type0, *type1]) == BINDING_REQUEST).then_some(*transaction)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StunError {
    NotStun,
    NotBindingSuccess,
    WrongTransaction,
    Truncated,
    NoAddress,
}

/// Parses a binding success response for `transaction` and returns the
/// reflexive address. XOR-MAPPED-ADDRESS wins over MAPPED-ADDRESS.
pub fn parse_binding_success(
    datagram: &[u8],
    transaction: &TransactionId,
) -> Result<SocketAddr, StunError> {
    if crate::classify::classify(datagram) != crate::classify::DatagramClass::Stun {
        return Err(StunError::NotStun);
    }
    let Some((header, mut attributes)) = datagram.split_first_chunk::<STUN_HEADER_LEN>() else {
        return Err(StunError::NotStun);
    };
    let [type0, type1, _, _, _, _, _, _, header_transaction @ ..] = header;
    if u16::from_be_bytes([*type0, *type1]) != BINDING_SUCCESS {
        return Err(StunError::NotBindingSuccess);
    }
    if header_transaction != transaction {
        return Err(StunError::WrongTransaction);
    }
    let mut mapped = None;
    while let Some((attribute_header, rest)) = attributes.split_first_chunk::<4>() {
        let [kind0, kind1, len0, len1] = *attribute_header;
        let kind = u16::from_be_bytes([kind0, kind1]);
        let len = usize::from(u16::from_be_bytes([len0, len1]));
        let Some((value, after_value)) = rest.split_at_checked(len) else {
            return Err(StunError::Truncated);
        };
        match kind {
            ATTR_XOR_MAPPED_ADDRESS => return decode_address(value, Some(transaction)),
            ATTR_MAPPED_ADDRESS => mapped = Some(decode_address(value, None)?),
            _ => {}
        }
        // Attribute values are padded to a 4-byte boundary; a short final pad ends the walk.
        let padding = len.next_multiple_of(4).saturating_sub(len);
        attributes = after_value.get(padding..).unwrap_or_default();
    }
    mapped.ok_or(StunError::NoAddress)
}

fn decode_address(value: &[u8], xor: Option<&TransactionId>) -> Result<SocketAddr, StunError> {
    let Some(([_, family, port0, port1], address)) = value.split_first_chunk::<4>() else {
        return Err(StunError::Truncated);
    };
    let cookie = STUN_MAGIC_COOKIE.to_be_bytes();
    let mut port = u16::from_be_bytes([*port0, *port1]);
    if xor.is_some() {
        port ^= u16::from_be_bytes([cookie[0], cookie[1]]);
    }
    let ip = match *family {
        FAMILY_V4 => {
            let Some((v4, _)) = address.split_first_chunk::<4>() else {
                return Err(StunError::Truncated);
            };
            let mut octets = *v4;
            if xor.is_some() {
                for (octet, mask) in octets.iter_mut().zip(cookie) {
                    *octet ^= mask;
                }
            }
            IpAddr::V4(Ipv4Addr::from(octets))
        }
        FAMILY_V6 => {
            let Some((v6, _)) = address.split_first_chunk::<16>() else {
                return Err(StunError::Truncated);
            };
            let mut octets = *v6;
            if let Some(transaction) = xor {
                let mask = cookie.iter().chain(transaction.iter());
                for (octet, mask) in octets.iter_mut().zip(mask) {
                    *octet ^= mask;
                }
            }
            IpAddr::V6(Ipv6Addr::from(octets))
        }
        _ => return Err(StunError::Truncated),
    };
    Ok(SocketAddr::new(ip, port))
}

/// Builds a binding success response: what the relay PoP answers a binding
/// request with (`cmux-hop-relay`), and test support. An endpoint never
/// answers STUN itself.
pub fn binding_success(transaction: TransactionId, reflexive: SocketAddr) -> Vec<u8> {
    let cookie = STUN_MAGIC_COOKIE.to_be_bytes();
    let port = (reflexive.port() ^ u16::from_be_bytes([cookie[0], cookie[1]])).to_be_bytes();
    match reflexive.ip() {
        IpAddr::V4(ip) => {
            let raw = ip.octets();
            let mut buf = [0u8; STUN_HEADER_LEN + 4 + 8];
            buf[0..2].copy_from_slice(&BINDING_SUCCESS.to_be_bytes());
            buf[2..4].copy_from_slice(&12u16.to_be_bytes());
            buf[4..8].copy_from_slice(&cookie);
            buf[8..20].copy_from_slice(&transaction);
            buf[20..22].copy_from_slice(&ATTR_XOR_MAPPED_ADDRESS.to_be_bytes());
            buf[22..24].copy_from_slice(&8u16.to_be_bytes());
            buf[25] = FAMILY_V4;
            buf[26..28].copy_from_slice(&port);
            buf[28] = raw[0] ^ cookie[0];
            buf[29] = raw[1] ^ cookie[1];
            buf[30] = raw[2] ^ cookie[2];
            buf[31] = raw[3] ^ cookie[3];
            buf.to_vec()
        }
        IpAddr::V6(ip) => {
            let [c0, c1, c2, c3] = cookie;
            let [t0, t1, t2, t3, t4, t5, t6, t7, t8, t9, t10, t11] = transaction;
            let mask = [c0, c1, c2, c3, t0, t1, t2, t3, t4, t5, t6, t7, t8, t9, t10, t11];
            let xored =
                (u128::from_ne_bytes(ip.octets()) ^ u128::from_ne_bytes(mask)).to_ne_bytes();
            let mut buf = [0u8; STUN_HEADER_LEN + 4 + 20];
            buf[0..2].copy_from_slice(&BINDING_SUCCESS.to_be_bytes());
            buf[2..4].copy_from_slice(&24u16.to_be_bytes());
            buf[4..8].copy_from_slice(&cookie);
            buf[8..20].copy_from_slice(&transaction);
            buf[20..22].copy_from_slice(&ATTR_XOR_MAPPED_ADDRESS.to_be_bytes());
            buf[22..24].copy_from_slice(&20u16.to_be_bytes());
            buf[25] = FAMILY_V6;
            buf[26..28].copy_from_slice(&port);
            buf[28..44].copy_from_slice(&xored);
            buf.to_vec()
        }
    }
}

#[cfg(test)]
#[path = "stun_tests.rs"]
mod tests;
