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

/// Zero-copy string wrapper for serde deserialization: borrows unescaped
/// JSON strings directly from the input slice and falls back to owned when
/// escapes or non-borrowing deserializers require it.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) struct BorrowedStr<'a>(pub(crate) std::borrow::Cow<'a, str>);

impl BorrowedStr<'_> {
    #[inline]
    pub(crate) fn as_str(&self) -> &str {
        self.0.as_ref()
    }

    #[cfg(feature = "crypto")]
    #[inline]
    pub(crate) fn into_owned(self) -> String {
        self.0.into_owned()
    }
}

impl<'de: 'a, 'a> serde::Deserialize<'de> for BorrowedStr<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct BorrowedStrVisitor;

        impl<'de> serde::de::Visitor<'de> for BorrowedStrVisitor {
            type Value = BorrowedStr<'de>;

            fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                formatter.write_str("a string")
            }

            fn visit_borrowed_str<E: serde::de::Error>(
                self,
                value: &'de str,
            ) -> Result<Self::Value, E> {
                Ok(BorrowedStr(std::borrow::Cow::Borrowed(value)))
            }

            fn visit_str<E: serde::de::Error>(self, value: &str) -> Result<Self::Value, E> {
                Ok(BorrowedStr(std::borrow::Cow::Owned(value.to_owned())))
            }

            fn visit_string<E: serde::de::Error>(self, value: String) -> Result<Self::Value, E> {
                Ok(BorrowedStr(std::borrow::Cow::Owned(value)))
            }
        }

        deserializer.deserialize_str(BorrowedStrVisitor)
    }
}

/// Branchless lowercase ASCII hex digit for a 4-bit nibble.
#[cfg(feature = "crypto")]
#[inline]
pub(crate) const fn hex_nibble(nibble: u8) -> u8 {
    let n = nibble & 0x0f;
    if n < 10 { b'0'.wrapping_add(n) } else { b'a'.wrapping_add(n.wrapping_sub(10)) }
}

/// Encode `bytes` as lowercase ASCII hex directly into `out`.
#[cfg(feature = "crypto")]
#[inline]
pub(crate) fn push_hex_lower(bytes: &[u8], out: &mut Vec<u8>) {
    out.reserve(bytes.len().saturating_mul(2));
    for &byte in bytes {
        out.push(hex_nibble(byte >> 4));
        out.push(hex_nibble(byte));
    }
}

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
    let mut out = Vec::with_capacity(count.saturating_mul(2));
    if count <= 64 {
        let mut stack = [0u8; 64];
        if let Some(slice) = stack.get_mut(..count) {
            // getrandom fails only when the OS has no entropy source at all; a zero
            // id would then collide and be refused by the UNIQUE constraints.
            let _ = getrandom::fill(slice);
            push_hex_lower(slice, &mut out);
        }
    } else {
        let mut bytes = vec![0u8; count];
        let _ = getrandom::fill(&mut bytes);
        push_hex_lower(&bytes, &mut out);
    }
    String::from_utf8(out).unwrap_or_default()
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
