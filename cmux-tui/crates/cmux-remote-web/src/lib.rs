//! Browser-side Noise and service multiplexing for cmux Remote.
//!
//! The WebSocket remains in TypeScript. This crate consumes and produces one
//! binary WebSocket message at a time, keeping the browser surface small while
//! sharing the wire types and handshake dialect with the native client.
//!
//! A connection goes prelude, Noise XX, hello, welcome, link-ready, then frames. The page feeds each
//! WebSocket message to `receive` and sends what `nextOutbound` gives until it gives nothing. When
//! the socket drops it calls `reconnect` and dials again: the same session goes on, and what did
//! not arrive is sent again.
//!
//! A client made with `circuit` speaks to one of the person's own machines instead (`circuit.rs`).

mod circuit;
mod lanes;
mod outside_key;
mod streams;

use std::collections::{BTreeMap, VecDeque};
use std::fmt;

use cmux_remote_protocol::{
    FrameFlags, Lane, REMOTE_PROTOCOL_VERSION, Service, ServiceControl, SessionId, WireFrame,
};
use lanes::Lanes;
use serde::{Deserialize, Serialize};
use snow::params::NoiseParams;
use streams::{AcpmuxStream, ControlStream, Phase};
use wasm_bindgen::prelude::*;

const HANDSHAKE_NAME: &str = "cmux-remote-noise";
const NOISE_PATTERN: &str = "Noise_XX_25519_ChaChaPoly_BLAKE2s";
const MAX_MESSAGE_BYTES: usize = 65_535;
const MAX_HANDSHAKE_PAYLOAD: usize = 16 * 1024;
const NONCE_BYTES: usize = 8;
const TAG_BYTES: usize = 16;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteWebConfig {
    pub private_key: [u8; 32],
    /// The machine's Noise key, from the signed-in platform answer. There is no unpinned mode: the
    /// relay between the browser and the machine could otherwise answer as the machine.
    pub daemon_key: [u8; 32],
    pub session: SessionId,
    pub device_name: String,
    pub grant: Option<String>,
}

impl RemoteWebConfig {
    pub fn new(
        private_key: [u8; 32],
        daemon_key: [u8; 32],
        session: SessionId,
        device_name: impl Into<String>,
    ) -> Self {
        Self { private_key, daemon_key, session, device_name: device_name.into(), grant: None }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClientState {
    New,
    AwaitingServerHandshake,
    /// The machine is the pinned one: `agree` with its ephemeral key to go on.
    AwaitingKey,
    AwaitingWelcome,
    AwaitingReady,
    Established,
    /// A circuit to an own machine is up: one service, then its bytes.
    Circuit,
    Closed,
}

#[derive(Debug)]
pub enum RemoteWebError {
    InvalidConfig(String),
    InvalidState {
        state: ClientState,
        operation: &'static str,
    },
    Json(serde_json::Error),
    Noise(snow::Error),
    MessageTooLarge(usize),
    InvalidMessage(String),
    Protocol(String),
    DaemonKeyMismatch,
    /// The daemon no longer holds this session (its resume lease ended): start a new client.
    SessionUnavailable,
    /// The daemon serves as many clients as it can: try again later.
    TooManyClients,
    /// Too much is waiting for the daemon to acknowledge: try again later.
    Backpressure,
    StreamClosed(String),
}

impl fmt::Display for RemoteWebError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidConfig(message) => write!(formatter, "invalid config: {message}"),
            Self::InvalidState { state, operation } => {
                write!(formatter, "cannot {operation} while remote client is {state:?}")
            }
            Self::Json(error) => write!(formatter, "protocol JSON failed: {error}"),
            Self::Noise(error) => write!(formatter, "Noise handshake failed: {error}"),
            Self::MessageTooLarge(size) => write!(formatter, "message is too large: {size} bytes"),
            Self::InvalidMessage(message) => {
                write!(formatter, "invalid WebSocket message: {message}")
            }
            Self::Protocol(message) => write!(formatter, "remote protocol failed: {message}"),
            Self::DaemonKeyMismatch => {
                formatter.write_str("daemon key did not match the pinned key")
            }
            Self::SessionUnavailable => {
                formatter.write_str("session-unavailable: the daemon no longer holds this session")
            }
            Self::TooManyClients => {
                formatter.write_str("too-many-clients: the daemon is at its client limit")
            }
            Self::Backpressure => {
                formatter.write_str("backpressure: too much is waiting to be sent")
            }
            Self::StreamClosed(reason) => write!(formatter, "stream closed: {reason}"),
        }
    }
}

impl std::error::Error for RemoteWebError {}

impl From<serde_json::Error> for RemoteWebError {
    fn from(error: serde_json::Error) -> Self {
        Self::Json(error)
    }
}

#[derive(Debug, Serialize)]
struct ClientPrelude {
    name: &'static str,
    protocol: u8,
    auth: AuthKind,
    invitation_id: Option<String>,
    session: SessionId,
    lane: Lane,
    lanes: Vec<Lane>,
    generation: u64,
    connection_attempt: [u8; 16],
}

#[derive(Debug, Clone, Copy, Serialize)]
#[serde(rename_all = "kebab-case")]
enum AuthKind {
    Enrolled,
    Grant,
}

#[derive(Debug, Serialize)]
struct ClientHello {
    device_name: String,
    resume: BTreeMap<Lane, u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    grant: Option<String>,
}

#[derive(Debug, Deserialize)]
struct ServerWelcome {
    accepted: bool,
    error: Option<String>,
}

/// The daemon's first record after its welcome: the session is registered, or why not.
#[derive(Debug, Deserialize)]
#[serde(untagged)]
enum LinkResponse {
    Ready { session: SessionId, generation: u64, daemon_resume: BTreeMap<Lane, u64> },
    Rejected { rejected: LinkRejection },
}

#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(rename_all = "kebab-case")]
enum LinkRejection {
    SessionUnavailable,
    TooManyClients,
}

enum HandshakeState {
    New,
    AwaitingServerHandshake(Box<snow::HandshakeState>),
    /// The machine's ephemeral key, which the page's device key must agree with.
    AwaitingKey(Box<snow::HandshakeState>, [u8; 32]),
    AwaitingWelcome(SecureState),
    AwaitingReady(SecureState),
    Established(SecureState),
    Circuit(SecureState),
    Closed,
}

struct SecureState {
    transport: snow::StatelessTransportState,
    send_nonce: u64,
    receive_nonce: u64,
}

/// Queue-based browser remote session. Each outbound item is one WebSocket
/// message. The session daemon's lines come from `next_control`, the agent
/// chats' from `next_event`.
#[wasm_bindgen]
pub struct RemoteWebClient {
    config: RemoteWebConfig,
    generation: u64,
    connection_attempt: u128,
    state: HandshakeState,
    /// Handshake messages. Frames wait in `lanes` and are sealed as they leave.
    outbound: VecDeque<Vec<u8>>,
    lanes: Lanes,
    /// The session exists at the daemon, so a new connection resumes it.
    registered: bool,
    next_stream: u64,
    control: Option<ControlStream>,
    acpmux: Option<AcpmuxStream>,
    heartbeats: u32,
    /// Set for a circuit to an own machine, which has no session frames and no resume.
    circuit: Option<circuit::Circuit>,
}

impl fmt::Debug for RemoteWebClient {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("RemoteWebClient")
            .field("state", &self.state())
            .field("generation", &self.generation)
            .finish_non_exhaustive()
    }
}

impl RemoteWebClient {
    pub fn from_config(config: RemoteWebConfig) -> Result<Self, RemoteWebError> {
        if config.device_name.trim().is_empty() {
            return Err(RemoteWebError::InvalidConfig("device name cannot be empty".into()));
        }
        Ok(Self {
            config,
            generation: 0,
            connection_attempt: 1,
            state: HandshakeState::New,
            outbound: VecDeque::new(),
            lanes: Lanes::default(),
            registered: false,
            next_stream: 1,
            control: None,
            acpmux: None,
            heartbeats: 0,
            circuit: None,
        })
    }

    pub fn state(&self) -> ClientState {
        state_for(&self.state)
    }

    pub fn start(&mut self) -> Result<(), RemoteWebError> {
        if !matches!(self.state, HandshakeState::New) {
            return Err(RemoteWebError::InvalidState { state: self.state(), operation: "start" });
        }
        let prelude = self.prelude()?;
        let prelude_bytes = serde_json::to_vec(&prelude)?;
        let params: NoiseParams = NOISE_PATTERN.parse().map_err(RemoteWebError::Noise)?;
        let (builder, key) = match &self.circuit {
            Some(circuit) => {
                (snow::Builder::with_resolver(params, circuit.key.resolver()), &circuit.key.public)
            }
            None => (snow::Builder::new(params), &self.config.private_key),
        };
        let mut handshake = builder
            .prologue(&prelude_bytes)
            .map_err(RemoteWebError::Noise)?
            .local_private_key(key)
            .map_err(RemoteWebError::Noise)?
            .build_initiator()
            .map_err(RemoteWebError::Noise)?;
        let message = write_handshake(&mut handshake, &[])?;
        self.outbound.push_back(prelude_bytes);
        self.outbound.push_back(message);
        self.state = HandshakeState::AwaitingServerHandshake(Box::new(handshake));
        Ok(())
    }

    /// The socket is gone: start the handshake of a new one for the same session. Works from any
    /// point of a connection once the first one was up, so a phone that loses its network in the
    /// middle of a reconnect tries again.
    pub fn begin_reconnect(&mut self) -> Result<(), RemoteWebError> {
        if !self.registered || matches!(self.state, HandshakeState::New | HandshakeState::Closed) {
            return Err(RemoteWebError::InvalidState {
                state: self.state(),
                operation: "begin reconnect",
            });
        }
        self.generation = self
            .generation
            .checked_add(1)
            .ok_or_else(|| RemoteWebError::Protocol("connection generation exhausted".into()))?;
        self.connection_attempt = self
            .connection_attempt
            .checked_add(1)
            .ok_or_else(|| RemoteWebError::Protocol("connection attempt exhausted".into()))?;
        self.state = HandshakeState::New;
        self.outbound.clear();
        self.lanes.disconnected();
        if let Some(acpmux) = &mut self.acpmux {
            acpmux.disconnected();
        }
        self.start()
    }

    pub fn receive(&mut self, message: &[u8]) -> Result<(), RemoteWebError> {
        if message.len() > MAX_MESSAGE_BYTES {
            return Err(RemoteWebError::MessageTooLarge(message.len()));
        }
        let state = std::mem::replace(&mut self.state, HandshakeState::Closed);
        match state {
            HandshakeState::AwaitingServerHandshake(mut handshake) => {
                let payload = read_handshake(&mut handshake, message)?;
                let remote_static: [u8; 32] = handshake
                    .get_remote_static()
                    .ok_or_else(|| RemoteWebError::Protocol("server omitted static key".into()))?
                    .try_into()
                    .map_err(|_| RemoteWebError::Protocol("server static key is invalid".into()))?;
                if self.config.daemon_key != remote_static {
                    return Err(RemoteWebError::DaemonKeyMismatch);
                }
                if !payload.is_empty() {
                    return Err(RemoteWebError::InvalidMessage(
                        "server handshake message carried an unexpected payload".into(),
                    ));
                }
                if self.circuit.is_none() {
                    return self.introduce(handshake);
                }
                // The first bytes of the machine's message are its ephemeral key.
                let ephemeral = message.first_chunk::<32>().copied().ok_or_else(|| {
                    RemoteWebError::Protocol("server omitted ephemeral key".into())
                })?;
                self.state = HandshakeState::AwaitingKey(handshake, ephemeral);
                Ok(())
            }
            HandshakeState::AwaitingWelcome(mut secure) => {
                let welcome = decrypt_record(&mut secure, message)?;
                let welcome: ServerWelcome = serde_json::from_slice(&welcome)?;
                if !welcome.accepted {
                    return Err(RemoteWebError::Protocol(format!(
                        "daemon rejected device: {}",
                        welcome.error.unwrap_or_else(|| "no reason given".into())
                    )));
                }
                self.state = if self.circuit.is_some() {
                    HandshakeState::Circuit(secure)
                } else {
                    HandshakeState::AwaitingReady(secure)
                };
                Ok(())
            }
            HandshakeState::Circuit(mut secure) => {
                let record = decrypt_record(&mut secure, message)?;
                if self.take_circuit_record(record)? {
                    self.state = HandshakeState::Circuit(secure);
                }
                Ok(())
            }
            HandshakeState::AwaitingReady(mut secure) => {
                let response = decrypt_record(&mut secure, message)?;
                match serde_json::from_slice::<LinkResponse>(&response)? {
                    LinkResponse::Rejected { rejected: LinkRejection::SessionUnavailable } => {
                        return Err(RemoteWebError::SessionUnavailable);
                    }
                    LinkResponse::Rejected { rejected: LinkRejection::TooManyClients } => {
                        return Err(RemoteWebError::TooManyClients);
                    }
                    LinkResponse::Ready { session, generation, daemon_resume } => {
                        if session != self.config.session || generation != self.generation {
                            return Err(RemoteWebError::Protocol(
                                "the daemon answered for another session".into(),
                            ));
                        }
                        self.lanes.resume(&daemon_resume)?;
                    }
                }
                self.registered = true;
                self.state = HandshakeState::Established(secure);
                Ok(())
            }
            HandshakeState::Established(mut secure) => {
                let plaintext = decrypt_record(&mut secure, message)?;
                let frame = WireFrame::decode(&plaintext)
                    .map_err(|error| RemoteWebError::Protocol(error.to_string()))?;
                if frame.session != self.config.session || frame.generation != self.generation {
                    return Err(RemoteWebError::Protocol(
                        "a frame named another session or connection".into(),
                    ));
                }
                if !self.lanes.admit(&frame)? || self.deliver(&frame)? {
                    self.state = HandshakeState::Established(secure);
                }
                Ok(())
            }
            state => {
                Err(RemoteWebError::InvalidState { state: state_for(&state), operation: "receive" })
            }
        }
    }

    /// The last handshake message: who this browser is.
    fn introduce(
        &mut self,
        mut handshake: Box<snow::HandshakeState>,
    ) -> Result<(), RemoteWebError> {
        let hello = ClientHello {
            device_name: self.config.device_name.clone(),
            resume: if self.circuit.is_some() { BTreeMap::new() } else { self.lanes.cursors() },
            grant: (!self.registered).then(|| self.config.grant.clone()).flatten(),
        };
        let hello_payload = serde_json::to_vec(&hello)?;
        let message = write_handshake(&mut handshake, &hello_payload)?;
        let transport = handshake.into_stateless_transport_mode().map_err(RemoteWebError::Noise)?;
        self.outbound.push_back(message);
        self.state = HandshakeState::AwaitingWelcome(SecureState {
            transport,
            send_nonce: 0,
            receive_nonce: 0,
        });
        Ok(())
    }

    /// Hand a new frame to its stream; `false` when the daemon ended the session.
    fn deliver(&mut self, frame: &WireFrame) -> Result<bool, RemoteWebError> {
        if frame.stream == 0 {
            if frame.flags.contains(FrameFlags::SESSION_CLOSE) {
                return Ok(false);
            }
            if frame.flags.contains(FrameFlags::HEARTBEAT_RESPONSE) {
                self.heartbeats = self.heartbeats.wrapping_add(1);
            } else if frame.flags.contains(FrameFlags::HEARTBEAT_REQUEST) {
                self.lanes.queue(Lane::Control, 0, FrameFlags::HEARTBEAT_RESPONSE, Vec::new())?;
            }
            return Ok(true);
        }
        let out = if let Some(control) = self.control.as_mut().filter(|s| s.id == frame.stream) {
            control.receive(frame)?
        } else if let Some(acpmux) = self.acpmux.as_mut().filter(|s| s.id == frame.stream) {
            acpmux.receive(frame)?
        } else if frame.stream % 2 == 1 && frame.stream < self.next_stream {
            // A stream this client replaced: what the daemon sent before it knew.
            Vec::new()
        } else {
            return Err(RemoteWebError::Protocol(format!(
                "the daemon used stream {}, which this client did not open",
                frame.stream
            )));
        };
        self.queue_all(frame.stream, out)?;
        Ok(true)
    }

    fn queue_all(
        &mut self,
        stream: u64,
        out: Vec<streams::Outgoing>,
    ) -> Result<(), RemoteWebError> {
        for (lane, payload) in out {
            self.lanes.queue(lane, stream, FrameFlags::empty(), payload)?;
        }
        Ok(())
    }

    fn require_established(&self, operation: &'static str) -> Result<(), RemoteWebError> {
        match self.state {
            HandshakeState::Established(_) => Ok(()),
            _ => Err(RemoteWebError::InvalidState { state: self.state(), operation }),
        }
    }

    fn open(&mut self, lane: Lane, service: Service) -> Result<u64, RemoteWebError> {
        let stream = self.next_stream;
        self.next_stream = stream
            .checked_add(2)
            .ok_or_else(|| RemoteWebError::Protocol("service stream id exhausted".into()))?;
        let open = ServiceControl::Open { service, metadata: BTreeMap::new() };
        self.lanes.queue(lane, stream, FrameFlags::OPEN, serde_json::to_vec(&open)?)?;
        Ok(stream)
    }

    /// Open the session daemon's protocol, once; again after it closed.
    pub fn open_control(&mut self) -> Result<(), RemoteWebError> {
        self.require_established("open control")?;
        if self.control.as_ref().is_none_or(|stream| matches!(stream.phase(), Phase::Closed(_))) {
            let id = self.open(Lane::Control, Service::MuxControl)?;
            self.control = Some(ControlStream::new(id));
        }
        Ok(())
    }

    /// Send one JSON line to the session daemon. A line given while the stream opens or while the
    /// connection is down goes out when it can.
    pub fn send_control(&mut self, line: &[u8]) -> Result<(), RemoteWebError> {
        let control = self
            .control
            .as_mut()
            .ok_or_else(|| RemoteWebError::StreamClosed("it was never opened".into()))?;
        let (id, out) = (control.id, control.send(line)?);
        self.queue_all(id, out)
    }

    /// The session daemon's next line, without its newline.
    pub fn next_control(&mut self) -> Option<Vec<u8>> {
        self.control.as_mut()?.next_line()
    }

    /// Why the session daemon's stream ended, once it did.
    pub fn control_closed(&self) -> Option<&str> {
        closed_reason(self.control.as_ref()?.phase())
    }

    /// Open the agent chats, once per connection.
    pub fn open_acpmux(&mut self) -> Result<(), RemoteWebError> {
        self.require_established("open acpmux")?;
        if self.acpmux.as_ref().is_none_or(|stream| matches!(stream.phase(), Phase::Closed(_))) {
            let id = self.open(Lane::Tunnel, Service::Acpmux)?;
            self.acpmux = Some(AcpmuxStream::new(id));
        }
        Ok(())
    }

    /// Send one JSON line to acpmux.
    pub fn send_acpmux(&mut self, line: &[u8]) -> Result<(), RemoteWebError> {
        let acpmux = self
            .acpmux
            .as_mut()
            .ok_or_else(|| RemoteWebError::StreamClosed("it was never opened".into()))?;
        let (id, out) = (acpmux.id, acpmux.send(line)?);
        self.queue_all(id, out)
    }

    /// Why the agent chats' stream ended, once it did.
    pub fn acpmux_closed(&self) -> Option<&str> {
        closed_reason(self.acpmux.as_ref()?.phase())
    }

    /// Ask the daemon to answer; `heartbeats` counts its answers. A phone that wakes up learns
    /// this way that its socket is dead.
    pub fn send_heartbeat(&mut self) -> Result<(), RemoteWebError> {
        self.require_established("send heartbeat")?;
        self.lanes.queue(Lane::Control, 0, FrameFlags::HEARTBEAT_REQUEST, Vec::new())
    }

    pub fn heartbeats(&self) -> u32 {
        self.heartbeats
    }

    /// End the session at the daemon, which would otherwise hold it for a reconnect.
    pub fn close(&mut self) -> Result<(), RemoteWebError> {
        self.require_established("close")?;
        self.lanes.queue(Lane::Control, 0, FrameFlags::SESSION_CLOSE, Vec::new())
    }

    pub fn next_outbound(&mut self) -> Option<Vec<u8>> {
        if let Some(message) = self.outbound.pop_front() {
            return Some(message);
        }
        let HandshakeState::Established(secure) = &mut self.state else { return None };
        let frame = self.lanes.next(self.config.session, self.generation)?;
        let sealed = frame.encode().ok().and_then(|plain| encrypt_record(secure, &plain).ok());
        if sealed.is_none() {
            // A frame that cannot be sealed leaves a gap the daemon would refuse.
            self.state = HandshakeState::Closed;
        }
        sealed
    }

    /// The agent chats' next line, without its newline.
    pub fn next_event(&mut self) -> Option<Vec<u8>> {
        self.acpmux.as_mut()?.next_line()
    }

    fn prelude(&self) -> Result<ClientPrelude, RemoteWebError> {
        Ok(ClientPrelude {
            name: HANDSHAKE_NAME,
            protocol: REMOTE_PROTOCOL_VERSION,
            auth: if self.config.grant.is_some() { AuthKind::Grant } else { AuthKind::Enrolled },
            invitation_id: None,
            session: self.config.session,
            lane: Lane::Interactive,
            lanes: if self.circuit.is_some() {
                vec![Lane::Interactive]
            } else {
                Lane::ALL.to_vec()
            },
            generation: self.generation,
            connection_attempt: self.connection_attempt.to_be_bytes(),
        })
    }
}

fn closed_reason(phase: &Phase) -> Option<&str> {
    match phase {
        Phase::Closed(reason) => Some(reason),
        Phase::Opening | Phase::Open => None,
    }
}

fn state_for(state: &HandshakeState) -> ClientState {
    match state {
        HandshakeState::New => ClientState::New,
        HandshakeState::AwaitingServerHandshake(_) => ClientState::AwaitingServerHandshake,
        HandshakeState::AwaitingKey(..) => ClientState::AwaitingKey,
        HandshakeState::AwaitingWelcome(_) => ClientState::AwaitingWelcome,
        HandshakeState::AwaitingReady(_) => ClientState::AwaitingReady,
        HandshakeState::Established(_) => ClientState::Established,
        HandshakeState::Circuit(_) => ClientState::Circuit,
        HandshakeState::Closed => ClientState::Closed,
    }
}

fn write_handshake(
    handshake: &mut snow::HandshakeState,
    payload: &[u8],
) -> Result<Vec<u8>, RemoteWebError> {
    if payload.len() > MAX_HANDSHAKE_PAYLOAD {
        return Err(RemoteWebError::MessageTooLarge(payload.len()));
    }
    let mut output = vec![0; MAX_MESSAGE_BYTES];
    let size = handshake.write_message(payload, &mut output).map_err(RemoteWebError::Noise)?;
    output.truncate(size);
    Ok(output)
}

fn read_handshake(
    handshake: &mut snow::HandshakeState,
    message: &[u8],
) -> Result<Vec<u8>, RemoteWebError> {
    let mut payload = vec![0; MAX_MESSAGE_BYTES];
    let size = handshake.read_message(message, &mut payload).map_err(RemoteWebError::Noise)?;
    payload.truncate(size);
    Ok(payload)
}

fn encrypt_record(secure: &mut SecureState, plaintext: &[u8]) -> Result<Vec<u8>, RemoteWebError> {
    let nonce = secure.send_nonce;
    secure.send_nonce = secure
        .send_nonce
        .checked_add(1)
        .ok_or_else(|| RemoteWebError::Protocol("Noise send nonce exhausted".into()))?;
    let mut body = vec![0; plaintext.len().saturating_add(TAG_BYTES)];
    let size = secure
        .transport
        .write_message(nonce, plaintext, &mut body)
        .map_err(RemoteWebError::Noise)?;
    body.truncate(size);
    let mut output = Vec::with_capacity(NONCE_BYTES.saturating_add(body.len()));
    output.extend_from_slice(&nonce.to_be_bytes());
    output.extend_from_slice(&body);
    Ok(output)
}

fn decrypt_record(secure: &mut SecureState, message: &[u8]) -> Result<Vec<u8>, RemoteWebError> {
    let Some((nonce_bytes, ciphertext)) = message.split_first_chunk::<NONCE_BYTES>() else {
        return Err(RemoteWebError::InvalidMessage("encrypted record is truncated".into()));
    };
    if ciphertext.len() < TAG_BYTES {
        return Err(RemoteWebError::InvalidMessage("encrypted record is truncated".into()));
    }
    let nonce = u64::from_be_bytes(*nonce_bytes);
    if nonce != secure.receive_nonce {
        return Err(RemoteWebError::Protocol(format!(
            "encrypted record nonce {nonce} does not follow {}",
            secure.receive_nonce
        )));
    }
    let mut output = vec![0; ciphertext.len()];
    let size = secure
        .transport
        .read_message(nonce, ciphertext, &mut output)
        .map_err(RemoteWebError::Noise)?;
    secure.receive_nonce = secure
        .receive_nonce
        .checked_add(1)
        .ok_or_else(|| RemoteWebError::Protocol("Noise receive nonce exhausted".into()))?;
    output.truncate(size);
    Ok(output)
}

fn js_error(error: RemoteWebError) -> JsValue {
    JsValue::from_str(&error.to_string())
}

#[wasm_bindgen]
impl RemoteWebClient {
    /// `daemon_key` is the machine's Noise key, from the signed-in platform answer.
    #[wasm_bindgen(constructor)]
    pub fn new(
        private_key: &[u8],
        daemon_key: &[u8],
        session_id: &[u8],
        device_name: String,
        grant: Option<String>,
    ) -> Result<RemoteWebClient, JsValue> {
        let private_key: [u8; 32] = private_key
            .try_into()
            .map_err(|_| JsValue::from_str("private key must contain 32 bytes"))?;
        let daemon_key: [u8; 32] = daemon_key
            .try_into()
            .map_err(|_| JsValue::from_str("daemon key must contain 32 bytes"))?;
        let session: [u8; 16] = session_id
            .try_into()
            .map_err(|_| JsValue::from_str("session id must contain 16 bytes"))?;
        let mut config =
            RemoteWebConfig::new(private_key, daemon_key, SessionId(session), device_name);
        config.grant = grant;
        Self::from_config(config).map_err(js_error)
    }

    #[wasm_bindgen(js_name = state)]
    pub fn wasm_state(&self) -> String {
        format!("{:?}", self.state()).to_lowercase()
    }

    #[wasm_bindgen(js_name = start)]
    pub fn wasm_start(&mut self) -> Result<(), JsValue> {
        self.start().map_err(js_error)
    }

    #[wasm_bindgen(js_name = reconnect)]
    pub fn wasm_reconnect(&mut self) -> Result<(), JsValue> {
        self.begin_reconnect().map_err(js_error)
    }

    #[wasm_bindgen(js_name = receive)]
    pub fn wasm_receive(&mut self, message: &[u8]) -> Result<(), JsValue> {
        self.receive(message).map_err(js_error)
    }

    #[wasm_bindgen(js_name = openControl)]
    pub fn wasm_open_control(&mut self) -> Result<(), JsValue> {
        self.open_control().map_err(js_error)
    }

    #[wasm_bindgen(js_name = sendControl)]
    pub fn wasm_send_control(&mut self, line: &[u8]) -> Result<(), JsValue> {
        self.send_control(line).map_err(js_error)
    }

    #[wasm_bindgen(js_name = nextControl)]
    pub fn wasm_next_control(&mut self) -> Option<Vec<u8>> {
        self.next_control()
    }

    #[wasm_bindgen(js_name = controlClosed)]
    pub fn wasm_control_closed(&self) -> Option<String> {
        self.control_closed().map(str::to_owned)
    }

    #[wasm_bindgen(js_name = acpmuxClosed)]
    pub fn wasm_acpmux_closed(&self) -> Option<String> {
        self.acpmux_closed().map(str::to_owned)
    }

    #[wasm_bindgen(js_name = sendHeartbeat)]
    pub fn wasm_send_heartbeat(&mut self) -> Result<(), JsValue> {
        self.send_heartbeat().map_err(js_error)
    }

    #[wasm_bindgen(js_name = heartbeats)]
    pub fn wasm_heartbeats(&self) -> u32 {
        self.heartbeats()
    }

    #[wasm_bindgen(js_name = close)]
    pub fn wasm_close(&mut self) -> Result<(), JsValue> {
        self.close().map_err(js_error)
    }

    #[wasm_bindgen(js_name = openAcpmux)]
    pub fn wasm_open_acpmux(&mut self) -> Result<(), JsValue> {
        self.open_acpmux().map_err(js_error)
    }

    #[wasm_bindgen(js_name = sendAcpmux)]
    pub fn wasm_send_acpmux(&mut self, payload: &[u8]) -> Result<(), JsValue> {
        self.send_acpmux(payload).map_err(js_error)
    }

    #[wasm_bindgen(js_name = nextOutbound)]
    pub fn wasm_next_outbound(&mut self) -> Option<Vec<u8>> {
        self.next_outbound()
    }

    #[wasm_bindgen(js_name = nextEvent)]
    pub fn wasm_next_event(&mut self) -> Option<Vec<u8>> {
        self.next_event()
    }
}

#[cfg(test)]
mod tests;
