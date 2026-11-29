//! Hub carrier: a live binary stream between two of one person's machines via the platform,
//! carrying the acpmux WebSocket so `serve_heard` and `afterSeq` replay run unchanged (carrier
//! audit fix 3); the hub was a mailbox before (`mesh.rs`).
//!
//! The relay is the Cloud carrier's (cmux `relays/cloudflare-do`, Worker
//! `cmux-remote-relay-<env>`; [`RelayProvider`], [`spawn_relay_daemon_registration`]), the
//! handshake cmux-remote's Noise XX ([`initiate_secure_link_pipelined`], [`accept_secure_link`])
//! on the node key (`node.wg.key`, public half = `daemonId`). Both see ciphertext only.
//!
//! Tickets (`POST /v1/mesh/carrier`, cmux-platform `MeshCarrier.ts`, `cmm_` credential): Register
//! for the own slot with the person's other live machines' keys (`peers`, the only ones let in);
//! Connect for a peer's slot with `peer_key` to pin. Others' or revoked machines get none.
//!
//! - [`HubCarrier::dial`] gives a [`HubStream`] to the peer's listener (its checks still run);
//!   [`HubCarrier::probe`] dials, measures, closes, to rank paths. [`HubCarrier::serve`]
//!   bridges admitted circuits to loopback, as `wireguard.rs`. WireGuard-key peers use
//!   [`HubCarrierSlot`]; [`HubCarrier::set_route`] names another.
//! - A first record may name a [`CircuitService`], else acpmux. `CmuxTui`: the remote daemon
//!   (`--via-machine`) if the owner named it and granted control ([`CmuxTuiGate`],
//!   `cmux_tui_service.rs`); its own Noise and enrollment run inside: the carrier proves only the
//!   machine. `CmuxTuiSession`: the app's session daemon, only under "control for my other
//!   machines signed in to this account" ([`SessionGate`], `session_service.rs`), off by
//!   default. `TransferSource`: a move's pages, to its proven target only ([`TransferGate`],
//!   `transfer_service.rs`, `hub/transfer_pull.rs`).
//!
//! `node.wg.key` is also this Noise XX static key; the acpmux owner allows it only while:
//! 1. Both stay BLAKE2s ([`NOISE_PROTOCOL`], [`WIREGUARD_NOISE_PROTOCOL`]; names split the
//!    transcripts), else the keys split. `tests/hub_carrier.rs` pins it.
//! 2. It is only a Noise static key: no signing, raw DH or KDF input.
//! 3. A copied or unsettled-clone home runs no carrier (`daemon.rs`) and gets no ticket; a
//!    replaced key (`mesh_node_key::replace_at`) stops it ([`HubCarrier::with_key_check`]).
//!
//! Only the key is needed (not `transport.wireguard`, `wireguardStatic` or Labs), read under the
//! key lock (`cmux_link::key_holder`; one WireGuard session per peer per key): the transport's,
//! else a [`KeyLease`] where no link serves it (`mesh_node_key::link_serves_node_key`). Under the
//! link's lock, `key_holder::open_for_noise_static` opens no session, so `--via-machine` works.
//!
//! Load: one relay control socket per machine (pinged each third of its lease); per live pair one
//! circuit (two sockets) and a ticket call per dial; the dialer closes its allocation socket.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::net::SocketAddr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use base64::Engine;
use bytes::Bytes;
use cmux_remote::crypto::{
    AuthGrant, AuthKind, AuthRequest, ClientAuthMode, ClientHandshake, ConnectionAttemptId,
    CryptoError, InboundAuthEvidence, NetworkPeer, ServerAuthenticator, ServiceAuthority,
    StaticIdentity, accept_secure_link, initiate_secure_link_pipelined, public_key_fingerprint,
};
use cmux_remote::link::FrameLink;
use cmux_remote::provider::{
    ConnectRequest, EARLY_CONNECT_NOT_INLINE, LinkRequest, RegistrationState, RelayClientConfig,
    RelayCredentialSource, RelayDaemonConfig, RelayDaemonRegistration, RelayIncoming,
    RelayProvider, TransportProvider, spawn_relay_daemon_registration,
};
use cmux_remote_protocol::{Lane, LanePolicy, SessionId};

use crate::protocol::peer_state::OfflineReason;
use serde::Deserialize;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use url::Url;
use zeroize::Zeroizing;

/// The carrier's Noise protocol (cmux-remote's handshake).
pub const NOISE_PROTOCOL: &str = cmux_remote::crypto::NOISE_XX_PROTOCOL;
/// WireGuard's Noise suite, key reused.
pub const WIREGUARD_NOISE_PROTOCOL: &str = "Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s";

/// The largest relay frame: the Noise record limit, as the Cloud carrier uses.
const MAX_FRAME_BYTES: usize = 65_535;
/// Bytes read from either side before they go out as one record.
const CHUNK_BYTES: usize = 16 * 1024;
/// The duplex buffer between the WebSocket and the carrier pump.
const DUPLEX_BYTES: usize = 64 * 1024;
const DEVICE_NAME: &str = "acpmux";

/// A relay answer from the platform (`POST /v1/mesh/carrier`).
#[derive(Clone, Deserialize)]
pub struct CarrierAnswer {
    /// `relay+do://` (DO) or `relay+ws://`.
    pub relay: String,
    pub slot: String,
    pub ticket: String,
    #[serde(default)]
    pub expires_at: u64,
    /// Connect: the peer's key to pin (standard base64 of 32 bytes).
    #[serde(default)]
    pub peer_key: Option<String>,
    /// Register: the keys this machine lets in.
    #[serde(default)]
    pub peers: Vec<String>,
    /// Connect: join name (cmux-platform#1917), for machines lent from
    /// another team ([`Self::peer_host`] too).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_name: Option<String>,
    /// Connect: the far machine's hostname, when the platform says.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_host: Option<String>,
    /// Services by `peers` key (RFD 0127 cut 3); an omitted one fails
    /// pre-dial ([`HubCarrier::dial_service_on`]).
    #[serde(default)]
    pub peer_services: HashMap<String, Vec<String>>,
    /// Fallback relays after `relay` (`hub_carrier_rehome.rs`).
    #[serde(default)]
    pub relays: Vec<String>,
    /// Placed relays' tickets (RFD 0060, `hub_carrier_placed.rs`).
    #[serde(default)]
    pub placed: Vec<placed::PlacedTicket>,
    /// `hub_carrier_reflexive.rs`
    #[serde(default)]
    pub stun: Vec<String>,
}

impl std::fmt::Debug for CarrierAnswer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CarrierAnswer")
            .field("relay", &cmux_remote::provider::sanitized_route_text(&self.relay))
            .field("peers", &self.peers.len())
            .field("relays", &self.relays.len())
            .field("placed", &self.placed.len())
            .finish_non_exhaustive()
    }
}

/// What a circuit reaches on the machine it was dialed to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CircuitService {
    /// The loopback acpmux WebSocket: the default for a hello naming none.
    Acpmux,
    /// cmux-tui remote daemon on loopback.
    CmuxTui { port: u16 },
    /// [`Self::CmuxTui`] on a held pipe: ssh outlives a dialer restart (RFD 0127 cut 4,
    /// `hub_carrier_resume.rs`). Hello target `resume`; old daemons: `service.unknown`.
    CmuxTuiResume { port: u16 },
    /// The app's cmux-tui session daemon (`CMUX_TUI_SOCKET`) for the person's other
    /// machines; hello target `session`. Needs the grant ([`SessionGate`],
    /// `cmux_tui_service.rs`); off by default.
    CmuxTuiSession,
    /// One request, one answer (`consent_grant_service.rs`).
    Consent,
    /// Calls for the person's other machines, a JSON line each way
    /// (`machine_call_service.rs`), e.g. Computer Use for a remote agent loop. Hello
    /// `machine-call`; needs the grant ([`MachineCallGate`]), off by default.
    MachineCall,
    /// A move's pages for the dialer (`hub/transfer_pull.rs`): JSON `read`/`renew`,
    /// [`TransferGate`]d to its proven target. Not the WebSocket: no origin.
    TransferSource,
    /// In-process echo: one-round-trip health check on the real path (RFD 0127 cut 3,
    /// H8), not sshd; always served, no grant.
    Echo,
    /// Lane-gh broker for the person's machines, a socket each (RFD 0127 cut 2,
    /// `hub_carrier_broker.rs`), not `ssh -R`. Off without `laneGhBroker`; kept circuits only.
    LaneGhBroker,
    /// Iroh address for a side path (`hub_carrier_iroh.rs`); kept circuits, iroh on.
    IrohAddr,
    /// Punch candidates (`hub_carrier_punch.rs`), a JSON line each way; old daemons
    /// refuse `service.unknown`, keeping the relay. Kept circuits only.
    DirectOffer,
}

/// The service name a hello gives [`CircuitService::IrohAddr`].
pub const IROH_ADDR_SERVICE: &str = "acpmux-iroh-addr";

/// The service name a hello gives [`CircuitService::Echo`].
pub const ECHO_SERVICE: &str = "echo";

/// The service name a hello gives [`CircuitService::LaneGhBroker`].
pub const LANE_GH_BROKER_SERVICE: &str = "lane-gh-broker";

/// The service name a hello gives [`CircuitService::TransferSource`].
pub const TRANSFER_SERVICE: &str = "acpmux-transfer";

/// Gate and server for [`CircuitService::TransferSource`].
#[async_trait]
pub trait TransferGate: Send + Sync + 'static {
    /// `from` is Noise-proven; each request is rechecked against its move.
    async fn admit(&self, from: &str) -> Result<(), ServiceRefusal>;
    /// Serves the circuit's requests on `io` until it closes.
    async fn serve(&self, from: String, io: tokio::io::DuplexStream);
}

/// The service name a hello gives [`CircuitService::MachineCall`].
pub const MACHINE_CALL_SERVICE: &str = "machine-call";

/// Which of a pair's two kept circuits (RFD 0039 cut 5, H13): cheap never queues behind
/// bulk. Bulk: `remote.pipe` (ssh, scp, ports). Cheap: acpmux, session, machine calls.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum CircuitLane {
    Cheap,
    Bulk,
}

impl CircuitLane {
    pub fn of(service: CircuitService) -> Self {
        match service {
            // A move's pages are bulk bytes, as a port pipe's are.
            CircuitService::CmuxTui { .. }
            | CircuitService::CmuxTuiResume { .. }
            | CircuitService::TransferSource => Self::Bulk,
            // A broker call is one request and its answer, which a click waits for.
            CircuitService::Acpmux
            | CircuitService::CmuxTuiSession
            | CircuitService::Consent
            | CircuitService::MachineCall
            | CircuitService::Echo
            | CircuitService::LaneGhBroker
            | CircuitService::DirectOffer
            | CircuitService::IrohAddr => Self::Cheap,
        }
    }

    pub(crate) fn name(self) -> &'static str {
        match self {
            Self::Cheap => "kept",
            Self::Bulk => "kept bulk",
        }
    }
}

/// The service name a hello gives [`CircuitService::Consent`].
pub const CONSENT_SERVICE: &str = "consent";

/// The `target` a hello gives [`CircuitService::CmuxTuiSession`].
pub const SESSION_TARGET: &str = "session";

/// The `target` a hello gives [`CircuitService::CmuxTuiResume`].
pub const RESUME_TARGET: &str = "resume";

/// Service hello; no WebSocket upgrade starts with NUL.
pub const SERVICE_HELLO: &[u8] = b"\0cmux-circuit/1\n";
/// The service name a hello gives [`CircuitService::CmuxTui`].
pub const CMUX_TUI_SERVICE: &str = "cmux-tui";
/// [`CircuitService::Acpmux`]'s hello name on a kept circuit; plain circuits send none.
pub const ACPMUX_SERVICE: &str = "acpmux";
/// The longest hello or answer record.
const MAX_HELLO_BYTES: usize = 1024;

/// Refusal: actionable `reason` code plus a human line.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServiceRefusal {
    pub reason: String,
    pub message: String,
}

impl ServiceRefusal {
    pub fn new(reason: &str, message: impl Into<String>) -> Self {
        Self { reason: reason.to_owned(), message: message.into() }
    }
}

impl std::fmt::Display for ServiceRefusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} ({})", self.message, self.reason)
    }
}

/// Gate for the cmux-tui remote daemon.
#[async_trait]
pub trait CmuxTuiGate: Send + Sync + 'static {
    /// `port`'s loopback address, or why not.
    async fn admit(&self, port: u16) -> Result<SocketAddr, ServiceRefusal>;
}

/// Gate for [`CircuitService::CmuxTuiSession`]'s unix socket.
#[async_trait]
pub trait SessionGate: Send + Sync + 'static {
    /// Socket for dialer `from` (Noise-proven `daemonId`), or why not.
    async fn admit(&self, from: &str) -> Result<std::path::PathBuf, ServiceRefusal>;
}

/// Gate for [`CircuitService::MachineCall`] and its handler stream.
#[async_trait]
pub trait MachineCallGate: Send + Sync + 'static {
    /// Our end, handler reading the other, for dialer `from` (Noise-proven); or why not.
    async fn open(&self, from: &str) -> Result<HubStream, ServiceRefusal>;
}

/// `service`'s hello; None for plain acpmux.
fn service_hello(service: CircuitService) -> Option<Bytes> {
    match service {
        CircuitService::Acpmux => None,
        named => Some(hello_record(named)),
    }
}

/// `service`'s `peer_services` name (the hello word); cmux-tui's daemon, pipe and session
/// all advertise `cmux-tui`.
pub fn service_name(service: CircuitService) -> &'static str {
    match service {
        CircuitService::Acpmux => ACPMUX_SERVICE,
        CircuitService::CmuxTui { .. }
        | CircuitService::CmuxTuiResume { .. }
        | CircuitService::CmuxTuiSession => CMUX_TUI_SERVICE,
        CircuitService::Consent => CONSENT_SERVICE,
        CircuitService::MachineCall => MACHINE_CALL_SERVICE,
        CircuitService::TransferSource => TRANSFER_SERVICE,
        CircuitService::Echo => ECHO_SERVICE,
        CircuitService::LaneGhBroker => LANE_GH_BROKER_SERVICE,
        CircuitService::DirectOffer => punch::DIRECT_OFFER_SERVICE,
        CircuitService::IrohAddr => IROH_ADDR_SERVICE,
    }
}

/// Echoes every byte a circuit's stream sends until it ends, in process.
fn echo_stream() -> HubStream {
    let (ours, theirs) = tokio::io::duplex(DUPLEX_BYTES);
    tickets::scope().spawn_named("hub carrier echo", async move {
        let (mut read, mut write) = tokio::io::split(theirs);
        let _ = tokio::io::copy(&mut read, &mut write).await;
        let _ = write.shutdown().await;
    });
    ours
}

/// Hello for `service`; kept streams name acpmux too.
fn hello_record(service: CircuitService) -> Bytes {
    let body = match service {
        CircuitService::Acpmux => serde_json::json!({"service": ACPMUX_SERVICE}),
        CircuitService::CmuxTui { port } => {
            serde_json::json!({"service": CMUX_TUI_SERVICE, "port": port})
        }
        CircuitService::CmuxTuiResume { port } => {
            serde_json::json!({"service": CMUX_TUI_SERVICE, "port": port, "target": RESUME_TARGET})
        }
        CircuitService::CmuxTuiSession => {
            serde_json::json!({"service": CMUX_TUI_SERVICE, "target": SESSION_TARGET})
        }
        CircuitService::Consent => serde_json::json!({"service": CONSENT_SERVICE}),
        CircuitService::MachineCall => serde_json::json!({"service": MACHINE_CALL_SERVICE}),
        CircuitService::TransferSource => serde_json::json!({"service": TRANSFER_SERVICE}),
        CircuitService::Echo => serde_json::json!({"service": ECHO_SERVICE}),
        CircuitService::LaneGhBroker => serde_json::json!({"service": LANE_GH_BROKER_SERVICE}),
        CircuitService::IrohAddr => serde_json::json!({"service": IROH_ADDR_SERVICE}),
        CircuitService::DirectOffer => serde_json::json!({"service": punch::DIRECT_OFFER_SERVICE}),
    };
    let mut record = SERVICE_HELLO.to_vec();
    record.extend_from_slice(body.to_string().as_bytes());
    Bytes::from(record)
}

/// Service a first record names: None (acpmux), it, or a parse refusal.
fn named_service(first: &[u8]) -> Option<Result<CircuitService, ServiceRefusal>> {
    let body = first.strip_prefix(SERVICE_HELLO)?;
    let unknown = || {
        ServiceRefusal::new("service.unknown", "the circuit named no service this machine serves")
    };
    if first.len() > MAX_HELLO_BYTES {
        return Some(Err(unknown()));
    }
    let Ok(hello) = serde_json::from_slice::<serde_json::Value>(body) else {
        return Some(Err(unknown()));
    };
    let port =
        hello.get("port").and_then(serde_json::Value::as_u64).and_then(|p| u16::try_from(p).ok());
    let target = hello.get("target").and_then(serde_json::Value::as_str);
    Some(match (hello.get("service").and_then(serde_json::Value::as_str), port, target) {
        (Some(CMUX_TUI_SERVICE), Some(port), None) if port != 0 => {
            Ok(CircuitService::CmuxTui { port })
        }
        (Some(CMUX_TUI_SERVICE), Some(port), Some(RESUME_TARGET)) if port != 0 => {
            Ok(CircuitService::CmuxTuiResume { port })
        }
        (Some(CMUX_TUI_SERVICE), None, Some(SESSION_TARGET)) if hello.get("port").is_none() => {
            Ok(CircuitService::CmuxTuiSession)
        }
        (Some(CONSENT_SERVICE), None, None) if hello.get("port").is_none() => {
            Ok(CircuitService::Consent)
        }
        (Some(MACHINE_CALL_SERVICE), None, None) if hello.get("port").is_none() => {
            Ok(CircuitService::MachineCall)
        }
        (Some(TRANSFER_SERVICE), None, None) if hello.get("port").is_none() => {
            Ok(CircuitService::TransferSource)
        }
        (Some(ECHO_SERVICE), None, None) if hello.get("port").is_none() => Ok(CircuitService::Echo),
        (Some(ACPMUX_SERVICE), None, None) if hello.get("port").is_none() => {
            Ok(CircuitService::Acpmux)
        }
        (Some(LANE_GH_BROKER_SERVICE), None, None) if hello.get("port").is_none() => {
            Ok(CircuitService::LaneGhBroker)
        }
        (Some(IROH_ADDR_SERVICE), None, None) if hello.get("port").is_none() => {
            Ok(CircuitService::IrohAddr)
        }
        (Some(punch::DIRECT_OFFER_SERVICE), None, None) if hello.get("port").is_none() => {
            Ok(CircuitService::DirectOffer)
        }
        _ => Err(unknown()),
    })
}

/// The answer record to a hello: `{"ok":true}`, or the refusal.
fn service_answer(answer: &Result<(), ServiceRefusal>) -> Bytes {
    let value = match answer {
        Ok(()) => serde_json::json!({"ok": true}),
        Err(refusal) => serde_json::json!({
            "ok": false, "reason": refusal.reason, "error": refusal.message,
        }),
    };
    Bytes::from(value.to_string())
}

/// Redial an unanswered kept open ([`mux::UNANSWERED`]) fresh? Only with no early bytes
/// (none reach the service twice) and only for no-consent services (acpmux, echo, iroh
/// address, punch offer); others could ask the owner twice.
fn unanswered_retries(
    hello: &[u8],
    early: &[u8],
    opened: &Result<Result<HubStream, ServiceRefusal>, mux::OpenFailed>,
) -> bool {
    let unanswered = matches!(
        opened,
        Ok(Err(refusal)) if refusal.reason == "service.bad_answer" && refusal.message == mux::UNANSWERED
    );
    unanswered
        && early.is_empty()
        && matches!(
            named_service(hello),
            Some(Ok(CircuitService::Acpmux
                | CircuitService::Echo
                | CircuitService::IrohAddr
                | CircuitService::DirectOffer))
        )
}

/// [`unanswered_retries`]'s reason.
const UNANSWERED_FRESH: &str = "the kept circuit's open went unanswered";

/// The far end's answer record, read back.
fn read_service_answer(record: &[u8]) -> Result<(), ServiceRefusal> {
    let bad = || ServiceRefusal::new("service.bad_answer", "the machine sent no service answer");
    if record.len() > MAX_HELLO_BYTES {
        return Err(bad());
    }
    let value: serde_json::Value = serde_json::from_slice(record).map_err(|_| bad())?;
    if value.get("ok").and_then(serde_json::Value::as_bool) == Some(true) {
        return Ok(());
    }
    let text = |key: &str| value.get(key).and_then(serde_json::Value::as_str).map(str::to_owned);
    Err(ServiceRefusal {
        reason: text("reason").ok_or_else(bad)?,
        message: text("error").unwrap_or_else(|| "the machine refused the service".into()),
    })
}

/// Ticket source: platform or test relay.
#[async_trait]
pub trait Tickets: Send + Sync + 'static {
    /// A Register ticket for this machine's own slot, with the keys it lets in.
    async fn register(&self) -> Result<CarrierAnswer, String>;
    /// A Connect ticket for the slot of the machine whose hub `daemonId` is `peer`.
    async fn connect(&self, peer: &str) -> Result<CarrierAnswer, String>;
    /// A Connect ticket asked now, never a kept one: after the relay refused one.
    async fn connect_fresh(&self, peer: &str) -> Result<CarrierAnswer, String> {
        self.connect(peer).await
    }
    /// Pre-minted Connects for allowed peers (RFD 0039 cut 5), or `None`.
    async fn connects(&self) -> Result<Option<Vec<CarrierAnswer>>, String> {
        Ok(None)
    }
    /// For logs: the hub's origin, no token.
    fn shown(&self) -> String {
        "the hub".into()
    }
}

/// Relay drops callback errors; log the hub's reason here (Register or Connect).
fn log_ticket_renewal_failure(operation: &str, reason: &str) {
    let reason = crate::mesh_http::ticket_failure_reason(reason);
    tracing::warn!("hub carrier: {operation} ticket renewal failed: {reason}");
}

/// Backoff cap; doubles from 1 s.
const REGISTER_WAIT_MAX: Duration = Duration::from_secs(60);

/// Info line cadence while the hub refuses, after the first warn. By time: one ask takes ms
/// to 30 s (hub call bound). At the 60 s cap, ~1 per 8-10 asks, 6/hour; never 10 min stale.
const REFUSAL_SAID_EVERY: Duration = Duration::from_secs(600);
/// [`HubCarrier::keep_reopening`] scan; no I/O unless one ended.
const REOPEN_SCAN: Duration = Duration::from_secs(1);

/// The carrier's timings.
#[derive(Debug, Clone, Copy)]
pub struct Timings {
    /// One relay control step: register, allocate, join.
    pub control: Duration,
    /// The Noise exchange.
    pub handshake: Duration,
    /// How often a serving carrier checks that its key is still the machine's.
    pub key_check: Duration,
    /// Wait for the far machine to join; a serving carrier answers in well under 1 s, so past
    /// this the dial reports it not serving.
    pub peer_join: Duration,
    /// Ping period (`hub_carrier_mux.rs`); 2 silent ones close.
    pub keepalive: Duration,
    /// How long a kept circuit with no stream stays open.
    pub kept_idle: Duration,
    /// Downtime before moving to the next relay, if named (`hub_carrier_rehome.rs`).
    pub rehome_after: Duration,
}

impl Default for Timings {
    fn default() -> Self {
        Self {
            control: Duration::from_secs(10),
            handshake: Duration::from_secs(10),
            key_check: Duration::from_secs(30),
            peer_join: Duration::from_secs(6),
            keepalive: Duration::from_secs(30),
            // Relay drops 10-min-idle circuits (`relays/cloudflare-do/src/abuse.rs`). At 10 min, each
            // 15-min NOW weft probe and peer ssh paid a new circuit (0.6 s p50, 0.86 s p95,
            // 2026-11-24) vs 0.086 s kept; idle costs one 30 s ping.
            kept_idle: Duration::from_secs(3600),
            // A restarting relay is back in ~1 s; past this, the host moves.
            rehome_after: Duration::from_secs(3),
        }
    }
}

/// False once the node key was replaced.
pub type KeyCheck = Arc<dyn Fn(&[u8; 32]) -> bool + Send + Sync>;

/// Relay load (`acpmux peers --json`).
#[derive(Debug, Default)]
pub struct Stats {
    pub dials: AtomicU64,
    pub accepted: AtomicU64,
    /// Plaintext bytes this machine sent and received over the carrier.
    pub sent: AtomicU64,
    pub received: AtomicU64,
    /// Relay records (one Noise record each) both ways.
    pub records: AtomicU64,
    /// Reopens by [`HubCarrier::keep_reopening`].
    pub kept_reopens: AtomicU64,
    /// Kept-stream dials (`hub_carrier_mux.rs`).
    pub kept_opens: AtomicU64,
    /// Kept circuits opened.
    pub kept_circuits: AtomicU64,
    /// Re-homings of our own slot.
    pub rehomes: AtomicU64,
}

/// Circuit steps (`RUST_LOG=acpmux::hub_carrier=debug`).
#[derive(Debug, Clone, Copy, Default)]
pub struct DialStages {
    /// The platform's Connect ticket (`POST /v1/mesh/carrier`).
    pub ticket: Duration,
    /// TCP, TLS, WebSocket, allocate answer.
    pub relay: Duration,
    /// Far machine's join (its socket open).
    pub peer_join: Duration,
    /// Noise XX, the far machine's accept included.
    pub noise: Duration,
    /// The service hello and its answer (the far machine's admission included).
    pub answer: Duration,
}

/// `gauges.carrier.calls`: bulk (ssh, scp, ports) or cheap, kept or new (RFD 0056 part 5).
fn record_call(lane: CircuitLane, kept: bool) {
    crate::gauges::carrier::global().call(lane == CircuitLane::Bulk, kept);
}

impl DialStages {
    pub fn total(&self) -> Duration {
        self.ticket + self.relay + self.peer_join + self.noise + self.answer
    }

    /// Log into `gauges.carrier`; a plain acpmux link's zero answer is no sample.
    fn log(&self, daemon: &str, kind: &str) {
        crate::gauges::carrier::global().circuit(&crate::gauges::carrier::Stages {
            ticket: self.ticket,
            relay: self.relay,
            peer_join: self.peer_join,
            noise: self.noise,
            answer: (!self.answer.is_zero()).then_some(self.answer),
        });
        let ms = |d: Duration| d.as_secs_f64() * 1e3;
        tracing::debug!(
            machine = %daemon.get(..8).unwrap_or(daemon),
            kind,
            ticket_ms = ms(self.ticket),
            relay_ms = ms(self.relay),
            peer_join_ms = ms(self.peer_join),
            noise_ms = ms(self.noise),
            answer_ms = ms(self.answer),
            total_ms = ms(self.total()),
            "hub carrier: a circuit opened"
        );
    }
}

/// A dial's report (`_acpmux/remote.pipe`).
#[derive(Debug, Clone, Copy, Default)]
pub struct DialReport {
    /// Rode an open kept circuit.
    pub kept: bool,
    /// Its new circuit's stages, if any.
    pub circuit: Option<DialStages>,
    /// The stream's OPEN to its ANSWER on an already-open kept circuit.
    pub stream: Duration,
    /// Relay or `hub_carrier_direct.rs`.
    pub via: direct::Via,
    /// Bytes sent with the OPEN ([`HubCarrier::dial_service_early`]).
    pub early: usize,
}

impl DialReport {
    /// `{"circuit": "kept"|"new"|"plain", "ms": {...}}`, milliseconds per step.
    pub fn to_json(&self) -> serde_json::Value {
        let mut json = self.steps_json();
        if let Some(object) = json.as_object_mut() {
            object.insert("path".into(), self.via.name().into());
            if self.early > 0 {
                object.insert("early".into(), self.early.into());
            }
        }
        json
    }

    fn steps_json(&self) -> serde_json::Value {
        let ms = |d: Duration| (d.as_secs_f64() * 1e4).round() / 10.0;
        match (self.kept, self.circuit) {
            (true, _) => serde_json::json!({"circuit": "kept", "ms": {"stream": ms(self.stream)}}),
            (false, Some(st)) => serde_json::json!({
                "circuit": "new",
                "ms": {
                    "ticket": ms(st.ticket), "relay": ms(st.relay), "peer_join": ms(st.peer_join),
                    "noise": ms(st.noise), "answer": ms(st.answer), "total": ms(st.total()),
                },
            }),
            (false, None) => serde_json::json!({"circuit": "unknown"}),
        }
    }
}

/// How a dial on the kept circuit went.
enum KeptOpen {
    Stream(HubStream),
    /// The far machine refused the service: the dial's answer.
    Refused(ServiceRefusal),
    /// Never opened; plain fares no better.
    Failed(String),
    /// Failed after early bytes; no redial ([`mux::OpenFailed::early_out`]).
    Lost(String),
    /// No kept circuit for this one: take a plain circuit.
    Plain(String),
}

/// One machine's hub carrier: its key, its ticket source and its peer routes.
pub struct HubCarrier {
    /// Connects via [`Self::ticket_cache`].
    tickets: Arc<dyn Tickets>,
    /// Per-peer Connect, off-dial (cut 5).
    ticket_cache: Arc<tickets::TicketCache>,
    /// Whether the pre-mint loop ([`tickets::TicketCache::premint_until`]) runs.
    preminting: std::sync::atomic::AtomicBool,
    /// The node key as a Noise static key; [`Self::rekey`] puts the next one in.
    identity: RwLock<StaticIdentity>,
    /// [`Self::rekey`]s; serve re-registers.
    generation: AtomicU64,
    rekeyed: tokio::sync::Notify,
    routes: Mutex<HashMap<String, String>>,
    /// Keys the last Register ticket let in (`peers`).
    allowed: Arc<RwLock<HashSet<[u8; 32]>>>,
    /// Their services (`peer_services`) by base64 key; empty if none named.
    peer_services: Arc<RwLock<HashMap<String, HashSet<String>>>>,
    timings: Timings,
    stats: Arc<Stats>,
    key_check: Option<KeyCheck>,
    /// cmux-tui remote gate; none refuses.
    cmux_tui: RwLock<Option<Arc<dyn CmuxTuiGate>>>,
    /// Own session daemon gate; none refuses.
    session: RwLock<Option<Arc<dyn SessionGate>>>,
    /// Whether a circuit may reach this machine's consent service; none refuses it.
    consent: RwLock<Option<Arc<dyn crate::consent_grant_service::ConsentGate>>>,
    /// Machine-call gate; None refuses.
    machine_call: RwLock<Option<Arc<dyn MachineCallGate>>>,
    /// Move-page gate; none refuses.
    transfer: RwLock<Option<Arc<dyn TransferGate>>>,
    /// Whether a stream may reach this machine's lane-gh broker; none refuses it.
    lane_gh_broker: RwLock<Option<Arc<dyn broker::LaneGhBrokerGate>>>,
    /// Why retries can't heal us (`credential-unavailable`); [`Self::serve_reason`].
    serve_reason: RwLock<Option<OfflineReason>>,
    /// Per-machine kept mux circuits.
    kept: mux::KeptCircuits,
    /// Its loss closes kept circuits.
    alive: Arc<()>,
    /// Off only to mimic old acpmux ([`Self::serve_kept_circuits`]).
    serves_kept: std::sync::atomic::AtomicBool,
    /// Kept-stream acpmux ([`Self::acpmux_streams`]).
    acpmux_streams: std::sync::atomic::AtomicBool,
    /// Last relay per peer, tried first.
    homes: rehome::Homes,
    /// The relay this machine's own slot is registered on now, once one is.
    serving_on: RwLock<Option<String>>,
    /// LAN path (`hub_carrier_direct.rs`).
    direct: direct::Direct,
    /// `hub_carrier_iroh.rs`; off unless `irohDirect`.
    iroh: iroh_path::Iroh,
    /// Relay RTTs (`hub_carrier_placed.rs`).
    nearest: Arc<placed::Nearest>,
}

impl std::fmt::Debug for HubCarrier {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("HubCarrier").field("key", &self.identity().fingerprint()).finish()
    }
}

/// The stream a dial returns: bytes to and from the peer's WebSocket listener.
pub type HubStream = tokio::io::DuplexStream;

impl HubCarrier {
    /// A carrier with `private_key` (the node key) as its Noise static key.
    pub fn new(tickets: Arc<dyn Tickets>, private_key: [u8; 32], timings: Timings) -> Arc<Self> {
        let ticket_cache = tickets::TicketCache::new(tickets);
        Arc::new(Self {
            tickets: Arc::new(tickets::CachedTickets(ticket_cache.clone())),
            ticket_cache,
            preminting: std::sync::atomic::AtomicBool::new(false),
            identity: RwLock::new(StaticIdentity::from_private(private_key)),
            generation: AtomicU64::new(0),
            rekeyed: tokio::sync::Notify::new(),
            routes: Mutex::new(HashMap::new()),
            allowed: Arc::default(),
            peer_services: Arc::default(),
            timings,
            stats: Arc::default(),
            key_check: None,
            cmux_tui: RwLock::new(None),
            session: RwLock::new(None),
            consent: RwLock::new(None),
            machine_call: RwLock::new(None),
            transfer: RwLock::new(None),
            lane_gh_broker: RwLock::new(None),
            serve_reason: RwLock::new(None),
            kept: mux::KeptCircuits::default(),
            alive: Arc::new(()),
            serves_kept: std::sync::atomic::AtomicBool::new(true),
            acpmux_streams: std::sync::atomic::AtomicBool::new(true),
            homes: rehome::Homes::default(),
            serving_on: RwLock::new(None),
            direct: direct::Direct::default(),
            iroh: iroh_path::Iroh::default(),
            nearest: Arc::default(),
        })
    }

    /// `check` runs per dial and `timings.key_check`; stale: refuse, unregister (condition 3).
    pub fn with_key_check(
        tickets: Arc<dyn Tickets>,
        private_key: [u8; 32],
        timings: Timings,
        check: KeyCheck,
    ) -> Arc<Self> {
        let ticket_cache = tickets::TicketCache::new(tickets);
        Arc::new(Self {
            tickets: Arc::new(tickets::CachedTickets(ticket_cache.clone())),
            ticket_cache,
            preminting: std::sync::atomic::AtomicBool::new(false),
            identity: RwLock::new(StaticIdentity::from_private(private_key)),
            generation: AtomicU64::new(0),
            rekeyed: tokio::sync::Notify::new(),
            routes: Mutex::new(HashMap::new()),
            allowed: Arc::default(),
            peer_services: Arc::default(),
            timings,
            stats: Arc::default(),
            key_check: Some(check),
            cmux_tui: RwLock::new(None),
            session: RwLock::new(None),
            consent: RwLock::new(None),
            machine_call: RwLock::new(None),
            transfer: RwLock::new(None),
            lane_gh_broker: RwLock::new(None),
            serve_reason: RwLock::new(None),
            kept: mux::KeptCircuits::default(),
            alive: Arc::new(()),
            serves_kept: std::sync::atomic::AtomicBool::new(true),
            acpmux_streams: std::sync::atomic::AtomicBool::new(true),
            homes: rehome::Homes::default(),
            serving_on: RwLock::new(None),
            direct: direct::Direct::default(),
            iroh: iroh_path::Iroh::default(),
            nearest: Arc::default(),
        })
    }

    /// Checked under the key lock: never sees a half-done [`Self::rekey`].
    pub fn key_current(&self) -> bool {
        let identity = self.identity.read().unwrap_or_else(|e| e.into_inner());
        self.key_check.as_ref().is_none_or(|check| check(&identity.public_key()))
    }

    /// This carrier's key now.
    fn identity(&self) -> StaticIdentity {
        self.identity.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Key rotation (`machine_tunnel.rs`): `promote` saves `private` under the check lock, then
    /// the carrier adopts it; no check sees a mix. Re-registers; a failed `promote` changes nothing.
    pub fn rekey<E>(
        &self,
        private: [u8; 32],
        promote: impl FnOnce() -> Result<(), E>,
    ) -> Result<(), E> {
        let mut identity = self.identity.write().unwrap_or_else(|e| e.into_inner());
        promote()?;
        *identity = StaticIdentity::from_private(private);
        drop(identity);
        // The far machines pinned the old key: its kept circuits go with it.
        self.kept.clear();
        self.direct.kept.clear();
        self.iroh.kept.clear();
        self.ticket_cache.clear();
        self.homes.clear();
        self.generation.fetch_add(1, Ordering::SeqCst);
        self.rekeyed.notify_one();
        Ok(())
    }

    /// Register-ticket peers (base64, sorted); empty before registering.
    pub fn registered_peers(&self) -> Vec<String> {
        let allowed = self.allowed.read().unwrap_or_else(|e| e.into_inner());
        let mut keys: Vec<String> =
            allowed.iter().map(|k| base64::engine::general_purpose::STANDARD.encode(k)).collect();
        keys.sort();
        keys
    }

    /// `daemon`'s advertised services; None if unnamed (no local refusal).
    pub fn peer_services(&self, daemon: &str) -> Option<Vec<String>> {
        let known = self.peer_services.read().unwrap_or_else(|e| e.into_inner());
        let mut names: Vec<String> = known.get(daemon)?.iter().cloned().collect();
        names.sort();
        Some(names)
    }

    /// Since `daemon`'s freshest kept circuit last heard anything; local (RFD 0127 cut 3). Healthy:
    /// under one [`Timings::keepalive`]. None if none open.
    pub fn link_age(&self, daemon: &str) -> Option<Duration> {
        self.kept.live(daemon).iter().map(|mux| mux.heard_age()).min()
    }

    /// This machine's key as the hub knows it (`daemonId`): standard base64.
    pub fn public_key(&self) -> String {
        base64::engine::general_purpose::STANDARD.encode(self.identity().public_key())
    }

    pub fn stats(&self) -> &Stats {
        &self.stats
    }

    /// Reach peer `name` at the machine whose hub `daemonId` is `daemon`.
    pub fn set_route(&self, name: &str, daemon: &str) {
        self.routes.lock().unwrap_or_else(|e| e.into_inner()).insert(name.into(), daemon.into());
    }

    /// The daemon id peer `name` is reached at, when one was named.
    pub fn route(&self, name: &str) -> Option<String> {
        self.routes.lock().unwrap_or_else(|e| e.into_inner()).get(name).cloned()
    }

    /// Key for join name or hostname `name` ([`tickets::TicketCache::named`]), any team.
    pub fn lent_machine(&self, name: &str) -> Option<String> {
        self.ticket_cache.named(name)
    }

    /// Let circuits reach this machine's cmux-tui remote daemon as `gate` decides.
    pub fn set_cmux_tui_gate(&self, gate: Arc<dyn CmuxTuiGate>) {
        *self.cmux_tui.write().unwrap_or_else(|e| e.into_inner()) = Some(gate);
    }

    fn cmux_tui_gate(&self) -> Option<Arc<dyn CmuxTuiGate>> {
        self.cmux_tui.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Set the session daemon gate.
    pub fn set_session_gate(&self, gate: Arc<dyn SessionGate>) {
        *self.session.write().unwrap_or_else(|e| e.into_inner()) = Some(gate);
    }

    fn session_gate(&self) -> Option<Arc<dyn SessionGate>> {
        self.session.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Let circuits reach this machine's consent service as `gate` decides.
    pub fn set_consent_gate(&self, gate: Arc<dyn crate::consent_grant_service::ConsentGate>) {
        *self.consent.write().unwrap_or_else(|e| e.into_inner()) = Some(gate);
    }

    /// Set the machine-call gate.
    pub fn set_machine_call_gate(&self, gate: Arc<dyn MachineCallGate>) {
        *self.machine_call.write().unwrap_or_else(|e| e.into_inner()) = Some(gate);
    }

    fn machine_call_gate(&self) -> Option<Arc<dyn MachineCallGate>> {
        self.machine_call.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Let circuits read the pages of this machine's moves as `gate` decides.
    pub fn set_transfer_gate(&self, gate: Arc<dyn TransferGate>) {
        *self.transfer.write().unwrap_or_else(|e| e.into_inner()) = Some(gate);
    }

    fn transfer_gate(&self) -> Option<Arc<dyn TransferGate>> {
        self.transfer.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// lane-gh broker gate (RFD 0127 cut 2).
    pub fn set_lane_gh_broker_gate(&self, gate: Arc<dyn broker::LaneGhBrokerGate>) {
        *self.lane_gh_broker.write().unwrap_or_else(|e| e.into_inner()) = Some(gate);
    }

    fn lane_gh_broker_gate(&self) -> Option<Arc<dyn broker::LaneGhBrokerGate>> {
        self.lane_gh_broker.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Noise stream to `daemon`, key pinned to `peer_key`; caller speaks WebSocket.
    pub async fn dial(&self, daemon: &str) -> Result<HubStream, String> {
        self.dial_service(daemon, CircuitService::Acpmux).await
    }

    /// Kept `lane` circuit open: [`Self::dial_service_on`] asks the relay nothing.
    pub fn kept_live(&self, daemon: &str, lane: CircuitLane) -> bool {
        self.kept.has_live(daemon, lane) || self.direct.kept.has_live(daemon, lane)
    }

    /// [`Self::dial`] to `service`. Non-acpmux services are named in the first record; returns
    /// on reach or refusal. Rides the [`CircuitLane`] kept circuit as a stream if the machine
    /// keeps one (`hub_carrier_mux.rs`), else a plain circuit.
    pub async fn dial_service(
        &self,
        daemon: &str,
        service: CircuitService,
    ) -> Result<HubStream, String> {
        self.dial_service_on(daemon, service, CircuitLane::of(service)).await
    }

    /// [`Self::dial_service`], and where its time went ([`DialReport`]).
    pub async fn dial_service_reported(
        &self,
        daemon: &str,
        service: CircuitService,
    ) -> Result<(HubStream, DialReport), String> {
        self.dial_service_early(daemon, service, &[]).await
    }

    /// [`Self::dial_service_reported`] with first bytes `early` (as `lane-gh` to its broker).
    /// On a kept circuit they ride the OPEN: reply in one round trip, not two; elsewhere they
    /// follow the answer. No redial once they left (maybe acted on).
    /// At most [`Self::EARLY_BYTES`] ride it; the rest follow.
    pub async fn dial_service_early(
        &self,
        daemon: &str,
        service: CircuitService,
        early: &[u8],
    ) -> Result<(HubStream, DialReport), String> {
        let mut report = DialReport::default();
        let (pipelined, rest) = early.split_at(early.len().min(Self::EARLY_BYTES));
        let mut stream = self
            .dial_service_report_early(
                daemon,
                service,
                CircuitLane::of(service),
                pipelined,
                &mut report,
            )
            .await?;
        if !rest.is_empty() {
            stream.write_all(rest).await.map_err(|e| e.to_string())?;
        }
        Ok((stream, report))
    }

    /// The most bytes [`Self::dial_service_early`] sends behind a stream's OPEN.
    pub const EARLY_BYTES: usize = mux::EARLY_BYTES;

    /// [`Self::dial_service`] forced to `lane`.
    pub async fn dial_service_on(
        &self,
        daemon: &str,
        service: CircuitService,
        lane: CircuitLane,
    ) -> Result<HubStream, String> {
        self.dial_service_report(daemon, service, lane, &mut DialReport::default()).await
    }

    async fn dial_service_report(
        &self,
        daemon: &str,
        service: CircuitService,
        lane: CircuitLane,
        report: &mut DialReport,
    ) -> Result<HubStream, String> {
        self.dial_service_report_early(daemon, service, lane, &[], report).await
    }

    /// One try; returns capacity refusals too.
    async fn dial_service_once(
        &self,
        daemon: &str,
        service: CircuitService,
        lane: CircuitLane,
        early: &[u8],
        report: &mut DialReport,
    ) -> Result<HubStream, String> {
        if !self.key_current() {
            return Err("the node key was replaced; this carrier is stopped".into());
        }
        if let Some(refusal) = self.advertised_off(daemon, service) {
            return Err(refusal.to_string());
        }
        let after_answer = |mut stream: HubStream| async move {
            if !early.is_empty() {
                stream.write_all(early).await.map_err(|e| e.to_string())?;
            }
            Ok::<_, String>(stream)
        };
        let Some(hello) = service_hello(service) else {
            return after_answer(self.dial_acpmux(daemon, lane).await?).await;
        };
        match self.direct_open(daemon, lane, hello.clone(), early, report).await {
            Some(KeptOpen::Stream(stream)) => return Ok(stream),
            Some(KeptOpen::Refused(refusal)) => return Err(refusal.to_string()),
            Some(KeptOpen::Lost(e)) => return Err(e),
            _ => {}
        }
        match self.iroh_open(daemon, lane, hello.clone(), early, report).await {
            Some(KeptOpen::Stream(stream)) => return Ok(stream),
            Some(KeptOpen::Refused(refusal)) => return Err(refusal.to_string()),
            Some(KeptOpen::Lost(e)) => return Err(e),
            _ => {}
        }
        match self.kept_open(daemon, lane, hello.clone(), early, report, Path::Relay).await {
            KeptOpen::Stream(stream) => return Ok(stream),
            KeptOpen::Refused(refusal) => return Err(refusal.to_string()),
            KeptOpen::Failed(e) | KeptOpen::Lost(e) => return Err(e),
            KeptOpen::Plain(why) => {
                tracing::debug!("hub carrier: a plain circuit for this dial: {why}");
            }
        }
        match self.plain_service(daemon, hello, report).await? {
            Ok(secure) => {
                record_call(lane, false);
                after_answer(self.carry_plain(secure)).await
            }
            Err(refusal) => Err(refusal.to_string()),
        }
    }

    /// `service.off`, no dial, when `daemon`'s listed services omit `service` (as
    /// `machine.unknown`). Never for acpmux.
    fn advertised_off(&self, daemon: &str, service: CircuitService) -> Option<ServiceRefusal> {
        if service == CircuitService::Acpmux {
            return None;
        }
        let known = self.peer_services.read().unwrap_or_else(|e| e.into_inner());
        let served = known.get(daemon)?;
        let name = service_name(service);
        (!served.contains(name)).then(|| {
            ServiceRefusal::new(
                "service.off",
                format!("the machine's registration lists no {name} service; not dialed"),
            )
        })
    }

    /// An acpmux link to `daemon`: a stream on the kept circuit its hub probe shares, else a
    /// plain hello-less circuit. A `service.unknown` refusal (older peer) goes plain for
    /// [`mux::NO_MUX_ASK_AGAIN`].
    async fn dial_acpmux(&self, daemon: &str, lane: CircuitLane) -> Result<HubStream, String> {
        if self.acpmux_streams.load(Ordering::SeqCst) {
            let slot = self.kept.slot(daemon, lane);
            let refused_until = slot.lock().await.no_acpmux_until;
            if refused_until.is_none_or(|until| Instant::now() >= until) {
                let hello = hello_record(CircuitService::Acpmux);
                let mut report = DialReport::default();
                if let Some(KeptOpen::Stream(stream)) =
                    self.direct_open(daemon, lane, hello.clone(), &[], &mut report).await
                {
                    return Ok(stream);
                }
                if let Some(KeptOpen::Stream(stream)) =
                    self.iroh_open(daemon, lane, hello.clone(), &[], &mut report).await
                {
                    return Ok(stream);
                }
                match self.kept_open(daemon, lane, hello, &[], &mut report, Path::Relay).await {
                    KeptOpen::Stream(stream) => return Ok(stream),
                    KeptOpen::Refused(refusal) => {
                        tracing::debug!(
                            "hub carrier: the machine takes no acpmux streams: {refusal}"
                        );
                        if refusal.reason == "service.unknown" {
                            slot.lock().await.no_acpmux_until =
                                Some(Instant::now() + mux::NO_MUX_ASK_AGAIN);
                        }
                    }
                    // No circuit opened; plain wouldn't either, and would double dials.
                    KeptOpen::Failed(e) | KeptOpen::Lost(e) => return Err(e),
                    KeptOpen::Plain(why) => {
                        tracing::debug!("hub carrier: a plain circuit for this acpmux dial: {why}");
                    }
                }
            }
        }
        crate::gauges::bump(&crate::gauges::links().hub_plain_dials);
        let (secure, stages) = self.open_circuit(daemon).await?;
        stages.log(daemon, "plain");
        record_call(lane, false);
        Ok(self.carry_plain(secure))
    }

    /// `hello`-answered plain circuit, or the refusal.
    async fn plain_service(
        &self,
        daemon: &str,
        hello: Bytes,
        report: &mut DialReport,
    ) -> Result<Result<cmux_remote::crypto::SecureLink, ServiceRefusal>, String> {
        crate::gauges::bump(&crate::gauges::links().hub_plain_dials);
        let (secure, mut stages) = self.open_circuit(daemon).await?;
        let answered = Instant::now();
        let answer = Self::ask_service(&secure, hello, self.timings.handshake).await;
        stages.answer = answered.elapsed();
        stages.log(daemon, "plain");
        *report = DialReport {
            kept: false,
            circuit: Some(stages),
            stream: Duration::ZERO,
            via: direct::Via::Hub,
            early: 0,
        };
        match answer {
            Ok(Ok(())) => Ok(Ok(secure)),
            Ok(Err(refusal)) => {
                let _ = secure.close().await;
                Ok(Err(refusal))
            }
            Err(e) => {
                let _ = secure.close().await;
                Err(e)
            }
        }
    }

    /// Send `hello` as a circuit's first record and read the answer.
    async fn ask_service(
        secure: &cmux_remote::crypto::SecureLink,
        hello: Bytes,
        wait: Duration,
    ) -> Result<Result<(), ServiceRefusal>, String> {
        secure.send(hello).await.map_err(|e| e.to_string())?;
        let answer = tokio::time::timeout(wait, secure.receive())
            .await
            .map_err(|_| "the machine did not answer the service hello in time".to_owned())?
            .map_err(|e| e.to_string())?
            .ok_or_else(|| "the machine closed the circuit before answering".to_owned())?;
        Ok(read_service_answer(&answer))
    }

    fn carry_plain(&self, secure: cmux_remote::crypto::SecureLink) -> HubStream {
        self.stats.dials.fetch_add(1, Ordering::Relaxed);
        let (ours, theirs) = tokio::io::duplex(DUPLEX_BYTES);
        let stats = self.stats.clone();
        tokio::spawn(async move { pump(Box::new(secure), theirs, &stats).await });
        ours
    }

    /// Stream on the `lane` kept circuit, opened if none; a failing one reopens once.
    async fn kept_open(
        &self,
        daemon: &str,
        lane: CircuitLane,
        hello: Bytes,
        early: &[u8],
        report: &mut DialReport,
        path: Path,
    ) -> KeptOpen {
        let slot = match path {
            Path::Relay => self.kept.slot(daemon, lane),
            Path::Direct(_) | Path::Punched => self.direct.kept.slot(daemon, lane),
            Path::Iroh => self.iroh.kept.slot(daemon, lane),
        };
        let mut why = String::new();
        for _ in 0..2 {
            let mux = {
                let mut kept = slot.lock().await;
                match kept.live.clone().filter(|mux| !mux.is_closed()) {
                    Some(mux) => mux,
                    None => {
                        if kept.no_mux_until.is_some_and(|until| Instant::now() < until) {
                            return KeptOpen::Plain("the machine keeps no circuits".into());
                        }
                        // Parallel dials share this open; no plain dial beside it (consent asked once).
                        let (mux, said, mut stages) = match self.open_kept(daemon, lane, path).await
                        {
                            Ok(opened) => opened,
                            Err(e) => return KeptOpen::Failed(e),
                        };
                        // OPEN rides behind the `mux` hello: no extra round trip vs plain.
                        let asked = Instant::now();
                        let wait = self.timings.handshake;
                        let (first, said) = tokio::join!(
                            mux.open(hello.clone(), early, wait),
                            tokio::time::timeout(wait, said)
                        );
                        stages.answer = asked.elapsed();
                        stages.log(daemon, lane.name());
                        *report = DialReport {
                            kept: false,
                            circuit: Some(stages),
                            stream: Duration::ZERO,
                            via: direct::Via::Hub,
                            early: early.len(),
                        };
                        let early_out = first.as_ref().err().is_some_and(|e| e.early_out);
                        match said {
                            Ok(Ok(Ok(()))) => {
                                self.stats.kept_circuits.fetch_add(1, Ordering::Relaxed);
                                if kept.held {
                                    mux.hold();
                                }
                                kept.live = Some(mux.clone());
                                kept.path = Some(path);
                                kept.reopen_at = None;
                                kept.saved_since = None;
                            }
                            // `mux` hello refused: early bytes never read.
                            Ok(Ok(Err(refusal))) => {
                                mux.close().await;
                                tracing::debug!(
                                    "hub carrier: the machine keeps no circuits: {refusal}"
                                );
                                kept.no_mux_until = Some(Instant::now() + mux::NO_MUX_ASK_AGAIN);
                                return KeptOpen::Plain("the machine keeps no circuits".into());
                            }
                            Ok(Err(_)) | Err(_) => {
                                mux.close().await;
                                let why = mux.ended().unwrap_or_else(|| {
                                    "the machine did not answer the kept circuit's hello".into()
                                });
                                return if early_out {
                                    KeptOpen::Lost(why)
                                } else {
                                    KeptOpen::Failed(why)
                                };
                            }
                        }
                        if unanswered_retries(&hello, early, &first) {
                            return KeptOpen::Plain(UNANSWERED_FRESH.into());
                        }
                        match first {
                            Ok(Ok(stream)) => {
                                record_call(lane, false);
                                return KeptOpen::Stream(stream);
                            }
                            Ok(Err(refusal)) => return KeptOpen::Refused(refusal),
                            Err(e) if e.early_out => {
                                mux.close().await;
                                return KeptOpen::Lost(e.why);
                            }
                            Err(e) => {
                                mux.close().await;
                                why = e.why;
                                continue;
                            }
                        }
                    }
                }
            };
            let asked = Instant::now();
            // Hedge after `KEPT_HEDGE`: `hub_carrier_kept_hedge.rs`.
            let opened = if early.is_empty() {
                match self.open_or_replace(&mux, &slot, daemon, lane, path, hello.clone()).await {
                    hedge::Hedged::Old(opened) => opened,
                    hedge::Hedged::Replaced => continue,
                    hedge::Hedged::Failed(e) => {
                        mux.close().await;
                        return KeptOpen::Failed(e);
                    }
                }
            } else {
                mux.open(hello.clone(), early, self.timings.handshake).await
            };
            *report = DialReport {
                kept: true,
                circuit: None,
                stream: asked.elapsed(),
                via: direct::Via::Hub,
                early: early.len(),
            };
            // Alive but unanswered: one fresh circuit for this dial; the kept one stays.
            if unanswered_retries(&hello, early, &opened) {
                tracing::info!(
                    "hub carrier: a kept circuit's open went unanswered; dialing a fresh circuit"
                );
                return KeptOpen::Plain(UNANSWERED_FRESH.into());
            }
            if matches!(opened, Ok(Ok(_))) {
                crate::gauges::carrier::global().kept_stream(report.stream);
                record_call(lane, true);
            }
            match opened {
                Ok(Ok(stream)) => return KeptOpen::Stream(stream),
                Ok(Err(refusal)) => return KeptOpen::Refused(refusal),
                Err(e) if e.early_out => {
                    tracing::info!(
                        "hub carrier: a kept circuit failed after a stream's first bytes left \
                         ({}); not sent again",
                        e.why
                    );
                    mux.close().await;
                    return KeptOpen::Lost(e.why);
                }
                Err(e) => {
                    let e = e.why;
                    tracing::info!(
                        "hub carrier: a kept circuit failed under a dial ({e}); opening it again"
                    );
                    mux.close().await;
                    why = e;
                }
            }
        }
        KeptOpen::Plain(format!("the kept circuit failed twice: {why}"))
    }

    /// `hub_carrier_direct.rs`: a kept direct stream or the peer's refusal; None (no address,
    /// or failed and held off): relay.
    async fn direct_open(
        &self,
        daemon: &str,
        lane: CircuitLane,
        hello: Bytes,
        early: &[u8],
        report: &mut DialReport,
    ) -> Option<KeptOpen> {
        // Private, else punch (`hub_carrier_punch.rs`); first dials don't wait.
        let path = match self.direct_address(daemon).await {
            Some(address) => Path::Direct(address),
            None => self.punch_path(daemon, lane)?,
        };
        let address = path;
        let miss = |carrier: &Self| match path {
            Path::Punched => carrier.direct.punch.miss(daemon),
            _ => carrier.direct.miss(daemon),
        };
        match self.kept_open(daemon, lane, hello, early, report, path).await {
            KeptOpen::Stream(stream) => {
                report.via = direct::Via::Direct;
                Some(KeptOpen::Stream(stream))
            }
            KeptOpen::Refused(refusal) if refusal.reason != "service.unknown" => {
                Some(KeptOpen::Refused(refusal))
            }
            // The far service may have read the early bytes: no relay dial repeats them.
            KeptOpen::Lost(why) => {
                tracing::info!("hub carrier direct: {address:?} failed ({why}) after early bytes");
                miss(self);
                Some(KeptOpen::Lost(why))
            }
            KeptOpen::Refused(refusal) => {
                tracing::debug!("hub carrier direct: {address:?} refused: {refusal}; the relay");
                miss(self);
                *report = DialReport::default();
                None
            }
            KeptOpen::Failed(why) | KeptOpen::Plain(why) => {
                tracing::info!("hub carrier direct: {address:?} failed ({why}); the relay");
                miss(self);
                *report = DialReport::default();
                None
            }
        }
    }

    /// `hub_carrier_iroh.rs`: a stream on its open kept circuit, or the peer's refusal; None
    /// (off, opening, or failed and held off): relay.
    async fn iroh_open(
        &self,
        daemon: &str,
        lane: CircuitLane,
        hello: Bytes,
        early: &[u8],
        report: &mut DialReport,
    ) -> Option<KeptOpen> {
        if !self.iroh_ready(daemon, lane).await {
            return None;
        }
        match self.kept_open(daemon, lane, hello, early, report, Path::Iroh).await {
            KeptOpen::Stream(stream) => {
                report.via = self.iroh.via(daemon);
                Some(KeptOpen::Stream(stream))
            }
            KeptOpen::Refused(refusal) if refusal.reason != "service.unknown" => {
                Some(KeptOpen::Refused(refusal))
            }
            KeptOpen::Lost(why) => {
                tracing::info!("hub carrier iroh: failed ({why}) after early bytes");
                self.iroh.miss(daemon);
                Some(KeptOpen::Lost(why))
            }
            KeptOpen::Refused(refusal) => {
                tracing::debug!("hub carrier iroh: refused: {refusal}; the relay");
                self.iroh.miss(daemon);
                *report = DialReport::default();
                None
            }
            KeptOpen::Failed(why) | KeptOpen::Plain(why) => {
                tracing::info!("hub carrier iroh: failed ({why}); the relay");
                self.iroh.miss(daemon);
                *report = DialReport::default();
                None
            }
        }
    }

    /// A kept circuit to `daemon` opened with the `mux` hello; answer on `said`. Older acpmux
    /// says `service.unknown`.
    async fn open_kept(
        &self,
        daemon: &str,
        lane: CircuitLane,
        path: Path,
    ) -> Result<(Arc<mux::Mux>, mux::HelloAnswer, DialStages), String> {
        crate::gauges::bump(&crate::gauges::links().hub_kept_dials);
        let (secure, stages) = match path {
            Path::Relay => self.open_circuit(daemon).await?,
            Path::Direct(address) => self.open_direct(daemon, address).await?,
            Path::Iroh => self.open_iroh(daemon).await?,
            Path::Punched => self.open_punched(daemon, lane).await?,
        };
        secure.send(mux::mux_hello()).await.map_err(|e| e.to_string())?;
        let (mux, said) = mux::start_dialer(
            Box::new(secure),
            self.stats.clone(),
            Arc::downgrade(&self.alive),
            self.timings.keepalive,
            self.timings.kept_idle,
        );
        Ok((mux, said, stages))
    }

    /// Leo, 2026-11-25: "small, chatty calls stay on whichever machine holds the files, batched
    /// over one always-open connection, never a new connection per call". Every [`REOPEN_SCAN`],
    /// reopen ended kept circuits (new: 0.5-0.9 s; stream: 0.07 s); not idle-closed
    /// ones or a machine away past `kept_idle`.
    pub fn keep_reopening(self: &Arc<Self>) {
        let carrier = Arc::downgrade(self);
        mux::spawn_reopening(async move {
            loop {
                tokio::time::sleep(REOPEN_SCAN).await;
                let Some(carrier) = carrier.upgrade() else { return };
                carrier.reopen_closed().await;
            }
        });
    }

    /// One [`Self::keep_reopening`] pass; a locked slot makes dials wait, not race.
    pub async fn reopen_closed(&self) -> usize {
        // Drop machines with nothing kept first.
        self.kept.prune();
        self.direct.kept.prune();
        self.iroh.kept.prune();
        let slots: Vec<_> = self
            .kept
            .to_reopen()
            .into_iter()
            .chain(self.direct.kept.to_reopen())
            .chain(self.iroh.kept.to_reopen())
            .collect();
        let opened =
            futures::future::join_all(slots.into_iter().map(|(daemon, lane, slot)| async move {
                self.reopen(&daemon, lane, &slot).await
            }))
            .await;
        opened.into_iter().filter(|opened| *opened).count()
    }

    async fn reopen(
        &self,
        daemon: &str,
        lane: CircuitLane,
        slot: &tokio::sync::Mutex<mux::Kept>,
    ) -> bool {
        let mut kept = slot.lock().await;
        // Quiet time: ended here, or pre-restart and not yet open.
        let quiet = match kept.live.clone() {
            Some(old) if old.wants_reopen() => old.quiet_for(),
            None if kept.saved_waiting() => {
                kept.saved_since.map_or(Duration::MAX, |at| at.elapsed())
            }
            _ => return false,
        };
        if kept.reopen_at.is_some_and(|at| Instant::now() < at) {
            return false;
        }
        let Some(path) = kept.path else { return false };
        if quiet >= self.timings.kept_idle {
            kept.live = None;
            kept.saved_since = None;
            return false;
        }
        let why = match self.open_kept(daemon, lane, path).await {
            Ok((mux, said, _)) => match tokio::time::timeout(self.timings.handshake, said).await {
                Ok(Ok(Ok(()))) => {
                    self.stats.kept_circuits.fetch_add(1, Ordering::Relaxed);
                    self.stats.kept_reopens.fetch_add(1, Ordering::Relaxed);
                    tracing::info!(daemon, ?path, "hub carrier: opened a kept circuit again");
                    if kept.held {
                        mux.hold();
                    }
                    kept.live = Some(mux);
                    kept.saved_since = None;
                    kept.reopen_at = None;
                    kept.reopen_wait = Duration::ZERO;
                    return true;
                }
                Ok(Ok(Err(refusal))) => {
                    mux.close().await;
                    kept.live = None;
                    kept.saved_since = None;
                    kept.no_mux_until = Some(Instant::now() + mux::NO_MUX_ASK_AGAIN);
                    tracing::info!(
                        daemon,
                        "hub carrier: the machine keeps no circuits now: {refusal}"
                    );
                    return false;
                }
                Ok(Err(_)) | Err(_) => {
                    mux.close().await;
                    mux.ended().unwrap_or_else(|| "no answer to the `mux` hello".into())
                }
            },
            Err(e) => e,
        };
        kept.reopen_wait =
            (kept.reopen_wait * 2).clamp(mux::REOPEN_BACKOFF_MIN, mux::REOPEN_BACKOFF_MAX);
        kept.reopen_at = Some(Instant::now() + kept.reopen_wait);
        tracing::debug!(
            daemon,
            "hub carrier: a kept circuit did not open again ({why}); next try in {:?}",
            kept.reopen_wait
        );
        false
    }

    /// `false`: kept hellos get `service.unknown`, like old acpmux; tests dialer fallback.
    #[doc(hidden)]
    pub fn serve_kept_circuits(&self, on: bool) {
        self.serves_kept.store(on, Ordering::SeqCst);
    }

    /// `false`: a pre-kept daemon: plain dials, no hello, kept acpmux streams get
    /// `service.unknown`. Tests old/new interop.
    #[doc(hidden)]
    pub fn acpmux_streams(&self, on: bool) {
        self.acpmux_streams.store(on, Ordering::SeqCst);
    }

    /// Streams riding `daemon`'s open kept circuits (cheap, bulk).
    pub fn kept_streams(&self, daemon: &str) -> Option<usize> {
        let live = self.kept.live(daemon);
        (!live.is_empty()).then(|| live.iter().map(|mux| mux.streams()).sum())
    }

    /// How many kept circuits to `daemon` are open now (at most one per lane).
    pub fn kept_circuits(&self, daemon: &str) -> usize {
        self.kept.live(daemon).len()
    }

    /// Relay-drop `daemon`'s kept circuit (tests, moved path).
    pub async fn cut_kept(&self, daemon: &str) -> bool {
        let live = self.kept.live(daemon);
        for mux in &live {
            mux.close().await;
        }
        !live.is_empty()
    }

    /// A kept-circuit link to `daemon` got no byte for `silent`: close its kept circuits
    /// equally silent (it pinged across them: dead), so the redial skips
    /// [`mux::ANSWER_SUSPECT`] on an unanswerable OPEN; ones that heard a byte stay. Under
    /// `ANSWER_SUSPECT` nothing closes. Returns the count closed.
    pub async fn close_kept_silent_for(&self, daemon: &str, silent: Duration) -> usize {
        if silent < mux::ANSWER_SUSPECT {
            return 0;
        }
        let dead: Vec<_> = [&self.kept, &self.direct.kept, &self.iroh.kept]
            .into_iter()
            .flat_map(|kept| kept.silent_for(daemon, silent))
            .collect();
        for mux in &dead {
            tracing::info!(
                "hub carrier: a link on a kept circuit heard nothing for {}ms, nor did the circuit; closing it so the redial opens a new one",
                silent.as_millis()
            );
            mux.close().await;
        }
        dead.len()
    }

    /// [`Self::dial`] for a link's replacement after `silent`: own plain circuit if
    /// `daemon`'s kept circuit was silent too (stalled; a new stream would queue behind unread
    /// bytes and retransmits). The kept one stays for the old link. Under
    /// [`mux::ANSWER_SUSPECT`]: just [`Self::dial`].
    pub async fn dial_past_silent(
        &self,
        daemon: &str,
        silent: Duration,
    ) -> Result<HubStream, String> {
        let stalled = silent >= mux::ANSWER_SUSPECT
            && [&self.kept, &self.direct.kept, &self.iroh.kept]
                .into_iter()
                .any(|kept| !kept.silent_for(daemon, silent).is_empty());
        if !stalled {
            return self.dial(daemon).await;
        }
        tracing::info!(
            "hub carrier: a replacement for a link silent {}ms; its kept circuit heard nothing either, so the replacement opens a circuit of its own",
            silent.as_millis()
        );
        crate::gauges::bump(&crate::gauges::links().hub_plain_dials);
        let (secure, stages) = self.open_circuit(daemon).await?;
        stages.log(daemon, "plain past a silent kept circuit");
        record_call(CircuitLane::of(CircuitService::Acpmux), false);
        Ok(self.carry_plain(secure))
    }

    /// Relay+Noise circuit to `daemon`, pinned `peer_key`, step times.
    pub(crate) async fn open_circuit(
        &self,
        daemon: &str,
    ) -> Result<(cmux_remote::crypto::SecureLink, DialStages), String> {
        match self.open_circuit_with(daemon, true).await {
            // No inline circuit (no free Standby) or refused: classic dial handles all (new
            // ticket, next relay, two-hop join).
            Err(e) if e.contains(EARLY_CONNECT_NOT_INLINE) => {
                self.open_circuit_with(daemon, false).await
            }
            other => other,
        }
    }

    /// [`Self::open_circuit`]; early Connect per `early`.
    async fn open_circuit_with(
        &self,
        daemon: &str,
        early: bool,
    ) -> Result<(cmux_remote::crypto::SecureLink, DialStages), String> {
        let mut stages = DialStages::default();
        let step = Instant::now();
        // No ticket: `credential-unavailable`; no carrier: [`ticket_refusal`].
        let answer = self.tickets.connect(daemon).await.map_err(|e| {
            if e.contains("machine.not_found") {
                ticket_refusal(daemon, e)
            } else {
                format!(
                    "{} no relay ticket: {e}",
                    crate::protocol::peer_state::CREDENTIAL_UNAVAILABLE
                )
            }
        })?;
        stages.ticket = step.elapsed();
        let pinned = key_bytes(answer.peer_key.as_deref().ok_or("the hub named no key to pin")?)
            .ok_or("the hub's peer key is not 32 bytes of base64")?;
        if pinned != key_bytes(daemon).unwrap_or(pinned) {
            return Err("the hub's peer key is not the one asked for".into());
        }
        // Order: nearest placed relay (unwaited, `hub_carrier_placed.rs`), last one used, then
        // the platform's; a left relay refuses `slot-offline` at once (`hub_carrier_rehome.rs`).
        // Handshake failures are the far machine's.
        let order = placed::dial_order(
            self.nearest.now(&answer.placed),
            self.homes.order(daemon, rehome::candidates(&answer)),
        );
        let mut last = String::from("the hub named no relay");
        let mut found = None;
        for relay in order {
            match self.circuit_on(daemon, &relay, &answer, early, &mut stages).await {
                Ok(circuit) => {
                    self.homes.carried(daemon, &relay);
                    found = Some(circuit);
                    break;
                }
                Err(e) => last = e,
            }
        }
        let (link, session) = found.ok_or(last)?;
        let step = Instant::now();
        // Hello rides last Noise msg; first receive checks welcome (pinned, no human wait).
        let mut handshake = self.client_handshake(pinned, self.timings.handshake)?;
        handshake.session = session;
        let secure =
            initiate_secure_link_pipelined(link, handshake).await.map_err(|e| e.to_string())?;
        stages.noise = step.elapsed();
        Ok((secure, stages))
    }

    /// Pre-Noise circuit to `daemon`'s slot on `relay`; `stages` times it.
    async fn circuit_on(
        &self,
        daemon: &str,
        relay: &str,
        answer: &CarrierAnswer,
        early: bool,
        stages: &mut DialStages,
    ) -> Result<(Box<dyn FrameLink>, SessionId), String> {
        let endpoint = relay_url(relay)?;
        // Hand ticket first, then re-ask; placed relays own theirs (`hub_carrier_placed.rs`).
        let first = Arc::new(Mutex::new(Some(Zeroizing::new(placed::ticket_on(answer, relay)))));
        let tickets = self.tickets.clone();
        let peer = daemon.to_owned();
        let on = relay.to_owned();
        let credentials = RelayCredentialSource::callback(move || {
            let first = first.lock().unwrap_or_else(|e| e.into_inner()).take();
            let tickets = tickets.clone();
            let peer = peer.clone();
            let on = on.clone();
            async move {
                match first {
                    Some(ticket) => Ok(ticket.to_string()),
                    // The relay refused the ticket in hand (or wants another): a fresh one.
                    None => tickets
                        .connect_fresh(&peer)
                        .await
                        .inspect_err(|e| log_ticket_renewal_failure("Connect", e))
                        .map(|a| placed::ticket_on(&a, &on)),
                }
            }
        });
        let provider = RelayProvider::with_credentials(
            RelayClientConfig {
                slot: answer.slot.clone(),
                ticket: String::new(),
                maximum_frame_bytes: MAX_FRAME_BYTES,
                control_timeout: self.timings.control,
            },
            credentials,
        )
        .map_err(|e| e.to_string())?;
        // `CMUX_RELAY_EARLY_CONNECT=1`: msg1 rides Connect; join times in `stages.noise`.
        let provider = if early { provider } else { provider.with_early_connect(false) };
        let session = SessionId(random_16()?);
        let step = Instant::now();
        let group = provider
            .connect(ConnectRequest {
                endpoint,
                session,
                lane_policy: LanePolicy::Single,
                routing: BTreeMap::new(),
            })
            .await
            .map_err(|e| relay_refusal(e.to_string(), self.timings.peer_join))?;
        stages.relay = step.elapsed();
        let step = Instant::now();
        let opened = tokio::time::timeout(
            self.timings.peer_join,
            group.open(LinkRequest { lane: Lane::Control, generation: 0 }),
        )
        .await;
        // The circuit is its own socket: the allocation socket is not needed past this.
        let _ = group.close().await;
        let link = opened
            .map_err(|_| carrier_not_serving(self.timings.peer_join))?
            .map_err(|e| relay_refusal(e.to_string(), self.timings.peer_join))?;
        stages.peer_join = step.elapsed();
        Ok((link, session))
    }

    /// Noise XX dialer pinned to `pinned`.
    pub(crate) fn client_handshake(
        &self,
        pinned: [u8; 32],
        handshake_timeout: Duration,
    ) -> Result<ClientHandshake, String> {
        Ok(ClientHandshake {
            identity: self.identity(),
            expected_daemon: Some(pinned),
            auth: ClientAuthMode::Enrolled,
            device_name: DEVICE_NAME.into(),
            session: SessionId(random_16()?),
            lane: Lane::Control,
            lanes: vec![Lane::Control],
            generation: 0,
            connection_attempt: ConnectionAttemptId(random_16()?),
            resume: BTreeMap::new(),
            daemon_takes_ik: false,
            early: Vec::new(),
            handshake_timeout,
        })
    }

    /// Probe: time a full dial to `daemon`, closed at once; live paths rank by it.
    pub async fn probe(&self, daemon: &str) -> Result<Duration, String> {
        let started = Instant::now();
        let stream = self.dial(daemon).await?;
        drop(stream);
        Ok(started.elapsed())
    }

    /// Register the slot, bridging circuits to loopback `websocket`; retries through
    /// outages; drop unregisters.
    pub fn serve(self: &Arc<Self>, websocket: SocketAddr) -> HubServe {
        let me = self.clone();
        let task = tokio::spawn(async move { me.serve_until_dropped(websocket).await });
        HubServe { task, lease: None, direct: None, iroh: None }
    }

    /// A [`Self::rekey`] re-registers; any other end (key swapped, bad relay) stops the carrier.
    async fn serve_until_dropped(self: Arc<Self>, websocket: SocketAddr) {
        loop {
            let generation = self.generation.load(Ordering::SeqCst);
            self.clone().serve_once(websocket, generation).await;
            if self.generation.load(Ordering::SeqCst) == generation {
                return;
            }
            tracing::info!("hub carrier: the node key was rotated; registering again");
        }
    }

    async fn serve_once(self: Arc<Self>, websocket: SocketAddr, generation: u64) {
        let allowed = self.allowed.clone();
        allowed.write().unwrap_or_else(|e| e.into_inner()).clear();
        let mut wait = Duration::from_secs(1);
        let mut attempts: u64 = 0;
        let mut last_said: Option<tokio::time::Instant> = None;
        // Logged first: an ask may take `mesh_http.rs` `CALL_WAIT` (30 s).
        tracing::info!("hub carrier: asking {} for a register ticket", self.tickets.shown());
        // Answer names relay, slot; each re-auth re-asks, so revoked keys drop next time.
        let answer = loop {
            if !self.key_current() {
                tracing::warn!(
                    "hub carrier off: the node key is no longer this machine's; not registering"
                );
                return;
            }
            attempts += 1;
            match self.tickets.register().await {
                Ok(answer) => break answer,
                Err(e) => {
                    self.set_serve_reason(Some(OfflineReason::CredentialUnavailable));
                    // Warn once; then info at most once per `REFUSAL_SAID_EVERY`.
                    let now = tokio::time::Instant::now();
                    if attempts == 1 {
                        tracing::warn!(
                            "hub carrier: no register ticket yet, retrying in {}s: {e}",
                            wait.as_secs()
                        );
                        last_said = Some(now);
                    } else if last_said
                        .is_none_or(|said| now.duration_since(said) >= REFUSAL_SAID_EVERY)
                    {
                        tracing::info!(
                            "hub carrier: still no register ticket after {attempts} attempts, next try in {}s: {e}",
                            wait.as_secs()
                        );
                        last_said = Some(now);
                    } else {
                        tracing::debug!("hub carrier: no register ticket yet: {e}");
                    }
                    tokio::time::sleep(wait).await;
                    wait = (wait * 2).min(REGISTER_WAIT_MAX);
                }
            }
        };
        if attempts > 1 {
            tracing::info!("hub carrier: a register ticket came after {attempts} attempts");
        }
        // Rehome (`hub_carrier_rehome.rs`): next relay after `rehome_after` down.
        let relays = rehome::candidates(&answer);
        let Some(mut home) = relays.first().cloned() else {
            tracing::warn!("hub carrier off: the hub named no relay");
            return;
        };
        set_allowed(&allowed, &answer.peers);
        set_peer_services(&self.peer_services, &answer);
        self.set_punch_pop_stun(&answer.stun);
        // Keep peers' Connect tickets ready (cut 5).
        if !self.preminting.swap(true, Ordering::SeqCst) {
            tickets::scope().spawn_named(
                "hub carrier ticket pre-mint",
                self.ticket_cache.clone().premint_until(Arc::downgrade(&self.alive)),
            );
        }
        // Plus the nearest reachable placed relay (`hub_carrier_placed.rs`), if any.
        let _placed = match self.nearest.nearest(&answer.placed).await {
            Some(_) => Some(self.clone().hold_placed(
                websocket,
                self.nearest.ranked(&answer.placed),
                answer.clone(),
            )),
            None => None,
        };
        let mut first = Some(Zeroizing::new(answer.ticket.clone()));
        let mut full = rehome::Full::default();
        loop {
            let served = self
                .clone()
                .serve_on(websocket, generation, &home, &answer.slot, first.take(), relays.len())
                .await;
            *self.serving_on.write().unwrap_or_else(|e| e.into_inner()) = None;
            if served == Served::Stop {
                return;
            }
            let Some(next) = rehome::next_home(&relays, &home) else { return };
            if let Served::Full(retry_after) = served {
                tracing::warn!("hub carrier: the relay is full; registering on the next one now");
                full.mark(&home, retry_after);
                full.wait_for(&next).await;
            } else {
                tracing::warn!(
                    "hub carrier: the relay stayed down over {}s; registering on the next one",
                    self.timings.rehome_after.as_secs_f32()
                );
            }
            self.stats.rehomes.fetch_add(1, Ordering::Relaxed);
            home = next;
        }
    }

    /// Serves `relay` until [`Served::Stop`], or [`Served::Rehome`] if down past `rehome_after`
    /// (`relays` > 1). `first`: ticket.
    async fn serve_on(
        self: Arc<Self>,
        websocket: SocketAddr,
        generation: u64,
        relay: &str,
        slot: &str,
        first: Option<Zeroizing<String>>,
        relays: usize,
    ) -> Served {
        let allowed = self.allowed.clone();
        let endpoint = match relay_url(relay) {
            Ok(endpoint) => endpoint,
            Err(e) => {
                tracing::warn!("hub carrier off: {e}");
                return Served::Stop;
            }
        };
        let first = Arc::new(Mutex::new(first));
        let credentials = {
            let tickets = self.tickets.clone();
            let allowed = allowed.clone();
            let services = self.peer_services.clone();
            RelayCredentialSource::callback(move || {
                let first = first.lock().unwrap_or_else(|e| e.into_inner()).take();
                let tickets = tickets.clone();
                let allowed = allowed.clone();
                let services = services.clone();
                async move {
                    if let Some(ticket) = first {
                        return Ok(ticket.to_string());
                    }
                    let answer = tickets
                        .register()
                        .await
                        .inspect_err(|e| log_ticket_renewal_failure("Register", e))?;
                    set_allowed(&allowed, &answer.peers);
                    set_peer_services(&services, &answer);
                    Ok::<_, String>(answer.ticket)
                }
            })
        };
        let incoming = Arc::new(Incoming { carrier: self.clone(), websocket, allowed });
        // Direct circuits are admitted as this registration's relay circuits are.
        self.direct.set_incoming(&incoming);
        let registration = spawn_relay_daemon_registration(
            incoming,
            RelayDaemonConfig {
                endpoint,
                slot: slot.to_owned(),
                ticket: String::new(),
                maximum_frame_bytes: MAX_FRAME_BYTES,
                control_timeout: self.timings.control,
            },
            credentials,
            "acpmux hub carrier",
        );
        let registration: RelayDaemonRegistration = match registration {
            Ok(registration) => registration,
            Err(e) => {
                tracing::warn!("hub carrier off: {e}");
                return Served::Stop;
            }
        };
        tracing::info!("hub carrier: serving on the relay as {}", self.identity().fingerprint());
        // [`HubServe`] drop or new key drops it (unregisters).
        let mut state = registration.state();
        let _registration = registration;
        let mut every = tokio::time::interval(self.timings.key_check);
        every.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        // Off once its task ends (at shutdown).
        let mut reporting = true;
        // Down since: refusal, no answer, or first try; a missing ticket is the platform's.
        let mut down_since = Some(tokio::time::Instant::now());
        loop {
            let now = state.borrow_and_update().clone();
            self.set_serve_reason(now.reason().map(|_| OfflineReason::CredentialUnavailable));
            match now {
                RegistrationState::Registered => {
                    down_since = None;
                    *self.serving_on.write().unwrap_or_else(|e| e.into_inner()) =
                        Some(relay.to_owned());
                }
                RegistrationState::CredentialUnavailable { .. } => down_since = None,
                // Busy (503, 429) is full, not down: with another relay to go to, go there now.
                RegistrationState::RelayBusy { retry_after, .. } if relays > 1 => {
                    *self.serving_on.write().unwrap_or_else(|e| e.into_inner()) = None;
                    return Served::Full(retry_after);
                }
                RegistrationState::Registering
                | RegistrationState::RelayUnavailable { .. }
                | RegistrationState::RelayBusy { .. } => {
                    *self.serving_on.write().unwrap_or_else(|e| e.into_inner()) = None;
                    down_since.get_or_insert_with(tokio::time::Instant::now);
                }
            }
            let rehome_at =
                down_since.filter(|_| relays > 1).map(|since| since + self.timings.rehome_after);
            tokio::select! {
                () = sleep_until_some(rehome_at), if rehome_at.is_some() => return Served::Rehome,
                _ = every.tick() => {}
                () = self.rekeyed.notified() => {}
                changed = state.changed(), if reporting => {
                    reporting = changed.is_ok();
                    continue;
                }
            }
            if self.generation.load(Ordering::SeqCst) != generation {
                return Served::Stop;
            }
            if !self.key_current() {
                tracing::warn!("hub carrier: the node key was replaced; unregistering");
                return Served::Stop;
            }
        }
    }

    /// Nearer path: also register on placed `relay` (own tickets; drop unregisters);
    /// [`Self::serve_on`] alone re-homes, reports.
    fn register_placed(
        self: Arc<Self>,
        websocket: SocketAddr,
        relay: &str,
        answer: &CarrierAnswer,
    ) -> Option<RelayDaemonRegistration> {
        let endpoint = match relay_url(relay) {
            Ok(endpoint) => endpoint,
            Err(e) => {
                tracing::warn!("hub carrier: not registering on the placed relay: {e}");
                return None;
            }
        };
        let allowed = self.allowed.clone();
        let first = Arc::new(Mutex::new(Some(Zeroizing::new(placed::ticket_on(answer, relay)))));
        let credentials = {
            let tickets = self.tickets.clone();
            let allowed = allowed.clone();
            let on = relay.to_owned();
            RelayCredentialSource::callback(move || {
                let first = first.lock().unwrap_or_else(|e| e.into_inner()).take();
                let tickets = tickets.clone();
                let allowed = allowed.clone();
                let on = on.clone();
                async move {
                    if let Some(ticket) = first {
                        return Ok(ticket.to_string());
                    }
                    let answer = tickets.register().await?;
                    set_allowed(&allowed, &answer.peers);
                    // A platform that stopped placing this relay gives no ticket for it.
                    answer
                        .placed
                        .iter()
                        .find(|p| p.relay == on)
                        .map(|p| p.ticket.clone())
                        .ok_or_else(|| "the platform no longer places this relay".to_owned())
                }
            })
        };
        let incoming = Arc::new(Incoming { carrier: self.clone(), websocket, allowed });
        match spawn_relay_daemon_registration(
            incoming,
            RelayDaemonConfig {
                endpoint,
                slot: answer.slot.clone(),
                ticket: String::new(),
                maximum_frame_bytes: MAX_FRAME_BYTES,
                control_timeout: self.timings.control,
            },
            credentials,
            "acpmux hub carrier (placed relay)",
        ) {
            Ok(registration) => {
                tracing::info!(
                    "hub carrier: serving on the nearest placed relay too ({})",
                    cmux_remote::provider::sanitized_route_text(relay)
                );
                Some(registration)
            }
            Err(e) => {
                tracing::warn!("hub carrier: not registering on the placed relay: {e}");
                None
            }
        }
    }

    /// The relay this machine's own slot is registered on now, if it is.
    pub fn serving_relay(&self) -> Option<String> {
        self.serving_on.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// The relay that last carried a circuit to `daemon`.
    pub fn relay_of(&self, daemon: &str) -> Option<String> {
        self.homes.of(daemon)
    }
}

/// How one registration of [`HubCarrier::serve_on`] ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Served {
    /// Stopped: shutdown, rekey, replaced key.
    Stop,
    /// The relay stayed down past `rehome_after`: register on the next one.
    Rehome,
    /// Busy (503/429, `Retry-After`?): next relay now; back after the wait.
    Full(Option<Duration>),
}

/// `None` never wakes: `select!` arm off.
async fn sleep_until_some(at: Option<tokio::time::Instant>) {
    match at {
        Some(at) => tokio::time::sleep_until(at).await,
        None => std::future::pending().await,
    }
}

/// [`HubCarrier::serve`]'s run; drop unregisters, frees any [`KeyLease`].
pub struct HubServe {
    task: tokio::task::JoinHandle<()>,
    lease: Option<KeyLease>,
    /// The direct listener (`hub_carrier_direct.rs`), when `directPort` is set.
    direct: Option<tokio::task::JoinHandle<()>>,
    /// The iroh listener (`hub_carrier_iroh.rs`), when `irohDirect` is set.
    iroh: Option<tokio::task::JoinHandle<()>>,
}

impl HubServe {
    /// A registration that is `task` (a test's stand-in), dropped as a real one is.
    #[cfg(test)]
    pub(crate) fn of_task(task: tokio::task::JoinHandle<()>) -> Self {
        Self { task, lease: None, direct: None, iroh: None }
    }

    /// True once the registration stopped for good (its key was replaced).
    pub fn is_finished(&self) -> bool {
        self.task.is_finished()
    }
}

impl Drop for HubServe {
    fn drop(&mut self) {
        self.task.abort();
        if let Some(direct) = &self.direct {
            direct.abort();
        }
        if let Some(iroh) = &self.iroh {
            iroh.abort();
        }
    }
}

/// Peers' carrier, set after they start (`hub/mod.rs` `build`); bool: expected.
#[derive(Clone, Default)]
pub struct HubCarrierSlot(Arc<std::sync::RwLock<Option<Arc<HubCarrier>>>>, bool);

impl HubCarrierSlot {
    /// For a `meshRelay.credential: "join"` daemon; [`start_configured`] runs the carrier
    /// whatever holds the key lock (WireGuard, own lease, cmux link).
    pub fn for_daemon(
        config: &crate::config::Config,
        _wireguard: Option<&Arc<crate::wireguard::Transport>>,
    ) -> Self {
        let joined = config
            .mesh_relay
            .as_ref()
            .is_some_and(|relay| relay.credential.as_deref() == Some("join"));
        Self(Arc::default(), joined)
    }

    /// Whether the carrier runs or this daemon's startup may start it.
    pub fn expected(&self) -> bool {
        self.1 || self.get().is_some()
    }

    /// Installs `carrier` over any old one.
    pub fn set(&self, carrier: Arc<HubCarrier>) {
        use crate::no_panic::RwLockExt;
        *self.0.write_or_recover() = Some(carrier);
    }

    /// The carrier that runs, if one does.
    pub fn get(&self) -> Option<Arc<HubCarrier>> {
        use crate::no_panic::RwLockExt;
        self.0.read_or_recover().clone()
    }

    /// On [`stop_kept`]: dials find none, not one ticketed by a left join.
    pub fn clear(&self) -> Option<Arc<HubCarrier>> {
        use crate::no_panic::RwLockExt;
        self.0.write_or_recover().take()
    }
}

/// Keys of this person's other live machines.
struct PeerKeys(HashSet<[u8; 32]>);

#[async_trait]
impl ServerAuthenticator for PeerKeys {
    async fn invitation_secret(&self, _id: &str) -> Result<Option<[u8; 32]>, CryptoError> {
        Ok(None)
    }

    async fn authorize(&self, request: AuthRequest) -> Result<AuthGrant, String> {
        if request.mode != AuthKind::Enrolled {
            return Err("the hub carrier takes a machine key only".into());
        }
        if !self.0.contains(&request.device_public_key) {
            return Err("not one of this person's machines".into());
        }
        Ok(AuthGrant {
            device_id: public_key_fingerprint(&request.device_public_key),
            daemon_name: DEVICE_NAME.into(),
            revocation_generation: 0,
            authority: ServiceAuthority::none(),
        })
    }
}

pub(crate) struct Incoming {
    carrier: Arc<HubCarrier>,
    websocket: SocketAddr,
    allowed: Arc<RwLock<HashSet<[u8; 32]>>>,
}

impl Incoming {
    /// Local cmux-tui daemon on `port`, gated.
    async fn cmux_tui(&self, port: u16) -> Result<tokio::net::TcpStream, ServiceRefusal> {
        let gate = self.carrier.cmux_tui_gate().ok_or_else(|| {
            ServiceRefusal::new(
                "service.off",
                "this machine does not serve its cmux-tui remote daemon to its other machines",
            )
        })?;
        let target = gate.admit(port).await?;
        let daemon = tokio::net::TcpStream::connect(target).await.map_err(|e| {
            ServiceRefusal::new(
                "service.unreachable",
                format!("the cmux-tui remote daemon at {target} is not listening: {e}"),
            )
        })?;
        let _ = daemon.set_nodelay(true);
        Ok(daemon)
    }

    /// Machine-call end for `from`, or refusal.
    async fn machine_call(&self, from: Option<String>) -> Result<HubStream, ServiceRefusal> {
        match (self.carrier.machine_call_gate(), from) {
            (Some(gate), Some(from)) => gate.open(&from).await,
            (None, _) => Err(ServiceRefusal::new(
                "service.off",
                "this machine runs no calls for its other machines",
            )),
            (Some(_), None) => Err(ServiceRefusal::new(
                "service.unknown_machine",
                "the circuit's machine key is not one this machine admitted",
            )),
        }
    }

    /// Consent stream from `from`, the consent service's server to run beside, or refusal.
    async fn consent(
        &self,
        from: Option<String>,
    ) -> Result<(HubStream, impl Future<Output = ()> + Send + use<>), ServiceRefusal> {
        let gate = self.carrier.consent.read().unwrap_or_else(|e| e.into_inner()).clone();
        let (gate, host) = crate::consent_grant_service::admit(gate, from).await?;
        let wait = self.carrier.timings.handshake;
        let (ours, theirs) = tokio::io::duplex(DUPLEX_BYTES);
        Ok((ours, async move {
            crate::consent_grant_service::serve_stream(gate, host, theirs, wait).await;
        }))
    }

    /// Move-page circuit from `from`, the transfer gate's server to run beside, or refusal.
    async fn transfer(
        &self,
        from: Option<String>,
    ) -> Result<(HubStream, impl Future<Output = ()> + Send + use<>), ServiceRefusal> {
        match (self.carrier.transfer_gate(), from) {
            (Some(gate), Some(from)) => {
                gate.admit(&from).await?;
                let (ours, theirs) = tokio::io::duplex(DUPLEX_BYTES);
                Ok((ours, async move { gate.serve(from, theirs).await }))
            }
            (None, _) => Err(ServiceRefusal::new(
                "service.off",
                "this machine serves no move pages to its other machines",
            )),
            (Some(_), None) => Err(ServiceRefusal::new(
                "service.unknown_machine",
                "the circuit's machine key is not one this machine admitted",
            )),
        }
    }

    /// Gated session socket for proven key `from`.
    async fn admit_session(
        &self,
        from: Option<String>,
    ) -> Result<std::path::PathBuf, ServiceRefusal> {
        match (self.carrier.session_gate(), from) {
            (Some(gate), Some(from)) => gate.admit(&from).await,
            (None, _) => Err(ServiceRefusal::new(
                "service.off",
                "this machine does not open workspaces for its other machines",
            )),
            (Some(_), None) => Err(ServiceRefusal::new(
                "service.unknown_machine",
                "the circuit's machine key is not one this machine admitted",
            )),
        }
    }
}

#[async_trait]
impl RelayIncoming for Incoming {
    async fn incoming(self: Arc<Self>, link: Box<dyn FrameLink>) {
        self.accept(link, NetworkPeer::Relay).await;
    }
}

impl Incoming {
    /// Relay/direct (`peer`) circuit: admitted-key Noise, then named service.
    async fn accept(self: Arc<Self>, link: Box<dyn FrameLink>, peer: NetworkPeer) {
        let keys = PeerKeys(self.allowed.read().unwrap_or_else(|e| e.into_inner()).clone());
        let identity = self.carrier.identity();
        let accepted = tokio::time::timeout(
            self.carrier.timings.handshake,
            accept_secure_link(link, &identity, &keys, InboundAuthEvidence::Network(peer)),
        )
        .await;
        let accepted = match accepted {
            Ok(Ok(accepted)) => accepted,
            Ok(Err(e)) => {
                tracing::debug!("hub carrier: a circuit was refused: {e}");
                return;
            }
            Err(_) => return,
        };
        // Proven key; grants name its fingerprint.
        let from = keys
            .0
            .iter()
            .find(|key| public_key_fingerprint(key) == accepted.grant.device_id)
            .map(|key| base64::engine::general_purpose::STANDARD.encode(key));
        let link = accepted.link;
        // Connect now: a hello-less circuit may idle, timed by the listener from the start.
        // Failure refuses all but session circuits.
        let listener = tokio::net::TcpStream::connect(self.websocket).await.ok();
        if let Some(listener) = &listener {
            let _ = listener.set_nodelay(true);
        }
        // First record: a hello naming a service, else acpmux WebSocket upgrade bytes.
        let first = match link.receive().await {
            Ok(Some(first)) => first,
            _ => {
                let _ = link.close().await;
                return;
            }
        };
        if named_service(&first) == Some(Ok(CircuitService::Consent)) {
            drop(listener);
            let gate = self.carrier.consent.read().unwrap_or_else(|e| e.into_inner()).clone();
            let wait = self.carrier.timings.handshake;
            crate::consent_grant_service::serve(gate, from, Box::new(link), wait).await;
            return;
        }
        if mux::is_mux_hello(&first) && self.carrier.serves_kept.load(Ordering::SeqCst) {
            // A kept circuit: each stream names its own service and is admitted on its own.
            drop(listener);
            if link.send(service_answer(&Ok(()))).await.is_err() {
                let _ = link.close().await;
                return;
            }
            let stats = self.carrier.stats.clone();
            mux::serve(Box::new(link), self, from, stats).await;
            return;
        }
        if named_service(&first) == Some(Ok(CircuitService::MachineCall)) {
            // Machine call: in-process; listener unused.
            drop(listener);
            let local = match self.machine_call(from).await {
                Ok(local) => local,
                Err(refusal) => {
                    tracing::info!("hub carrier: a machine-call circuit was refused: {refusal}");
                    let _ = link.send(service_answer(&Err(refusal))).await;
                    let _ = link.close().await;
                    return;
                }
            };
            if link.send(service_answer(&Ok(()))).await.is_err() {
                let _ = link.close().await;
                return;
            }
            self.carrier.stats.accepted.fetch_add(1, Ordering::Relaxed);
            pump(Box::new(link), local, &self.carrier.stats).await;
            return;
        }
        if named_service(&first) == Some(Ok(CircuitService::CmuxTuiSession)) {
            // Session: cmux-tui session socket; listener unused.
            drop(listener);
            let admitted = self.admit_session(from).await;
            let local = match admitted {
                Ok(socket) => connect_session(&socket).await.map_err(|e| {
                    ServiceRefusal::new(
                        "service.unreachable",
                        format!("this machine's cmux-tui session is not running: {e}"),
                    )
                }),
                Err(refusal) => Err(refusal),
            };
            let local = match local {
                Ok(local) => local,
                Err(refusal) => {
                    tracing::info!("hub carrier: a session circuit was refused: {refusal}");
                    let _ = link.send(service_answer(&Err(refusal))).await;
                    let _ = link.close().await;
                    return;
                }
            };
            if link.send(service_answer(&Ok(()))).await.is_err() {
                let _ = link.close().await;
                return;
            }
            self.carrier.stats.accepted.fetch_add(1, Ordering::Relaxed);
            pump(Box::new(link), local, &self.carrier.stats).await;
            return;
        }
        if named_service(&first) == Some(Ok(CircuitService::Echo)) {
            // Echo: in-process; listener unused.
            drop(listener);
            if link.send(service_answer(&Ok(()))).await.is_err() {
                let _ = link.close().await;
                return;
            }
            pump(Box::new(link), echo_stream(), &self.carrier.stats).await;
            return;
        }
        if named_service(&first) == Some(Ok(CircuitService::TransferSource)) {
            // A move's pages: served in process, never through the WebSocket listener.
            drop(listener);
            let admitted = match (self.carrier.transfer_gate(), from.as_deref()) {
                (Some(gate), Some(from)) => gate.admit(from).await.map(|()| gate),
                (None, _) => Err(ServiceRefusal::new(
                    "service.off",
                    "this machine serves no move pages to its other machines",
                )),
                (Some(_), None) => Err(ServiceRefusal::new(
                    "service.unknown_machine",
                    "the circuit's machine key is not one this machine admitted",
                )),
            };
            let gate = match admitted {
                Ok(gate) => gate,
                Err(refusal) => {
                    tracing::info!("hub carrier: a transfer circuit was refused: {refusal}");
                    let _ = link.send(service_answer(&Err(refusal))).await;
                    let _ = link.close().await;
                    return;
                }
            };
            if link.send(service_answer(&Ok(()))).await.is_err() {
                let _ = link.close().await;
                return;
            }
            self.carrier.stats.accepted.fetch_add(1, Ordering::Relaxed);
            let (ours, theirs) = tokio::io::duplex(DUPLEX_BYTES);
            let from = from.unwrap_or_default();
            // Ends together: link end shuts `ours`, server end drops `theirs`.
            tokio::join!(gate.serve(from, theirs), pump(Box::new(link), ours, &self.carrier.stats));
            return;
        }
        let Some(mut local) = listener else {
            let _ = link.close().await;
            return;
        };
        let started = match named_service(&first) {
            None => local.write_all(&first).await.map_err(|e| e.to_string()),
            Some(named) => {
                let reached = match named {
                    Ok(CircuitService::Acpmux) => Ok(local),
                    Ok(CircuitService::CmuxTui { port }) => self.cmux_tui(port).await,
                    // Served above. Held pipe, broker: kept-circuit mux only.
                    Ok(
                        CircuitService::CmuxTuiResume { .. }
                        | CircuitService::CmuxTuiSession
                        | CircuitService::Consent
                        | CircuitService::MachineCall
                        | CircuitService::TransferSource
                        | CircuitService::Echo
                        | CircuitService::LaneGhBroker
                        | CircuitService::DirectOffer
                        | CircuitService::IrohAddr,
                    ) => Err(ServiceRefusal::new("service.unknown", "no such service")),
                    Err(refusal) => Err(refusal),
                };
                match reached {
                    // For cmux-tui, the acpmux listener's connection closes unused.
                    Ok(reached) => {
                        local = reached;
                        link.send(service_answer(&Ok(()))).await.map_err(|e| e.to_string())
                    }
                    Err(refusal) => {
                        tracing::info!("hub carrier: a circuit's service was refused: {refusal}");
                        let _ = link.send(service_answer(&Err(refusal))).await;
                        let _ = link.close().await;
                        return;
                    }
                }
            }
        };
        if started.is_err() {
            let _ = link.close().await;
            return;
        }
        self.carrier.stats.accepted.fetch_add(1, Ordering::Relaxed);
        pump(Box::new(link), local, &self.carrier.stats).await;
    }
}

/// Local cmux-tui session socket.
#[cfg(unix)]
async fn connect_session(path: &std::path::Path) -> std::io::Result<tokio::net::UnixStream> {
    tokio::net::UnixStream::connect(path).await
}
#[cfg(not(unix))]
async fn connect_session(_path: &std::path::Path) -> std::io::Result<tokio::io::DuplexStream> {
    Err(std::io::Error::from(std::io::ErrorKind::Unsupported))
}

/// Pipe `io`⇄link; either end closes both.
async fn pump<S>(link: Box<dyn FrameLink>, io: S, stats: &Stats)
where
    S: AsyncRead + AsyncWrite + Send + Unpin,
{
    // Held while the circuit is carried: `gauges.links.hubPlainOpen`.
    let _open = crate::gauges::Held::on(&crate::gauges::links().hub_plain_open);
    let link: Arc<dyn FrameLink> = Arc::from(link);
    let (mut read, mut write) = tokio::io::split(io);
    let chunk = link.maximum_frame_bytes().clamp(1, CHUNK_BYTES);
    let up = async {
        let mut buf = vec![0u8; chunk];
        loop {
            let n = read.read(&mut buf).await.map_err(|e| e.to_string())?;
            if n == 0 {
                return Ok::<_, String>(());
            }
            // `read` never returns more than `buf` holds; `get` keeps that a checked fact.
            let read_bytes = buf.get(..n).ok_or("the read overran its buffer")?;
            link.send(Bytes::copy_from_slice(read_bytes)).await.map_err(|e| e.to_string())?;
            stats.sent.fetch_add(n as u64, Ordering::Relaxed);
            stats.records.fetch_add(1, Ordering::Relaxed);
        }
    };
    let down = async {
        while let Some(frame) = link.receive().await.map_err(|e| e.to_string())? {
            write.write_all(&frame).await.map_err(|e| e.to_string())?;
            stats.received.fetch_add(frame.len() as u64, Ordering::Relaxed);
            stats.records.fetch_add(1, Ordering::Relaxed);
        }
        Ok::<_, String>(())
    };
    tokio::select! {
        _ = up => {}
        _ = down => {}
    }
    let _ = write.shutdown().await;
    let _ = link.close().await;
}

/// Each machine's services, per Register.
fn set_peer_services(known: &RwLock<HashMap<String, HashSet<String>>>, answer: &CarrierAnswer) {
    let named = answer
        .peer_services
        .iter()
        .map(|(key, names)| (key.clone(), names.iter().cloned().collect()))
        .collect();
    *known.write().unwrap_or_else(|e| e.into_inner()) = named;
}

fn set_allowed(allowed: &RwLock<HashSet<[u8; 32]>>, peers: &[String]) {
    let keys = peers.iter().filter_map(|k| key_bytes(k)).collect();
    *allowed.write().unwrap_or_else(|e| e.into_inner()) = keys;
}

/// A 32-byte key in standard or URL-safe base64.
fn key_bytes(text: &str) -> Option<[u8; 32]> {
    use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
    let bytes = STANDARD.decode(text).or_else(|_| URL_SAFE_NO_PAD.decode(text)).ok()?;
    bytes.try_into().ok()
}

fn relay_url(relay: &str) -> Result<Url, String> {
    let url = Url::parse(relay).map_err(|_| "the hub named no relay".to_owned())?;
    match url.scheme() {
        "relay+do" | "relay+wss" | "relay+https" => Ok(url),
        // A plain relay only on this machine (tests, a local relay).
        "relay+ws"
            if url.host_str().is_some_and(|h| {
                h == "localhost" || h.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback())
            }) =>
        {
            Ok(url)
        }
        _ => Err("the hub named a relay this carrier does not dial".into()),
    }
}

fn random_16() -> Result<[u8; 16], String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(|e| e.to_string())?;
    Ok(bytes)
}

/// Platform tickets by `cmm_` credential.
pub(crate) struct PlatformTickets {
    hub: crate::mesh_http::HttpHub,
    /// The hub's scheme, host and port (`MeshRelayConfig::shown`), for the log.
    shown: String,
}

#[async_trait]
impl Tickets for PlatformTickets {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        self.hub.carrier(None).await
    }

    async fn connect(&self, peer: &str) -> Result<CarrierAnswer, String> {
        self.hub.carrier(Some(peer)).await
    }

    async fn connects(&self) -> Result<Option<Vec<CarrierAnswer>>, String> {
        self.hub.carrier_connects().await
    }

    fn shown(&self) -> String {
        self.shown.clone()
    }
}

/// Lease's link-handoff poll, as `daemon.rs` `LINK_HANDOFF_EVERY`.
const LINK_HANDOFF_EVERY: Duration = Duration::from_secs(2);

/// A cmux link (recorded, else env's) serves or will serve `home`'s node key; then acpmux
/// takes no lock (`wireguard.rs`).
fn link_serves(home: &std::path::Path) -> bool {
    let link_dir = crate::cli::mesh_node_key::recorded_link_dir(home)
        .or_else(crate::wireguard::env_link_state_dir);
    crate::cli::mesh_node_key::link_serves_node_key(link_dir.as_deref(), home)
}

/// Carrier's own key lock (no WireGuard), yielded to a cmux link serving the node key
/// (as `Transport::yield_to_link`): `cmux link ensure` never waits. Weak share
/// ([`KeyCheck`]): lock gone, it unregisters, refuses dials. Drop frees.
pub(crate) struct KeyLease {
    held: Arc<Mutex<Option<Arc<cmux_link::key_holder::KeyHolder>>>>,
    handoff: tokio::task::JoinHandle<()>,
}

impl KeyLease {
    /// Key lock in `home` (after [`link_serves`]); held elsewhere: `None`, carrier off.
    fn take(home: &std::path::Path) -> Option<(Self, Arc<cmux_link::key_holder::KeyHolder>)> {
        use cmux_link::key_holder::{KeyHolder, KeyHolderError};
        let holder = match KeyHolder::acquire(home) {
            Ok(holder) => Arc::new(holder),
            Err(KeyHolderError::KeyHeld { pid }) => {
                tracing::warn!(
                    holder_pid = ?pid,
                    "hub carrier off for this run: another process holds this machine's node key"
                );
                return None;
            }
            Err(KeyHolderError::Io(e)) => {
                tracing::warn!("hub carrier off: take the node key lock: {e}");
                return None;
            }
        };
        let held = Arc::new(Mutex::new(Some(holder.clone())));
        let handoff = Self::scope().spawn_named(
            "hub carrier key handoff",
            Self::hand_to_link(held.clone(), home.to_path_buf()),
        );
        Some((Self { held, handoff }, holder))
    }

    /// The owner of every lease's handoff task; a lease's drop aborts its own.
    fn scope() -> &'static cmux_scope::Scope {
        static SCOPE: std::sync::OnceLock<cmux_scope::Scope> = std::sync::OnceLock::new();
        SCOPE.get_or_init(|| cmux_scope::Scope::new("hub carrier key lease"))
    }

    /// Frees the lock once a cmux link serves the node key in `home`.
    async fn hand_to_link(
        held: Arc<Mutex<Option<Arc<cmux_link::key_holder::KeyHolder>>>>,
        home: std::path::PathBuf,
    ) {
        loop {
            tokio::time::sleep(LINK_HANDOFF_EVERY).await;
            let at = home.clone();
            if tokio::task::spawn_blocking(move || link_serves(&at)).await.unwrap_or(false) {
                break;
            }
        }
        tracing::info!(
            "hub carrier: the cmux link now serves this machine's node key; the carrier gives \
             it the key lock and goes on serving on the Noise key alone"
        );
        drop(held.lock().unwrap_or_else(|e| e.into_inner()).take());
    }
}

impl Drop for KeyLease {
    fn drop(&mut self) {
        self.handoff.abort();
        drop(self.held.lock().unwrap_or_else(|e| e.into_inner()).take());
    }
}

/// Node key under the key lock (`cmux_link::key_holder`): WireGuard's or
/// [`KeyLease`]. Link-held: no lock (it'd refuse `cmux link ensure`,
/// `key_held`): [`linked_node_key`].
fn node_key(
    state_dir: &std::path::Path,
    held: Arc<cmux_link::key_holder::KeyHolder>,
) -> Result<(Arc<cmux_link::key_holder::KeyHolder>, zeroize::Zeroizing<[u8; 32]>), String> {
    let (_, private) = crate::cli::mesh_node_key::load_or_create_held(state_dir, &held)
        .map_err(|e| format!("no node key: {e:#}"))?;
    Ok((held, private))
}

/// Link-served node key, lockless Noise static read; never created (absent: off).
fn linked_node_key(state_dir: &std::path::Path) -> Result<zeroize::Zeroizing<[u8; 32]>, String> {
    crate::cli::mesh_node_key::read_noise_static(state_dir)
        .map_err(|e| format!("no node key to read beside the cmux link: {e:#}"))
}

/// Hub carrier: on given a config.json mesh hub, `meshRelay.credential: "join"`, a
/// non-copied home, the node key: WireGuard's lock (`held`), else [`KeyLease`] (no link),
/// else lockless Noise ([`linked_node_key`]): app-linked Macs stay relay-reachable.
/// No `transport.wireguard`/`wireguardStatic`/Labs switch needed. Peers: `hub.hub_carrier`.
pub async fn start_configured(
    hub: &Arc<crate::hub::Hub>,
    state_dir: &std::path::Path,
    websocket: Option<SocketAddr>,
    held: Option<Arc<cmux_link::key_holder::KeyHolder>>,
) -> Option<HubServe> {
    // Every way out says why, so a start's log always holds the carrier's state.
    let Some(config) = hub.config.read().await.mesh_relay.clone() else {
        tracing::info!(
            "hub carrier off: this machine is not joined (config.json has no meshRelay)"
        );
        return None;
    };
    if config.credential.as_deref() != Some("join") {
        tracing::info!("hub carrier off: meshRelay's credential is not the machine join");
        return None;
    }
    let Some(websocket) = websocket else {
        tracing::warn!("hub carrier off: the daemon has no loopback WebSocket listener");
        return None;
    };
    // Loopback only, tokens kept (as WireGuard).
    let websocket = match crate::wireguard::local_websocket(websocket) {
        Ok(websocket) => websocket,
        Err(e) => {
            tracing::warn!("hub carrier off: {e:#}");
            return None;
        }
    };
    let client = match crate::mesh_http::HttpHub::new(&config) {
        Ok(client) => client,
        Err(e) => {
            tracing::warn!("hub carrier off: {e}");
            return None;
        }
    };
    // Transport's lock, else a lease; link-held key: no lock (Noise read).
    let linked = held.is_none() && link_serves(state_dir);
    let (lease, held) = match held {
        Some(held) => (None, Some(held)),
        None if linked => {
            tracing::info!(
                "hub carrier: the cmux link holds this machine's node key; serving on the Noise \
                 key alone, with no key lock"
            );
            (None, None)
        }
        None => {
            let (lease, held) = KeyLease::take(state_dir)?;
            (Some(lease), Some(held))
        }
    };
    let (holder, private) = match held {
        Some(held) => match node_key(state_dir, held) {
            Ok((holder, private)) => (Some(holder), private),
            Err(why) => {
                tracing::warn!("hub carrier off: {why}");
                return None;
            }
        },
        None => match linked_node_key(state_dir) {
            Ok(private) => (None, private),
            Err(why) => {
                tracing::warn!("hub carrier off: {why}");
                return None;
            }
        },
    };
    // A copied home never serves (condition 3).
    let copied_home = state_dir.to_path_buf();
    if tokio::task::spawn_blocking(move || {
        crate::cli::cloud_join::copied_from_another_box_at(&copied_home)
    })
    .await
    .unwrap_or(true)
    {
        tracing::warn!("hub carrier off: this home was copied from another machine");
        return None;
    }
    let home = state_dir.to_path_buf();
    // No lock share kept: a yield to the cmux link (`Transport::yield_to_link`, [`KeyLease`])
    // frees it at once and the check fails (unregister, refuse dials), unless a link serves
    // its key: then the Noise key alone passes.
    let holder = holder.as_ref().map(Arc::downgrade);
    let check: KeyCheck = Arc::new(move |public: &[u8; 32]| {
        let held =
            holder.as_ref().is_none_or(|holder| holder.upgrade().is_some()) || link_serves(&home);
        held && crate::cli::mesh_node_key::public_key_at(&home).is_some_and(|now| now == *public)
    });
    let carrier = HubCarrier::with_key_check(
        Arc::new(PlatformTickets { hub: client, shown: config.shown() }),
        *private,
        Timings::default(),
        check,
    );
    // Off unless the owner names the daemon (`remoteDaemon`) and grants control.
    carrier.set_cmux_tui_gate(Arc::new(crate::cmux_tui_service::ConfiguredGate::new(hub)));
    // Person's opt-in: their other machines.
    carrier.set_session_gate(Arc::new(crate::session_service::ConfiguredSessionGate::new(hub)));
    // Pinned grants (`consent_grant_service.rs`).
    carrier
        .set_consent_gate(Arc::new(crate::consent_grant_service::ConfiguredConsentGate::new(hub)));
    // Same grant: Computer Use calls for them.
    carrier.set_machine_call_gate(Arc::new(crate::machine_call_service::ConfiguredGate::new(hub)));
    // Move pages, to the named machine (`hub/transfer_pull.rs`); target needs `move`
    // in `meshRelay.controlFrom`.
    carrier.set_transfer_gate(Arc::new(crate::transfer_service::ConfiguredTransferGate::new(hub)));
    // lane-gh broker, once its socket is named.
    carrier.set_lane_gh_broker_gate(Arc::new(broker::ConfiguredBrokerGate::new(hub)));
    hub.set_transfer_dial(Arc::new(crate::transfer_service::CarrierDial::new(hub)));
    hub.hub_carrier.set(carrier.clone());
    carrier.keep_reopening();
    // Off unless `ACPMUX_HUB_HOLD_CIRCUITS` names machines (`hub_carrier_hold.rs`).
    carrier.hold_configured(hub);
    // Logged even before the relay registers us.
    tracing::info!(
        "hub carrier: on, bridging admitted circuits to this daemon's listener {websocket}"
    );
    let (direct_port, iroh_direct) = {
        let config = hub.config.read().await;
        (config.direct_port, config.iroh_on())
    };
    let mut serving = carrier.serve(websocket);
    serving.lease = lease;
    serving.direct = match direct_port {
        // `directPort` 0: no direct path at all.
        Some(0) => None,
        Some(port) => start_direct(hub, &carrier, port).await,
        // Unset: no dialing by name, but a port of its own for punches (on by default).
        None if punch::enabled() => start_punch(&carrier, 0),
        None => None,
    };
    if iroh_direct {
        // Beside the node key: stable endpoint id.
        let secret = Some(state_dir.join("iroh.key"));
        let config = iroh_path::IrohConfig { secret, relay: true, bind: None };
        match carrier.start_iroh(config).await {
            Ok(task) => {
                tracing::info!("hub carrier iroh: on");
                serving.iroh = Some(task);
            }
            Err(e) => tracing::warn!("hub carrier iroh: off ({e}); the relay only"),
        }
    }
    // Last, so kept circuits reopen on their path.
    saved::keep_across_restarts(&carrier, state_dir);
    Some(serving)
}

/// Direct path (`hub_carrier_direct.rs`): dialed first, listened on `port`; a failed bind
/// still dials.
async fn start_direct(
    hub: &Arc<crate::hub::Hub>,
    carrier: &Arc<HubCarrier>,
    port: u16,
) -> Option<tokio::task::JoinHandle<()>> {
    let book = Arc::downgrade(hub);
    carrier.set_direct(
        port,
        Some(Arc::new(move |daemon: &str| {
            let hub = book.upgrade()?;
            hub.mesh_book_machines()
                .into_iter()
                .find(|(key, _)| key == daemon)
                .map(|(_, host)| host)
        })),
    );
    let served = start_punch(carrier, port);
    if served.is_none() {
        tracing::warn!("hub carrier direct: port {port} will not bind; dialing only");
    }
    served
}

/// Listen on `port` (0: any) punch-ready, map it via PCP/NAT-PMP if granted, and serve.
fn start_punch(carrier: &Arc<HubCarrier>, port: u16) -> Option<tokio::task::JoinHandle<()>> {
    let listener = match punch::punch_listener(port) {
        Ok(listener) => listener,
        Err(e) => {
            tracing::warn!("hub carrier punch: no listener on port {port}: {e}");
            return None;
        }
    };
    let port = listener.local_addr().ok()?.port();
    tracing::info!("hub carrier direct: listening on port {port}");
    if punch::enabled() {
        carrier.set_punch_port(port);
        punch::keep_public(carrier, port);
    }
    Some(carrier.serve_direct(listener))
}

/// [`start_configured`] on the daemon's key lock, kept on the hub
/// (`Hub::hub_carrier_serve`) so a sign-out can [`stop_kept`]. A rekey (`machine_tunnel.rs`)
/// re-registers on the new key, not read as replaced.
pub async fn start_kept(hub: &Arc<crate::hub::Hub>, websocket: Option<SocketAddr>) {
    use crate::no_panic::LockExt;
    // The WireGuard transport's lock, when it runs; else the carrier takes its own.
    let held = hub.wireguard.as_ref().and_then(|transport| transport.key_holder());
    let Some(serving) = start_configured(hub, &crate::config::home(), websocket, held).await else {
        return;
    };
    if let (Some(transport), Some(carrier)) = (hub.wireguard.as_ref(), hub.hub_carrier.get()) {
        transport.add_key_user(Arc::new(move |private, write| carrier.rekey(*private, write)));
    }
    *hub.hub_carrier_serve.lock_or_recover() = Some(serving);
}

/// Stops [`start_kept`]'s carrier, unregistering; true if one ran.
pub fn stop_kept(hub: &crate::hub::Hub) -> bool {
    use crate::no_panic::LockExt;
    let carrier = hub.hub_carrier.clear();
    let serving = hub.hub_carrier_serve.lock_or_recover().take();
    // Routes over the carrier go with it.
    hub.machine_routes.clear();
    carrier.is_some() || serving.is_some()
}

#[path = "hub_carrier_serve_reason.rs"]
mod serve_reason;

#[path = "hub_carrier_tickets.rs"]
pub mod tickets;

#[path = "hub_carrier_mux.rs"]
pub(crate) mod mux;

#[path = "hub_carrier_broker.rs"]
pub mod broker;

#[path = "hub_carrier_rehome.rs"]
mod rehome;

#[path = "hub_carrier_refusals.rs"]
mod refusals;

#[path = "hub_carrier_capacity.rs"]
mod capacity;
#[path = "hub_carrier_echo.rs"]
mod echo;
pub(crate) use capacity::*;
pub use echo::{ECHO_ROUNDS_MAX, EchoReport, EchoRounds};
pub(crate) use refusals::{
    carrier_not_serving, carrier_off, not_a_teammate_machine, relay_refusal, ticket_refusal,
};

#[path = "hub_carrier_placed_hold.rs"]
mod placed_hold;

#[path = "hub_carrier_hold.rs"]
mod hold;
pub use hold::{HOLD_BOOK_WAIT, HOLD_CIRCUITS_ENV, held_machines, is_daemon_id, resolve_held};

#[path = "hub_carrier_placed.rs"]
pub mod placed;

#[path = "hub_carrier_direct.rs"]
pub mod direct;
#[path = "hub_carrier_iroh.rs"]
pub mod iroh_path;

#[path = "hub_carrier_punch.rs"]
pub mod punch;

#[path = "hub_carrier_kept_saved.rs"]
mod saved;

#[path = "hub_carrier_kept_hedge.rs"]
mod hedge;

/// Which path a kept circuit runs on.
#[derive(Clone, Copy, Debug)]
pub(crate) enum Path {
    Relay,
    Direct(SocketAddr),
    /// Over iroh (`hub_carrier_iroh.rs`).
    Iroh,
    /// Hole-punched (`hub_carrier_punch.rs`).
    Punched,
}

#[cfg(test)]
#[path = "hub_carrier_register_log_tests.rs"]
mod register_log_tests;

#[cfg(test)]
#[path = "hub_carrier_key_lock_tests.rs"]
mod key_lock_tests;

#[cfg(test)]
#[path = "hub_carrier_services_tests.rs"]
mod services_tests;

#[cfg(test)]
#[path = "hub_carrier_silent_circuit_tests.rs"]
mod silent_circuit_tests;

#[cfg(test)]
#[path = "hub_carrier_kept_hedge_tests.rs"]
mod kept_hedge_tests;

#[cfg(test)]
#[path = "hub_carrier_kept_prune_tests.rs"]
mod kept_prune_tests;
