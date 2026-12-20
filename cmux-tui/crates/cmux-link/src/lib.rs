//! The contract of `cmux link`, the per-user process that owns this machine's
//! overlay endpoint (plans/cmux-next/transport.md sections 3 and 12a).
//!
//! Pure pieces shared by the link agent, the session daemon's remote entry
//! and the dial provider in `cmux-remote`:
//!
//! - [`stamp`]: the verified peer identity the link writes as the first line
//!   of every stream it hands to the daemon's remote entry.
//! - [`entry_path`]: where the daemon's remote entry listens, next to (never
//!   equal to) the session's local socket.
//! - [`dial`]: the `link.dial` request and reply on the link's local socket,
//!   and the service hello on an overlay stream.
//! - [`overlay_addr`]: the overlay address of an install.
//! - [`owner_session`]: the owner-only trusted session service of a paired
//!   server (who may open it, which socket it reaches).
//! - [`pairing`]: the paired peers the link accepts and dials (slice 1: a
//!   file written by `cmux link peer add`).
//! - [`registration`]: `link.json` in the daemon state dir, which names
//!   the running link's socket.
//! - [`token`]: the host side's link token check (deny by default).
//! - [`carrier_grant`]: the session daemon's check of a carrier grant, the
//!   signed admission a Mac presents over the relay carrier.
//! - [`keyset`]: the Cloud keyset that signs carrier grants: the reader of a
//!   keyset answer and its refresh schedule.
//! - [`caller`]: who may connect to the link's socket and to the daemon's
//!   remote entry (same user, and on macOS the cmux code signature).
//! - [`app_caller`]: whether a local peer, named by its audit token, is the
//!   signed cmux app that contains this binary (the daemon's `verified_app`).
//! - [`key_holder`]: the one lock that decides which process holds this
//!   machine's WireGuard key, and the only opener of its key files.

pub mod app_caller;
pub mod caller;
#[cfg(feature = "full")]
pub mod carrier_grant;
#[cfg(feature = "full")]
pub mod carrier_role;
#[cfg(feature = "full")]
pub mod dial;
pub mod elapsed;
#[cfg(feature = "full")]
pub mod entry_path;
#[cfg(feature = "full")]
mod jws;
#[cfg(feature = "full")]
pub mod key_holder;
#[cfg(feature = "full")]
pub mod keyset;
#[cfg(feature = "full")]
pub mod overlay_addr;
#[cfg(feature = "full")]
pub mod owner_phone;
#[cfg(feature = "full")]
pub mod owner_session;
#[cfg(feature = "full")]
pub mod pairing;
#[cfg(feature = "full")]
pub mod registration;
#[cfg(all(target_os = "linux", feature = "full"))]
pub mod root_bootstrap;
#[cfg(any(test, target_os = "macos"))]
mod sign_clone;
#[cfg(feature = "stamp")]
pub mod stamp;
#[cfg(feature = "full")]
pub mod stream_lease;
#[cfg(feature = "full")]
pub mod token;

/// The overlay TCP port of the link service (transport.md 3.1).
pub const LINK_PORT: u16 = 4100;

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn elapsed_available_without_optional_features() {
        let clock = crate::elapsed::Elapsed::system();
        assert!(clock.and_then(|c| c.elapsed()).is_some());
    }

    #[cfg(feature = "stamp")]
    #[test]
    fn stamp_available_with_stamp_feature() {
        let peer = crate::stamp::LinkPeer {
            install: "inst_1".into(),
            user: "user_1".into(),
            team: "team_1".into(),
        };
        let encoded = crate::stamp::encode(&peer, None).unwrap();
        let decoded = crate::stamp::parse(&format!(
            "{encoded}
"
        ))
        .unwrap();
        assert_eq!(decoded.peer, peer);
    }
}
