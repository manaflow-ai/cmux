//! The device hub screen host (docs/device-hub/PROTOCOL.md), shared by `cmux-rd linux-host`,
//! `cmux-rd windows-host` and the acpmux share host on macOS: the device's identity and keys,
//! the hub client (signed requests, the account session and its renewal, the two WebSockets),
//! the cmux.rd/1 offer and answer documents, and serving one approved session through a
//! cmux.rd/1 helper process (`cmux-rd serve`). The platform parts (the command line, consent,
//! where the files live, the service manager) stay with each host.

pub mod b64;
// The device hub of a machine credential's deployment (deployment.rs).
pub mod deployment;
// The running linux-host process: holds its pid file locked, verified gone after a stop
// (host_process.rs).
#[cfg(all(unix, feature = "full"))]
pub mod host_process;
// The identity's private files are checked by owner and mode on Unix, and refused as reparse
// points on Windows (identity.rs).
#[cfg(feature = "full")]
pub mod hub;
#[cfg(feature = "full")]
pub mod identity;
#[cfg(feature = "full")]
pub mod net;
pub mod rd_doc;
#[cfg(feature = "full")]
pub mod session;
pub mod text;

pub use text::printable;

/// Every fallible call of this crate.
pub type Res<T> = Result<T, Box<dyn std::error::Error + Send + Sync>>;

/// Lowercase hex lookup table.
#[cfg(feature = "full")]
pub(crate) const HEX_LOWER: [u8; 16] = *b"0123456789abcdef";

/// Appends lowercase hex of `bytes` directly into `out`.
#[cfg(feature = "full")]
pub(crate) fn push_hex(out: &mut String, bytes: &[u8]) {
    out.reserve(bytes.len().saturating_mul(2));
    for &b in bytes {
        if let Some(&hi) = HEX_LOWER.get(usize::from(b >> 4)) {
            out.push(char::from(hi));
        }
        if let Some(&lo) = HEX_LOWER.get(usize::from(b & 0x0f)) {
            out.push(char::from(lo));
        }
    }
}

/// Lowercase hex of `bytes`.
#[cfg(feature = "full")]
pub(crate) fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    push_hex(&mut out, bytes);
    out
}

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn lean_hub_host_modules_work_without_full_feature() {
        let encoded = crate::b64::encode(b"cmux");
        assert_eq!(crate::b64::decode(&encoded).as_deref(), Some(b"cmux".as_slice()));
        assert_eq!(
            crate::deployment::device_hub_of("http://localhost:8788"),
            Some("http://localhost:8791")
        );
        assert_eq!(crate::printable("hello\x1b[31m world\x1b[0m"), "hello world");
        let doc = crate::rd_doc::RdDocument::default();
        assert!(doc.text().contains(crate::rd_doc::HEADER));
    }
}
