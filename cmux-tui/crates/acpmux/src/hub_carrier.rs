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

/// The relay discards arbitrary callback errors. Record the hub's safe diagnostic at the
/// renewal site, where we also know whether it was asking to Register or Connect.
///
/// One line per operation and reason per [`RENEWAL_FAILURE_SAID_EVERY`], then one that says how
/// many it left out: on 2026-11-30 a Mac's daemon logged "Connect ticket renewal failed: the hub
/// answered 503 mesh.authority_unavailable" 2,773 times in its last 20k lines, up to 243 a minute.
fn log_ticket_renewal_failure(operation: &str, reason: &str) {
    let reason = crate::mesh_http::ticket_failure_reason(reason);
    // Each test thread its own: a line one test leaves out never hides another test's.
    #[cfg(test)]
    thread_local!(static SAID: std::cell::RefCell<RenewalFailures> = Default::default());
    #[cfg(test)]
    let left_out = SAID.with(|said| said.borrow_mut().say(operation, reason, Instant::now()));
    #[cfg(not(test))]
    let left_out = {
        static SAID: Mutex<RenewalFailures> = Mutex::new(RenewalFailures(Vec::new()));
        SAID.lock().unwrap_or_else(|e| e.into_inner()).say(operation, reason, Instant::now())
    };
    match left_out {
        None => {}
        Some(0) => tracing::warn!("hub carrier: {operation} ticket renewal failed: {reason}"),
        Some(n) => tracing::warn!(
            "hub carrier: {operation} ticket renewal failed: {reason} ({n} more since the last line)"
        ),
    }
}

/// When each ticket renewal failure (operation, sanitized reason) was last said, and how many
/// repeats it left out since.
#[derive(Default)]
pub(crate) struct RenewalFailures(Vec<(String, String, Instant, u64)>);

impl RenewalFailures {
    /// `Some(left out since the last line)` when this failure is said now, `None` when it is one
    /// more repeat inside [`RENEWAL_FAILURE_SAID_EVERY`].
    pub(crate) fn say(&mut self, operation: &str, reason: &str, now: Instant) -> Option<u64> {
        let rows = &mut self.0;
        rows.retain(|row| now.saturating_duration_since(row.2) < RENEWAL_FAILURE_SAID_EVERY * 4);
        match rows.iter_mut().find(|row| row.0 == operation && row.1 == reason) {
            Some(row) if now.saturating_duration_since(row.2) < RENEWAL_FAILURE_SAID_EVERY => {
                row.3 += 1;
                None
            }
            Some(row) => {
                row.2 = now;
                Some(std::mem::take(&mut row.3))
            }
            None => {
                // The reasons are the sanitized few `ticket_failure_reason` keeps; a bound all the same.
                if rows.len() < 64 {
                    rows.push((operation.to_owned(), reason.to_owned(), now, 0));
                }
                Some(0)
            }
        }
    }
}

/// How often one ticket renewal failure (operation and reason) is said again while it repeats.
const RENEWAL_FAILURE_SAID_EVERY: Duration = Duration::from_secs(60);

/// The longest wait between two register asks; the wait doubles from 1 s up to it.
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
    /// When a circuit from a key [`Self::allowed`] did not hold last asked the platform for
    /// this machine's peers again ([`Self::admits`]); held across the ask, so one runs at a time.
    peer_refresh: tokio::sync::Mutex<Option<Instant>>,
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
            peer_refresh: tokio::sync::Mutex::new(None),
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
            peer_refresh: tokio::sync::Mutex::new(None),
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

pub(crate) struct Incoming {
    carrier: Arc<HubCarrier>,
    websocket: SocketAddr,
    allowed: Arc<RwLock<HashSet<[u8; 32]>>>,
}

/// A connection to this machine's own cmux-tui session socket: a unix socket, or on Windows the
/// daemon's AF_UNIX socket bridged to a duplex (`hub_carrier_session_windows.rs`).
#[cfg(unix)]
async fn connect_session(path: &std::path::Path) -> std::io::Result<tokio::net::UnixStream> {
    tokio::net::UnixStream::connect(path).await
}
#[cfg(windows)]
use crate::hub_carrier_session_windows::connect_session;
#[cfg(not(any(unix, windows)))]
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

#[path = "hub_carrier_circuit.rs"]
mod circuit;
#[path = "hub_carrier_dial.rs"]
mod dial;
#[path = "hub_carrier_incoming.rs"]
mod incoming;
#[path = "hub_carrier_kept.rs"]
mod kept;
#[path = "hub_carrier_serve_reason.rs"]
mod serve_reason;
#[path = "hub_carrier_serving.rs"]
mod serving;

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
// The capacity dial's callers outside this module are tests (`transfer_service.rs`).
#[cfg_attr(not(test), allow(unused_imports))]
pub(crate) use capacity::*;
pub use echo::{ECHO_ROUNDS_MAX, EchoReport, EchoRounds};
pub(crate) use refusals::{carrier_not_serving, relay_refusal, ticket_refusal};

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

#[path = "hub_carrier_peers.rs"]
mod peers;
use peers::PeerKeys;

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
#[path = "hub_carrier_peer_refresh_tests.rs"]
mod peer_refresh_tests;

#[cfg(test)]
#[path = "hub_carrier_silent_circuit_tests.rs"]
mod silent_circuit_tests;

#[cfg(test)]
#[path = "hub_carrier_kept_hedge_tests.rs"]
mod kept_hedge_tests;

#[cfg(test)]
#[path = "hub_carrier_kept_prune_tests.rs"]
mod kept_prune_tests;
