//! This machine's paired machines as other commands name them: `cmux ssh HOST`,
//! `cmux remote connect --via-machine M` and a Computer Use tool's `machine` reach a paired
//! machine through this machine's link (`cmux link peer add`), by its install id or by its
//! WireGuard key (the node key another machine's invitation carries).
//!
//! The pairing file is read where the link keeps it (`<daemon state dir>/link/peers.json`); no
//! link state means no paired machine, and the callers go their old way (ssh, this machine).

use std::path::PathBuf;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use cmux_link::pairing::{PairingRecord, Pairings};

/// Every machine this machine's link pairs (none without a link state).
pub(crate) fn paired() -> Vec<PairingRecord> {
    let Some(dir) = super::state::default_dir() else { return Vec::new() };
    let path = dir.join("peers.json");
    if !path.exists() {
        return Vec::new();
    }
    Pairings::load(&path).map(|pairings| pairings.peers).unwrap_or_default()
}

/// The paired machine `name` names: its install id (ASCII case ignored), else its WireGuard
/// public key (standard base64).
pub(crate) fn find(name: &str) -> Option<PairingRecord> {
    let peers = paired();
    if let Some(record) = peers.iter().find(|record| record.install.eq_ignore_ascii_case(name)) {
        return Some(record.clone());
    }
    let key: [u8; 32] = STANDARD.decode(name).ok()?.try_into().ok()?;
    peers.into_iter().find(|record| record.key() == Some(key))
}

/// The running link's local socket (its registration, else the default state directory's).
pub(crate) fn link_socket() -> PathBuf {
    super::dial_cli::link_socket()
}
