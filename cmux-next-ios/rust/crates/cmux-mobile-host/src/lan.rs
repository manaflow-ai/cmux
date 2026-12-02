//! The Mac's side of the LAN direct path (`cmux_mobile_link::lan`): one
//! WireGuard mesh on UDP 7421 that every enrolled phone may reach on this
//! Mac's network, with no signaling, token or ICE, so it works with the
//! internet down.
//!
//! - It starts beside the signaling loop and outlives it (`host.rs`).
//! - A phone enrolls through the `lan` service, which `services::serve` runs
//!   only past the pairing gate: the phone's Secure Enclave key was proven on
//!   this link first. Its LAN key is stored with its device id
//!   (`<state>/lan-phones.json`); the Mac's key is `<state>/lan.key`.
//! - A link accepted on the mesh is served exactly like an answered one
//!   (`host::serve_link`): `auth` runs on it again before any other service.
//! - Removing the phone (Settings > Mobile > Remove) removes its mesh peer.
//! - `CMUX_MOBILE_LAN=0` keeps the mesh off.

use std::sync::{Arc, OnceLock};

use bytes::Bytes;
use cmux_mobile_link::lan::{self, LanEnrollRequest, LanHost, LanIdentity};
use cmux_mobile_link::link::ChannelSender;
use cmux_mobile_link::{LinkConfig, Timeline, TransportKind};
use serde_json::Value;

use crate::config::ServiceConfig;
use crate::services::{Peer, Refusal};

/// The service a phone opens to enroll ([`lan::LAN_SERVICE`]).
pub const SERVICE: &str = lan::LAN_SERVICE;
/// `version`'s capability while the mesh runs.
pub const CAPABILITY: &str = "lan-direct-v1";

static HOST: OnceLock<Arc<LanHost>> = OnceLock::new();

/// Whether this Mac's LAN mesh is running.
pub fn running() -> bool {
    HOST.get().is_some()
}

/// Off in this crate's unit tests: they run the host (`host_recovery_tests`), and a real mesh
/// would bind UDP 7421, write `lan.key` to the user's state dir and, being process-global, add
/// its capability to every other test's `version`.
fn enabled() -> bool {
    !cfg!(test) && std::env::var("CMUX_MOBILE_LAN").map_or(true, |v| v.trim() != "0")
}

/// `transport.tailnetCarrier` (RFD 0164 T5). `CMUX_TAILNET_CARRIER` wins, as in the Mac daemon
/// (cmux-tui-util `user_settings::tailnet_carrier`); then cmux-next.json. Default off; off in
/// this crate's unit tests.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Carrier {
    /// No tailnet hint, no LocalAPI call.
    Off,
    /// The enroll reply carries this Mac's tailnet addresses; a link that
    /// arrives over Tailscale is kept only while tailscaled says its path
    /// is direct (no DERP, no peer relay).
    DirectOnly,
    /// As `DirectOnly`, and a relayed tailnet path is kept too.
    On,
}

impl Carrier {
    /// The enroll reply carries the Mac's tailnet addresses.
    fn hints(self) -> bool {
        self != Self::Off
    }
}

fn tailnet_carrier() -> Carrier {
    let env = |name: &str| std::env::var_os(name).filter(|value| !value.is_empty());
    if let Some(value) = env("CMUX_TAILNET_CARRIER") {
        return carrier(value.to_str());
    }
    if cfg!(test) {
        return Carrier::Off;
    }
    std::fs::read_to_string(next_config_path(env)).map_or(Carrier::Off, |text| carrier_in_config(&text))
}

/// `direct-only` (or `direct_only`) and `on`; anything else, absent included, is off.
fn carrier(value: Option<&str>) -> Carrier {
    match value.map(str::trim) {
        Some("direct-only" | "direct_only") => Carrier::DirectOnly,
        Some("on") => Carrier::On,
        _ => Carrier::Off,
    }
}

fn carrier_in_config(text: &str) -> Carrier {
    serde_json::from_str::<Value>(&cmux_json::strip_jsonc(text)).ok().map_or(Carrier::Off, |document| {
        carrier(document.pointer("/transport/tailnetCarrier").and_then(Value::as_str))
    })
}

/// Whether to keep a link the mesh accepted from `remote` (RFD 0164 T5). Only `DirectOnly`
/// with a tailnet source asks `path` (tailscaled's read-only view of that peer); a relayed
/// answer (DERP or a peer relay) drops the link, so the phone's race settles on another path.
/// No answer keeps it: an unknown path is not a relayed one.
fn keep_accepted(
    mode: Carrier,
    remote: Option<std::net::SocketAddr>,
    path: impl FnOnce(std::net::IpAddr) -> Option<cmux_tailnet_local::PeerPath>,
) -> bool {
    if mode != Carrier::DirectOnly {
        return true;
    }
    let Some(remote) = remote.filter(|remote| cmux_tailnet_local::is_tailnet_ip(remote.ip())) else {
        return true;
    };
    !path(remote.ip()).is_some_and(|path| path.is_relayed())
}

/// tailscaled's path to `ip` now: the cached view, else one read bounded by `READ_WAIT`.
/// The address this Mac sends from toward `remote`: the route's own choice, read from a
/// connected UDP socket (no packet is sent).
fn local_address_toward(remote: std::net::SocketAddr) -> Option<std::net::IpAddr> {
    let any: std::net::SocketAddr = if remote.is_ipv4() {
        (std::net::Ipv4Addr::UNSPECIFIED, 0).into()
    } else {
        (std::net::Ipv6Addr::UNSPECIFIED, 0).into()
    };
    let socket = std::net::UdpSocket::bind(any).ok()?;
    socket.connect(remote).ok()?;
    Some(socket.local_addr().ok()?.ip())
}

async fn tailnet_path(ip: std::net::IpAddr) -> Option<cmux_tailnet_local::PeerPath> {
    const READ_WAIT: std::time::Duration = std::time::Duration::from_millis(500);
    tokio::task::spawn_blocking(move || {
        let local = cmux_tailnet_local::TailnetLocal::global();
        match local.snapshot() {
            Some(view) => view.path_hint(ip),
            None => local.refresh_blocking(READ_WAIT).ok()?.path_hint(ip),
        }
    })
    .await
    .ok()
    .flatten()
}

/// The settings file, as `cmux_config::location::config_path_from` finds it:
/// `CMUX_NEXT_CONFIG_FILE` (a leading `~` is the home), else
/// `$HOME/.config/<cmux-next on macOS, cmux elsewhere>/cmux-next.json`.
fn next_config_path(env: impl Fn(&str) -> Option<std::ffi::OsString>) -> std::path::PathBuf {
    use std::path::PathBuf;
    if let Some(path) = env("CMUX_NEXT_CONFIG_FILE") {
        let path = PathBuf::from(path);
        if let Ok(rest) = path.strip_prefix("~")
            && let Some(home) = env("HOME")
        {
            return PathBuf::from(home).join(rest);
        }
        return path;
    }
    let dir = if cfg!(target_os = "macos") { "cmux-next" } else { "cmux" };
    PathBuf::from(env("HOME").unwrap_or_default()).join(".config").join(dir).join("cmux-next.json")
}

/// Start the mesh and serve the links it accepts; `None` when it is off or
/// its socket could not be had (logged; the relayed paths are unaffected).
pub async fn start(
    services: Arc<ServiceConfig>,
    include_loopback: bool,
    session_exposure: Option<tokio::sync::watch::Receiver<crate::control::SessionExposure>>,
) -> Option<tokio::task::JoinHandle<()>> {
    if !enabled() {
        return None;
    }
    let host = match HOST.get() {
        Some(host) => Arc::clone(host),
        None => {
            let state = crate::config::default_state_dir();
            let identity = match LanIdentity::load_or_create(&state.join("lan.key")) {
                Ok(identity) => identity,
                Err(error) => {
                    tracing::warn!(%error, "LAN key unavailable; LAN direct path off");
                    return None;
                }
            };
            let port = std::env::var("CMUX_MOBILE_LAN_PORT")
                .ok()
                .and_then(|v| v.trim().parse().ok())
                .unwrap_or(lan::LAN_PORT);
            match LanHost::start(identity, port, Some(state.join("lan-phones.json")), include_loopback).await
            {
                Ok(host) => {
                    tracing::info!(port = host.port(), key = host.public_b64(), "LAN direct path listening");
                    let host = Arc::new(host);
                    let _ = HOST.set(Arc::clone(&host));
                    Arc::clone(HOST.get().unwrap_or(&host))
                }
                Err(error) => {
                    tracing::warn!(%error, "LAN mesh did not start; LAN direct path off");
                    return None;
                }
            }
        }
    };
    let removals = Arc::clone(&host);
    let mut drops = crate::control::drops();
    tokio::spawn(async move {
        loop {
            match drops.recv().await {
                Ok(id) => removals.remove(&id).await,
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
                Err(_) => return,
            }
        }
    });
    Some(tokio::spawn(async move {
        while let Some(accepted) = host.accept().await {
            let mode = tailnet_carrier();
            let remote = accepted.remote;
            let path = match (mode, remote) {
                (Carrier::DirectOnly, Some(remote)) if cmux_tailnet_local::is_tailnet_ip(remote.ip()) => {
                    tailnet_path(remote.ip()).await
                }
                _ => None,
            };
            let kind = path.as_ref().map(cmux_tailnet_local::PeerPath::kind);
            if !keep_accepted(mode, remote, |_| path) {
                tracing::info!(
                    phone = accepted.device_id,
                    ?remote,
                    path = kind,
                    "tailnet direct-only: relayed link dropped"
                );
                continue;
            }
            let timeline = Timeline::new();
            timeline.mark("lan_accepted");
            let (device_id, connected) = lan::answer(accepted, LinkConfig::default());
            let peer = Peer {
                device_id,
                session_id: connected.session_id.clone(),
                video: None,
                session_exposure: session_exposure.clone(),
                // serve_link fills both from the link.
                route: None,
                path: None,
                // A LAN link rides no WireGuard overlay, so it has no viewport sync port.
                viewport: None,
            };
            // Which of this Mac's addresses the phone reached and from where: a link over the
            // Wi-Fi address, the wired one or the tailnet reads apart in the log.
            let scope = cmux_mobile_link::dial::peer_scope(remote.map(|remote| remote.ip()));
            let local = remote.and_then(local_address_toward);
            tracing::info!(
                phone = peer.device_id,
                session_id = peer.session_id,
                ?remote,
                scope,
                ?local,
                "LAN link up"
            );
            if let Some(remote) = remote.filter(|remote| cmux_tailnet_local::is_tailnet_ip(remote.ip())) {
                // Direct or through a tailnet relay: asked after the link is up, so the answer
                // never delays it.
                let session_id = peer.session_id.clone();
                tokio::spawn(async move {
                    let path = tailnet_path(remote.ip()).await;
                    let kind = path.as_ref().map(cmux_tailnet_local::PeerPath::kind);
                    tracing::info!(session_id, ?kind, "LAN link over the tailnet");
                });
            }
            crate::host::lan_link_up(&peer.device_id);
            tokio::spawn(crate::host::serve_link(
                connected,
                TransportKind::WireGuard,
                peer,
                timeline,
                Arc::clone(&services),
            ));
        }
    }))
}

/// The `lan` service: enroll this link's phone (`args`: `{phoneKey}`) and
/// reply with what it keeps ([`lan::LanEnrollReply`]).
pub(crate) async fn enroll(peer: &Peer, args: &Value, sender: &ChannelSender) -> Result<(), Refusal> {
    let Some(host) = HOST.get() else {
        return Err(Refusal::new("unavailable", "this Mac's LAN direct path is off"));
    };
    let request: LanEnrollRequest = serde_json::from_value(args.clone())
        .map_err(|error| Refusal::new("bad_request", format!("lan args: {error}")))?;
    let carrier = tailnet_carrier().hints();
    let reply = host
        .enroll_hinting(&peer.device_id, &request, carrier)
        .await
        .map_err(|reason| Refusal::new("bad_request", reason))?;
    tracing::info!(
        phone = peer.device_id,
        tailnet = reply.tailnet.as_ref().map_or(0, |hint| hint.addresses.len()),
        "LAN direct path enrolled"
    );
    let body = serde_json::to_vec(&reply).map_err(|error| Refusal::new("internal", error.to_string()))?;
    let _ = sender.send(Bytes::from(body)).await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_link_up_line_names_the_mac_address_the_phone_reached() {
        let loopback: std::net::SocketAddr = (std::net::Ipv4Addr::LOCALHOST, 7421).into();
        assert_eq!(local_address_toward(loopback), Some(std::net::Ipv4Addr::LOCALHOST.into()));
        let tailnet: std::net::IpAddr = "100.84.1.2".parse().unwrap();
        assert_eq!(cmux_mobile_link::dial::peer_scope(Some(tailnet)), "tailnet");
        let wifi: std::net::IpAddr = "172.20.21.40".parse().unwrap();
        assert_eq!(cmux_mobile_link::dial::peer_scope(Some(wifi)), "lan");
    }

    #[test]
    fn the_carrier_setting_reads_like_the_mac_daemon() {
        assert_eq!(carrier(None), Carrier::Off, "absent is off");
        assert_eq!(carrier(Some("off")), Carrier::Off);
        assert_eq!(carrier(Some("bogus")), Carrier::Off, "unknown is off");
        assert_eq!(carrier(Some("on")), Carrier::On);
        assert_eq!(carrier(Some(" direct-only ")), Carrier::DirectOnly);
        assert_eq!(carrier(Some("direct_only")), Carrier::DirectOnly);
        assert!(Carrier::On.hints() && Carrier::DirectOnly.hints() && !Carrier::Off.hints());
        assert_eq!(carrier_in_config("{}"), Carrier::Off);
        assert_eq!(carrier_in_config("not json"), Carrier::Off);
        assert_eq!(carrier_in_config(r#"{"transport": {"tailnetCarrier": "off"}}"#), Carrier::Off);
        assert_eq!(
            carrier_in_config(
                "{\n  // chosen in Settings\n  \"transport\": {\"tailnetCarrier\": \"on\",},\n}"
            ),
            Carrier::On
        );
        assert_eq!(
            carrier_in_config(r#"{"transport": {"tailnetCarrier": "direct-only"}}"#),
            Carrier::DirectOnly
        );
    }

    /// tailscaled's status as the fixture shows it: `desk` (100.64.0.2) has a `CurAddr`
    /// (direct), `cafe-box` (100.64.0.3) is active with none (DERP), `office-router`
    /// (100.64.0.6) rides a peer relay.
    fn fixture_path(ip: std::net::IpAddr) -> Option<cmux_tailnet_local::PeerPath> {
        let json = include_bytes!(
            "../../../../../cmux-tui/crates/cmux-tailnet-local/tests/fixtures/status_mixed.json"
        );
        cmux_tailnet_local::parse_status(json, cmux_tailnet_local::Source::Supplied).ok()?.path_hint(ip)
    }

    #[test]
    fn direct_only_keeps_a_direct_tailnet_link_and_drops_a_relayed_one() {
        let at = |ip: &str| Some(std::net::SocketAddr::new(ip.parse().unwrap(), 51820));
        assert!(matches!(fixture_path("100.64.0.2".parse().unwrap()), Some(p) if p.is_direct()));
        assert!(matches!(
            fixture_path("100.64.0.3".parse().unwrap()),
            Some(cmux_tailnet_local::PeerPath::Derp { .. })
        ));
        assert!(keep_accepted(Carrier::DirectOnly, at("100.64.0.2"), fixture_path), "direct is kept");
        assert!(!keep_accepted(Carrier::DirectOnly, at("100.64.0.3"), fixture_path), "DERP is dropped");
        assert!(
            !keep_accepted(Carrier::DirectOnly, at("100.64.0.6"), fixture_path),
            "a peer relay is dropped"
        );
        assert!(
            keep_accepted(Carrier::DirectOnly, at("100.64.0.99"), fixture_path),
            "an unknown peer is kept"
        );
        assert!(keep_accepted(Carrier::DirectOnly, None, fixture_path), "no path yet is kept");
    }

    #[test]
    fn on_keeps_a_relayed_link_and_off_never_asks_tailscaled() {
        let at = |ip: &str| Some(std::net::SocketAddr::new(ip.parse().unwrap(), 51820));
        assert!(keep_accepted(Carrier::On, at("100.64.0.3"), fixture_path), "on keeps DERP");
        let never = |_: std::net::IpAddr| -> Option<cmux_tailnet_local::PeerPath> {
            panic!("off and on make no LocalAPI call")
        };
        assert!(keep_accepted(Carrier::Off, at("100.64.0.3"), never));
        assert!(keep_accepted(Carrier::On, at("100.64.0.3"), never));
        assert!(
            keep_accepted(Carrier::DirectOnly, at("192.168.1.5"), never),
            "a LAN source is not asked about"
        );
    }

    #[test]
    fn the_settings_file_is_where_the_mac_app_keeps_it() {
        use std::ffi::OsString;
        let env = |pairs: &'static [(&'static str, &'static str)]| {
            move |name: &str| {
                pairs.iter().find(|(key, _)| *key == name).map(|(_, value)| OsString::from(value))
            }
        };
        assert_eq!(
            next_config_path(env(&[("CMUX_NEXT_CONFIG_FILE", "~/x.json"), ("HOME", "/h")])),
            std::path::PathBuf::from("/h/x.json")
        );
        let dir = if cfg!(target_os = "macos") { "cmux-next" } else { "cmux" };
        assert_eq!(
            next_config_path(env(&[("HOME", "/h")])),
            std::path::PathBuf::from(format!("/h/.config/{dir}/cmux-next.json"))
        );
    }
}
