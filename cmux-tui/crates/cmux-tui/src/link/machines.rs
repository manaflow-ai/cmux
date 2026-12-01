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

/// This machine's own link key (standard base64), the name a paired machine's invitation
/// route carries for it; None without an initialized link.
pub(crate) fn own_key() -> Option<String> {
    let dir = super::state::default_dir()?;
    if !dir.join("config.json").exists() {
        return None;
    }
    let state = super::state::LinkState::open(Some(dir)).ok()?;
    state.own_public_key().ok().map(|key| STANDARD.encode(key))
}

/// A dialer that reaches `machine`'s loopback remote daemon through this machine's link
/// (`--via-machine`), or why it cannot.
pub(crate) fn remote_daemon_dialer(
    machine: &str,
) -> anyhow::Result<cmux_remote::provider::LinkMachineDialer> {
    let record = find(machine).ok_or_else(|| {
        anyhow::anyhow!(
            "--via-machine {machine}: this machine's cmux link pairs no machine by that name or key \
             (`cmux link peer list` lists the paired machines; `cmux link peer add` pairs one)"
        )
    })?;
    Ok(cmux_remote::provider::LinkMachineDialer::new(link_socket(), record.install))
}
