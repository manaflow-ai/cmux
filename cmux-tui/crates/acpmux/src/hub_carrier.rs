//! The hub carrier: a live, binary, two-way stream between two of one person's own machines
//! through the platform, carrying the acpmux WebSocket so `serve_heard` and its `afterSeq` replay
//! run over it unchanged (carrier audit fix 3). The hub was only a mailbox before (`mesh.rs`):
//! long-polled inbox, text sends, 64 KB reads, no live attach.
//!
//! Nothing here is a second relay or a second handshake. The relay is the Cloud carrier's
//! (cmux `relays/cloudflare-do`, Worker `cmux-remote-relay-<env>`), reached with cmux-remote's
//! relay client ([`RelayProvider`] to dial, [`spawn_relay_daemon_registration`] to serve), and
//! the stream runs cmux-remote's Noise XX handshake ([`initiate_secure_link_pipelined`],
//! [`accept_secure_link`]) with each machine's node key (`node.wg.key`, whose public half the hub
//! already holds as the machine's `daemonId`). The relay and the platform see ciphertext only.
//!
//! Tickets come from the platform (`POST /v1/mesh/carrier`, cmux-platform `MeshCarrier.ts`) by
//! the machine's `cmm_` credential: a Register ticket for this machine's own slot with the keys
//! of its person's other live machines (`peers`, the only keys the handshake lets in), or a
//! Connect ticket for a peer's slot with the key to pin (`peer_key`). Another person's machine,
//! another team's or a revoked one gets no ticket.
//!
//! - Dial: [`HubCarrier::dial`] returns a [`HubStream`], a duplex byte stream to the peer's
//!   WebSocket listener (its tokens and peer proofs are still checked there, as over WireGuard).
//!   [`HubCarrier::probe`] is the same dial, measured and closed: the probe hook a set of live
//!   paths uses to rank this one.
//! - Serve: [`HubCarrier::serve`] registers this machine's slot and bridges each admitted circuit
//!   to the daemon's loopback WebSocket listener, as `wireguard.rs` bridges WireGuard streams.
//! - Peers: a peer whose config names a WireGuard key reaches it through the carrier too
//!   ([`HubCarrierSlot`]); [`HubCarrier::set_route`] names another.
//! - Services: a circuit reaches the acpmux listener unless its first record names another
//!   service ([`CircuitService`]). [`CircuitService::CmuxTui`] reaches the machine's cmux-tui
//!   remote daemon on loopback (`cmux remote exec|cp|connect --via-machine`), only while the
//!   machine's owner named that daemon and granted control ([`CmuxTuiGate`],
//!   `cmux_tui_service.rs`). The remote protocol's own Noise handshake and device enrollment run
//!   inside the circuit: the carrier proves which machine dialed, never who may run commands.
//!   [`CircuitService::CmuxTuiSession`] reaches the machine's own cmux-tui session daemon (its
//!   app's, a unix socket), so another of the person's machines opens a workspace there; only
//!   while the person on that machine granted "control for my other machines signed in to this
//!   account" ([`SessionGate`], `session_service.rs`), refused by default.
//!   [`CircuitService::TransferSource`] reads the pages of a chat this machine is moving to the
//!   dialer (`hub/transfer_pull.rs`), only for a move whose target is the dialer's proven key
//!   ([`TransferGate`], `transfer_service.rs`).
//!
//! The node key in two protocols. `node.wg.key` is WireGuard's static key and this carrier's
//! Noise XX static key. The acpmux owner allows that reuse on these conditions, and they bind
//! every change here:
//! 1. Both protocols stay BLAKE2s ([`NOISE_PROTOCOL`] and [`WIREGUARD_NOISE_PROTOCOL`] name the
//!    same hash, and the two names keep their transcripts apart). If either suite changes, the
//!    keys split. `tests/hub_carrier.rs` pins it.
//! 2. The key is used only as a Noise static key: no signing, no raw DH and no KDF input
//!    anywhere else.
//! 3. A copied home stays off: `daemon.rs` starts no carrier while the clone check is unsettled
//!    or the home is a copy, and a copy's join credential gets no ticket. A key replaced
//!    (`mesh_node_key::replace_at`) while the carrier runs stops it: its key check
//!    ([`HubCarrier::with_key_check`]) unregisters it and refuses its dials.
//!
//! The carrier needs the node key and nothing else of WireGuard: not acpmux's WireGuard transport
//! (`transport.wireguard`), its static endpoints (`wireguardStatic`) or any Labs switch. It reads
//! the key only under this machine's key lock (`cmux_link::key_holder`): the transport's, when
//! the transport runs, else its own ([`KeyLease`]), taken only where no cmux link serves this
//! home's node key and handed to the link once one does, the rule the transport follows
//! (`mesh_node_key::link_serves_node_key`). The lock exists because a key carries one live
//! WireGuard session per peer, so the link (or the transport) stays the one holder of the key's
//! session. Where the link holds the lock the carrier takes none and reads the key through
//! `key_holder::open_for_noise_static`: it opens no WireGuard session, only the Noise XX static
//! key of condition 2, so the key still has one session holder and the machine stays reachable
//! (`cmux remote exec --via-machine`) with the app's link running. A key the link then replaces
//! stops the carrier, as any replaced key does (condition 3).
//!
//! Load: per machine one relay control socket (the registration, pinged a third of its lease);
//! per live pair one relay circuit (two sockets) and one ticket call per dial. The dialer closes
//! its allocation socket once the circuit is open.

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
/// WireGuard's Noise protocol (its CONSTRUCTION), whose static key the carrier reuses.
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
    /// `relay+do://host` (the Durable Object relay) or `relay+ws://host` (the native one).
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
    /// Connect: the far machine's join name (`cmux16`), when the platform says
    /// (cmux-platform#1917). It names machines the carrier lends from another team of the
    /// person, which this team's mesh address book never lists ([`Self::peer_host`] too).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_name: Option<String>,
    /// Connect: the far machine's hostname, when the platform says.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_host: Option<String>,
    /// Register: the services each key in `peers` serves (RFD 0127 cut 3), by key. A machine the
    /// map names refuses a service it leaves out at the dialer, before any circuit
    /// ([`HubCarrier::dial_service_on`]); a key it does not name, or no map, dials as before.
    #[serde(default)]
    pub peer_services: HashMap<String, Vec<String>>,
    /// The other relays the platform may carry this slot on, in its order of preference after
    /// `relay` (re-homing, `hub_carrier_rehome.rs`).
    #[serde(default)]
    pub relays: Vec<String>,
    /// Relays we placed near the machines (RFD 0060 Weft move 4), each with its own ticket for
    /// this same slot and permission (`hub_carrier_placed.rs`).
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
    /// The acpmux daemon's loopback WebSocket listener. A circuit whose first record names no
    /// service is this one's, as every circuit was before services had names.
    Acpmux,
    /// The machine's cmux-tui remote daemon, its WebSocket listener on loopback `port`.
    CmuxTui { port: u16 },
    /// [`Self::CmuxTui`]'s daemon through a pipe this machine holds across the stream's end, so
    /// an ssh session lives through the dialer's acpmux restarting (RFD 0127 cut 4,
    /// `hub_carrier_resume.rs`). Hello `{"service":"cmux-tui","port":P,"target":"resume"}`; a
    /// daemon from before it refuses it `service.unknown`, and the dialer opens a plain one.
    CmuxTuiResume { port: u16 },
    /// The machine's own cmux-tui session daemon, the one its app shows (`CMUX_TUI_SOCKET`): a
    /// workspace and its terminals opened from another of the person's machines. Hello
    /// `{"service":"cmux-tui","target":"session"}`. Reached only while the person granted
    /// "control for my other machines signed in to this account" on that machine
    /// ([`SessionGate`], `cmux_tui_service.rs`); refused by default.
    CmuxTuiSession,
    /// The machine's consent service: one request, one answer (`consent_grant_service.rs`).
    /// Hello `{"service":"consent"}`.
    Consent,
    /// Calls this machine's acpmux daemon runs for another of the person's machines, one JSON
    /// line each way per call (`machine_call_service.rs`): Computer Use here for an agent whose
    /// loop runs on that machine. Hello `{"service":"machine-call"}`. Reached only while the
    /// person granted "control for my other machines signed in to this account" on this machine
    /// ([`MachineCallGate`]); refused by default.
    MachineCall,
    /// The pages of a chat this machine is moving to the dialer (`hub/transfer_pull.rs`):
    /// length-prefixed JSON requests `read` and `renew`, served by [`TransferGate`] for a move
    /// whose target is the dialer's Noise-proven key. Hello `{"service":"acpmux-transfer"}`.
    /// Never the WebSocket listener, so it has no connection origin.
    TransferSource,
    /// Answers every byte it reads with the same byte, in process: a health check that goes
    /// through the real path (RFD 0127 cut 3, H8) at one round trip, never a dial of sshd.
    /// Hello `{"service":"echo"}`. Always served, and nothing it reaches needs a grant.
    Echo,
    /// The lane-gh broker this machine runs for the person's other machines, each reaching its
    /// own broker socket (RFD 0127 cut 2, `hub_carrier_broker.rs`), in place of a per-machine
    /// `ssh -R` forward. Hello `{"service":"lane-gh-broker"}`. Off unless the owner names the
    /// broker's socket (`laneGhBroker`); rides only a kept circuit's stream.
    LaneGhBroker,
    /// [`Self::LaneGhBroker`] through a pipe this machine's pipe host holds across the stream's
    /// end (`hub_carrier_pipe_host.rs`), so a broker call in flight lives through the broker
    /// host's acpmux updating to a new build: the dialer's hold redials and resumes it (RFD 0082
    /// path 3, hq `docs/design/carrier-circuit-host.md`). Hello
    /// `{"service":"lane-gh-broker","target":"resume"}`; a daemon from before it refuses it
    /// `service.unknown`, and the dialer opens a plain one. `bulk` is the dialer's own choice of
    /// circuit (the call's first line is no longer in the stream's open to classify it); it is
    /// not on the wire.
    LaneGhBrokerResume { bulk: bool },
    /// This machine's iroh address (`hub_carrier_iroh.rs`), so the dialer can open the iroh
    /// path beside the relay; rides only a kept circuit's stream, and is refused while iroh is
    /// off.
    IrohAddr,
    /// The candidate exchange of a punch (`hub_carrier_punch.rs`): one JSON line each way, the
    /// addresses each machine opens toward the other from. Hello `{"service":"direct-offer"}`;
    /// a daemon from before it refuses it `service.unknown` and the dialer keeps to the relay.
    /// Rides only a kept circuit's stream.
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

/// Whether this machine lets a circuit read the pages of its moves
/// ([`CircuitService::TransferSource`]), and the server of its requests.
#[async_trait]
pub trait TransferGate: Send + Sync + 'static {
    /// Whether the machine whose hub `daemonId` is `from` may open one at all (the Noise
    /// handshake proved `from`). Each request is held to its move again.
    async fn admit(&self, from: &str) -> Result<(), ServiceRefusal>;
    /// Serves the circuit's requests on `io` until it closes.
    async fn serve(&self, from: String, io: tokio::io::DuplexStream);
}

/// The service name a hello gives [`CircuitService::MachineCall`].
pub const MACHINE_CALL_SERVICE: &str = "machine-call";

/// Which of a pair's two kept circuits a stream rides (RFD 0039 cut 5, H13): a cheap read never
/// waits behind bulk bytes in one circuit's TCP. A plain port pipe (`remote.pipe`: ssh, scp,
/// rsync, a forwarded port) is bulk; the acpmux and cmux-tui session services are cheap, and so is
/// a machine call (one bounded line each way, which a click must not wait behind a copy for).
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
            | CircuitService::TransferSource
            | CircuitService::LaneGhBrokerResume { bulk: true } => Self::Bulk,
            // A broker call is one request and its answer, which a click waits for.
            CircuitService::Acpmux
            | CircuitService::CmuxTuiSession
            | CircuitService::Consent
            | CircuitService::MachineCall
            | CircuitService::Echo
            | CircuitService::LaneGhBroker
            | CircuitService::LaneGhBrokerResume { bulk: false }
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

/// The `target` a hello gives [`CircuitService::CmuxTuiResume`] and
/// [`CircuitService::LaneGhBrokerResume`].
pub const RESUME_TARGET: &str = "resume";

/// The first bytes of a record that names a circuit's service. A WebSocket upgrade (the acpmux
/// service's first bytes) never starts with NUL.
pub const SERVICE_HELLO: &[u8] = b"\0cmux-circuit/1\n";
/// The service name a hello gives [`CircuitService::CmuxTui`].
pub const CMUX_TUI_SERVICE: &str = "cmux-tui";
/// The service name a kept circuit's stream gives [`CircuitService::Acpmux`]. A plain circuit
/// to the acpmux listener still sends no hello, so a daemon from before this name reads it.
pub const ACPMUX_SERVICE: &str = "acpmux";
/// The longest hello or answer record.
const MAX_HELLO_BYTES: usize = 1024;

/// Why a machine refused a circuit's service: a `reason` code the dialer can act on and a line
/// for the person.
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

/// Whether this machine lets a circuit reach its cmux-tui remote daemon, and where it listens.
#[async_trait]
pub trait CmuxTuiGate: Send + Sync + 'static {
    /// The loopback address a circuit that asked for `port` reaches, or why it may not.
    async fn admit(&self, port: u16) -> Result<SocketAddr, ServiceRefusal>;
}

/// Whether this machine lets a circuit reach its own cmux-tui session daemon
/// ([`CircuitService::CmuxTuiSession`]), and the unix socket it listens on.
#[async_trait]
pub trait SessionGate: Send + Sync + 'static {
    /// The socket a circuit from the machine whose hub `daemonId` is `from` reaches, or why it
    /// may not. `from` is the dialer's key as the Noise handshake proved it.
    async fn admit(&self, from: &str) -> Result<std::path::PathBuf, ServiceRefusal>;
}

/// Whether this machine runs calls for another of the person's machines
/// ([`CircuitService::MachineCall`]), and the stream its handler answers on.
#[async_trait]
pub trait MachineCallGate: Send + Sync + 'static {
    /// This machine's end of the circuit, its handler already reading the other end, for a
    /// circuit from the machine whose hub `daemonId` is `from` (as the Noise handshake proved
    /// it), or why it may not.
    async fn open(&self, from: &str) -> Result<HubStream, ServiceRefusal>;
}

/// The hello record of `service`; None for the acpmux listener, whose plain circuits send none.
fn service_hello(service: CircuitService) -> Option<Bytes> {
    match service {
        CircuitService::Acpmux => None,
        named => Some(hello_record(named)),
    }
}

/// The name a machine advertises for `service` in its Register ticket's `peer_services`: the
/// hello's `service` word. The cmux-tui remote daemon, its resumable pipe and its session share
/// one word, so a machine serving any of them advertises `cmux-tui`.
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
        CircuitService::LaneGhBroker | CircuitService::LaneGhBrokerResume { .. } => {
            LANE_GH_BROKER_SERVICE
        }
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

/// The hello record that names `service`, the acpmux listener included (a kept circuit's
/// stream always names its service).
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
        CircuitService::LaneGhBrokerResume { .. } => {
            serde_json::json!({"service": LANE_GH_BROKER_SERVICE, "target": RESUME_TARGET})
        }
        CircuitService::IrohAddr => serde_json::json!({"service": IROH_ADDR_SERVICE}),
        CircuitService::DirectOffer => serde_json::json!({"service": punch::DIRECT_OFFER_SERVICE}),
    };
    let mut record = SERVICE_HELLO.to_vec();
    record.extend_from_slice(body.to_string().as_bytes());
    Bytes::from(record)
}

/// The service a circuit's first record names: None when it names none (the acpmux listener's
/// bytes), else the service or why the hello does not parse.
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
        (Some(LANE_GH_BROKER_SERVICE), None, Some(RESUME_TARGET))
            if hello.get("port").is_none() =>
        {
            Ok(CircuitService::LaneGhBrokerResume { bulk: false })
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

/// Whether a kept circuit's open that came to `opened` is dialed once more on a fresh circuit.
/// Only when the far service never answered at all ([`mux::UNANSWERED`]): no refusal, no error,
/// no admission. Only with no early bytes, so nothing the stream sent can reach the service
/// twice. And only for a service whose admission asks no person (the acpmux listener, echo, the
/// iroh address, a punch's offer): a fresh open of any other service could ask the far
/// machine's owner for consent a second time, so its unanswered open stays the dial's answer.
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

/// Why a dial left its kept circuit for a fresh one after [`unanswered_retries`].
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

/// Where the relay tickets come from: the platform in a daemon, a fixed relay in tests.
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
    /// Connect tickets for every machine the Register ticket lets in, pre-minted by the platform
    /// (RFD 0039 cut 5); `None` from a platform that mints none.
    async fn connects(&self) -> Result<Option<Vec<CarrierAnswer>>, String> {
        Ok(None)
    }
    /// What a log may say of where the tickets come from: the hub's origin, never a token.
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

/// How often the register loop says at info that the hub still refuses, after its first warn.
/// By time, not by attempt count: one ask can take from milliseconds (a refusal) to the hub
/// client's 30 s call bound (a hub that does not answer), so a count would say nothing of when
/// the next line comes. At the 60 s backoff cap this is about one line per 8 to 10 asks, six an
/// hour, which keeps a day of refusals readable and the current state never older than 10 min.
const REFUSAL_SAID_EVERY: Duration = Duration::from_secs(600);
/// How often the carrier looks for kept circuits that ended under it ([`HubCarrier::keep_reopening`]):
/// a scan of its own table, no I/O unless one ended.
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
    /// How long a dial waits for the far machine to join the circuit it allocated. A carrier
    /// that serves answers in well under a second; past this the machine's carrier is taken as
    /// not serving, and the dial says so rather than leave the caller on its own timeout.
    pub peer_join: Duration,
    /// How often a kept circuit (`hub_carrier_mux.rs`) pings the far machine; two periods with
    /// nothing heard close it.
    pub keepalive: Duration,
    /// How long a kept circuit with no stream stays open.
    pub kept_idle: Duration,
    /// How long a serving carrier's registration may stay down before it registers on the
    /// platform's next relay (`hub_carrier_rehome.rs`); only when the platform names another.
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
            // The relay drops a circuit idle 10 min (`relays/cloudflare-do/src/abuse.rs`); the
            // keepalive keeps it busy, and this lets go of a machine nobody dialed in an hour. At
            // 10 min every 15-minute NOW weft probe pass and every agent's occasional ssh to a
            // peer paid a whole new circuit (0.6 s p50, 0.86 s p95 measured 2026-11-24 from
            // gcp-agent-lane-13) where a stream on the kept one costs 0.086 s p50: an idle kept
            // circuit is one 30 s ping, so holding it an hour is cheap.
            kept_idle: Duration::from_secs(3600),
            // A relay that restarts is back in about a second (the registration's first retry);
            // past this one that went away is taken as gone, and the host moves.
            rehome_after: Duration::from_secs(3),
        }
    }
}

/// Whether the carrier's key is still the machine's node key (false once it was replaced).
pub type KeyCheck = Arc<dyn Fn(&[u8; 32]) -> bool + Send + Sync>;

/// Counters for the load a carrier puts on the relay (`acpmux peers --json` may show them).
#[derive(Debug, Default)]
pub struct Stats {
    pub dials: AtomicU64,
    pub accepted: AtomicU64,
    /// Plaintext bytes this machine sent and received over the carrier.
    pub sent: AtomicU64,
    pub received: AtomicU64,
    /// Relay records (one Noise record each) both ways.
    pub records: AtomicU64,
    /// Kept circuits opened again after they ended under the carrier ([`HubCarrier::keep_reopening`]).
    pub kept_reopens: AtomicU64,
    /// Dials that rode a kept circuit as a new stream (`hub_carrier_mux.rs`), not a new circuit.
    pub kept_opens: AtomicU64,
    /// Kept circuits opened.
    pub kept_circuits: AtomicU64,
    /// Times this machine's own slot moved to the platform's next relay (re-homing).
    pub rehomes: AtomicU64,
}

/// Where a new circuit's time went, step by step (`RUST_LOG=acpmux::hub_carrier=debug` logs it
/// for every dial).
#[derive(Debug, Clone, Copy, Default)]
pub struct DialStages {
    /// The platform's Connect ticket (`POST /v1/mesh/carrier`).
    pub ticket: Duration,
    /// The relay's allocation socket: TCP, TLS, the WebSocket upgrade and the allocate answer.
    pub relay: Duration,
    /// The far machine joining the circuit (its registration hears of it and opens its socket).
    pub peer_join: Duration,
    /// Noise XX, the far machine's accept included.
    pub noise: Duration,
    /// The service hello and its answer (the far machine's admission included).
    pub answer: Duration,
    /// The circuit rides a relay later in its dial order than the first: the first (the
    /// nearest placed relay, or the one that last carried the machine) refused or failed, as it
    /// does while the far machine's registration there is down. A kept circuit opened so is
    /// moved back once the first carries again (`hub_carrier_kept_fallback.rs`).
    pub fell_back: bool,
}

/// Count a call that got its stream in `gauges.carrier.calls`: a port pipe (ssh, scp, a forwarded
/// port: the bulk lane) or a cheap call, on a kept circuit or a new one (RFD 0056 part 5).
fn record_call(lane: CircuitLane, kept: bool) {
    crate::gauges::carrier::global().call(lane == CircuitLane::Bulk, kept);
}

impl DialStages {
    pub fn total(&self) -> Duration {
        self.ticket + self.relay + self.peer_join + self.noise + self.answer
    }

    /// Log the stages and record them in `gauges.carrier` (`acpmux status`'s `carrier:` line).
    /// A plain acpmux link asks no service, so its zero answer is no answer sample.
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

/// How one service dial went, for a caller that reports it (`_acpmux/remote.pipe`'s reply).
#[derive(Debug, Clone, Copy, Default)]
pub struct DialReport {
    /// It rode a kept circuit that was already open: one stream OPEN and its ANSWER.
    pub kept: bool,
    /// The new circuit it opened, step by step (a kept circuit's first dial, or a plain one).
    pub circuit: Option<DialStages>,
    /// The stream's OPEN to its ANSWER on an already-open kept circuit.
    pub stream: Duration,
    /// The path it took: the relay, or a direct connection (`hub_carrier_direct.rs`).
    pub via: direct::Via,
    /// How many of the stream's first bytes rode behind its OPEN, before the answer
    /// ([`HubCarrier::dial_service_early`]); 0 when none did.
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
    /// The circuit could not open at all (no ticket, not serving): a plain dial fares no better.
    Failed(String),
    /// The circuit failed after the stream's early bytes left: the far service may have acted
    /// on them, so no other path dials it again ([`mux::OpenFailed::early_out`]).
    Lost(String),
    /// No kept circuit for this one: take a plain circuit.
    Plain(String),
}

/// One machine's hub carrier: its key, its ticket source and its peer routes.
pub struct HubCarrier {
    /// Connect asks go through [`Self::ticket_cache`]; Register asks pass straight through.
    tickets: Arc<dyn Tickets>,
    /// One Connect ticket per far machine, kept and renewed off the dial path (cut 5).
    ticket_cache: Arc<tickets::TicketCache>,
    /// Whether the pre-mint loop ([`tickets::TicketCache::premint_until`]) runs.
    preminting: std::sync::atomic::AtomicBool,
    /// The node key as a Noise static key; [`Self::rekey`] puts the next one in.
    identity: RwLock<StaticIdentity>,
    /// How many times [`Self::rekey`] ran; the serve loop registers again when it moves.
    generation: AtomicU64,
    rekeyed: tokio::sync::Notify,
    routes: Mutex<HashMap<String, String>>,
    /// The keys the last Register ticket let in (`peers`): the machines that reach this one
    /// under its current key.
    allowed: Arc<RwLock<HashSet<[u8; 32]>>>,
    /// The services each of those machines serves, as the last Register ticket named them
    /// (`peer_services`), by key (standard base64). Empty when the ticket named none.
    peer_services: Arc<RwLock<HashMap<String, HashSet<String>>>>,
    /// When a circuit from a key [`Self::allowed`] did not hold last asked the platform for
    /// this machine's peers again ([`Self::admits`]); held across the ask, so one runs at a time.
    peer_refresh: tokio::sync::Mutex<Option<Instant>>,
    timings: Timings,
    stats: Arc<Stats>,
    key_check: Option<KeyCheck>,
    /// Whether a circuit may reach this machine's cmux-tui remote daemon; none refuses it.
    cmux_tui: RwLock<Option<Arc<dyn CmuxTuiGate>>>,
    /// Whether a circuit may reach this machine's own cmux-tui session daemon; none refuses it.
    session: RwLock<Option<Arc<dyn SessionGate>>>,
    /// Whether a circuit may reach this machine's consent service; none refuses it.
    consent: RwLock<Option<Arc<dyn crate::consent_grant_service::ConsentGate>>>,
    /// Who may have this machine run calls for them; None refuses every such circuit.
    machine_call: RwLock<Option<Arc<dyn MachineCallGate>>>,
    /// Whether a circuit may read the pages of a move this machine began; none refuses it.
    transfer: RwLock<Option<Arc<dyn TransferGate>>>,
    /// Whether a stream may reach this machine's lane-gh broker; none refuses it.
    lane_gh_broker: RwLock<Option<Arc<dyn broker::LaneGhBrokerGate>>>,
    /// Why this machine's own registration cannot heal by retrying alone, while it cannot
    /// (`credential-unavailable`: no Register ticket comes). [`Self::serve_reason`].
    serve_reason: RwLock<Option<OfflineReason>>,
    /// One kept, multiplexed circuit per machine this carrier dialed a named service on.
    kept: mux::KeptCircuits,
    /// Held while the carrier lives: a kept circuit's keepalive closes it once this is gone.
    alive: Arc<()>,
    /// Whether this machine serves kept circuits; off only to stand in for an acpmux that
    /// predates them ([`Self::serve_kept_circuits`]).
    serves_kept: std::sync::atomic::AtomicBool,
    /// Whether acpmux links ride kept circuits as streams, dialed and served
    /// ([`Self::acpmux_streams`]).
    acpmux_streams: std::sync::atomic::AtomicBool,
    /// Which relay last carried each far machine; a dial tries it first (re-homing).
    homes: rehome::Homes,
    /// The relay this machine's own slot is registered on now, once one is.
    serving_on: RwLock<Option<String>>,
    /// The direct path to machines on this machine's private network (`hub_carrier_direct.rs`).
    direct: direct::Direct,
    /// The iroh path to the person's other machines (`hub_carrier_iroh.rs`), off unless
    /// `irohDirect` is set.
    iroh: iroh_path::Iroh,
    /// The placed relays' round trips, and which is nearest (`hub_carrier_placed.rs`).
    nearest: Arc<placed::Nearest>,
    /// Circuits refused at the join on each placed relay's slot (`hub_carrier_slot_faults.rs`).
    slot_faults: Arc<slot_faults::SlotFaults>,
    /// A take-over's make-before-break (`hub_carrier_handover.rs`).
    handover: handover::Handover,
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
            slot_faults: Arc::default(),
            handover: handover::Handover::default(),
        })
    }

    /// The carrier with `check`, asked before every dial and every `timings.key_check` while it
    /// serves: once it says the key is no longer the machine's, dials are refused and the slot
    /// is unregistered (condition 3 in the module doc).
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
            slot_faults: Arc::default(),
            handover: handover::Handover::default(),
        })
    }

    /// False once the machine's node key is no longer this carrier's. Checked under the key's
    /// lock, so it never sees a [`Self::rekey`] half done.
    pub fn key_current(&self) -> bool {
        // Handing over: the lease went to the next daemon; this carrier serves on the Noise key
        // alone until that daemon's registration replaces its own (`hub_carrier_handover.rs`).
        if self.handover.on() {
            return true;
        }
        let identity = self.identity.read().unwrap_or_else(|e| e.into_inner());
        self.key_check.as_ref().is_none_or(|check| check(&identity.public_key()))
    }

    /// This carrier's key now.
    fn identity(&self) -> StaticIdentity {
        self.identity.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// The node key rotated (`machine_tunnel.rs` rekey): `promote`, which makes `private` the
    /// machine's node key on disk, runs under the lock every key check takes, then `private`
    /// becomes this carrier's key. A check sees the old key in both places or the new key in
    /// both, never one of each, so a rotation never reads as a replaced key; the serve loop
    /// registers the slot again under the new key. A failed `promote` changes nothing.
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

    /// The keys of the machines the platform's last Register ticket let reach this one
    /// (standard base64, sorted). Empty before the first registration.
    pub fn registered_peers(&self) -> Vec<String> {
        let allowed = self.allowed.read().unwrap_or_else(|e| e.into_inner());
        let mut keys: Vec<String> =
            allowed.iter().map(|k| base64::engine::general_purpose::STANDARD.encode(k)).collect();
        keys.sort();
        keys
    }

    /// The services machine `daemon` advertised in the last Register ticket; None when the ticket
    /// named none for it (then nothing is refused locally).
    pub fn peer_services(&self, daemon: &str) -> Option<Vec<String>> {
        let known = self.peer_services.read().unwrap_or_else(|e| e.into_inner());
        let mut names: Vec<String> = known.get(daemon)?.iter().cloned().collect();
        names.sort();
        Some(names)
    }

    /// The machines (keys, standard base64) whose last Register ticket advertised `service`,
    /// the freshest kept link first, then those with none, each group by key.
    pub fn peers_serving(&self, service: &str) -> Vec<String> {
        let mut keys: Vec<String> = {
            let known = self.peer_services.read().unwrap_or_else(|e| e.into_inner());
            known.iter().filter(|(_, s)| s.contains(service)).map(|(k, _)| k.clone()).collect()
        };
        keys.sort();
        keys.sort_by_key(|k| self.link_age(k).unwrap_or(Duration::MAX));
        keys
    }

    /// How long since anything came back on a live kept circuit to `daemon`, the freshest of its
    /// circuits: a local read of link liveness, no round trip (RFD 0127 cut 3). The dialer pings
    /// each kept circuit every [`Timings::keepalive`] and closes it after two silent periods, so a
    /// healthy link reads under one period. None when no kept circuit to `daemon` is open.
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

    /// The key of the machine the platform's pre-minted Connect tickets name `name` (its join
    /// name or hostname, [`tickets::TicketCache::named`]): every machine this carrier lends,
    /// the ones joined in another team of the person included.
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

    /// Let circuits reach this machine's own cmux-tui session daemon as `gate` decides.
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

    /// Let this machine run calls for the person's other machines as `gate` decides.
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

    /// Let streams reach this machine's lane-gh broker as `gate` decides (RFD 0127 cut 2).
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
    /// The carrier stops (shutdown, a rekey, a replaced key): the caller decides what follows.
    Stop,
    /// The relay stayed down past `rehome_after`: register on the next one.
    Rehome,
    /// The relay answered busy (503, 429), with its `Retry-After` when it sent one: register on
    /// the next one now, and come back to this one only after that wait.
    Full(Option<Duration>),
}

/// Sleeps until `at`; never returns without one (its `select!` arm is off then).
async fn sleep_until_some(at: Option<tokio::time::Instant>) {
    match at {
        Some(at) => tokio::time::sleep_until(at).await,
        None => std::future::pending().await,
    }
}

/// The running registration of [`HubCarrier::serve`]. Dropping it unregisters, and frees the key
/// lock the carrier took itself ([`KeyLease`]), if it took one.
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

/// Where a peer finds its hub carrier: the daemon's one carrier, set once it starts (peers
/// start before it, `hub/mod.rs` `build`), and whether one is expected at all.
#[derive(Clone, Default)]
pub struct HubCarrierSlot(Arc<std::sync::RwLock<Option<Arc<HubCarrier>>>>, bool, bool);

impl HubCarrierSlot {
    /// A slot for a daemon whose startup may run the carrier: one with the joined machine
    /// credential (`meshRelay.credential: "join"`). Whichever holds the node key lock (the
    /// WireGuard transport, the carrier's own lease, or the cmux link, whose key the carrier
    /// reads as a Noise static key only), [`start_configured`] runs it.
    pub fn for_daemon(
        config: &crate::config::Config,
        _wireguard: Option<&Arc<crate::wireguard::Transport>>,
    ) -> Self {
        let joined = config
            .mesh_relay
            .as_ref()
            .is_some_and(|relay| relay.credential.as_deref() == Some("join"));
        Self(Arc::default(), joined, config.hub_by_name)
    }

    /// `hubByName`: a saved peer whose config names no hub `daemonId` takes the hub path to
    /// the machine the hub lists under the same name ([`HubCarrier::lent_machine`]), with its
    /// configured `ssh://` URL kept as the fallback (docs/design/autocloud-hub.md, "Peer
    /// entries"). Off by default until tested on the person's Mac and phone.
    pub fn by_name(&self) -> bool {
        self.2
    }

    /// Whether the carrier runs or this daemon's startup may start it.
    pub fn expected(&self) -> bool {
        self.1 || self.get().is_some()
    }

    /// Makes `carrier` the daemon's, in place of one a stop left or a join replaced.
    pub fn set(&self, carrier: Arc<HubCarrier>) {
        use crate::no_panic::RwLockExt;
        *self.0.write_or_recover() = Some(carrier);
    }

    /// The carrier that runs, if one does.
    pub fn get(&self) -> Option<Arc<HubCarrier>> {
        use crate::no_panic::RwLockExt;
        self.0.read_or_recover().clone()
    }

    /// No carrier: it stopped ([`stop_kept`]). A peer's dial finds none rather than the stopped
    /// one, whose tickets come from the left join's hub and credential.
    pub fn clear(&self) -> Option<Arc<HubCarrier>> {
        use crate::no_panic::RwLockExt;
        self.0.write_or_recover().take()
    }
}

pub(crate) struct Incoming {
    carrier: Arc<HubCarrier>,
    websocket: SocketAddr,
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

/// Carry bytes between `io` and the Noise link until either side ends, then close both.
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

/// Keep the services the Register answer named for each machine (none when it named none).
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

/// The platform's tickets, by this machine's `cmm_` credential, through the mesh hub's client.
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

/// How often a carrier on its own key lock asks whether a cmux link now serves this home's node
/// key (the transport's handoff asks as often, `daemon.rs` `LINK_HANDOFF_EVERY`).
const LINK_HANDOFF_EVERY: Duration = Duration::from_secs(2);

/// Whether a cmux link serves the node key in `home` (or will at its next start): the link
/// recorded for it, else the one by this process's environment. The transport's rule
/// (`wireguard.rs`): there the link is the one key holder and acpmux takes no key lock.
fn link_serves(home: &std::path::Path) -> bool {
    let link_dir =
        crate::mesh_node_key::recorded_link_dir(home).or_else(crate::wireguard::env_link_state_dir);
    crate::mesh_node_key::link_serves_node_key(link_dir.as_deref(), home)
}

/// The key lock the carrier took itself, with no WireGuard transport running: held while the
/// carrier serves, and handed to the cmux link as soon as one serves this home's node key (as
/// `Transport::yield_to_link` hands the transport's), so `cmux link ensure` never waits on the
/// daemon. The carrier keeps only a weak share ([`KeyCheck`]): once the lock goes, its key check
/// fails, and it unregisters and refuses its dials. Dropping the lease frees the lock at once.
pub(crate) struct KeyLease {
    held: Arc<Mutex<Option<Arc<cmux_link::key_holder::KeyHolder>>>>,
    handoff: tokio::task::JoinHandle<()>,
}

impl KeyLease {
    /// Takes this machine's key lock in `home` (the caller checked that no cmux link serves its
    /// node key there, [`link_serves`]), unless another process holds the lock (a link, another
    /// daemon): then the carrier stays off.
    fn take(home: &std::path::Path) -> Option<(Self, Arc<cmux_link::key_holder::KeyHolder>)> {
        use cmux_link::key_holder::{KeyHolder, KeyHolderError};
        let holder = match KeyHolder::acquire(home) {
            Ok(holder) => Arc::new(holder),
            // A link that outlived its state directory holds it for nothing: stop that one
            // process and take the lock (`hub_carrier_orphan_link.rs`).
            Err(KeyHolderError::KeyHeld { pid: Some(pid) }) if orphan_link::reclaim(home, pid) => {
                match KeyHolder::acquire(home) {
                    Ok(holder) => Arc::new(holder),
                    Err(e) => {
                        tracing::warn!(
                            "hub carrier off for this run: the node key lock stayed held after \
                             its orphaned cmux link was stopped: {e}"
                        );
                        return None;
                    }
                }
            }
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

/// The node key, read only under this machine's key lock (`cmux_link::key_holder`): the one this
/// daemon's WireGuard transport holds, or the carrier's own ([`KeyLease`]). Where the cmux link
/// is the key holder the carrier takes no lock (it would refuse the link's `cmux link ensure`,
/// `key_held`) and reads the key as a Noise static key instead ([`linked_node_key`]).
fn node_key(
    state_dir: &std::path::Path,
    held: Arc<cmux_link::key_holder::KeyHolder>,
) -> Result<(Arc<cmux_link::key_holder::KeyHolder>, zeroize::Zeroizing<[u8; 32]>), String> {
    let (_, private) = crate::mesh_node_key::load_or_create_held(state_dir, &held)
        .map_err(|e| format!("no node key: {e:#}"))?;
    Ok((held, private))
}

/// The node key where a cmux link serves it, read with no lock as a Noise static key (never
/// created: the link adopted the key, so it exists; none means the carrier stays off).
fn linked_node_key(state_dir: &std::path::Path) -> Result<zeroize::Zeroizing<[u8; 32]>, String> {
    crate::mesh_node_key::read_noise_static(state_dir)
        .map_err(|e| format!("no node key to read beside the cmux link: {e:#}"))
}

/// The daemon's hub carrier: on when config.json names a mesh hub with the joined machine
/// credential (`meshRelay.credential: "join"`), this home is not a copy, and it holds the node
/// key: under the key lock the daemon's WireGuard transport hands it (`held`), else under its own
/// ([`KeyLease`]), which it takes only where no cmux link serves this home's node key. No
/// `transport.wireguard`, `wireguardStatic` or Labs switch is needed. Where the link holds the
/// key the carrier serves too, on a lockless read of the key as a Noise static key
/// ([`linked_node_key`]): a customer's Mac with the app's link running stays reachable over the
/// relay. It serves at once; peers find it through `hub.hub_carrier`.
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
    // Only this daemon's loopback listener, whose tokens stay mandatory, as WireGuard's bridge.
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
    // The transport's lock when it runs; else the carrier's own, unless the link holds the key
    // (then none: the carrier reads the key as a Noise static key).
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
    // A copy of another machine's home never serves (condition 3), whatever its credential.
    let copied_home = state_dir.to_path_buf();
    if tokio::task::spawn_blocking(move || {
        crate::cloud_join::copied_from_another_box_at(&copied_home)
    })
    .await
    .unwrap_or(true)
    {
        tracing::warn!("hub carrier off: this home was copied from another machine");
        return None;
    }
    let home = state_dir.to_path_buf();
    // The carrier runs only while the transport or its lease holds the lock: it keeps no share of
    // it, so a transport or lease that yields to the cmux link (`Transport::yield_to_link`,
    // [`KeyLease`]) frees the key at once, and from then the check fails: the carrier unregisters
    // and refuses its dials.
    // A lock handed to the cmux link is no end of the carrier: it serves on the Noise key, so
    // while a link serves this home's key the check holds on the key alone.
    let holder = holder.as_ref().map(Arc::downgrade);
    let check: KeyCheck = Arc::new(move |public: &[u8; 32]| {
        let held =
            holder.as_ref().is_none_or(|holder| holder.upgrade().is_some()) || link_serves(&home);
        held && crate::mesh_node_key::public_key_at(&home).is_some_and(|now| now == *public)
    });
    let carrier = HubCarrier::with_key_check(
        Arc::new(PlatformTickets { hub: client, shown: config.shown() }),
        *private,
        Timings::default(),
        check,
    );
    // Off unless the owner names the daemon (`remoteDaemon`) and grants control.
    carrier.set_cmux_tui_gate(Arc::new(crate::cmux_tui_service::ConfiguredGate::new(hub)));
    // Off unless the person on this machine allowed its other signed-in machines in.
    carrier.set_session_gate(Arc::new(crate::session_service::ConfiguredSessionGate::new(hub)));
    // Switches only by a grant a key pinned here signed (`consent_grant_service.rs`).
    carrier
        .set_consent_gate(Arc::new(crate::consent_grant_service::ConfiguredConsentGate::new(hub)));
    // Off under the same grant: this machine runs Computer Use calls for those machines.
    carrier.set_machine_call_gate(Arc::new(crate::machine_call_service::ConfiguredGate::new(hub)));
    // A move's pages, only to the machine its move names (`hub/transfer_pull.rs`); and this
    // machine's own way to the source of a move it pulls. A move needs `move` in
    // `meshRelay.controlFrom` on the target, off by default.
    carrier.set_transfer_gate(Arc::new(crate::transfer_service::ConfiguredTransferGate::new(hub)));
    // The lane-gh broker, to the machines the hub names, only once the owner names its socket.
    carrier.set_lane_gh_broker_gate(Arc::new(broker::ConfiguredBrokerGate::new(hub)));
    hub.set_transfer_dial(Arc::new(crate::transfer_service::CarrierDial::new(hub)));
    hub.hub_carrier.set(carrier.clone());
    carrier.keep_reopening();
    // Off unless `ACPMUX_HUB_HOLD_CIRCUITS` names machines (`hub_carrier_hold.rs`).
    carrier.hold_configured(hub);
    // The start's answer, whether or not the relay takes the registration yet (it retries).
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
        // In the daemon's state dir, beside its node key: the endpoint id stays the same across restarts.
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
    // After the direct and iroh paths are set, so a kept circuit that ran on it opens on it again.
    saved::keep_across_restarts(&carrier, state_dir);
    Some(serving)
}

/// The direct path on `port` (`hub_carrier_direct.rs`): dial the person's other machines on it
/// first, by the name the hub's address book lists each by, and listen on it. A port that will
/// not bind leaves dialing on and says why.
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

/// Listen for direct connections on `port` (0: a port of its own) where punches can open from
/// the same port, map it on the router when PCP or NAT-PMP grants one, and serve it.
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

/// [`start_configured`] on the daemon's key lock (its WireGuard transport's, else the carrier's
/// own) and node key, kept on the hub (`Hub::hub_carrier_serve`) so a sign-out's leave can stop it
/// ([`stop_kept`]). A rekey (`machine_tunnel.rs`, which runs on the transport's lock) rotates the
/// node key under the carrier: it takes the new key with the key file and registers again, rather
/// than reading it as replaced.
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

/// Stops the carrier [`start_kept`] started, if it runs: dropping its registration unregisters
/// this machine's slot on the relay. True when one ran.
pub fn stop_kept(hub: &crate::hub::Hub) -> bool {
    use crate::no_panic::LockExt;
    let carrier = hub.hub_carrier.clear();
    let serving = hub.hub_carrier_serve.lock_or_recover().take();
    // The workspace routes to the person's other machines go with the carrier they dial.
    hub.machine_routes.clear();
    carrier.is_some() || serving.is_some()
}

/// A take-over begins (`daemon/listener_handover.rs`): the carrier [`start_kept`] started keeps
/// its relay registration and frees the key lock, the direct port and the iroh endpoint for the
/// next daemon's carrier (`hub_carrier_handover.rs`). True when a carrier serves.
pub fn begin_handover(hub: &crate::hub::Hub) -> bool {
    use crate::no_panic::LockExt;
    let Some(carrier) = hub.hub_carrier.get() else { return false };
    let mut kept = hub.hub_carrier_serve.lock_or_recover();
    let Some(serving) = kept.as_mut() else { return false };
    carrier.handover.begin();
    drop(serving.lease.take());
    for task in [serving.direct.take(), serving.iroh.take()].into_iter().flatten() {
        task.abort();
    }
    tracing::info!("hub carrier: handing over; serving on until the next daemon registers");
    true
}

/// Whether the carrier hands over to the next daemon's ([`begin_handover`]).
pub fn handing_over(hub: &crate::hub::Hub) -> bool {
    hub.hub_carrier.get().is_some_and(|carrier| carrier.handover.on())
}

/// The end of a hand-over: waits, at most [`handover::HANDOVER_BOUND`], for the next daemon's
/// registration to replace this carrier's, then stops it ([`stop_kept`]). True when it was
/// replaced; false, at once, when no hand-over runs.
pub async fn end_handover(hub: &crate::hub::Hub) -> bool {
    let Some(carrier) = hub.hub_carrier.get().filter(|carrier| carrier.handover.on()) else {
        return false;
    };
    let started = tokio::time::Instant::now();
    let replaced = carrier.handover.ended_within(handover::HANDOVER_BOUND).await;
    stop_kept(hub);
    if replaced {
        tracing::info!(
            "hub carrier: the next daemon's registration replaced this one after {} ms",
            started.elapsed().as_millis()
        );
    } else {
        tracing::warn!("hub carrier: no next daemon registered within the bound; unregistering");
    }
    replaced
}

#[path = "hub_carrier_circuit.rs"]
mod circuit;
#[path = "hub_carrier_dial.rs"]
mod dial;
#[path = "hub_carrier_handover.rs"]
pub(crate) mod handover;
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
    /// Over iroh, to the address the carrier holds for the machine (`hub_carrier_iroh.rs`).
    Iroh,
    /// A connection both machines opened toward each other (`hub_carrier_punch.rs`).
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

#[path = "hub_carrier_orphan_link.rs"]
mod orphan_link;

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

#[path = "hub_carrier_kept_fallback.rs"]
mod kept_fallback;

#[path = "hub_carrier_slot_faults.rs"]
mod slot_faults;

#[cfg(test)]
#[path = "hub_carrier_kept_fallback_tests.rs"]
mod kept_fallback_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_carrier_by_name_tests.rs"]
mod by_name_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_carrier_pause_quiet_tests.rs"]
mod pause_quiet_tests;
