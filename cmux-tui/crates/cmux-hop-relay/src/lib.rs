//! hop/1 UDP relay PoP (RFD 0142 Phase 2, R4 and R5): docs/cmux-next/relay-pop-hop.md.
//!
//! - `server` (`server`): the PoP. BIND allocations, a relayed UDP port each, the
//!   phone's hop/1 leg drained at a set rate, per-leg stats on a health port.
//! - `forward` (`server`): a plain UDP forwarder, today's TURN data plane (the BEFORE).
//! - `bench` (`server`): hop-bench's phone and Mac ends.
//! - `leg` (`server`): one hop/1 leg, sans-IO.
//! - `handoff` (`server`): a zero-downtime upgrade's socket and state handoff (RFD 0142 M3; Unix).
//! - `stun_check` (`server`): ask a deployed PoP for this socket's public address (RFD 0223).
//! - [`ticket`] and [`wire`]: always available (even with `--no-default-features`).

// The crash ratchet keeps this crate at zero production panics
// (plans/cmux-next/crash-elimination.md section 6).
#![cfg_attr(
    not(test),
    deny(
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable,
        clippy::todo,
        clippy::unimplemented,
        clippy::exit,
        clippy::indexing_slicing
    )
)]

#[cfg(feature = "server")]
pub mod bench;
#[cfg(feature = "server")]
pub mod forward;
#[cfg(all(unix, feature = "server"))]
pub mod handoff;
#[cfg(feature = "server")]
pub mod leg;
#[cfg(feature = "server")]
pub mod server;
#[cfg(feature = "server")]
pub mod stun_check;
pub mod ticket;
pub mod wire;

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn lean_wire_and_ticket_work_without_server_feature() {
        assert_eq!(crate::wire::MAGIC, *b"CMXH");
        assert!(crate::ticket::verify(&[0u8; 32], "not-a-ticket", 1000).is_err());
    }
}
