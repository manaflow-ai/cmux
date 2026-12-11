//! The WireGuard transport's settings and their checks (`wireguard.rs` starts the transport and
//! re-exports these). In base so the config, its start check and the node key name them without
//! the transport (RFD 0280). No key, socket or DNS lookup here.

use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;

use anyhow::{Context, Result, anyhow, ensure};
use base64::Engine;
use serde::{Deserialize, Serialize};

/// Static interface settings. `address` is virtual: it creates no system route.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
// skew: strict local configuration: a misspelled WireGuard key must fail the start check, not be ignored
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct StaticConfig {
    pub listen: SocketAddr,
    pub address: SocketAddr,
}

/// A peer's key, UDP endpoint and virtual service address. No private material.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
// skew: strict local configuration: a misspelled WireGuard key must fail the start check, not be ignored
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct StaticPeer {
    pub public_key: String,
    pub endpoint: String,
    pub address: SocketAddr,
}

/// `<daemon state dir>/link` by this process's environment.
pub(crate) fn env_link_state_dir() -> Option<PathBuf> {
    cmux_tui_platform::platform::workspace_state_dir().map(|dir| dir.join("link"))
}

/// The static settings the transport starts with: None while `transport.wireguard` is off, else
/// the `wireguardStatic` block once it and every configured WireGuard peer pass the checks the
/// start makes before it binds anything. The daemon's start check (`config/start_check.rs`), which
/// `config --set` and `_acpmux/reload_config` run too, calls this, so a config the CLI writes is
/// one the transport starts with. No key, socket or DNS lookup.
pub(crate) fn enabled_settings(config: &crate::config::Config) -> Result<Option<&StaticConfig>> {
    if !config.transport.wireguard {
        return Ok(None);
    }
    let settings = config.transport.wireguard_static.as_ref().context(
        "transport.wireguard needs transport.wireguardStatic.listen (this machine's WireGuard UDP \
         address, e.g. 0.0.0.0:51820) and transport.wireguardStatic.address (its virtual service \
         address, e.g. 10.77.0.1:4100) in config.json, and a wireguard block on each peer it \
         reaches. The hub carrier (`cmux remote ... --via-machine`) needs neither: it runs on the \
         node key alone",
    )?;
    check_service(settings).context("transport.wireguardStatic.address")?;
    for (name, peer) in &config.peers {
        if let Some(wireguard) = &peer.wireguard {
            check_peer(settings, wireguard).with_context(|| format!("peers.{name}.wireguard"))?;
        }
    }
    Ok(Some(settings))
}

/// This machine's virtual service address: a nonzero port on a unicast address.
pub(crate) fn check_service(settings: &StaticConfig) -> Result<()> {
    ensure!(settings.address.port() != 0, "WireGuard service port must be nonzero");
    ensure!(
        !settings.address.ip().is_unspecified() && !settings.address.ip().is_multicast(),
        "WireGuard service address must be unicast"
    );
    Ok(())
}

/// A peer's key (returned) and virtual service address, beside this machine's `settings`.
pub(crate) fn check_peer(settings: &StaticConfig, peer: &StaticPeer) -> Result<[u8; 32]> {
    let key = public_key(&peer.public_key)?;
    ensure!(
        peer.address.port() != 0
            && peer.address.ip() != settings.address.ip()
            && peer.address.is_ipv4() == settings.address.is_ipv4()
            && !peer.address.ip().is_unspecified()
            && !peer.address.ip().is_multicast(),
        "invalid WireGuard peer service address"
    );
    Ok(key)
}

pub(crate) fn host_prefix(ip: IpAddr) -> u8 {
    if ip.is_ipv4() { 32 } else { 128 }
}

pub(crate) fn public_key(text: &str) -> Result<[u8; 32]> {
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(text)
        .map_err(|_| anyhow!("WireGuard public key must be standard padded base64"))?;
    let key: [u8; 32] =
        bytes.try_into().map_err(|_| anyhow!("WireGuard public key must decode to 32 bytes"))?;
    ensure!(
        base64::engine::general_purpose::STANDARD.encode(key) == text,
        "WireGuard public key must be canonical padded base64"
    );
    Ok(key)
}
