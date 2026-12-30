//! Pure core of the cmux overlay transport (plans/cmux-next/transport.md).
//!
//! Every remote link in cmux-next is one end-to-end WireGuard session between
//! two endpoints. The session's datagrams travel on interchangeable paths:
//! direct UDP (LAN, IPv6, a punched IPv4 mapping), the team VPC through the
//! device's Freestyle tunnel, or a binary WebSocket through the host's
//! Durable Object relay. This crate holds the parts of that design that need
//! no I/O, so they can be tested exhaustively and shared with other
//! implementations through golden vectors:
//!
//! - [`mod@classify`]: tells WireGuard, STUN and anything else apart on the one
//!   UDP socket an endpoint owns.
//! - [`stun`]: RFC 5389 binding requests and responses, for the reflexive
//!   address candidate.
//! - [`relay_frame`]: the binary frame the Durable Object relay forwards.
//! - [`hop`]: hop/1, per-leg repair and latest-wins on our UDP relay PoP
//!   (RFD 0142 R4, R5).
//! - [`hub`], `hub_truth` (`hub-seal` feature): the three-way hub's frame, seal, relay rule
//!   and the viewer's truth tracker (RFD 0142 R6).
//! - [`probe`]: path probes carried inside the WireGuard session.
//! - [`candidates`]: the addresses a peer advertises inside the session.
//! - [`medium`]: what a direct path physically rides (Thunderbolt, LAN, routed).
//! - [`selector`]: which path the next datagram takes, with hysteresis.
//!
//! The I/O engine (sockets, boringtun sessions, the relay WebSocket) lives in
//! the endpoint and drives these types.

pub mod candidates;
pub mod classify;
pub mod hop;
pub mod hub;
#[cfg(feature = "hub-seal")]
pub mod hub_truth;
pub mod medium;
pub mod path;
pub mod probe;
pub mod relay_frame;
pub mod selector;
pub mod stun;

pub use candidates::{
    CANDIDATE_PORT, CandidateError, MAX_CANDIDATES, decode_candidates, encode_candidates,
};
pub use classify::{DatagramClass, classify, is_hop};
pub use hop::{
    Delivered, HopClass, HopError, HopMsg, HopRelay, Leg, LegConfig, LegMode, LegStats, Record,
    Repair, Side, StreamTag, decode_records, encode_records,
};
pub use medium::{LocalNetwork, Medium, local_networks, medium_of};
pub use path::{PathClass, PathId, PathKind};
pub use probe::{Probe, ProbeError, ProbeKind};
pub use relay_frame::{FrameKind, PeerId, RelayFrame, RelayFrameError, RelaySender, TaggedRecord};
pub use selector::{
    PathState, PathView, ProbeOutcome, Selector, SelectorConfig, SelectorError, Switch,
};

#[cfg(test)]
mod perf_bench_tests;
#[cfg(test)]
mod perf_parity_tests;
#[cfg(test)]
mod perf_ref_tests;
#[cfg(test)]
mod perf_selector_ref_tests;
