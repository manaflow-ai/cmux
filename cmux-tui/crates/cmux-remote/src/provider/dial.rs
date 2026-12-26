//! How a direct route's bytes reach the wire.
//!
//! A route names the daemon (`ws://[fd7a::10]:1337/v1/link`); it says nothing
//! about how this client reaches that address. Usually the operating system
//! does, over its own TCP stack and whatever interfaces it has. A cmux Cloud
//! machine sits on a private network with no public port, so a client without
//! a system WireGuard interface needs another carrier: an in-process tunnel
//! (`cmux-wg`) whose TCP stack lives in this process.
//!
//! The [`Dialer`] is that seam. It produces a byte stream for a host and port;
//! TLS, the WebSocket upgrade, and the cmux Noise handshake run above it
//! unchanged. The route the control plane hands out is the same either way.

use std::fmt;
use std::io;
use std::net::{IpAddr, SocketAddr};
#[cfg(unix)]
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use tokio::io::{AsyncRead, AsyncWrite};
#[cfg(unix)]
use tokio::net::UnixStream;
use zeroize::Zeroizing;

use crate::link::LinkError;
#[cfg(unix)]
use crate::provider::socks;
use crate::provider::tailnet::{
    TailnetCarrierMode, TailnetHints, direct_candidates, merge_direct_candidates,
};

/// The bounds a dialed carrier must satisfy. Blanket-implemented, so any
/// Tokio stream qualifies; the trait exists only because a trait object can
/// name one non-auto trait.
pub trait DialedIo: AsyncRead + AsyncWrite + Send + Sync + Unpin {}

impl<T: AsyncRead + AsyncWrite + Send + Sync + Unpin + ?Sized> DialedIo for T {}

/// A connected, ordered byte stream to the dialed host.
pub type DialedStream = Box<dyn DialedIo>;

/// Produces a byte stream to `host:port`. Implementations own the carrier only.
#[async_trait]
pub trait Dialer: Send + Sync + fmt::Debug {
    fn name(&self) -> &'static str;
    /// Whether each lane may have a link of its own over this carrier. A dial that costs a
    /// relay circuit of its own (a ticket, a relay allocation, the far machine joining and a
    /// Noise exchange before the route's own) answers false: every lane's link then shares one
    /// dial, as `--lanes single` would.
    fn parallel_links(&self) -> bool {
        true
    }
    /// The next dial serves a person's act, not a link that rebuilds itself. A carrier that can
    /// start a paused machine does so for such a dial only ([`super::MachinePipeDialer`]).
    fn in_use(&self) {}
    async fn dial(&self, host: &str, port: u16) -> Result<DialedStream, LinkError>;
    /// [`Self::dial`] for a route whose stream will carry TLS (`secure`: a `wss` route), which
    /// a proxy-aware carrier ([`OsTcpDialer`]) asks the system's proxy settings about as an
    /// `https` URL. The rest ignore it.
    async fn dial_secure(
        &self,
        host: &str,
        port: u16,
        secure: bool,
    ) -> Result<DialedStream, LinkError> {
        let _ = secure;
        self.dial(host, port).await
    }
}

/// Resolve a URL host (an IP literal, a bracketed IPv6 literal, or a name) to
/// socket addresses without touching the network for literals.
///
/// A name whose lookup fails, or answers no addresses, gets the addresses its
/// last good lookup in this process answered ([`LastGood`]), when it had one.
/// A cmux Cloud machine's resolver is down for minutes around a resume:
/// systemd-resolved restarts and flushes on every clock step, so the relay's
/// name failed to resolve on every attempt, and the daemon stayed off the relay
/// for 605 s (90 attempts) while dials parked against it (link connect probe
/// 2026-11-29T03:55Z, RFD 0223 row 2). The relay's addresses had not changed.
/// A stale address costs only a failed connect, which is what the failed
/// lookup already cost; TLS still checks the name.
pub async fn resolve_dial_target(host: &str, port: u16) -> Result<Vec<SocketAddr>, LinkError> {
    let bare = host.strip_prefix('[').and_then(|rest| rest.strip_suffix(']')).unwrap_or(host);
    if let Ok(address) = bare.parse::<IpAddr>() {
        return Ok(vec![SocketAddr::new(address, port)]);
    }
    let lookup = tokio::net::lookup_host((bare, port)).await.map(Iterator::collect);
    LastGood::process().settle(bare, port, lookup)
}

/// The most names [`LastGood`] keeps; past it, the table starts over.
const LAST_GOOD_MAX_NAMES: usize = 256;

/// The last addresses each name resolved to in this process, for a lookup
/// that fails ([`resolve_dial_target`]).
#[derive(Debug, Default)]
pub(crate) struct LastGood {
    names: std::sync::Mutex<std::collections::HashMap<(String, u16), LastGoodEntry>>,
}

#[derive(Debug)]
struct LastGoodEntry {
    addresses: Vec<SocketAddr>,
    /// A fallback for this name was logged since its last good lookup.
    told: bool,
}

impl LastGood {
    fn process() -> &'static LastGood {
        static TABLE: std::sync::OnceLock<LastGood> = std::sync::OnceLock::new();
        TABLE.get_or_init(LastGood::default)
    }

    /// The addresses to dial for `name:port`, given its lookup's answer.
    pub(crate) fn settle(
        &self,
        name: &str,
        port: u16,
        lookup: io::Result<Vec<SocketAddr>>,
    ) -> Result<Vec<SocketAddr>, LinkError> {
        let failure = match lookup {
            Ok(addresses) if !addresses.is_empty() => {
                let mut names = self.names.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
                if names.len() >= LAST_GOOD_MAX_NAMES
                    && !names.contains_key(&(name.to_owned(), port))
                {
                    names.clear();
                }
                names.insert(
                    (name.to_owned(), port),
                    LastGoodEntry { addresses: addresses.clone(), told: false },
                );
                return Ok(addresses);
            }
            Ok(_) => format!("{name} resolved to no addresses"),
            Err(error) => format!("resolve {name}: {error}"),
        };
        let mut names = self.names.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        let Some(entry) = names.get_mut(&(name.to_owned(), port)) else {
            return Err(LinkError::Transport(failure));
        };
        if !entry.told {
            entry.told = true;
            eprintln!(
                "cmux-remote: {failure}; dialing its last good addresses until it resolves again"
            );
        }
        Ok(entry.addresses.clone())
    }
}

/// How long one resolved address may take to accept a TCP connect before the
/// next address is tried, for dialers that try addresses one after the other
/// ([`SocksDialer`]; [`OsTcpDialer`] hedges instead). A name that resolves to an
/// address that black-holes SYNs (an IPv6 address on a network with no IPv6
/// route, a stale record) otherwise held the dial for the kernel's whole SYN
/// retry window (over two minutes on Linux) before the next address was tried.
/// The last address has no bound of its own here. The whole dial stays
/// under the caller's own deadline ([`crate::provider::DIRECT_DIAL_TIMEOUT`]
/// for a direct WebSocket).
pub const PER_ADDRESS_CONNECT_TIMEOUT: Duration = Duration::from_secs(5);

/// Await one address's connect: within [`PER_ADDRESS_CONNECT_TIMEOUT`] when
/// another address follows it, or unbounded here for the last one, which has
/// the rest of the caller's deadline (a cold tunnel's first WireGuard
/// handshake retries at 5 s, so the only address must not be cut at 5 s).
/// `Err(())` means the bound passed.
#[cfg(unix)]
async fn bounded_unless_last<T>(last: bool, connect: impl Future<Output = T>) -> Result<T, ()> {
    if last {
        Ok(connect.await)
    } else {
        tokio::time::timeout(PER_ADDRESS_CONNECT_TIMEOUT, connect).await.map_err(|_| ())
    }
}

/// The operating system's TCP stack, hedged over the resolved addresses
/// ([`super::hedge`]: a new socket when one's SYN goes unanswered), with
/// Nagle disabled because the link carries keystrokes; through the system's
/// proxy when the system names one for the destination ([`super::proxied`]:
/// never for loopback or tailnet hosts, and a direct route pays nothing more).
#[derive(Debug, Clone, Copy, Default)]
pub struct OsTcpDialer;

#[async_trait]
impl Dialer for OsTcpDialer {
    fn name(&self) -> &'static str {
        "tcp"
    }

    async fn dial(&self, host: &str, port: u16) -> Result<DialedStream, LinkError> {
        self.dial_secure(host, port, port == 443).await
    }

    async fn dial_secure(
        &self,
        host: &str,
        port: u16,
        secure: bool,
    ) -> Result<DialedStream, LinkError> {
        let direct = async {
            let addresses = resolve_dial_target(host, port)
                .await
                .map_err(|error| io::Error::other(error.to_string()))?;
            let stream = super::hedge::connect_tcp(
                host,
                port,
                &addresses,
                super::hedge::HedgePolicy::INTERNET,
            )
            .await?;
            let _ = stream.set_nodelay(true);
            Ok(stream)
        };
        let (stream, _) =
            super::proxied::connect(host, port, secure, &cmux_proxy::ProxyConfig::System, direct)
                .await
                .map_err(|error| LinkError::Transport(format!("connect {host}:{port}: {error}")))?;
        Ok(Box::new(stream))
    }
}

/// The operating-system dialer with an optional, cached Tailscale hint source.
/// The hint source is consulted without I/O, so a stale or unavailable
/// tailscaled cannot delay the ordinary transport race.
pub struct TailnetDialer {
    mode: TailnetCarrierMode,
    hints: Arc<dyn TailnetHints>,
}

impl fmt::Debug for TailnetDialer {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("TailnetDialer").field("mode", &self.mode).finish_non_exhaustive()
    }
}

impl TailnetDialer {
    pub fn new(mode: TailnetCarrierMode, hints: Arc<dyn TailnetHints>) -> Self {
        Self { mode, hints }
    }
}

#[async_trait]
impl Dialer for TailnetDialer {
    fn name(&self) -> &'static str {
        "tcp"
    }

    async fn dial(&self, host: &str, port: u16) -> Result<DialedStream, LinkError> {
        self.dial_secure(host, port, port == 443).await
    }

    async fn dial_secure(
        &self,
        host: &str,
        port: u16,
        secure: bool,
    ) -> Result<DialedStream, LinkError> {
        let hinted = direct_candidates(host, port, self.mode, self.hints.as_ref());
        if hinted.is_empty() {
            // No tailnet address for this host: the operating system's way, through the
            // system's proxy when it names one (`OsTcpDialer`).
            return OsTcpDialer.dial_secure(host, port, secure).await;
        }
        let resolved = match resolve_dial_target(host, port).await {
            Ok(addresses) => addresses,
            Err(_) if !hinted.is_empty() => Vec::new(),
            Err(error) => return Err(error),
        };
        let addresses = merge_direct_candidates(&hinted, &resolved);
        let stream = super::hedge::connect_tcp_preferring(
            host,
            port,
            &addresses,
            hinted.len(),
            super::hedge::HedgePolicy::INTERNET,
        )
        .await
        .map_err(|error| LinkError::Transport(format!("connect {host}:{port}: {error}")))?;
        let _ = stream.set_nodelay(true);
        Ok(Box::new(stream))
    }
}

/// The secret a hub's clients present. The hub's starter (the cmux app) makes
/// one per launch and hands it to the hub (`wg hub --client-token-stdin`) and to
/// each sidecar (`remote connect --wireguard-hub-token-stdin`) on stdin.
#[derive(Clone)]
pub struct HubClientToken(Zeroizing<String>);

impl HubClientToken {
    /// 32 random bytes, hex encoded.
    pub fn generate() -> io::Result<Self> {
        let mut bytes = Zeroizing::new([0u8; 32]);
        getrandom::fill(bytes.as_mut()).map_err(|error| io::Error::other(error.to_string()))?;
        let mut text = Zeroizing::new(String::with_capacity(64));
        for byte in bytes.iter() {
            use std::fmt::Write as _;
            let _ = write!(text, "{byte:02x}");
        }
        Ok(Self(text))
    }

    /// A token received from the hub's starter. Empty or longer than SOCKS5's
    /// 255-byte password field is refused.
    pub fn new(text: impl Into<String>) -> Option<Self> {
        let text = Zeroizing::new(text.into());
        (!text.is_empty() && text.len() <= 255).then_some(Self(text))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    #[cfg(unix)]
    pub(crate) fn as_bytes(&self) -> &[u8] {
        self.0.as_bytes()
    }
}

impl fmt::Debug for HubClientToken {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("HubClientToken(..)")
    }
}

/// SOCKS5 CONNECT through a hub process on a Unix socket
/// (`cmux-tui wg hub`). Used by sidecars that share one WireGuard tunnel: the
/// hub owns the key, the sidecar owns nothing but this path. Names are
/// resolved here and sent as literal addresses, because the hub dials
/// literals only. Unix only: the hub listens on a Unix socket.
#[cfg(unix)]
pub struct SocksDialer {
    path: PathBuf,
    token: Option<HubClientToken>,
}

#[cfg(unix)]
impl SocksDialer {
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self { path: path.into(), token: None }
    }

    /// Present `token` to a hub started with one (`wg hub --client-token-stdin`; the hub's
    /// starter, the cmux app, makes the token and hands it to each sidecar on stdin).
    pub fn with_token(mut self, token: HubClientToken) -> Self {
        self.token = Some(token);
        self
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

#[cfg(unix)]
impl fmt::Debug for SocksDialer {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("SocksDialer").field("path", &self.path).finish()
    }
}

#[cfg(unix)]
#[async_trait]
impl Dialer for SocksDialer {
    fn name(&self) -> &'static str {
        "socks-hub"
    }

    async fn dial(&self, host: &str, port: u16) -> Result<DialedStream, LinkError> {
        let addresses = resolve_dial_target(host, port).await?;
        let mut last_error = None;
        let last = addresses.len().saturating_sub(1);
        for (index, address) in addresses.into_iter().enumerate() {
            let mut stream = UnixStream::connect(&self.path).await.map_err(|error| {
                LinkError::Transport(format!(
                    "wireguard hub {} is not reachable: {error}",
                    self.path.display()
                ))
            })?;
            let token = self.token.as_ref().map(HubClientToken::as_bytes);
            // The hub dials `address` inside its tunnel before it answers the CONNECT, so the
            // answer is bounded like a direct TCP connect to that address.
            match bounded_unless_last(
                index == last,
                socks::client_connect(&mut stream, address, token),
            )
            .await
            {
                Ok(Ok(())) => return Ok(Box::new(stream)),
                Ok(Err(socks::SocksError::Reply(code))) => {
                    last_error = Some(match socks::hub_reply_reason(code) {
                        Some(reason) => format!(
                            "{}: {reason} (CONNECT to {address})",
                            socks::SocksError::Reply(code)
                        ),
                        None => socks::SocksError::Reply(code).to_string(),
                    });
                }
                Ok(Err(error)) => last_error = Some(error.to_string()),
                Err(_) => {
                    last_error = Some(format!(
                        "CONNECT to {address} was not answered within {} s",
                        PER_ADDRESS_CONNECT_TIMEOUT.as_secs()
                    ));
                }
            }
        }
        Err(LinkError::Transport(match last_error {
            Some(error) => format!("wireguard hub {}: {error}", self.path.display()),
            None => format!("wireguard hub {}: no addresses for {host}", self.path.display()),
        }))
    }
}

/// An in-process WireGuard tunnel that rejects addresses outside its routes.
#[cfg(feature = "wireguard-transport")]
pub struct WireGuardDialer {
    net: Arc<cmux_wg::WgNet>,
}

#[cfg(feature = "wireguard-transport")]
impl WireGuardDialer {
    /// Every address must be inside `net`'s configured routes.
    pub fn new(net: Arc<cmux_wg::WgNet>) -> Self {
        Self { net }
    }

    pub fn net(&self) -> &Arc<cmux_wg::WgNet> {
        &self.net
    }
}

#[cfg(feature = "wireguard-transport")]
impl fmt::Debug for WireGuardDialer {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("WireGuardDialer").field("routes", &self.net.routes()).finish()
    }
}

#[cfg(feature = "wireguard-transport")]
#[async_trait]
impl Dialer for WireGuardDialer {
    fn name(&self) -> &'static str {
        "wireguard"
    }

    async fn dial(&self, host: &str, port: u16) -> Result<DialedStream, LinkError> {
        let addresses = resolve_dial_target(host, port).await?;
        let address = addresses
            .into_iter()
            .find(|address| self.net.routes_contain(address.ip()))
            .ok_or_else(|| {
            LinkError::Transport(format!(
                "{host}:{port} is outside the configured WireGuard routes"
            ))
        })?;
        let stream = self.net.connect(address).await.map_err(|error| {
            LinkError::Transport(format!("wireguard connect {address}: {error}"))
        })?;
        Ok(Box::new(stream))
    }
}

#[cfg(test)]
#[path = "dial_tests.rs"]
mod tests;
