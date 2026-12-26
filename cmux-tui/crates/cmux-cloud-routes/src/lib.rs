//! Every route of cmux-platform's spec as its method and path, for a caller with a transport of its
//! own: a machine's signed session, sign-in as a step machine, a send that wipes its body. Any other
//! caller uses `cmux_cloud_client`.
//!
//! Generated from that client's `openapi.json` (`build.rs`), so neither can drift from the platform's.
//! A crate of its own because the client's build is a large one, and these callers would wait for it.

/// Where one call goes: `method` to the platform's origin with `path` behind it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Route {
    pub method: &'static str,
    pub path: String,
}

/// A value as one segment of a path: it can neither end the segment nor start a query.
fn segment(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || b"-._~".contains(&byte) {
            out.push(char::from(byte));
        } else {
            out.push_str(&format!("%{byte:02X}"));
        }
    }
    out
}

include!(concat!(env!("OUT_DIR"), "/routes.rs"));
