//! Overlay addresses (transport.md 3.1): `fd7c:6d78::/32` plus the first 96
//! bits of SHA-256 of the install or host id. Stable across key rotation,
//! unique without allocation, and only meaningful inside the overlay.

use std::net::Ipv6Addr;

use sha2::{Digest, Sha256};

/// The overlay prefix, `fd7c:6d78::/32`.
pub const PREFIX: [u8; 4] = [0xfd, 0x7c, 0x6d, 0x78];

/// The overlay address of install or host `id`.
pub fn overlay_address(id: &str) -> Ipv6Addr {
    let digest = Sha256::digest(id.as_bytes());
    let [p0, p1, p2, p3] = PREFIX;
    let [d0, d1, d2, d3, d4, d5, d6, d7, d8, d9, d10, d11] =
        digest.split_first_chunk::<12>().map_or([0u8; 12], |(head, _)| *head);
    Ipv6Addr::from([p0, p1, p2, p3, d0, d1, d2, d3, d4, d5, d6, d7, d8, d9, d10, d11])
}

#[cfg(test)]
#[path = "overlay_addr_tests.rs"]
mod tests;
