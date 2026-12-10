//! cmux-next-ios link core (cmux-next-ios/PROTOCOL.md).
//!
//! - [`link`]: the transport-agnostic [`Link`]: framing, channel mux, ping,
//!   open and close.
//! - [`signaling`]: the backend signaling WebSocket client.
//! - [`api`]: the backend HTTP API.
//! - [`build_space`]: a dev build's `x-cmux-build-space` header.
//! - [`egress`]: how the link's own TCP connections leave this device: the
//!   system's proxy (PAC included) and the OS trust store.
//! - [`dial`]: the WebRTC and WireGuard dialers behind one [`dial::Dialer`]
//!   trait, selected by [`TransportKind`].
//! - [`hybrid`]: the phone's WebRTC media session beside a WireGuard link.
//! - [`keepalive`]: the phone's one keepalive clock (Align Keepalives).
//! - [`link_stat`]: the phone's path report (`link_stat` on the signaling socket).
//! - [`link_proof`]: what a transport change should move, measured on the link for the app's
//!   latency records and the person's report.

pub mod api;
pub mod build_space;
pub mod class_queue;
pub mod dial;
pub mod egress;
pub mod frame;
pub mod hybrid;
pub mod keepalive;
pub mod link;
pub mod link_proof;
pub mod link_report;
pub mod link_stat;
pub mod media;
mod send_queue;
pub mod signaling;
#[cfg(feature = "testing")]
pub mod testing;
pub mod timing;

pub use build_space::BuildSpace;
pub use dial::{Connected, DialError, DialOptions, LinkPath, TransportKind, UltraSetting};
pub use link::{
    Channel, ChannelEvent, CloseInfo, IncomingChannel, Lane, LaneState, Link, LinkConfig, LinkError, Role,
};
pub use signaling::SignalingClient;
pub use timing::Timeline;

/// Install rustls's aws-lc-rs provider once (HTTP and WebSocket TLS): it offers the post-quantum
/// X25519MLKEM768 key exchange first, which the mobile Worker negotiates.
pub fn install_crypto_provider() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    });
}
