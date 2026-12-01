use std::collections::{HashMap, HashSet, VecDeque};
use std::ffi::OsString;
use std::fmt;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::process::Stdio;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use cmux_deadline::Deadline;
use cmux_remote_protocol::{
    CircuitId, LaneToken, MAX_RELAY_BATCH_BYTES, REMOTE_PROTOCOL_VERSION, RelayControl, RelayRole,
    RelayTicketClaims, VERSION_INCOMPATIBLE,
};
use futures_util::stream::{SplitSink, SplitStream};
use futures_util::{Sink, SinkExt, StreamExt};
use http::StatusCode;
use http::header::{AUTHORIZATION, HeaderValue};
use tokio::io::AsyncReadExt;
use tokio::net::TcpStream;
use tokio::process::Command;
use tokio::sync::{Mutex, mpsc, oneshot, watch};
use tokio::task::{Id, JoinSet};
use tokio::time::Instant;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::error::UrlError;
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;
use tokio_tungstenite::tungstenite::{Error as WebSocketError, Message};
use tokio_tungstenite::{Connector, MaybeTlsStream, WebSocketStream, client_async_tls_with_config};
use url::Url;
use zeroize::{Zeroize, Zeroizing};

use crate::daemon::{InboundLink, NetworkPeer, RemoteDaemon};

#[path = "relay_batch.rs"]
mod batch;
use batch::{
    decode_relay_batch, encode_relay_batch, ensure_relay_frame_size, relay_batch_encoded_len,
};
#[path = "relay_carrier.rs"]
mod carrier;
#[path = "relay_credential_read.rs"]
mod credential_read;
#[path = "relay_errors.rs"]
mod errors;
#[path = "relay_liveness.rs"]
mod liveness;
use credential_read::*;
use errors::*;
use liveness::retry_after_of;

/// Stderr tail ([`CREDENTIAL_COMMAND_STDERR_TAIL_BYTES`]), read live
/// so a full pipe can't stall; drop aborts.
struct StderrTail {
    tail: Arc<std::sync::Mutex<VecDeque<u8>>>,
    task: Option<tokio::task::JoinHandle<()>>,
}

impl StderrTail {
    fn spawn(stderr: Option<tokio::process::ChildStderr>) -> Self {
        let tail = Arc::new(std::sync::Mutex::new(VecDeque::new()));
        let task = stderr.map(|mut stderr| {
            let tail = tail.clone();
            tokio::spawn(async move {
                let mut chunk = [0_u8; 512];
                while let Ok(read) = stderr.read(&mut chunk).await {
                    if read == 0 {
                        break;
                    }
                    let mut tail = tail.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
                    tail.extend(chunk.get(..read).unwrap_or_default());
                    let excess = tail.len().saturating_sub(CREDENTIAL_COMMAND_STDERR_TAIL_BYTES);
                    tail.drain(..excess);
                }
            })
        });
        Self { tail, task }
    }

    /// `; stderr: …` via [`stderr_summary`], or empty. Briefly drains first.
    async fn describe(&mut self) -> String {
        if let Some(task) = &mut self.task
            && tokio::time::timeout(Duration::from_millis(100), task).await.is_ok()
        {
            // A finished handle must not be polled again.
            self.task = None;
        }
        let bytes: Vec<u8> = {
            let tail = self.tail.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            tail.iter().copied().collect()
        };
        stderr_summary(&bytes)
    }
}

impl Drop for StderrTail {
    fn drop(&mut self) {
        if let Some(task) = self.task.take() {
            task.abort();
        }
    }
}
#[path = "relay_dial_standby.rs"]
mod dial_standby;
#[path = "relay_registration_loop.rs"]
mod registration_loop;
#[path = "relay_registration_state.rs"]
mod registration_state;
#[path = "relay_standby.rs"]
mod standby;
use crate::link::{FrameLink, LinkError};
use crate::observability::{TransportPathKind, TransportPathSnapshot, TransportSnapshot};
use crate::provider::{
    CarrierEvidence, ConnectRequest, LinkGroup, LinkRequest, ProviderCapabilities, ProviderError,
    SupportedClientAuthModes, TransportProvider, sanitized_route,
};
use liveness::{
    CHECK_INTERVAL, CLOCK_JUMP, Check, ClockWatch, Ended, Liveness, Retry, random_unit,
};
use registration_loop::*;
pub use registration_state::RegistrationState;
#[cfg(test)]
pub(crate) use registration_state::test_wall;
use registration_state::wall_now;
pub use standby::EARLY_CONNECT_NOT_INLINE;

type RelaySocket = WebSocketStream<MaybeTlsStream<TcpStream>>;
type RelayCircuitSink = SplitSink<RelaySocket, Message>;
type RelayCircuitStream = SplitStream<RelaySocket>;

const MAX_RELAY_CREDENTIAL_BYTES: usize = 4 * 1024;
const MAX_RELAY_CONTROL_MESSAGE_BYTES: usize = 16 * 1024;
/// Bound on opening a relay WebSocket (TCP, TLS, upgrade; normally <1 s).
/// A socket dying mid-open (Cloud machine just restored) held a daemon's
/// registration silently forever; dials parked till restart (65 s cold
/// start). Then: retryable transport error.
pub(crate) const RELAY_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// The bound on one callback credential fetch ([`RelayCredentialSource::callback`]). A
/// callback asks a platform for a ticket (the hub carrier's `POST /v1/mesh/carrier`, itself
/// bounded at 30 s); one that never answers (a mint that stalls) would hold a registration in
/// `Registering` forever. Past this the fetch fails as a credential source failure, which the
/// registration reports as [`RegistrationState::CredentialUnavailable`] and retries.
pub const CREDENTIAL_CALLBACK_TIMEOUT: Duration = Duration::from_secs(35);
/// [`RelayCredentialSource::daemon_command`] timeout: `cmux host cloud
/// carrier-ticket` waits 30 s for the Cloud agent, plus 5 s to start/exit.
pub const DAEMON_TICKET_COMMAND_TIMEOUT: Duration = Duration::from_secs(35);
/// A client's relay ticket command's timeout ([`RelayCredentialSource::command`]).
/// It was 10 s, a fixed ceiling on the command: one that asks a service for
/// its ticket, as a daemon's does, answers slower on a busy machine, and one
/// killed at 10 s is asked again from scratch, so a slow answer never came.
/// The same bound as a daemon's: a slow answer is used, a hung command still
/// ends.
const DEFAULT_CREDENTIAL_COMMAND_TIMEOUT: Duration = DAEMON_TICKET_COMMAND_TIMEOUT;
/// How much of a failed credential command's stderr its error keeps: the
/// last bytes, where the reason usually is.
const CREDENTIAL_COMMAND_STDERR_TAIL_BYTES: usize = 2 * 1024;
/// Every credential source error starts with this.
const CREDENTIAL_SOURCE_ERROR_PREFIX: &str = "relay credential source ";
const RELAY_BATCH_MAGIC: [u8; 4] = *b"CMXB";
const RELAY_BATCH_VERSION: u8 = 1;
const RELAY_BATCH_HEADER_BYTES: usize = 8;
const RELAY_BATCH_ENTRY_HEADER_BYTES: usize = 4;
const MAX_RELAY_BATCH_FRAMES: usize = 32;
const RELAY_BATCH_QUEUE_FRAMES: usize = 128;
// Linger to fill a batch only after this many back-to-back sends, each
// within RELAY_BURST_LINGER of the last finishing. Floods get there in
// microseconds; typing, echoes and acks don't, so they skip the timer.
const RELAY_BURST_SENDS: usize = 4;
const RELAY_BURST_LINGER: Duration = Duration::from_millis(1);
const MAX_RELAY_INCOMING_TASKS: usize = 64;

type CredentialFuture = Pin<Box<dyn Future<Output = Result<String, ()>> + Send + 'static>>;
type CredentialCallback = dyn Fn() -> CredentialFuture + Send + Sync + 'static;
type BoundCredentialFuture =
    Pin<Box<dyn Future<Output = Result<BoundCredential, ()>> + Send + 'static>>;
type BoundCredentialCallback = dyn Fn() -> BoundCredentialFuture + Send + Sync + 'static;

/// Ticket plus its CarrierGrant; the relay admits a grant-naming
/// ticket only with it (cmuxterm-hq#19075).
pub struct BoundCredential {
    pub ticket: Zeroizing<String>,
    pub grant: Option<Zeroizing<String>>,
}

/// Short-lived relay credentials, fetched before every authentication.
/// Clones share callback state; nothing is cached.
#[derive(Clone)]
pub struct RelayCredentialSource {
    inner: Arc<RelayCredentialSourceInner>,
}

enum RelayCredentialSourceInner {
    Static(RelayCredential),
    File(PathBuf),
    Command(CommandCredentialSource),
    Callback(Arc<CredentialCallback>),
    BoundCallback(Arc<BoundCredentialCallback>),
}

struct CommandCredentialSource {
    program: OsString,
    args: Vec<OsString>,
    timeout: Duration,
}

#[derive(Clone)]
struct RelayCredential(Zeroizing<String>);

impl RelayCredentialSource {
    /// One fixed credential (legacy `ticket` config).
    pub fn static_ticket(ticket: impl Into<String>) -> Result<Self, ProviderError> {
        let credential = RelayCredential::parse(ticket.into())?;
        Ok(Self { inner: Arc::new(RelayCredentialSourceInner::Static(credential)) })
    }

    /// Reread a UTF-8 file per auth; surrounding whitespace is trimmed.
    pub fn file(path: impl Into<PathBuf>) -> Self {
        Self { inner: Arc::new(RelayCredentialSourceInner::File(path.into())) }
    }

    /// Run argv (no shell) per auth; stdout is the credential, never in an
    /// error. Failures carry exit status and [`stderr_summary`]: byte length
    /// and error codes, never free text.
    pub fn command<I, S>(program: impl Into<OsString>, args: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<OsString>,
    {
        Self::command_with_timeout(program, args, DEFAULT_CREDENTIAL_COMMAND_TIMEOUT)
    }

    /// `command` with [`DAEMON_TICKET_COMMAND_TIMEOUT`].
    pub fn daemon_command<I, S>(program: impl Into<OsString>, args: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<OsString>,
    {
        Self::command_with_timeout(program, args, DAEMON_TICKET_COMMAND_TIMEOUT)
    }

    pub fn command_with_timeout<I, S>(
        program: impl Into<OsString>,
        args: I,
        timeout: Duration,
    ) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<OsString>,
    {
        Self {
            inner: Arc::new(RelayCredentialSourceInner::Command(CommandCredentialSource {
                program: program.into(),
                args: args.into_iter().map(Into::into).collect(),
                timeout,
            })),
        }
    }

    /// Await a broker callback per auth; its error details are dropped so
    /// secrets can't leak.
    pub fn callback<F, Fut, E>(callback: F) -> Self
    where
        F: Fn() -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<String, E>> + Send + 'static,
        E: Send + 'static,
    {
        let callback = Arc::new(move || {
            let future = callback();
            Box::pin(async move { future.await.map_err(|_| ()) }) as CredentialFuture
        });
        Self { inner: Arc::new(RelayCredentialSourceInner::Callback(callback)) }
    }

    /// A callback also returning the CarrierGrant each client Connect
    /// presents; other uses take the ticket alone.
    pub fn bound_callback<F, Fut, E>(callback: F) -> Self
    where
        F: Fn() -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<BoundCredential, E>> + Send + 'static,
        E: Send + 'static,
    {
        let callback = Arc::new(move || {
            let future = callback();
            Box::pin(async move { future.await.map_err(|_| ()) }) as BoundCredentialFuture
        });
        Self { inner: Arc::new(RelayCredentialSourceInner::BoundCallback(callback)) }
    }

    /// Fetches may change: only then does a registration pre-renew.
    fn renews(&self) -> bool {
        !matches!(&*self.inner, RelayCredentialSourceInner::Static(_))
    }

    async fn fetch(&self) -> Result<RelayCredential, ProviderError> {
        self.fetch_with_grant().await.map(|(credential, _)| credential)
    }

    /// Plus a [`Self::bound_callback`]'s grant.
    async fn fetch_with_grant(
        &self,
    ) -> Result<(RelayCredential, Option<Zeroizing<String>>), ProviderError> {
        let mut grant = None;
        let value = match &*self.inner {
            RelayCredentialSourceInner::Static(credential) => {
                return Ok((credential.clone(), None));
            }
            RelayCredentialSourceInner::File(path) => read_credential_file(path).await?,
            RelayCredentialSourceInner::Command(command) => {
                read_credential_command(command).await?
            }
            RelayCredentialSourceInner::Callback(callback) => {
                let deadline = Deadline::<Instant>::after(CREDENTIAL_CALLBACK_TIMEOUT);
                let answer = tokio::time::timeout_at(deadline.end(), callback())
                    .await
                    .map_err(|_| credential_source_error("callback timed out"))?;
                Zeroizing::new(answer.map_err(|()| credential_source_error("callback failed"))?)
            }
            RelayCredentialSourceInner::BoundCallback(callback) => {
                let deadline = Deadline::<Instant>::after(CREDENTIAL_CALLBACK_TIMEOUT);
                let answer = tokio::time::timeout_at(deadline.end(), callback())
                    .await
                    .map_err(|_| credential_source_error("callback timed out"))?
                    .map_err(|()| credential_source_error("callback failed"))?;
                grant = answer.grant;
                answer.ticket
            }
        };
        let credential = RelayCredential::parse_secret(value)
            .map_err(|_| credential_source_error("returned invalid data"))?;
        Ok((credential, grant))
    }
}

impl fmt::Debug for RelayCredentialSource {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let kind = match &*self.inner {
            RelayCredentialSourceInner::Static(_) => "static",
            RelayCredentialSourceInner::File(_) => "file",
            RelayCredentialSourceInner::Command(_) => "command",
            RelayCredentialSourceInner::Callback(_) => "callback",
            RelayCredentialSourceInner::BoundCallback(_) => "bound callback",
        };
        formatter.debug_struct("RelayCredentialSource").field("kind", &kind).finish()
    }
}

impl RelayCredential {
    fn parse(value: String) -> Result<Self, ProviderError> {
        Self::parse_secret(Zeroizing::new(value))
    }

    fn parse_secret(value: Zeroizing<String>) -> Result<Self, ProviderError> {
        let trimmed = value.trim();
        if value.len() > MAX_RELAY_CREDENTIAL_BYTES
            || trimmed.is_empty()
            || !trimmed.bytes().all(|byte| (0x21..=0x7e).contains(&byte))
        {
            return Err(ProviderError::Configuration(
                "relay credential must be 1-4096 visible ASCII bytes".into(),
            ));
        }
        Ok(Self(Zeroizing::new(trimmed.to_owned())))
    }

    fn expose(&self) -> &str {
        self.0.as_str()
    }

    /// Lifetime from a `v2.` ticket's public claims (renewal timing
    /// only); None if opaque.
    fn lifetime(&self) -> Option<Duration> {
        use base64::Engine as _;
        let mut parts = self.expose().split('.');
        let (Some("v2"), Some(claims), Some(_), None) =
            (parts.next(), parts.next(), parts.next(), parts.next())
        else {
            return None;
        };
        let claims = base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(claims).ok()?;
        let claims: RelayTicketClaims = serde_json::from_slice(&claims).ok()?;
        claims
            .has_valid_lifetime()
            .then(|| Duration::from_secs(claims.expires_at_unix - claims.issued_at_unix))
    }
}

impl fmt::Debug for RelayCredential {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("RelayCredential([REDACTED])")
    }
}

/// TLS trust and proxy for relay `wss`/`relay+do` connections.
/// Default: platform roots, `SSL_CERT_FILE`/`SSL_CERT_DIR`, and the
/// system proxy (`provider::proxied`: macOS PAC, else `https_proxy`).
/// [`RelayTls::with_root_certificates`]/[`RelayTls::with_proxy`]: no env.
#[derive(Clone, Default)]
pub struct RelayTls {
    client_config: Option<Arc<rustls::ClientConfig>>,
    proxy: cmux_proxy::ProxyConfig,
    /// The last connection's outer path, for the transport snapshot.
    outer: super::proxied::OuterPath,
}

impl RelayTls {
    /// Trust exactly these DER-encoded root certificates.
    pub fn with_root_certificates<I, C>(certificates: I) -> Result<Self, ProviderError>
    where
        I: IntoIterator<Item = C>,
        C: Into<Vec<u8>>,
    {
        let mut roots = rustls::RootCertStore::empty();
        for certificate in certificates {
            roots.add(rustls::pki_types::CertificateDer::from(certificate.into())).map_err(
                |error| ProviderError::Configuration(format!("invalid relay TLS root: {error}")),
            )?;
        }
        let config = rustls::ClientConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .map_err(|error| ProviderError::Configuration(format!("relay TLS: {error}")))?
        .with_root_certificates(roots)
        .with_no_client_auth();
        Ok(Self { client_config: Some(Arc::new(config)), ..Self::default() })
    }

    /// Use `proxy`, not the system's (`Fixed` proxies loopback too);
    /// records its own outer path.
    #[must_use]
    pub fn with_proxy(mut self, proxy: cmux_proxy::ProxyConfig) -> Self {
        self.proxy = proxy;
        self.outer = super::proxied::OuterPath::default();
        self
    }

    /// Last connection's (clones too) proxy and TLS inspection.
    pub fn outer_path(&self) -> Option<crate::observability::OuterPathSnapshot> {
        self.outer.snapshot()
    }

    pub(crate) fn connector(&self) -> Option<Connector> {
        // No roots of its own: the platform's, read once (`websocket::native_tls`).
        self.client_config.clone().map(Connector::Rustls).or_else(super::websocket::native_tls)
    }
}

impl fmt::Debug for RelayTls {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("RelayTls")
            .field("custom_roots", &self.client_config.is_some())
            .field("proxy", &self.proxy)
            .finish()
    }
}

#[derive(Clone)]
pub struct RelayClientConfig {
    pub slot: String,
    pub ticket: String,
    pub maximum_frame_bytes: usize,
    pub control_timeout: Duration,
}

impl RelayClientConfig {
    pub fn validate(&self) -> Result<(), ProviderError> {
        self.validate_common()?;
        RelayCredential::parse(self.ticket.clone()).map(|_| ())
    }

    fn validate_common(&self) -> Result<(), ProviderError> {
        validate_identifier("relay slot", &self.slot)?;
        if self.maximum_frame_bytes == 0 || self.control_timeout.is_zero() {
            return Err(ProviderError::Configuration(
                "relay frame limit and control timeout must be positive".into(),
            ));
        }
        Ok(())
    }
}

impl fmt::Debug for RelayClientConfig {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("RelayClientConfig")
            .field("slot", &"[REDACTED]")
            .field("ticket", &"[REDACTED]")
            .field("maximum_frame_bytes", &self.maximum_frame_bytes)
            .field("control_timeout", &self.control_timeout)
            .finish()
    }
}

#[derive(Clone)]
pub struct RelayProvider {
    config: RelayClientConfig,
    credentials: RelayCredentialSource,
    tls: RelayTls,
    /// Allocation deadline replacing `control_timeout` for parked Connects.
    allocation_deadline: Option<Instant>,
    /// Daemon join wait ([`RelayProvider::with_peer_join_wait`]).
    peer_join_wait: Option<Duration>,
    /// [`RelayProvider::with_early_connect`].
    early_connect: bool,
    /// Cap on the group's first lane's wait: the one a relay parks for an
    /// unregistered daemon, which a caller may abandon early.
    first_allocation_deadline: Option<Instant>,
}

impl RelayProvider {
    pub fn new(mut config: RelayClientConfig) -> Result<Self, ProviderError> {
        if let Err(error) = config.validate_common() {
            config.ticket.zeroize();
            return Err(error);
        }
        let credentials = RelayCredentialSource::static_ticket(std::mem::take(&mut config.ticket))?;
        Self::with_credentials(config, credentials)
    }

    pub fn with_credentials(
        mut config: RelayClientConfig,
        credentials: RelayCredentialSource,
    ) -> Result<Self, ProviderError> {
        config.ticket.zeroize();
        config.validate_common()?;
        Ok(Self {
            config,
            credentials,
            tls: RelayTls::default(),
            allocation_deadline: None,
            peer_join_wait: None,
            first_allocation_deadline: None,
            early_connect: standby::early_connect_wanted(),
        })
    }

    /// Generation 0 allocations wait until `deadline`, not `control_timeout`:
    /// a relay may park them until the daemon registers (`RelayControl::Parked`).
    /// Resumes keep `control_timeout`.
    pub fn with_allocation_deadline(mut self, deadline: Instant) -> Self {
        self.allocation_deadline = Some(deadline);
        self
    }

    /// Give the daemon `wait`, not `control_timeout`, to join an allocated
    /// circuit, then reallocate (new circuit, new `Incoming`). Joins take ~1 s.
    /// Generation 0 only; the socket connect keeps its bound.
    pub fn with_peer_join_wait(mut self, wait: Duration) -> Self {
        self.peer_join_wait = Some(wait);
        self
    }

    /// Link = socket after a first lane's inline Connect (Noise msg1 skips
    /// a round trip; first receive reads `Ready`). `Allocated` fails with
    /// [`EARLY_CONNECT_NOT_INLINE`]: redial off. `CMUX_RELAY_EARLY_CONNECT=1`.
    pub fn with_early_connect(mut self, on: bool) -> Self {
        self.early_connect = on;
        self
    }

    /// Cap a group's first allocation wait at `deadline`. Relays park only
    /// before the daemon registers, so lanes opened after one is allocated
    /// wait the full allocation deadline.
    pub fn with_first_allocation_deadline(mut self, deadline: Instant) -> Self {
        self.first_allocation_deadline = Some(deadline);
        self
    }

    /// Connect with this TLS trust instead of the platform's roots.
    pub fn with_tls(mut self, tls: RelayTls) -> Self {
        self.tls = tls;
        self
    }
}

impl fmt::Debug for RelayProvider {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("RelayProvider")
            .field("config", &self.config)
            .field("credentials", &self.credentials)
            .finish()
    }
}

#[async_trait]
impl TransportProvider for RelayProvider {
    fn name(&self) -> &'static str {
        "websocket-relay"
    }

    fn schemes(&self) -> &'static [&'static str] {
        &["relay+ws", "relay+wss", "relay+https", "relay+do"]
    }

    fn supported_client_auth(&self) -> SupportedClientAuthModes {
        SupportedClientAuthModes::DeviceOnly
    }

    async fn connect(&self, request: ConnectRequest) -> Result<Arc<dyn LinkGroup>, ProviderError> {
        let route = sanitized_route(&request.endpoint);
        let framing = RelayCircuitFraming::for_route(&route);
        let endpoint =
            relay_websocket_url(&request.endpoint, &self.config.slot, RelayRole::Client)?;
        // Inline circuit (relay_standby.rs): circuit's limit.
        let limit = framing.websocket_message_limit(self.config.maximum_frame_bytes);
        // Take and leave a standby socket (`relay_dial_standby.rs`).
        let standby = dial_standby::dial_standby_wanted();
        let taken = if standby { dial_standby::take(&endpoint, limit).await } else { None };
        let control = match taken {
            Some(control) => control,
            None => {
                connect_provider_control(&endpoint, &self.credentials, limit, &self.tls).await?
            }
        };
        if standby {
            dial_standby::prime(&endpoint, &self.credentials, limit, &self.tls);
        }
        Ok(Arc::new(RelayLinkGroup {
            description: route.clone(),
            evidence: CarrierEvidence::Relay {
                provider: endpoint.host_str().unwrap_or("relay").to_string(),
            },
            route,
            endpoint,
            framing,
            config: self.config.clone(),
            credentials: self.credentials.clone(),
            tls: self.tls.clone(),
            allocation_deadline: self.allocation_deadline,
            peer_join_wait: self.peer_join_wait,
            first_allocation_deadline: self.first_allocation_deadline,
            early_connect: self.early_connect,
            allocated: AtomicBool::new(false),
            control: Mutex::new(Some(control)),
            closed: AtomicBool::new(false),
        }))
    }
}

struct RelayLinkGroup {
    description: String,
    evidence: CarrierEvidence,
    route: String,
    endpoint: Url,
    framing: RelayCircuitFraming,
    config: RelayClientConfig,
    credentials: RelayCredentialSource,
    tls: RelayTls,
    allocation_deadline: Option<Instant>,
    peer_join_wait: Option<Duration>,
    first_allocation_deadline: Option<Instant>,
    early_connect: bool,
    /// Set: no lane waits the first allocation's cap.
    allocated: AtomicBool,
    // Allocation takes the socket; a cancel leaves it empty: no stale reply.
    control: Mutex<Option<RelaySocket>>,
    closed: AtomicBool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum RelayCircuitFraming {
    Single,
    Batch,
}

impl RelayCircuitFraming {
    fn for_route(route: &str) -> Self {
        if Url::parse(route).is_ok_and(|url| url.scheme() == "relay+do") {
            Self::Batch
        } else {
            Self::Single
        }
    }

    fn websocket_message_limit(self, logical_frame_limit: usize) -> usize {
        match self {
            Self::Single => logical_frame_limit.max(MAX_RELAY_CONTROL_MESSAGE_BYTES),
            Self::Batch => MAX_RELAY_BATCH_BYTES.max(MAX_RELAY_CONTROL_MESSAGE_BYTES),
        }
    }
}

struct RelayCircuitLink {
    description: String,
    maximum: usize,
    framing: RelayCircuitFraming,
    sender: RelayCircuitSender,
    receiver: Mutex<RelayCircuitReceiver>,
    terminal: watch::Sender<Option<LinkError>>,
    closed: AtomicBool,
    /// Who ended the circuit and why, from the relay's Close frame ([`FrameLink::closed_by`]).
    closed_by: std::sync::Mutex<Option<String>>,
}

enum RelayCircuitSender {
    Direct(Mutex<RelayCircuitSink>),
    Batched(mpsc::Sender<RelayCircuitCommand>),
}

struct RelayCircuitReceiver {
    stream: RelayCircuitStream,
    pending: VecDeque<Bytes>,
    /// Early Connect's lane/generation: its `Ready` is still to come.
    awaiting: Option<(LaneToken, u64)>,
}

enum RelayCircuitCommand {
    Frame(Bytes),
    Message(Message),
    Close(oneshot::Sender<Result<(), LinkError>>),
}

/// A relay circuit's Close frame in words: the relay's code and its reason (cmux-platform
/// `workers/cmux-remote-relay/src/slot.rs`: 1011 `circuit peer disconnected` when the far
/// machine's end dropped, `circuit pairing failed`, 1008 policy, 1013 overloaded), so a handshake
/// that ends on it names who ended it instead of a bare EOF. The reason is the relay's own short
/// line, cut to 120 characters of printable text.
pub(crate) fn relay_close_words(
    frame: Option<&tokio_tungstenite::tungstenite::protocol::CloseFrame>,
) -> String {
    let Some(frame) = frame else {
        return "the relay closed the circuit with no close code".into();
    };
    let reason: String = frame.reason.chars().filter(|c| !c.is_control()).take(120).collect();
    if reason.is_empty() {
        format!("the relay closed the circuit (close {})", u16::from(frame.code))
    } else {
        format!("the relay closed the circuit (close {}: {reason})", u16::from(frame.code))
    }
}

impl RelayCircuitLink {
    fn new_with_framing(
        description: impl Into<String>,
        maximum: usize,
        framing: RelayCircuitFraming,
        socket: RelaySocket,
    ) -> Self {
        let (sender, receiver) = socket.split();
        let (terminal, _) = watch::channel(None);
        let sender = match framing {
            RelayCircuitFraming::Single => RelayCircuitSender::Direct(Mutex::new(sender)),
            RelayCircuitFraming::Batch => {
                let (commands, receiver) = mpsc::channel(RELAY_BATCH_QUEUE_FRAMES);
                tokio::spawn(run_batched_relay_sender(sender, receiver, terminal.clone()));
                RelayCircuitSender::Batched(commands)
            }
        };
        Self {
            description: description.into(),
            maximum,
            framing,
            sender,
            receiver: Mutex::new(RelayCircuitReceiver {
                stream: receiver,
                pending: VecDeque::new(),
                awaiting: None,
            }),
            terminal,
            closed: AtomicBool::new(false),
            closed_by: std::sync::Mutex::new(None),
        }
    }

    /// First receive reads `lane`/`generation`'s `Ready` (fails on `Allocated`).
    fn awaiting_ready(mut self, lane: LaneToken, generation: u64) -> Self {
        self.receiver.get_mut().awaiting = Some((lane, generation));
        self
    }

    async fn send_control(&self, control: &RelayControl) -> Result<(), LinkError> {
        let encoded = serde_json::to_string(control)
            .map_err(|error| LinkError::Protocol(format!("invalid relay control: {error}")))?;
        self.send_message(RelayCircuitCommand::Message(Message::Text(encoded.into()))).await
    }

    async fn send_message(&self, command: RelayCircuitCommand) -> Result<(), LinkError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(LinkError::Closed);
        }
        if let Some(error) = self.terminal.borrow().clone() {
            return Err(error);
        }
        let result = match (&self.sender, command) {
            (RelayCircuitSender::Direct(sender), RelayCircuitCommand::Frame(frame)) => {
                sender.lock().await.send(Message::Binary(frame)).await.map_err(relay_link_error)
            }
            (RelayCircuitSender::Direct(sender), RelayCircuitCommand::Message(message)) => {
                sender.lock().await.send(message).await.map_err(relay_link_error)
            }
            (RelayCircuitSender::Direct(_), RelayCircuitCommand::Close(_)) => {
                unreachable!("direct relay close bypasses the command queue")
            }
            (RelayCircuitSender::Batched(sender), command) => sender
                .send(command)
                .await
                .map_err(|_| self.terminal.borrow().clone().unwrap_or(LinkError::Closed)),
        };
        if let Err(error) = &result {
            self.publish_terminal(error.clone());
        }
        result
    }

    fn publish_terminal(&self, error: LinkError) {
        if self.terminal.borrow().is_none() {
            self.terminal.send_replace(Some(error));
        }
    }

    fn terminal_receive_result(&self) -> Result<Option<Bytes>, LinkError> {
        match self.terminal.borrow().clone() {
            Some(LinkError::Closed) => Ok(None),
            Some(error) => Err(error),
            None => {
                Err(LinkError::Protocol("relay terminal notification had no terminal state".into()))
            }
        }
    }
}

fn relay_link_error(error: WebSocketError) -> LinkError {
    LinkError::Transport(error.to_string())
}

async fn run_batched_relay_sender<S>(
    mut socket: S,
    mut commands: mpsc::Receiver<RelayCircuitCommand>,
    terminal: watch::Sender<Option<LinkError>>,
) where
    S: Sink<Message, Error = WebSocketError> + Unpin,
{
    let mut deferred = None;
    let mut last_send_finished: Option<Instant> = None;
    let mut burst_sends = 0_usize;
    loop {
        let command = match deferred.take() {
            Some(command) => command,
            None => match commands.recv().await {
                Some(command) => command,
                None => {
                    let _ = socket.close().await;
                    return;
                }
            },
        };
        let back_to_back =
            last_send_finished.is_some_and(|finished| finished.elapsed() < RELAY_BURST_LINGER);
        burst_sends = if back_to_back { burst_sends.saturating_add(1) } else { 0 };
        let result = match command {
            RelayCircuitCommand::Frame(first) => {
                let mut frames = vec![first];
                // Interactive frames skip the timer: a yield gathers same-pass frames;
                // those queued meanwhile drain below. Floods linger to batch.
                if burst_sends < RELAY_BURST_SENDS {
                    tokio::task::yield_now().await;
                } else if commands.len() + 1 < MAX_RELAY_BATCH_FRAMES {
                    tokio::time::sleep(RELAY_BURST_LINGER).await;
                }
                while frames.len() < MAX_RELAY_BATCH_FRAMES {
                    let Ok(command) = commands.try_recv() else {
                        break;
                    };
                    match command {
                        RelayCircuitCommand::Frame(frame) => {
                            let fits = relay_batch_encoded_len(&frames)
                                .and_then(|bytes| {
                                    bytes
                                        .checked_add(RELAY_BATCH_ENTRY_HEADER_BYTES)?
                                        .checked_add(frame.len())
                                })
                                .is_some_and(|bytes| bytes <= MAX_RELAY_BATCH_BYTES);
                            if fits {
                                frames.push(frame);
                            } else {
                                deferred = Some(RelayCircuitCommand::Frame(frame));
                                break;
                            }
                        }
                        other => {
                            deferred = Some(other);
                            break;
                        }
                    }
                }
                match encode_relay_batch(&frames) {
                    Ok(batch) => {
                        socket.send(Message::Binary(batch)).await.map_err(relay_link_error)
                    }
                    Err(error) => Err(error),
                }
            }
            RelayCircuitCommand::Message(message) => {
                socket.send(message).await.map_err(relay_link_error)
            }
            RelayCircuitCommand::Close(completion) => {
                let result = socket.close().await.map_err(relay_link_error);
                let _ = completion.send(result.clone());
                if let Err(error) = result {
                    terminal.send_replace(Some(error));
                } else {
                    terminal.send_replace(Some(LinkError::Closed));
                }
                return;
            }
        };
        if let Err(error) = result {
            terminal.send_replace(Some(error));
            return;
        }
        last_send_finished = Some(Instant::now());
    }
}

impl fmt::Debug for RelayCircuitLink {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("RelayCircuitLink")
            .field("description", &self.description)
            .field("maximum", &self.maximum)
            .field("framing", &self.framing)
            .finish_non_exhaustive()
    }
}

#[async_trait]
impl FrameLink for RelayCircuitLink {
    fn description(&self) -> &str {
        &self.description
    }

    fn maximum_frame_bytes(&self) -> usize {
        self.maximum
    }

    fn closed_by(&self) -> Option<String> {
        self.closed_by.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    async fn send(&self, frame: Bytes) -> Result<(), LinkError> {
        ensure_relay_frame_size(frame.len(), self.maximum)?;
        self.send_message(RelayCircuitCommand::Frame(frame)).await
    }

    async fn receive(&self) -> Result<Option<Bytes>, LinkError> {
        let mut receiver = self.receiver.lock().await;
        if let Some(frame) = receiver.pending.pop_front() {
            return Ok(Some(frame));
        }
        let mut terminal = self.terminal.subscribe();
        loop {
            if terminal.borrow().is_some() {
                return self.terminal_receive_result();
            }
            let next = tokio::select! {
                biased;
                changed = terminal.changed() => {
                    if changed.is_ok() {
                        return self.terminal_receive_result();
                    }
                    return Err(LinkError::Closed);
                }
                next = receiver.stream.next() => next,
            };
            match next {
                Some(Ok(Message::Binary(frame))) => match self.framing {
                    RelayCircuitFraming::Single => {
                        ensure_relay_frame_size(frame.len(), self.maximum)?;
                        return Ok(Some(frame));
                    }
                    RelayCircuitFraming::Batch => {
                        receiver.pending = decode_relay_batch(frame, self.maximum)?;
                        return Ok(receiver.pending.pop_front());
                    }
                },
                Some(Ok(Message::Text(text))) => {
                    if text.len() > MAX_RELAY_CONTROL_MESSAGE_BYTES {
                        return Err(LinkError::Protocol(
                            "relay circuit control message exceeded its limit".into(),
                        ));
                    }
                    match serde_json::from_str(&text) {
                        Ok(RelayControl::Ready { lane, generation, .. })
                            if receiver
                                .awaiting
                                .as_ref()
                                .is_some_and(|(l, g)| *l == lane && *g == generation) =>
                        {
                            receiver.awaiting = None;
                        }
                        Ok(RelayControl::Parked { .. }) if receiver.awaiting.is_some() => {}
                        // No Standby free, or Connect refused: redial with early Connect off.
                        Ok(RelayControl::Allocated { .. }) if receiver.awaiting.is_some() => {
                            let error = LinkError::Transport(EARLY_CONNECT_NOT_INLINE.into());
                            self.publish_terminal(error.clone());
                            return Err(error);
                        }
                        Ok(RelayControl::Error { code, .. }) if receiver.awaiting.is_some() => {
                            let error = LinkError::Transport(format!(
                                "{EARLY_CONNECT_NOT_INLINE}: {}",
                                sanitize_relay_code(&code)
                            ));
                            self.publish_terminal(error.clone());
                            return Err(error);
                        }
                        Ok(RelayControl::Error { retryable: true, .. }) => {
                            return Err(LinkError::Transport(
                                "relay circuit became unavailable".into(),
                            ));
                        }
                        Ok(RelayControl::Error { retryable: false, .. }) => {
                            return Err(LinkError::Protocol(
                                "relay circuit was rejected after establishment".into(),
                            ));
                        }
                        Ok(RelayControl::Ping { nonce }) => {
                            self.send_control(&RelayControl::Pong { nonce }).await?;
                        }
                        Ok(RelayControl::Pong { .. }) => {}
                        Ok(_) => {
                            return Err(LinkError::Protocol(
                                "relay sent unexpected circuit control".into(),
                            ));
                        }
                        Err(_) => {
                            return Err(LinkError::Protocol(
                                "relay sent invalid circuit control".into(),
                            ));
                        }
                    }
                }
                Some(Ok(Message::Ping(payload))) => {
                    self.send_message(RelayCircuitCommand::Message(Message::Pong(payload))).await?;
                }
                Some(Ok(Message::Pong(_))) => {}
                Some(Ok(Message::Close(frame))) => {
                    *self.closed_by.lock().unwrap_or_else(|e| e.into_inner()) =
                        Some(relay_close_words(frame.as_ref()));
                    self.publish_terminal(LinkError::Closed);
                    return Ok(None);
                }
                None => {
                    self.publish_terminal(LinkError::Closed);
                    return Ok(None);
                }
                Some(Ok(_)) => {
                    return Err(LinkError::Protocol(
                        "relay circuit accepts binary data and relay control only".into(),
                    ));
                }
                Some(Err(error)) => {
                    let error = relay_link_error(error);
                    self.publish_terminal(error.clone());
                    return Err(error);
                }
            }
        }
    }

    async fn close(&self) -> Result<(), LinkError> {
        if self.closed.swap(true, Ordering::AcqRel) {
            return Ok(());
        }
        let result = match &self.sender {
            RelayCircuitSender::Direct(sender) => {
                sender.lock().await.close().await.map_err(relay_link_error)
            }
            RelayCircuitSender::Batched(sender) => {
                let (completion, finished) = oneshot::channel();
                sender
                    .send(RelayCircuitCommand::Close(completion))
                    .await
                    .map_err(|_| self.terminal.borrow().clone().unwrap_or(LinkError::Closed))?;
                finished
                    .await
                    .map_err(|_| self.terminal.borrow().clone().unwrap_or(LinkError::Closed))?
            }
        };
        match &result {
            Ok(()) => self.publish_terminal(LinkError::Closed),
            Err(error) => self.publish_terminal(error.clone()),
        }
        result
    }
}

#[async_trait]
impl LinkGroup for RelayLinkGroup {
    fn description(&self) -> &str {
        &self.description
    }

    fn capabilities(&self) -> ProviderCapabilities {
        relay_capabilities(&self.endpoint)
    }

    fn evidence(&self) -> &CarrierEvidence {
        &self.evidence
    }

    async fn transport_snapshot(&self) -> TransportSnapshot {
        TransportSnapshot {
            provider: "websocket-relay".into(),
            route: self.route.clone(),
            selected_path: Some(TransportPathSnapshot {
                kind: TransportPathKind::Relay,
                remote: self.endpoint.host_str().map(str::to_owned),
                rtt_micros: None,
                outer: self.tls.outer_path(),
            }),
        }
    }

    async fn open(&self, request: LinkRequest) -> Result<Box<dyn FrameLink>, ProviderError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(ProviderError::Transport("relay connection group is closed".into()));
        }
        let lane = LaneToken(random_capability()?);
        let join_wait = self
            .peer_join_wait
            .filter(|_| request.generation == 0)
            .unwrap_or(self.config.control_timeout);
        let limit = self.framing.websocket_message_limit(self.config.maximum_frame_bytes);
        let allocation = {
            let mut stored_control = self.control.lock().await;
            if self.closed.load(Ordering::Acquire) {
                return Err(ProviderError::Transport("relay connection group is closed".into()));
            }
            // Control lock held: queued lanes see if one allocated.
            let wait_until = self.wait_until(request.generation);
            let mut control = match stored_control.take() {
                Some(control) => control,
                None => {
                    // Standby skips TCP and upgrade (`relay_dial_standby.rs`).
                    let standby = dial_standby::dial_standby_wanted();
                    let taken = if standby {
                        dial_standby::take(&self.endpoint, limit).await
                    } else {
                        None
                    };
                    let control = match taken {
                        Some(control) => control,
                        None => {
                            connect_provider_control(
                                &self.endpoint,
                                &self.credentials,
                                limit,
                                &self.tls,
                            )
                            .await?
                        }
                    };
                    if standby {
                        dial_standby::prime(&self.endpoint, &self.credentials, limit, &self.tls);
                    }
                    control
                }
            };
            if self.early_connect(request.generation) {
                // This socket is the link; first receive reads `Ready`.
                send_connect(
                    &mut control,
                    &self.config,
                    &self.credentials,
                    &lane,
                    request.generation,
                )
                .await
                .map_err(AllocationError::into_provider_error)?;
                self.allocated.store(true, Ordering::Release);
                return Ok(self.inline_link_awaiting(control, lane, request.generation));
            }
            match request_allocation(
                &mut control,
                &self.config,
                &self.credentials,
                allocation_wait(wait_until, self.config.control_timeout),
                &lane,
                request.generation,
            )
            .await
            {
                Ok(Allocation::Inline(_circuit)) => {
                    self.allocated.store(true, Ordering::Release);
                    return Ok(self.inline_link(control));
                }
                Ok(Allocation::Circuit(circuit, ticket)) => {
                    *stored_control = Some(control);
                    self.allocated.store(true, Ordering::Release);
                    (circuit, ticket)
                }
                Err(AllocationError::Terminal(error)) => {
                    *stored_control = Some(control);
                    return Err(error);
                }
                Err(
                    error @ (AllocationError::Reconnect(_) | AllocationError::Authentication(_)),
                ) => {
                    let control_error = error.into_provider_error();
                    drop(control);
                    if self.closed.load(Ordering::Acquire) {
                        return Err(ProviderError::Transport(
                            "relay connection group is closed".into(),
                        ));
                    }
                    let mut replacement = connect_provider_control(
                        &self.endpoint,
                        &self.credentials,
                        limit,
                        &self.tls,
                    )
                    .await
                    .map_err(|error| relay_reconnect_error(&control_error, error))?;
                    match request_allocation(
                        &mut replacement,
                        &self.config,
                        &self.credentials,
                        allocation_wait(wait_until, self.config.control_timeout),
                        &lane,
                        request.generation,
                    )
                    .await
                    {
                        Ok(Allocation::Inline(_circuit)) => {
                            self.allocated.store(true, Ordering::Release);
                            return Ok(self.inline_link(replacement));
                        }
                        Ok(Allocation::Circuit(circuit, ticket)) => {
                            *stored_control = Some(replacement);
                            self.allocated.store(true, Ordering::Release);
                            (circuit, ticket)
                        }
                        Err(AllocationError::Terminal(error)) => {
                            *stored_control = Some(replacement);
                            return Err(error);
                        }
                        Err(error) => return Err(error.into_provider_error()),
                    }
                }
            }
        };
        join_circuit(
            &self.endpoint,
            &self.config.slot,
            RelayRole::Client,
            self.framing,
            allocation.0,
            lane,
            request.generation,
            allocation.1,
            self.config.maximum_frame_bytes,
            join_wait,
            &self.tls,
        )
        .await
    }

    async fn close(&self) -> Result<(), ProviderError> {
        if !self.closed.swap(true, Ordering::AcqRel)
            && let Some(mut control) = self.control.lock().await.take()
        {
            control
                .close(None)
                .await
                .map_err(|_| ProviderError::Transport("relay WebSocket close failed".into()))?;
        }
        Ok(())
    }
}

impl RelayLinkGroup {
    /// Gen 0: allocation deadline, capped by the first's until a lane
    /// allocates. Resumes: `control_timeout`.
    fn wait_until(&self, generation: u64) -> Option<Instant> {
        if generation != 0 {
            return None;
        }
        let first =
            self.first_allocation_deadline.filter(|_| !self.allocated.load(Ordering::Acquire));
        match (self.allocation_deadline, first) {
            (Some(deadline), Some(first)) => Some(deadline.min(first)),
            (deadline, first) => deadline.or(first),
        }
    }
}

/// Circuit to join (circuit-DO) or this socket.
enum Allocation {
    Circuit(CircuitId, String),
    Inline(CircuitId),
}

enum AllocationError {
    Reconnect(ProviderError),
    Authentication(ProviderError),
    Terminal(ProviderError),
}

impl AllocationError {
    fn into_provider_error(self) -> ProviderError {
        match self {
            Self::Reconnect(error) | Self::Authentication(error) | Self::Terminal(error) => error,
        }
    }
}

/// Until the allocation deadline, else `control_timeout`.
fn allocation_wait(deadline: Option<Instant>, control_timeout: Duration) -> Duration {
    match deadline {
        Some(deadline) => deadline.saturating_duration_since(Instant::now()),
        None => control_timeout,
    }
}

async fn request_allocation(
    socket: &mut RelaySocket,
    config: &RelayClientConfig,
    credentials: &RelayCredentialSource,
    wait: Duration,
    lane: &LaneToken,
    generation: u64,
) -> Result<Allocation, AllocationError> {
    send_connect(socket, config, credentials, lane, generation).await?;
    tokio::time::timeout(wait, read_until_allocation(socket, lane, generation)).await.map_err(
        |_| AllocationError::Reconnect(relay_carrier_error("relay allocation timed out")),
    )?
}

/// A client's Connect for `lane`, its answer not read.
async fn send_connect(
    socket: &mut RelaySocket,
    config: &RelayClientConfig,
    credentials: &RelayCredentialSource,
    lane: &LaneToken,
    generation: u64,
) -> Result<(), AllocationError> {
    let (credential, grant) =
        credentials.fetch_with_grant().await.map_err(AllocationError::Authentication)?;
    send_control(
        socket,
        &RelayControl::Connect {
            protocol: REMOTE_PROTOCOL_VERSION,
            slot: config.slot.clone(),
            ticket: credential.expose().to_owned(),
            lane: lane.clone(),
            generation,
            // `read_until_allocation` reads past `Parked` to the answer.
            accepts_parked: true,
            wake: false,
            grant: grant.as_deref().map(ToOwned::to_owned),
            inline: standby::inline_wanted(),
        },
    )
    .await
    .map_err(AllocationError::Reconnect)
}

async fn read_until_allocation(
    socket: &mut RelaySocket,
    expected_lane: &LaneToken,
    expected_generation: u64,
) -> Result<Allocation, AllocationError> {
    loop {
        match read_control(socket).await.map_err(AllocationError::Reconnect)? {
            RelayControl::Allocated { circuit, lane, generation, join_ticket }
                if lane == *expected_lane && generation == expected_generation =>
            {
                return Ok(Allocation::Circuit(circuit, join_ticket));
            }
            // Standby paired: this is the circuit (relay_standby.rs).
            RelayControl::Ready { circuit, lane, generation }
                if lane == *expected_lane && generation == expected_generation =>
            {
                return Ok(Allocation::Inline(circuit));
            }
            RelayControl::Error { code, message, .. } if code == VERSION_INCOMPATIBLE => {
                return Err(AllocationError::Terminal(relay_version_refusal(&message)));
            }
            RelayControl::Error { code, message, retryable } => {
                return Err(if relay_credential_refusal(&code) {
                    AllocationError::Authentication(relay_credential_rejection(&code))
                } else if retryable {
                    AllocationError::Reconnect(relay_unavailable_detail(
                        "relay allocation is temporarily unavailable",
                        &code,
                        &message,
                    ))
                } else {
                    AllocationError::Terminal(relay_rejection(&code))
                });
            }
            RelayControl::Ping { nonce } => {
                send_control(socket, &RelayControl::Pong { nonce })
                    .await
                    .map_err(AllocationError::Reconnect)?;
            }
            // Parked till daemon registers; await `Allocated`.
            RelayControl::Parked { .. } => {}
            _ => {}
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn join_circuit(
    endpoint: &Url,
    slot: &str,
    role: RelayRole,
    framing: RelayCircuitFraming,
    circuit: CircuitId,
    lane: LaneToken,
    generation: u64,
    ticket: String,
    maximum_frame_bytes: usize,
    timeout: Duration,
    tls: &RelayTls,
) -> Result<Box<dyn FrameLink>, ProviderError> {
    let circuit_endpoint = relay_circuit_url(endpoint, &circuit)?;
    // The circuit opens with JSON Join/Ready, maybe above a caller's small
    // data limit; RelayCircuitLink enforces that limit once ready.
    let websocket_message_limit = framing.websocket_message_limit(maximum_frame_bytes);
    let mut socket =
        connect_relay_socket(&circuit_endpoint, Some(&ticket), websocket_message_limit, tls)
            .await?;
    send_control(
        &mut socket,
        &RelayControl::Join {
            protocol: REMOTE_PROTOCOL_VERSION,
            slot: slot.to_string(),
            circuit: circuit.clone(),
            lane: lane.clone(),
            generation,
            ticket,
            role,
        },
    )
    .await?;
    tokio::time::timeout(timeout, async {
        loop {
            match read_control(&mut socket).await? {
                RelayControl::Ready {
                    circuit: ready_circuit,
                    lane: ready_lane,
                    generation: ready_generation,
                } if ready_circuit == circuit
                    && ready_lane == lane
                    && ready_generation == generation =>
                {
                    return Ok(());
                }
                RelayControl::Error { code, message, .. } if code == VERSION_INCOMPATIBLE => {
                    return Err(relay_version_refusal(&message));
                }
                RelayControl::Error { code, retryable, .. } => {
                    return Err(relay_operation_rejection(
                        &code,
                        retryable,
                        "relay circuit is temporarily unavailable",
                    ));
                }
                _ => {}
            }
        }
    })
    .await
    .map_err(|_| relay_carrier_error("relay circuit join timed out"))??;
    Ok(Box::new(RelayCircuitLink::new_with_framing(
        sanitized_route(endpoint),
        maximum_frame_bytes,
        framing,
        socket,
    )))
}

/// Serves joined circuits: a cmux-remote daemon or a self-handshaking
/// endpoint (acpmux hub carrier).
#[async_trait]
pub trait RelayIncoming: Send + Sync + 'static {
    /// Serve one joined circuit until it ends.
    async fn incoming(self: Arc<Self>, link: Box<dyn FrameLink>);
}

#[async_trait]
impl RelayIncoming for RemoteDaemon {
    async fn incoming(self: Arc<Self>, link: Box<dyn FrameLink>) {
        let _ = self.accept(InboundLink::network(link, NetworkPeer::Relay)).await;
    }
}

#[derive(Clone)]
pub struct RelayDaemonConfig {
    pub endpoint: Url,
    pub slot: String,
    pub ticket: String,
    pub maximum_frame_bytes: usize,
    pub control_timeout: Duration,
}

impl RelayDaemonConfig {
    fn validate_common(&self) -> Result<(), ProviderError> {
        validate_identifier("relay slot", &self.slot)?;
        if self.maximum_frame_bytes == 0 || self.control_timeout.is_zero() {
            return Err(ProviderError::Configuration(
                "relay frame limit and control timeout must be positive".into(),
            ));
        }
        Ok(())
    }
}

impl fmt::Debug for RelayDaemonConfig {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("RelayDaemonConfig")
            .field("endpoint", &sanitized_route(&self.endpoint))
            .field("slot", &"[REDACTED]")
            .field("ticket", &"[REDACTED]")
            .field("maximum_frame_bytes", &self.maximum_frame_bytes)
            .field("control_timeout", &self.control_timeout)
            .finish()
    }
}

pub struct RelayDaemonRegistration {
    shutdown: watch::Sender<bool>,
    task: Option<tokio::task::JoinHandle<()>>,
    state: watch::Receiver<RegistrationState>,
}

impl fmt::Debug for RelayDaemonRegistration {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("RelayDaemonRegistration").finish_non_exhaustive()
    }
}

impl RelayDaemonRegistration {
    pub async fn shutdown(mut self) {
        let _ = self.shutdown.send(true);
        if let Some(task) = self.task.take() {
            let _ = task.await;
        }
    }
}

impl Drop for RelayDaemonRegistration {
    fn drop(&mut self) {
        let _ = self.shutdown.send(true);
    }
}

pub async fn register_relay_daemon(
    daemon: Arc<dyn RelayIncoming>,
    mut config: RelayDaemonConfig,
) -> Result<RelayDaemonRegistration, ProviderError> {
    if let Err(error) = config.validate_common() {
        config.ticket.zeroize();
        return Err(error);
    }
    let credentials = RelayCredentialSource::static_ticket(std::mem::take(&mut config.ticket))?;
    register_relay_daemon_with_credentials(daemon, config, credentials).await
}

/// [`register_relay_daemon`], own TLS.
pub async fn register_relay_daemon_with_tls(
    daemon: Arc<dyn RelayIncoming>,
    mut config: RelayDaemonConfig,
    tls: RelayTls,
) -> Result<RelayDaemonRegistration, ProviderError> {
    if let Err(error) = config.validate_common() {
        config.ticket.zeroize();
        return Err(error);
    }
    let credentials = RelayCredentialSource::static_ticket(std::mem::take(&mut config.ticket))?;
    register_with_credentials_and_tls(daemon, config, credentials, tls).await
}

pub async fn register_relay_daemon_with_credentials(
    daemon: Arc<dyn RelayIncoming>,
    config: RelayDaemonConfig,
    credentials: RelayCredentialSource,
) -> Result<RelayDaemonRegistration, ProviderError> {
    register_with_credentials_and_tls(daemon, config, credentials, RelayTls::default()).await
}

async fn register_with_credentials_and_tls(
    daemon: Arc<dyn RelayIncoming>,
    mut config: RelayDaemonConfig,
    credentials: RelayCredentialSource,
    tls: RelayTls,
) -> Result<RelayDaemonRegistration, ProviderError> {
    config.ticket.zeroize();
    config.validate_common()?;
    let framing = RelayCircuitFraming::for_route(&sanitized_route(&config.endpoint));
    let endpoint = relay_websocket_url(&config.endpoint, &config.slot, RelayRole::Daemon)?;
    let config = RelayDaemonConfig { endpoint, ..config };
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let (state_tx, state) = watch::channel(RegistrationState::Registering);
    let (ready_tx, ready_rx) = oneshot::channel();
    let task = tokio::spawn(run_registration_loop(
        daemon,
        config,
        framing,
        credentials,
        tls,
        shutdown_rx,
        Some(ready_tx),
        None,
        state_tx,
    ));
    ready_rx.await.map_err(|_| {
        ProviderError::Transport("relay registration stopped before ready".into())
    })??;
    Ok(RelayDaemonRegistration { shutdown: shutdown_tx, task: Some(task), state })
}

/// Register in the background, returning at once; only a bad config
/// errors. Credential or relay failures retry until
/// [`RelayDaemonRegistration::shutdown`] or drop, each logged once to stderr
/// under `log_label`; [`RelayDaemonRegistration::state`] shows the last
/// (`CredentialUnavailable`: mint down). Jittered waits cap at 5 s (relay) or
/// 60 s (credentials); a resume (`relay_liveness.rs`) re-registers at once.
/// Tickets renew before expiry on a replacing control socket; joined
/// circuits outlive it. Keeps local services up while the relay is down.
pub fn spawn_relay_daemon_registration(
    daemon: Arc<dyn RelayIncoming>,
    mut config: RelayDaemonConfig,
    credentials: RelayCredentialSource,
    log_label: &str,
) -> Result<RelayDaemonRegistration, ProviderError> {
    config.ticket.zeroize();
    config.validate_common()?;
    let framing = RelayCircuitFraming::for_route(&sanitized_route(&config.endpoint));
    let route = sanitized_route(&config.endpoint);
    let endpoint = relay_websocket_url(&config.endpoint, &config.slot, RelayRole::Daemon)?;
    let config = RelayDaemonConfig { endpoint, ..config };
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let (state_tx, state) = watch::channel(RegistrationState::Registering);
    let task = tokio::spawn(run_registration_loop(
        daemon,
        config,
        framing,
        credentials,
        RelayTls::default(),
        shutdown_rx,
        None,
        Some(format!("{log_label}: relay registration on {route}")),
        state_tx,
    ));
    Ok(RelayDaemonRegistration { shutdown: shutdown_tx, task: Some(task), state })
}

/// A daemon Join of an `Incoming` runs alone this long before a second
/// starts (new WebSocket, same ticket). Fresh Cloud daemons paired with a
/// parked Connect sometimes never joined (`cloud-chat-replies-production`,
/// 2026-11-22 18:00Z to 11-23 06:10Z): 3 of 9 first dials waited the full
/// 4 s peer-join wait (`outcome=relay`, link 7.2-11.7 s) though the daemon
/// registered in 340 ms; redials joined in 0.6-1 s. Healthy Joins are Ready
/// well under 1 s, so a retry at 1 s fits the client's wait. A surplus Join
/// gets `duplicate-role` and closes.
const DAEMON_JOIN_STAGGER: Duration = Duration::from_secs(1);
/// Joins per `Incoming`, one per [`DAEMON_JOIN_STAGGER`] until one is Ready.
const DAEMON_JOIN_ATTEMPTS: usize = 4;

/// First Ok of `attempt`: one now, one more per `stagger` (max `most`, all in
/// flight) within `budget`. Else the last error, or a join timeout.
async fn hedged_join<T, F, Fut>(
    mut attempt: F,
    stagger: Duration,
    most: usize,
    budget: Duration,
) -> Result<T, ProviderError>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<T, ProviderError>>,
{
    use futures_util::stream::FuturesUnordered;
    let deadline = Instant::now() + budget;
    let mut running = FuturesUnordered::new();
    running.push(attempt());
    let mut launched = 1_usize;
    let mut next_launch = Instant::now() + stagger;
    let mut last_error = None;
    loop {
        let more = launched < most.max(1);
        tokio::select! {
            Some(result) = running.next(), if !running.is_empty() => match result {
                Ok(joined) => return Ok(joined),
                Err(error) => {
                    last_error = Some(error);
                    if running.is_empty() && !more {
                        break;
                    }
                }
            },
            _ = tokio::time::sleep_until(next_launch), if more => {
                running.push(attempt());
                launched += 1;
                next_launch = Instant::now() + stagger;
            }
            _ = tokio::time::sleep_until(deadline) => break,
        }
    }
    Err(last_error.unwrap_or_else(|| relay_carrier_error("relay circuit join timed out")))
}

/// Delay before a second registration WebSocket opens. A fresh Cloud machine's
/// first open can die silently as its network settles: `cloud-chat-replies-production`,
/// 2026-11-20 to 11-24, 2 of 27 daemons logged `no answer within 10000 ms` and registered
/// at 10.8 and 11.1 s (others 0.15-0.5 s); dials parked behind them (`connect.link` 21-27 s).
const DAEMON_REGISTER_STAGGER: Duration = Duration::from_secs(1);
/// Opens per attempt, [`DAEMON_REGISTER_STAGGER`] apart.
const DAEMON_REGISTER_ATTEMPTS: usize = 3;

/// First Ok of `attempt`: one now, one more per `stagger` till one finishes (max `most`).
/// A `fatal` error, or the last one, ends it (the caller retries fast refusals). Losers
/// drop, closing sockets before any Register.
async fn hedged_open<T, E, F, Fut>(
    mut attempt: F,
    stagger: Duration,
    most: usize,
    fatal: impl Fn(&E) -> bool,
) -> Result<T, E>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<T, E>>,
{
    use futures_util::stream::FuturesUnordered;
    let mut running = FuturesUnordered::new();
    running.push(attempt());
    let mut launched = 1_usize;
    let mut next_launch = Instant::now() + stagger;
    loop {
        let more = launched < most.max(1);
        tokio::select! {
            Some(result) = running.next() => match result {
                Ok(opened) => return Ok(opened),
                Err(error) => {
                    if fatal(&error) || running.is_empty() {
                        return Err(error);
                    }
                }
            },
            _ = tokio::time::sleep_until(next_launch), if more => {
                running.push(attempt());
                launched += 1;
                next_launch = Instant::now() + stagger;
            }
        }
    }
}

/// Joins an `Incoming`'s circuit for `daemon`, hedged ([`DAEMON_JOIN_STAGGER`]), unless
/// joined or at the cap. Logs a never-Ready Join's duration.
#[allow(clippy::too_many_arguments)]
fn spawn_incoming(
    circuits: &mut IncomingCircuitTasks,
    daemon: &Arc<dyn RelayIncoming>,
    config: &RelayDaemonConfig,
    framing: RelayCircuitFraming,
    tls: &RelayTls,
    circuit: CircuitId,
    lane: LaneToken,
    generation: u64,
    join_ticket: String,
    log: &RegisterLog,
) {
    let daemon = daemon.clone();
    let endpoint = config.endpoint.clone();
    let slot = config.slot.clone();
    let maximum = config.maximum_frame_bytes;
    let timeout = config.control_timeout;
    let tls = tls.clone();
    let label = log.label.clone();
    let task_circuit = circuit.clone();
    circuits.try_spawn(circuit, async move {
        let started = Instant::now();
        let joined = hedged_join(
            || {
                join_circuit(
                    &endpoint,
                    &slot,
                    RelayRole::Daemon,
                    framing,
                    task_circuit.clone(),
                    lane.clone(),
                    generation,
                    join_ticket.clone(),
                    maximum,
                    timeout,
                    &tls,
                )
            },
            DAEMON_JOIN_STAGGER,
            DAEMON_JOIN_ATTEMPTS,
            timeout,
        )
        .await;
        match joined {
            Ok(link) => daemon.incoming(link).await,
            Err(error) => {
                if let Some(label) = &label {
                    eprintln!(
                        "{label}: an incoming circuit was not joined after {} ms: {error}",
                        started.elapsed().as_millis()
                    );
                }
            }
        }
    });
}

struct IncomingCircuitTasks {
    maximum: usize,
    active: HashSet<CircuitId>,
    task_circuits: HashMap<Id, CircuitId>,
    tasks: JoinSet<()>,
}

impl IncomingCircuitTasks {
    fn new(maximum: usize) -> Self {
        Self {
            maximum,
            active: HashSet::new(),
            task_circuits: HashMap::new(),
            tasks: JoinSet::new(),
        }
    }

    fn is_empty(&self) -> bool {
        self.tasks.is_empty()
    }

    fn try_spawn(
        &mut self,
        circuit: CircuitId,
        task: impl Future<Output = ()> + Send + 'static,
    ) -> bool {
        if self.tasks.len() >= self.maximum || !self.active.insert(circuit.clone()) {
            return false;
        }
        let handle = self.tasks.spawn(task);
        self.task_circuits.insert(handle.id(), circuit);
        true
    }

    async fn join_next(&mut self) {
        let task_id = match self.tasks.join_next_with_id().await {
            Some(Ok((task_id, ()))) => Some(task_id),
            Some(Err(error)) => Some(error.id()),
            None => None,
        };
        if let Some(circuit) = task_id.and_then(|task_id| self.task_circuits.remove(&task_id)) {
            self.active.remove(&circuit);
        }
    }

    async fn shutdown(&mut self) {
        self.tasks.shutdown().await;
        self.active.clear();
        self.task_circuits.clear();
    }
}

/// A second control socket's authentication, in flight while the first serves.
type Renewal<'a> = Pin<Box<dyn Future<Output = Result<DaemonControl, ProviderError>> + Send + 'a>>;

/// A daemon control socket the relay answered `Registered` on.
struct DaemonControl {
    socket: RelaySocket,
    lease_seconds: u32,
    /// The ticket this registered with, for its Standby sockets (relay_standby.rs).
    ticket: standby::StandbyTicket,
    /// Re-register time: [`RENEW_AT_LIFETIME_FRACTION`] of the ticket's lifetime after
    /// fetch (monotonic). None if no new ticket or unreadable lifetime.
    renew_at: Option<Instant>,
}

/// Renew at this share of ticket lifetime (200 s of 300 s), leaving a third to
/// retry a failed renewal.
const RENEW_AT_LIFETIME_FRACTION: (u32, u32) = (2, 3);
/// The wait before trying a failed renewal again.
const RENEWAL_RETRY: Duration = Duration::from_secs(5);

fn renewal_time(
    credentials: &RelayCredentialSource,
    credential: &RelayCredential,
    fetched_at: Instant,
) -> Option<Instant> {
    if !credentials.renews() {
        return None;
    }
    let (numerator, denominator) = RENEW_AT_LIFETIME_FRACTION;
    let lifetime = credential.lifetime()?;
    Some(fetched_at + lifetime * numerator / denominator)
}

async fn authenticate_daemon_control(
    config: &RelayDaemonConfig,
    credentials: &RelayCredentialSource,
    tls: &RelayTls,
) -> Result<DaemonControl, ProviderError> {
    let mut retried_authentication = false;
    loop {
        let fetched_at = Instant::now();
        let credential = credentials.fetch().await?;
        let renew_at = renewal_time(credentials, &credential, fetched_at);
        let mut socket = match hedged_open(
            || {
                connect_relay_socket_once(
                    &config.endpoint,
                    Some(&credential),
                    MAX_RELAY_CONTROL_MESSAGE_BYTES,
                    tls,
                )
            },
            DAEMON_REGISTER_STAGGER,
            DAEMON_REGISTER_ATTEMPTS,
            |error| {
                matches!(
                    error,
                    RelaySocketConnectError::Authentication | RelaySocketConnectError::Busy { .. }
                )
            },
        )
        .await
        {
            Ok(socket) => socket,
            Err(RelaySocketConnectError::Authentication) if !retried_authentication => {
                retried_authentication = true;
                continue;
            }
            Err(error) => return Err(error.into_provider_error()),
        };
        send_control(
            &mut socket,
            &RelayControl::Register {
                protocol: REMOTE_PROTOCOL_VERSION,
                slot: config.slot.clone(),
                ticket: credential.expose().to_owned(),
            },
        )
        .await?;
        let reply = tokio::time::timeout(config.control_timeout, read_control(&mut socket))
            .await
            .map_err(|_| relay_carrier_error("relay registration timed out"))??;
        match reply {
            RelayControl::Registered { lease_seconds } => {
                let expires = credential.lifetime().map(|lifetime| fetched_at + lifetime);
                let ticket = standby::StandbyTicket { credential, expires };
                return Ok(DaemonControl { socket, lease_seconds, ticket, renew_at });
            }
            RelayControl::Error { code, .. }
                if relay_authentication_error(&code) && !retried_authentication =>
            {
                retried_authentication = true;
            }
            RelayControl::Error { code, message, .. } if code == VERSION_INCOMPATIBLE => {
                return Err(relay_version_refusal(&message));
            }
            RelayControl::Error { code, retryable, .. } => {
                return Err(relay_operation_rejection(
                    &code,
                    retryable,
                    "relay registration is temporarily unavailable",
                ));
            }
            _ => {
                return Err(ProviderError::Link(LinkError::Protocol(
                    "relay sent an invalid registration reply".into(),
                )));
            }
        }
    }
}

async fn connect_provider_control(
    endpoint: &Url,
    credentials: &RelayCredentialSource,
    maximum_message_bytes: usize,
    tls: &RelayTls,
) -> Result<RelaySocket, ProviderError> {
    let mut retried_authentication = false;
    loop {
        let credential = credentials.fetch().await?;
        match connect_relay_socket_once(endpoint, Some(&credential), maximum_message_bytes, tls)
            .await
        {
            Ok(socket) => return Ok(socket),
            Err(RelaySocketConnectError::Authentication) if !retried_authentication => {
                retried_authentication = true;
            }
            Err(error) => return Err(error.into_provider_error()),
        }
    }
}

enum RelaySocketConnectError {
    Authentication,
    /// 503 or 429 on the upgrade: a wait, by its `Retry-After`.
    Busy {
        status: u16,
        retry_after: Option<Duration>,
    },
    Provider(ProviderError),
}

impl RelaySocketConnectError {
    fn into_provider_error(self) -> ProviderError {
        match self {
            Self::Authentication => {
                ProviderError::Transport("relay WebSocket authentication was rejected".into())
            }
            Self::Busy { status, retry_after } => ProviderError::RelayBusy { status, retry_after },
            Self::Provider(error) => error,
        }
    }
}

async fn connect_relay_socket(
    endpoint: &Url,
    authorization: Option<&str>,
    maximum_message_bytes: usize,
    tls: &RelayTls,
) -> Result<RelaySocket, ProviderError> {
    let credential =
        authorization.map(|ticket| RelayCredential::parse(ticket.to_owned())).transpose()?;
    connect_relay_socket_once(endpoint, credential.as_ref(), maximum_message_bytes, tls)
        .await
        .map_err(RelaySocketConnectError::into_provider_error)
}

/// Opens via [`carrier::RelaySocketRung`].
async fn connect_relay_socket_once(
    endpoint: &Url,
    authorization: Option<&RelayCredential>,
    maximum_message_bytes: usize,
    tls: &RelayTls,
) -> Result<RelaySocket, RelaySocketConnectError> {
    carrier::RelaySocketRung { endpoint, authorization, maximum_message_bytes, tls }.join().await
}

/// Hedged TCP, TLS, upgrade: [`RELAY_CONNECT_TIMEOUT`].
async fn open_relay_socket(
    endpoint: &Url,
    authorization: Option<&RelayCredential>,
    maximum_message_bytes: usize,
    tls: &RelayTls,
) -> Result<RelaySocket, RelaySocketConnectError> {
    let mut request = endpoint.as_str().into_client_request().map_err(|_| {
        RelaySocketConnectError::Provider(ProviderError::Transport(
            "relay WebSocket request could not be built".into(),
        ))
    })?;
    if let Some(credential) = authorization {
        let value = bearer_header(credential).map_err(RelaySocketConnectError::Provider)?;
        request.headers_mut().insert(AUTHORIZATION, value);
    }
    let config = WebSocketConfig::default()
        .max_message_size(Some(maximum_message_bytes))
        .max_frame_size(Some(maximum_message_bytes));
    let opened = tokio::time::timeout(RELAY_CONNECT_TIMEOUT, async {
        // Hedged TCP (`hedge`): a black-holed SYN retries in 400 ms, not the whole budget.
        let (socket, via) = connect_relay_tcp(endpoint, &tls.proxy).await?;
        let opened =
            client_async_tls_with_config(request, socket, Some(config), tls.connector()).await;
        if let Ok((socket, _)) = &opened {
            tls.outer.record(endpoint.host_str().unwrap_or(""), &via, socket);
        }
        opened
    })
    .await
    .map_err(|_| {
        RelaySocketConnectError::Provider(ProviderError::Link(LinkError::Transport(format!(
            "relay WebSocket connection failed: no answer within {} ms",
            RELAY_CONNECT_TIMEOUT.as_millis()
        ))))
    })?;
    match opened {
        Ok((socket, _)) => Ok(socket),
        Err(tokio_tungstenite::tungstenite::Error::Http(response))
            if matches!(response.status(), StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN) =>
        {
            Err(RelaySocketConnectError::Authentication)
        }
        Err(tokio_tungstenite::tungstenite::Error::Http(response))
            if matches!(
                response.status(),
                StatusCode::SERVICE_UNAVAILABLE | StatusCode::TOO_MANY_REQUESTS
            ) =>
        {
            Err(RelaySocketConnectError::Busy {
                status: response.status().as_u16(),
                retry_after: retry_after_of(response.headers()),
            })
        }
        Err(error) => Err(RelaySocketConnectError::Provider(relay_connect_error(error))),
    }
}

/// Nagle-off TCP: via `proxy` ([`super::proxied`]) or hedged ([`super::hedge`]).
async fn connect_relay_tcp(
    endpoint: &Url,
    proxy: &cmux_proxy::ProxyConfig,
) -> Result<(TcpStream, cmux_proxy::Via), WebSocketError> {
    let host = endpoint.host_str().ok_or(WebSocketError::Url(UrlError::NoHostName))?;
    let port = endpoint
        .port_or_known_default()
        .ok_or(WebSocketError::Url(UrlError::UnsupportedUrlScheme))?;
    let direct = async {
        let addresses = super::dial::resolve_dial_target(host, port)
            .await
            .map_err(|error| std::io::Error::other(error.to_string()))?;
        let socket =
            super::hedge::connect_tcp(host, port, &addresses, super::hedge::HedgePolicy::INTERNET)
                .await?;
        let _ = socket.set_nodelay(true);
        Ok(socket)
    };
    super::proxied::connect(host, port, endpoint.scheme() == "wss", proxy, direct)
        .await
        .map_err(WebSocketError::Io)
}

fn relay_connect_error(error: WebSocketError) -> ProviderError {
    let detail = match error {
        WebSocketError::ConnectionClosed => "connection closed".into(),
        WebSocketError::AlreadyClosed => "connection was already closed".into(),
        WebSocketError::Io(error) => format!("I/O error: {error}"),
        WebSocketError::Tls(error) => format!("TLS error: {error}"),
        WebSocketError::Capacity(error) => format!("capacity error: {error}"),
        WebSocketError::Protocol(error) => format!("protocol error: {error}"),
        WebSocketError::WriteBufferFull(_) => "write buffer was full".into(),
        WebSocketError::Utf8(_) => "invalid UTF-8".into(),
        WebSocketError::AttackAttempt => "attack attempt detected".into(),
        WebSocketError::Url(error) => format!("URL error: {error}"),
        WebSocketError::Http(response) => format!("HTTP status {}", response.status()),
        WebSocketError::HttpFormat(_) => "invalid HTTP handshake".into(),
    };
    ProviderError::Link(LinkError::Transport(format!(
        "relay WebSocket connection failed: {detail}"
    )))
}

fn bearer_header(credential: &RelayCredential) -> Result<HeaderValue, ProviderError> {
    let mut value = Zeroizing::new(Vec::with_capacity(7 + credential.expose().len()));
    value.extend_from_slice(b"Bearer ");
    value.extend_from_slice(credential.expose().as_bytes());
    let mut header = HeaderValue::from_bytes(&value)
        .map_err(|_| ProviderError::Configuration("relay credential is not header-safe".into()))?;
    header.set_sensitive(true);
    Ok(header)
}

async fn send_control(
    socket: &mut RelaySocket,
    control: &RelayControl,
) -> Result<(), ProviderError> {
    let encoded = serde_json::to_string(control)
        .map_err(|error| ProviderError::Link(LinkError::Protocol(error.to_string())))?;
    socket
        .send(Message::Text(encoded.into()))
        .await
        .map_err(|_| relay_carrier_error("relay WebSocket write failed"))
}

async fn read_control(socket: &mut RelaySocket) -> Result<RelayControl, ProviderError> {
    loop {
        match socket.next().await {
            Some(Ok(Message::Text(text))) => {
                return serde_json::from_str(&text).map_err(|error| {
                    ProviderError::Link(LinkError::Protocol(format!(
                        "invalid relay control: {error}"
                    )))
                });
            }
            Some(Ok(Message::Ping(bytes))) => {
                socket
                    .send(Message::Pong(bytes))
                    .await
                    .map_err(|_| relay_carrier_error("relay WebSocket write failed"))?;
            }
            Some(Ok(Message::Pong(_))) => {}
            Some(Ok(Message::Close(Some(frame)))) => {
                return Err(relay_carrier_error(format!(
                    "relay WebSocket closed (close {})",
                    u16::from(frame.code)
                )));
            }
            Some(Ok(Message::Close(None))) | None => {
                return Err(relay_carrier_error("relay WebSocket closed"));
            }
            Some(Ok(Message::Binary(_))) => {
                return Err(ProviderError::Link(LinkError::Protocol(
                    "relay sent binary data on a control socket".into(),
                )));
            }
            Some(Ok(_)) => {}
            Some(Err(_)) => {
                return Err(relay_carrier_error("relay WebSocket read failed"));
            }
        }
    }
}

fn relay_websocket_url(endpoint: &Url, slot: &str, role: RelayRole) -> Result<Url, ProviderError> {
    let durable_object = endpoint.scheme() == "relay+do";
    if durable_object {
        validate_durable_slot(slot)?;
    }
    let scheme = match endpoint.scheme() {
        "relay+ws" | "ws" => "ws",
        "relay+wss" | "relay+https" | "wss" | "https" => "wss",
        "relay+do" => "wss",
        other => return Err(ProviderError::UnsupportedScheme(other.into())),
    };
    let (_, remainder) = endpoint
        .as_str()
        .split_once("://")
        .ok_or_else(|| ProviderError::Configuration("relay URL has no authority".into()))?;
    let mut endpoint = Url::parse(&format!("{scheme}://{remainder}"))
        .map_err(|error| ProviderError::Configuration(format!("invalid relay URL: {error}")))?;
    if durable_object {
        endpoint.set_path("");
        endpoint
            .path_segments_mut()
            .map_err(|_| ProviderError::Configuration("relay URL cannot be a base URL".into()))?
            .extend([
                "v1",
                "slots",
                slot,
                match role {
                    RelayRole::Daemon => "control",
                    RelayRole::Client => "connect",
                },
            ]);
    } else if endpoint.path().is_empty() || endpoint.path() == "/" {
        endpoint.set_path("/v1/relay");
    }
    endpoint.set_query(None);
    endpoint.set_fragment(None);
    Ok(endpoint)
}

fn relay_capabilities(endpoint: &Url) -> ProviderCapabilities {
    ProviderCapabilities {
        carrier_encryption: endpoint.scheme() == "wss",
        ..ProviderCapabilities::MULTI_STREAM
    }
}

fn relay_circuit_url(endpoint: &Url, circuit: &CircuitId) -> Result<Url, ProviderError> {
    if !endpoint.path().starts_with("/v1/slots/") {
        return Ok(endpoint.clone());
    }
    let mut circuit_endpoint = endpoint.clone();
    circuit_endpoint.set_path("");
    circuit_endpoint
        .path_segments_mut()
        .map_err(|_| ProviderError::Configuration("relay URL cannot be a base URL".into()))?
        .extend(["v1", "circuits", circuit.0.as_str()]);
    Ok(circuit_endpoint)
}

fn validate_identifier(label: &str, value: &str) -> Result<(), ProviderError> {
    if value.is_empty() || value.len() > 256 || value.contains(char::is_whitespace) {
        return Err(ProviderError::Configuration(format!("{label} is invalid")));
    }
    Ok(())
}

fn validate_durable_slot(value: &str) -> Result<(), ProviderError> {
    if value.is_empty()
        || value.len() > 128
        || !value.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
    {
        return Err(ProviderError::Configuration(
            "Durable Object relay slots must be 1-128 base64url characters".into(),
        ));
    }
    Ok(())
}

fn random_capability() -> Result<String, ProviderError> {
    use base64::Engine as _;
    let mut bytes = [0_u8; 24];
    getrandom::fill(&mut bytes)
        .map_err(|error| ProviderError::Transport(format!("randomness failed: {error}")))?;
    Ok(base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes))
}

#[cfg(test)]
#[path = "relay_registration_state_tests.rs"]
mod registration_state_tests;
#[cfg(test)]
#[path = "relay_tests.rs"]
mod tests;
