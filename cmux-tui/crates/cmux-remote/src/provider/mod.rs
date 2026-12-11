//! Carrier-neutral connection establishment.
//!
//! Providers only produce ordered, bounded binary links. Device identity,
//! encryption, authorization, replay, and application services remain above
//! this boundary, so a relay or a TLS terminator is never an authority.

mod dial;
pub mod hedge;
#[cfg(feature = "iroh-transport")]
mod iroh;
mod iroh_config;
#[cfg(unix)]
mod machine_pipe;
#[cfg(unix)]
pub mod overlay;
mod proxied;
mod relay;
#[cfg(unix)]
pub(crate) mod socks;
mod ssh;
mod stream;
pub mod tailnet;
#[cfg(unix)]
mod unix;
mod websocket;

use std::collections::BTreeMap;
use std::fmt;
use std::sync::Arc;

use async_trait::async_trait;
use cmux_remote_protocol::{Lane, LanePolicy, SessionId};
use url::Url;

use crate::crypto::AuthKind;
use crate::link::{FrameLink, LinkError};
use crate::observability::TransportSnapshot;

#[cfg(unix)]
pub use dial::SocksDialer;
#[cfg(feature = "wireguard-transport")]
pub use dial::WireGuardDialer;
pub use dial::{
    DialedIo, DialedStream, Dialer, HubClientToken, OsTcpDialer, PER_ADDRESS_CONNECT_TIMEOUT,
    TailnetDialer, resolve_dial_target,
};
#[cfg(feature = "iroh-transport")]
pub use iroh::{
    IrohListener, IrohProvider, IrohProviderConfig, IrohRoute, load_or_create_iroh_secret,
};
pub use iroh_config::{
    CMUX_IROH_ALPN, IrohPathMode, ROUTING_DIRECT_ADDRS, ROUTING_NODE_ID, ROUTING_RELAY_URL,
};
#[cfg(unix)]
pub use machine_pipe::{
    MACHINE_PIPE_METHOD, MachinePipeDialer, TERMINAL_REFUSALS, machine_pipe_reply,
    machine_pipe_request,
};
pub use relay::{
    BoundCredential, EARLY_CONNECT_NOT_INLINE, RegistrationState, RelayClientConfig,
    RelayCredentialSource, RelayDaemonConfig, RelayDaemonRegistration, RelayIncoming,
    RelayProvider, RelayTls, announce_registrations_pausing, register_relay_daemon,
    register_relay_daemon_with_credentials, register_relay_daemon_with_tls,
    spawn_relay_daemon_registration,
};
pub use ssh::{
    REMOTE_LINK_MUX_SOCKET_CAPABILITY, REMOTE_LINK_STRICT_FLAGS_CAPABILITY, SSH_STDERR_MARK,
    SshProvider, SshProviderConfig, one_line, ssh_stderr_of,
};
pub use stream::LengthDelimitedLink;
pub use tailnet::{
    LocalApiTailnetHints, NoTailnetHints, PeerPath, TailnetCarrierMode, TailnetHints,
    add_candidates, hints_for_mode,
};
#[cfg(unix)]
pub use unix::UnixProvider;
pub(crate) use websocket::DisplaySeconds;
pub use websocket::{
    AxumWebSocketLink, DIRECT_DIAL_TIMEOUT, DirectWebSocketProvider, TungsteniteWebSocketLink,
    connect_websocket, connect_websocket_via, connect_websocket_within,
};

/// Non-authoritative facts learned from the carrier.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CarrierEvidence {
    None,
    LocalPeer { uid: Option<u32>, pid: Option<u32> },
    Ssh { destination: String },
    Tls { server_name: String },
    Relay { provider: String },
    Iroh { endpoint_id: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ProviderCapabilities {
    /// The provider can establish independent links without head-of-line
    /// blocking between them.
    pub parallel_links: bool,
    /// The provider can reconnect a lane without replacing every other lane.
    pub independent_reconnect: bool,
    /// The carrier may migrate between network paths while a link is alive.
    pub path_migration: bool,
    /// The carrier itself supplies confidentiality. Noise still runs above it.
    pub carrier_encryption: bool,
}

impl ProviderCapabilities {
    pub const STREAM: Self = Self {
        parallel_links: false,
        independent_reconnect: false,
        path_migration: false,
        carrier_encryption: false,
    };

    pub const WEBSOCKET: Self = Self {
        parallel_links: true,
        independent_reconnect: true,
        path_migration: false,
        carrier_encryption: false,
    };

    pub const MULTI_STREAM: Self = Self {
        parallel_links: true,
        independent_reconnect: true,
        path_migration: false,
        carrier_encryption: true,
    };
}

/// Routing hint (local, never sent) marking a dial as a warm standby: a provider whose groups
/// share per-peer path state (iroh keeps one selected path per peer per endpoint) dials it on a
/// socket apart from the one carrying the peer's live link, so a path that dies under the link
/// is not the standby's too. Value `1`; providers without shared state ignore it.
pub const ROUTING_STANDBY: &str = "cmux_standby";

/// Routing hint (local, never sent) asking an SSH connect to fold the binary's probe into its
/// first link: one remote exec runs `remote-probe --json`, checks the capabilities this link
/// needs, then becomes `remote-link` (a relink after a daemon restart or update, which skips the
/// separate bootstrap). Value `1`; other providers ignore it.
pub const ROUTING_SSH_PROBE_LINK: &str = "cmux_ssh_probe_link";

/// Routing hint (local, never sent) asking a first SSH connect to fold its bootstrap's probe
/// into its first link, as [`ROUTING_SSH_PROBE_LINK`] does, checked with the bootstrap's own
/// install rule: the value is that [`crate::ssh_bootstrap::InstalledRule`] as JSON. A probe line
/// the rule takes as installed becomes the link; any other answer ends the open and the group
/// says so ([`LinkGroup::folded_probe_wants_bootstrap`]): the caller runs its bootstrap (which
/// may install) and connects again, as it always did. Other providers ignore it.
pub const ROUTING_SSH_PROBE_INSTALLED: &str = "cmux_ssh_probe_installed";

#[derive(Clone, PartialEq, Eq)]
pub struct ConnectRequest {
    pub endpoint: Url,
    pub session: SessionId,
    pub lane_policy: LanePolicy,
    /// Provider-specific, non-secret routing hints. Authentication material
    /// belongs to the Noise handshake, never this map.
    pub routing: BTreeMap<String, String>,
}

#[cfg(test)]
impl ConnectRequest {
    /// A single-lane request to `endpoint` with no routing hints, for tests: a field
    /// added here then breaks no test literal in another file.
    pub(crate) fn for_test(endpoint: Url) -> Self {
        Self {
            endpoint,
            session: SessionId::ZERO,
            lane_policy: LanePolicy::Single,
            routing: BTreeMap::new(),
        }
    }
}

impl fmt::Debug for ConnectRequest {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let routing_keys = self.routing.keys().map(String::as_str).collect::<Vec<_>>();
        formatter
            .debug_struct("ConnectRequest")
            .field("endpoint", &sanitized_route(&self.endpoint))
            .field("session", &self.session)
            .field("lane_policy", &self.lane_policy)
            .field("routing_keys", &routing_keys)
            .finish()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LinkRequest {
    pub lane: Lane,
    pub generation: u64,
}

/// Client authentication modes a locally configured transport provider accepts.
///
/// Device authentication includes enrolled devices and invitation enrollment.
/// Carrier authentication is restricted to transports whose local endpoint
/// verifies the peer independently, currently Unix sockets and SSH. A carrier
/// grant proves itself (a signed token bound to the client's Noise key), so
/// every transport may carry one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SupportedClientAuthModes {
    DeviceOnly,
    DeviceOrCarrier,
}

impl SupportedClientAuthModes {
    pub fn supports(self, auth: AuthKind) -> bool {
        // Keep both enums exhaustive so new modes require an explicit trust-boundary decision.
        match (self, auth) {
            (Self::DeviceOnly, AuthKind::Enrolled | AuthKind::Invitation | AuthKind::Grant) => true,
            (Self::DeviceOnly, AuthKind::Carrier) => false,
            (
                Self::DeviceOrCarrier,
                AuthKind::Enrolled | AuthKind::Invitation | AuthKind::Carrier | AuthKind::Grant,
            ) => true,
        }
    }
}

/// One logical connection to a daemon. A group can open one carrier link for
/// every lane, or map all lanes to the same carrier when policy/capability
/// requires it.
#[async_trait]
pub trait LinkGroup: Send + Sync {
    fn description(&self) -> &str;
    fn capabilities(&self) -> ProviderCapabilities;
    fn evidence(&self) -> &CarrierEvidence;
    async fn transport_snapshot(&self) -> TransportSnapshot {
        TransportSnapshot::unknown()
    }
    async fn open(&self, request: LinkRequest) -> Result<Box<dyn FrameLink>, ProviderError>;
    async fn close(&self) -> Result<(), ProviderError>;
    /// Whether the group is known to be closed, read from local state with no round trip (a
    /// held QUIC connection the far end or an idle timeout closed). `false` for a group that
    /// cannot tell, such as one that opens its socket with each link.
    fn is_closed(&self) -> bool {
        false
    }
    /// Asks the far end to keep this group open while it carries nothing, for a standby: the lease
    /// granted, or None where the provider or the far end has no hold (the standby is redialed).
    async fn hold(&self) -> Option<std::time::Duration> {
        None
    }

    /// Resolves when the group closes (never, for a group that cannot tell): a warm standby
    /// held unused re-arms when it goes, instead of being found dead when it is needed.
    async fn wait_closed(&self) {
        std::future::pending::<()>().await;
    }
    /// Drops the carrier of a link that just failed, keeping the group: its next `open` dials
    /// fresh instead of opening a stream on a connection that waits out its idle timeout on a
    /// dead path. A no-op for a group that opens its socket with each link.
    fn abandon(&self) {}
    /// The far end answered this group's newest link and ended it before the link carried a
    /// frame (an ssh run whose remote command exited: the host's daemon was not taking links
    /// yet, a restart or an update). The path works, so a redial tries again within moments
    /// instead of waiting for its next wave. Read once: the read clears it. `false` for a group
    /// that cannot tell.
    fn answered_without_link(&self) -> bool {
        false
    }
    /// A first connect's folded probe ([`ROUTING_SSH_PROBE_INSTALLED`]) did not find the build
    /// its rule takes as installed, so its open ended: the caller runs its bootstrap and
    /// connects again. `false` for a group that folds no such probe.
    fn folded_probe_wants_bootstrap(&self) -> bool {
        false
    }
}

/// Returns an endpoint label safe for diagnostics and user-facing status.
///
/// The original URL remains available to the provider for dialing, while the
/// label omits userinfo and capability-bearing URL components.
pub fn sanitized_route(endpoint: &Url) -> String {
    let mut route = endpoint.clone();
    let _ = route.set_username("");
    let _ = route.set_password(None);
    // Network route paths can themselves be bearer capabilities. Diagnostics
    // need only the selected scheme and authority, never an application path.
    route.set_path("");
    route.set_query(None);
    route.set_fragment(None);
    route.to_string()
}

/// Returns a safe diagnostic label for a serialized route.
///
/// Invalid route strings are intentionally not echoed because parse failures
/// can otherwise expose an entire credential-bearing input.
pub fn sanitized_route_text(route: &str) -> String {
    Url::parse(route)
        .map(|endpoint| sanitized_route(&endpoint))
        .unwrap_or_else(|_| "<invalid route>".into())
}

#[async_trait]
pub trait TransportProvider: Send + Sync {
    fn name(&self) -> &'static str;
    fn schemes(&self) -> &'static [&'static str];
    fn supported_client_auth(&self) -> SupportedClientAuthModes;
    async fn connect(&self, request: ConnectRequest) -> Result<Arc<dyn LinkGroup>, ProviderError>;
}

#[derive(Clone, Default)]
pub struct ProviderRegistry {
    providers: Vec<Arc<dyn TransportProvider>>,
}

impl fmt::Debug for ProviderRegistry {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let providers = self
            .providers
            .iter()
            .map(|provider| (provider.name(), provider.schemes(), provider.supported_client_auth()))
            .collect::<Vec<_>>();
        formatter.debug_struct("ProviderRegistry").field("providers", &providers).finish()
    }
}

impl ProviderRegistry {
    pub fn register(&mut self, provider: Arc<dyn TransportProvider>) -> Result<(), ProviderError> {
        for scheme in provider.schemes() {
            if self.providers.iter().any(|current| current.schemes().contains(scheme)) {
                return Err(ProviderError::Configuration(format!(
                    "transport scheme {scheme:?} is already registered"
                )));
            }
        }
        self.providers.push(provider);
        Ok(())
    }

    pub fn supported_client_auth(
        &self,
        scheme: &str,
    ) -> Result<SupportedClientAuthModes, ProviderError> {
        Ok(self.provider(scheme)?.supported_client_auth())
    }

    pub async fn connect(
        &self,
        request: ConnectRequest,
        auth: AuthKind,
    ) -> Result<Arc<dyn LinkGroup>, ProviderError> {
        let scheme = request.endpoint.scheme().to_owned();
        let provider = self.provider(&scheme)?;
        if !provider.supported_client_auth().supports(auth) {
            return Err(ProviderError::UnsupportedClientAuth { scheme, auth });
        }
        provider.connect(request).await
    }

    fn provider(&self, scheme: &str) -> Result<&Arc<dyn TransportProvider>, ProviderError> {
        self.providers
            .iter()
            .find(|provider| provider.schemes().contains(&scheme))
            .ok_or_else(|| ProviderError::UnsupportedScheme(scheme.into()))
    }
}

/// Resolve logical lanes onto physical links. `Auto` protects keystrokes from
/// bulk traffic while avoiding four handshakes on carriers that cannot benefit.
pub fn lane_bindings(policy: LanePolicy, capabilities: ProviderCapabilities) -> Vec<Vec<Lane>> {
    if policy == LanePolicy::Single || !capabilities.parallel_links {
        return vec![Lane::ALL.to_vec()];
    }
    if policy == LanePolicy::Isolated {
        let mut lanes = Lane::ALL;
        lanes.sort_by_key(|lane| lane.priority());
        return lanes.into_iter().map(|lane| vec![lane]).collect();
    }
    vec![vec![Lane::Interactive], vec![Lane::Control], vec![Lane::Tunnel, Lane::Bulk]]
}

#[derive(Debug)]
pub enum ProviderError {
    UnsupportedScheme(String),
    UnsupportedClientAuth {
        scheme: String,
        auth: AuthKind,
    },
    Configuration(String),
    Link(LinkError),
    Transport(String),
    /// The relay is full or rate limiting: it answered the WebSocket upgrade 503 or 429. A
    /// recoverable wait, never a failure; `retry_after` is the relay's `Retry-After`, when it
    /// sent one. A caller waits it out (with jitter) and tries another relay meanwhile.
    RelayBusy {
        status: u16,
        retry_after: Option<std::time::Duration>,
    },
}

impl ProviderError {
    /// Distinguishes a live route whose daemon port is not listening from a
    /// provider shutdown. Callers can use the supported daemon recovery path
    /// without treating a refused port as VM destruction.
    pub fn is_connection_refused(&self) -> bool {
        matches!(self, Self::Link(LinkError::Transport(message)) if message.to_ascii_lowercase().contains("connection refused"))
    }

    /// Whether a provider failed because its current carrier path disappeared
    /// or could not be established. Configuration, authentication, and
    /// protocol failures remain terminal.
    ///
    /// A far refusal ([`LinkError::Refused`]) counts as retryable here, as it did before it had
    /// a type: an established link keeps redialing through one (a far daemon restarting answers
    /// `service.off` for a moment). Only a first connect ends on it, by asking [`Self::refusal`]
    /// first.
    pub fn is_retryable_carrier_failure(&self) -> bool {
        matches!(
            self,
            Self::Link(LinkError::Closed | LinkError::Transport(_) | LinkError::Refused(_))
                | Self::RelayBusy { .. }
        )
    }

    /// The far side's refusal, when it refused the route for good ([`LinkError::Refused`]).
    pub fn refusal(&self) -> Option<&crate::link::Refusal> {
        match self {
            Self::Link(error) => error.refusal(),
            _ => None,
        }
    }
}

impl fmt::Display for ProviderError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnsupportedScheme(scheme) => {
                write!(formatter, "no transport provider handles scheme {scheme:?}")
            }
            Self::UnsupportedClientAuth { scheme, auth } => {
                let auth = match auth {
                    AuthKind::Enrolled => "enrolled-device",
                    AuthKind::Invitation => "invitation",
                    AuthKind::Carrier => "carrier",
                    AuthKind::Grant => "carrier-grant",
                };
                write!(
                    formatter,
                    "transport scheme {scheme:?} does not support {auth} client authentication"
                )
            }
            Self::Configuration(message) => {
                write!(formatter, "invalid transport configuration: {message}")
            }
            Self::Link(error) => error.fmt(formatter),
            Self::Transport(message) => write!(formatter, "transport provider failed: {message}"),
            Self::RelayBusy { status, retry_after: Some(wait) } => write!(
                formatter,
                "relay WebSocket connection failed: HTTP status {status}, relay busy, retry after {} s",
                wait.as_secs()
            ),
            Self::RelayBusy { status, retry_after: None } => write!(
                formatter,
                "relay WebSocket connection failed: HTTP status {status}, relay busy"
            ),
        }
    }
}

impl std::error::Error for ProviderError {}

impl From<LinkError> for ProviderError {
    fn from(error: LinkError) -> Self {
        Self::Link(error)
    }
}
