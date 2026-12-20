//! Weft: cmux's own WireGuard mesh.
//!
//! Design: `plans/cmux-next/mesh-DESIGN.md`. Its coordination service and
//! relay (`weft-coord`, `weft-relay`) were deleted on 2026-11-16: nothing
//! called them. What is left:
//!
//! - `client`: a device. It runs `cmux-wg` (boringtun + smoltcp) inside the
//!   process, so it needs no root, no kernel extension and no system VPN, and
//!   enforces the inbound filter on every accepted connection.
//! - `admin`: the `weft admin` client of the coordinator's API.
//! - [`policy`], `signing`, `ticket`, [`relay_frame`]: the ACL and the
//!   wire formats the client speaks.

// Same crash ratchet as the other network services (crash-elimination.md 6).
#![cfg_attr(
    not(test),
    deny(
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable,
        clippy::todo,
        clippy::unimplemented
    )
)]

#[cfg(feature = "full")]
pub mod admin;
pub mod b64;
#[cfg(feature = "full")]
pub mod client;
#[cfg(feature = "crypto")]
pub mod keys;
pub mod policy;
pub mod relay_frame;
#[cfg(feature = "crypto")]
pub mod signing;
#[cfg(feature = "crypto")]
pub mod ticket;
pub mod types;

/// Milliseconds since the Unix epoch.
pub fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(0)
}

/// `count` bytes of operating-system randomness, hex encoded.
#[cfg(feature = "crypto")]
pub fn random_hex(count: usize) -> String {
    let mut bytes = vec![0u8; count];
    // getrandom fails only when the OS has no entropy source at all; a zero
    // id would then collide and be refused by the UNIQUE constraints.
    let _ = getrandom::fill(&mut bytes);
    hex::encode(bytes)
}

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn crypto_and_full_features_gate_heavy_deps() {
        let manifest = include_str!("../Cargo.toml");
        let deps =
            manifest.split_once("[dependencies]").expect("Cargo.toml missing [dependencies]").1;
        for dep in [
            "cmux-egress",
            "cmux-wg",
            "reqwest",
            "rustls",
            "tokio",
            "tokio-tungstenite",
            "ring",
            "x25519-dalek",
            "sha2",
        ] {
            let needle = format!("\"dep:{dep}\"");
            assert!(manifest.contains(&needle), "Cargo.toml must gate {dep} via {needle}");
            let line = deps
                .lines()
                .find(|l| l.trim().starts_with(&format!("{dep} =")))
                .unwrap_or_else(|| panic!("Cargo.toml missing {dep}"));
            assert!(
                line.contains("optional = true"),
                "Cargo.toml {dep} must be optional = true so lean callers skip it: {line}"
            );
        }
    }
}
