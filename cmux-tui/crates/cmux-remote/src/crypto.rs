use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::sync::Arc;
#[cfg(test)]
use std::sync::atomic::Ordering;
use std::time::Duration;

use async_trait::async_trait;
use base64::Engine;
use bytes::Bytes;
use cmux_braid_session::{Capabilities, EARLY_DATA_MAX_BYTES, LinkFacts, NOISE_XX, Pattern};
use cmux_link::carrier_grant::CarrierGrant;
use cmux_remote_protocol::{
    Lane, ProtocolRange, REMOTE_PROTOCOL_MIN, REMOTE_PROTOCOL_VERSION, Service, SessionId,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use snow::params::NoiseParams;
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::Zeroizing;

use crate::link::{FrameLink, LinkError};

const HANDSHAKE_NAME: &str = "cmux-remote-noise";
/// The Noise protocol of a link without an invitation. acpmux's hub carrier pins its hash to
/// WireGuard's, since it reuses the machine's WireGuard key as this static key.
pub const NOISE_XX_PROTOCOL: &str = NOISE_XX;
const NOISE_MAX_MESSAGE: usize = 65_535;
const NOISE_TAG_BYTES: usize = 16;
const NOISE_NONCE_BYTES: usize = 8;
pub(crate) const SECURE_FRAME_OVERHEAD_BYTES: usize = NOISE_TAG_BYTES + NOISE_NONCE_BYTES;
const HANDSHAKE_PAYLOAD_MAX: usize = 16 * 1024;
/// Bounds closing a link whose handshake deadline expired; the peer already
/// proved unresponsive, so a graceful close may never be acknowledged.
const HANDSHAKE_TEARDOWN_TIMEOUT: Duration = Duration::from_secs(2);

#[derive(Clone)]
pub struct StaticIdentity {
    private: Zeroizing<[u8; 32]>,
    public: [u8; 32],
}

impl StaticIdentity {
    pub fn generate() -> Result<Self, CryptoError> {
        let mut private = Zeroizing::new([0_u8; 32]);
        getrandom::fill(private.as_mut())
            .map_err(|error| CryptoError::Random(error.to_string()))?;
        Ok(Self::from_private(*private))
    }

    pub fn from_private(private: [u8; 32]) -> Self {
        let secret = StaticSecret::from(private);
        let public = PublicKey::from(&secret).to_bytes();
        Self { private: Zeroizing::new(private), public }
    }

    pub fn private_key(&self) -> &[u8; 32] {
        &self.private
    }

    pub fn public_key(&self) -> [u8; 32] {
        self.public
    }

    pub fn fingerprint(&self) -> String {
        public_key_fingerprint(&self.public)
    }
}

impl fmt::Debug for StaticIdentity {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("StaticIdentity")
            .field("fingerprint", &self.fingerprint())
            .finish_non_exhaustive()
    }
}

pub fn public_key_fingerprint(public: &[u8; 32]) -> String {
    let digest = Sha256::digest(public);
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(&digest[..16])
}

#[derive(Clone)]
pub enum ClientAuthMode {
    Enrolled,
    Invitation {
        id: String,
        secret: Zeroizing<[u8; 32]>,
    },
    Carrier,
    /// A carrier grant: a short-lived token the platform signed for this
    /// client's Noise key. It rides inside the encrypted handshake, and a
    /// daemon with no grant verifier refuses it.
    Grant {
        token: Zeroizing<String>,
    },
}

impl fmt::Debug for ClientAuthMode {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Enrolled => formatter.write_str("Enrolled"),
            Self::Invitation { id, .. } => {
                formatter.debug_struct("Invitation").field("id", id).finish_non_exhaustive()
            }
            Self::Carrier => formatter.write_str("Carrier"),
            Self::Grant { .. } => formatter.debug_struct("Grant").finish_non_exhaustive(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct ClientHandshake {
    pub identity: StaticIdentity,
    pub expected_daemon: Option<[u8; 32]>,
    pub auth: ClientAuthMode,
    pub device_name: String,
    pub session: SessionId,
    pub lane: Lane,
    pub lanes: Vec<Lane>,
    pub generation: u64,
    pub connection_attempt: ConnectionAttemptId,
    pub resume: BTreeMap<Lane, u64>,
    /// The daemon said, in an earlier welcome, that it takes Noise IK: with `expected_daemon`
    /// set and no bearer secret in the hello, the link runs IK and its welcome is back one round
    /// trip sooner (`cmux_braid_session::choose`).
    pub daemon_takes_ik: bool,
    /// Early data: encoded reliable Control frames (the reconnect's replay) for the hello, filled
    /// only when the daemon's welcome offered `early_data`. They ride only an IK link of
    /// generation 1 or later with no bearer secret (`cmux_braid_session::may_send_early`), at most
    /// `EARLY_DATA_MAX_BYTES`; on any other link they are left out, and the session's replay after
    /// the link commits sends them either way.
    pub early: Vec<Bytes>,
    /// Bounds the prelude and Noise exchange of one link, the phase a live
    /// daemon answers immediately with no human involved. An endpoint that
    /// accepts the transport and then never speaks (a preview-gateway edge
    /// whose machine was deleted) fails here instead of holding the
    /// connection open forever. The post-Noise welcome wait is exempt so an
    /// invitation may still spend its enrollment-approval window.
    pub handshake_timeout: Duration,
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ConnectionAttemptId(pub [u8; 16]);

impl fmt::Debug for ConnectionAttemptId {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        for byte in self.0 {
            write!(formatter, "{byte:02x}")?;
        }
        Ok(())
    }
}

/// The non-authoritative network path that delivered an inbound link.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NetworkPeer {
    Tcp,
    Tls,
    Relay,
    Iroh,
}

/// Kernel credentials verified to belong to the daemon's effective user.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VerifiedKernelPeer {
    uid: u32,
}

impl VerifiedKernelPeer {
    pub fn uid(&self) -> u32 {
        self.uid
    }
}

/// An SSH principal verified by a future SSH server boundary.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct VerifiedSshPrincipal {
    principal: String,
}

impl VerifiedSshPrincipal {
    pub fn principal(&self) -> &str {
        &self.principal
    }
}

/// Server-side evidence established by the transport boundary.
///
/// Network evidence identifies provenance for diagnostics but never
/// authorizes carrier authentication. `TrustedNetwork` is the one exception:
/// a listener the operator marked trusted, because the network it is bound to
/// already admits only authorized peers (a cmux Cloud machine's private VPC,
/// where every member is the owner's Mac or another of the owner's machines).
/// The listener, not the daemon, carries that policy, so ssh, relay, and iroh
/// links on the same daemon still enroll.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum InboundAuthEvidence {
    Kernel(VerifiedKernelPeer),
    Ssh(VerifiedSshPrincipal),
    Network(NetworkPeer),
    TrustedNetwork(NetworkPeer),
}

impl InboundAuthEvidence {
    pub(crate) fn verified_same_owner_kernel_peer(
        peer_uid: u32,
        effective_uid: u32,
    ) -> Option<Self> {
        (peer_uid == effective_uid).then_some(Self::Kernel(VerifiedKernelPeer { uid: peer_uid }))
    }
}

/// A carrier grant as the client presented it. Its `Debug` never shows it.
#[derive(Clone, PartialEq, Eq)]
pub struct GrantToken(Zeroizing<String>);

impl GrantToken {
    pub fn new(token: impl Into<String>) -> Self {
        Self(Zeroizing::new(token.into()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for GrantToken {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("GrantToken(..)")
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AuthRequest {
    pub mode: AuthKind,
    pub invitation_id: Option<String>,
    /// The carrier grant, present only when `mode` is [`AuthKind::Grant`].
    pub grant: Option<GrantToken>,
    /// The client's connection attempt: every physical link of one attempt
    /// may present the same grant.
    pub connection_attempt: ConnectionAttemptId,
    pub device_public_key: [u8; 32],
    pub device_name: String,
    pub session: SessionId,
    pub lane: Lane,
    pub lanes: Vec<Lane>,
    pub generation: u64,
    pub inbound: InboundAuthEvidence,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServiceAuthority {
    services: Box<[Service]>,
    /// The carrier grant that admitted the session, if one did: the only
    /// source of who the person is ([`Service::Acpmux`] names them to acpmux
    /// from it).
    grant: Option<Arc<CarrierGrant>>,
    /// The session came over this machine's own user (kernel-verified unix peer or an SSH
    /// login, [`InboundAuthEvidence::Kernel`] / [`InboundAuthEvidence::Ssh`]): its
    /// `mux-control` streams carry the owner's role stamp ([`Self::mux_role`]), so a
    /// personal box's daemon serves it the owner's file ops (a `cmux ssh --repo` seed).
    same_owner: bool,
}

impl ServiceAuthority {
    /// Refuse every service. Callers add authority deliberately rather than
    /// inheriting access when the protocol gains a new service.
    pub fn none() -> Self {
        Self { services: Box::new([]), grant: None, same_owner: false }
    }

    /// Preserve the service access held by devices before service-scoped
    /// authorization existed. This list is intentionally explicit: a future
    /// service is denied until an authority constructor includes it.
    pub fn legacy_full() -> Self {
        Self {
            services: Box::new([
                Service::MuxControl,
                Service::WorkspaceRpc,
                Service::ProcessStream,
                Service::TerminalBytes,
                Service::TcpTunnel,
                Service::ComputerUse,
            ]),
            grant: None,
            same_owner: false,
        }
    }

    /// Exactly `services`, each once, in the order given.
    pub fn from_services(services: impl IntoIterator<Item = Service>) -> Self {
        let mut unique = Vec::new();
        for service in services {
            if !unique.contains(&service) {
                unique.push(service);
            }
        }
        Self { services: unique.into_boxed_slice(), grant: None, same_owner: false }
    }

    /// This authority, held by the session `grant` admitted.
    pub fn with_grant(mut self, grant: CarrierGrant) -> Self {
        self.grant = Some(Arc::new(grant));
        self
    }

    /// Whether this grant may open the service.
    pub fn allows(&self, service: Service) -> bool {
        self.services.contains(&service)
    }

    /// The carrier grant that admitted the session, if one did.
    pub fn grant(&self) -> Option<&Arc<CarrierGrant>> {
        self.grant.as_ref()
    }

    /// This authority, held by a session this machine's own user opened (kernel or SSH
    /// evidence): see [`Self::mux_role`].
    pub fn same_owner(mut self) -> Self {
        self.same_owner = true;
        self
    }

    /// The role to stamp on each `mux-control` stream (`mux_carrier_role.rs`): the grant's
    /// signed role, the owner's for a same-owner session, and `None` (no stamp) otherwise.
    pub fn mux_role(&self) -> Option<Option<cmux_link::token::VmKind>> {
        match &self.grant {
            Some(grant) => Some(grant.vm_kind),
            None if self.same_owner => Some(Some(cmux_link::token::VmKind::Owner)),
            None => None,
        }
    }
}

impl Default for ServiceAuthority {
    fn default() -> Self {
        Self::none()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
#[cfg_attr(test, derive(Default))]
pub struct AuthGrant {
    pub device_id: String,
    pub daemon_name: String,
    pub revocation_generation: u64,
    pub authority: ServiceAuthority,
}

pub struct AcceptedSecureLink {
    pub link: SecureLink,
    pub grant: AuthGrant,
    pub resume: BTreeMap<Lane, u64>,
    /// Early data from an IK resume's first message (`ClientHandshake::early`), checked against
    /// the session when the link registers.
    pub early: Vec<Bytes>,
    pub session: SessionId,
    pub lane: Lane,
    pub lanes: Vec<Lane>,
    pub generation: u64,
    pub connection_attempt: ConnectionAttemptId,
}

pub(crate) struct VerifiedSecureLink {
    link: SecureLink,
    /// The prelude's `protocol`, the version the client frames at until the welcome.
    named_protocol: u8,
    request: AuthRequest,
    connection_attempt: ConnectionAttemptId,
    resume: BTreeMap<Lane, u64>,
    early: Vec<Bytes>,
}

/// The range a client's prelude offers: `protocol` up to `protocol_max`.
fn client_range(prelude: &ClientPrelude) -> ProtocolRange {
    match prelude.protocol_max {
        Some(max) if max > prelude.protocol => ProtocolRange { min: prelude.protocol, max },
        _ => ProtocolRange::exactly(prelude.protocol),
    }
}

impl VerifiedSecureLink {
    /// The version to name in the welcome: only when it differs from the prelude's `protocol`,
    /// so a welcome to a client that offered one version stays what older builds send.
    fn chosen_protocol(&self) -> Option<u8> {
        let chosen = self.link.frame_version();
        (chosen != self.named_protocol).then_some(chosen)
    }

    pub(crate) fn auth_kind(&self) -> AuthKind {
        self.request.mode
    }
}

impl fmt::Debug for AcceptedSecureLink {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("AcceptedSecureLink")
            .field("link", &self.link)
            .field("grant", &self.grant)
            .field("resume", &self.resume)
            .field("session", &self.session)
            .field("lane", &self.lane)
            .field("lanes", &self.lanes)
            .field("generation", &self.generation)
            .field("connection_attempt", &self.connection_attempt)
            .finish()
    }
}

#[async_trait]
pub trait ServerAuthenticator: Send + Sync {
    async fn invitation_secret(&self, id: &str) -> Result<Option<[u8; 32]>, CryptoError>;
    async fn authorize(&self, request: AuthRequest) -> Result<AuthGrant, String>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum AuthKind {
    Enrolled,
    Invitation,
    Carrier,
    Grant,
}

#[derive(Debug, Serialize, Deserialize)]
struct ClientPrelude {
    name: String,
    /// The version the client frames at until the welcome names another: its floor, so a daemon
    /// from before ranges (which serves exactly this) still reads it.
    protocol: u8,
    /// The client's newest version (hq RFD 0224). Absent: the client speaks only `protocol`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    protocol_max: Option<u8>,
    auth: AuthKind,
    invitation_id: Option<String>,
    session: SessionId,
    lane: Lane,
    lanes: Vec<Lane>,
    generation: u64,
    connection_attempt: ConnectionAttemptId,
    /// The Noise pattern that follows. Absent (an older client): XX, or XXpsk3 with an
    /// invitation. Part of the prologue, so a relay that rewrites it breaks the handshake.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pattern: Option<Pattern>,
}

#[derive(Debug, Serialize, Deserialize)]
struct ClientHello {
    device_name: String,
    resume: BTreeMap<Lane, u64>,
    /// The carrier grant. It travels in the third Noise message, encrypted
    /// to the daemon's static key, never in the plaintext prelude.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    grant: Option<String>,
    /// Early data (`ClientHandshake::early`), each frame base64. Absent from an older client; an
    /// older daemon ignores it, and the frames reach it in the replay after the commit.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    early: Vec<String>,
}

#[derive(Debug, Serialize, Deserialize)]
struct ServerWelcome {
    accepted: bool,
    error: Option<String>,
    daemon_name: Option<String>,
    device_id: Option<String>,
    revocation_generation: Option<u64>,
    /// What this daemon's handshake takes beyond XX. Absent from an older daemon, which an
    /// older client never reads either.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    capabilities: Option<Capabilities>,
    /// The CMXR version the daemon picked from the prelude's range; both sides frame at it from
    /// here on. Absent: the prelude's `protocol` (a daemon from before ranges, or no choice).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    protocol: Option<u8>,
}

pub use link_impl::SecureLink;
use link_impl::secure_link;

#[path = "crypto_link.rs"]
mod link_impl;

pub async fn initiate_secure_link(
    link: Box<dyn FrameLink>,
    config: ClientHandshake,
) -> Result<SecureLink, CryptoError> {
    let secure = complete_handshake(link, config).await?;
    let welcome: ServerWelcome = receive_secure_json(&secure).await?;
    secure.note_welcome(&welcome);
    if !welcome.accepted {
        return Err(CryptoError::Unauthorized(
            welcome.error.unwrap_or_else(|| "daemon rejected device".into()),
        ));
    }
    Ok(secure)
}

/// [`initiate_secure_link`] that returns once the Noise handshake is done, without waiting for
/// the daemon's welcome: the caller's first record rides right behind the last handshake
/// message, saving a round trip. The welcome is read and checked by the first receive, so a
/// refusal still fails the link before any answer is handed back. Records sent before then go
/// only to the pinned daemon key; use it only with `expected_daemon` set and an auth that never
/// waits on a human (an invitation's welcome can).
pub async fn initiate_secure_link_pipelined(
    link: Box<dyn FrameLink>,
    config: ClientHandshake,
) -> Result<SecureLink, CryptoError> {
    if config.expected_daemon.is_none() {
        return Err(CryptoError::Link("a pipelined handshake needs a pinned daemon key".into()));
    }
    let secure = complete_handshake(link, config).await?;
    secure.set_welcome_pending();
    Ok(secure)
}

async fn complete_handshake(
    link: Box<dyn FrameLink>,
    config: ClientHandshake,
) -> Result<SecureLink, CryptoError> {
    let (auth, invitation_id, psk) = match &config.auth {
        ClientAuthMode::Enrolled => (AuthKind::Enrolled, None, None),
        ClientAuthMode::Invitation { id, secret } => {
            (AuthKind::Invitation, Some(id.clone()), Some(&**secret))
        }
        ClientAuthMode::Carrier => (AuthKind::Carrier, None, None),
        ClientAuthMode::Grant { .. } => (AuthKind::Grant, None, None),
    };
    // A grant opens a new session only; a resume (generation 1+) re-admits
    // the same Noise key with no grant.
    let grant = match &config.auth {
        ClientAuthMode::Grant { token } if config.generation == 0 => {
            Some(token.as_str().to_owned())
        }
        _ => None,
    };
    let facts = LinkFacts {
        invitation: psk.is_some(),
        pinned_peer: config.expected_daemon.is_some(),
        peer_takes_ik: config.daemon_takes_ik,
        carries_bearer_secret: grant.is_some(),
    };
    let pattern = cmux_braid_session::choose(facts);
    // The caller fills `early` only for a daemon that offered it; the pattern, the generation and
    // the bearer secret are checked here, where the hello is built.
    let early = if cmux_braid_session::may_send_early(facts, config.generation, true) {
        let mut total = 0_usize;
        config
            .early
            .iter()
            .take_while(|frame| {
                total = total.saturating_add(frame.len());
                total <= EARLY_DATA_MAX_BYTES
            })
            .map(|frame| base64::engine::general_purpose::STANDARD.encode(frame))
            .collect()
    } else {
        Vec::new()
    };
    let prelude = ClientPrelude {
        name: HANDSHAKE_NAME.into(),
        // Make before break: frame at the floor every daemon in range serves, offer the newest.
        // With one version in the range the prelude stays byte for byte what older builds send.
        protocol: REMOTE_PROTOCOL_MIN,
        protocol_max: (REMOTE_PROTOCOL_VERSION > REMOTE_PROTOCOL_MIN)
            .then_some(REMOTE_PROTOCOL_VERSION),
        auth,
        invitation_id,
        session: config.session,
        lane: config.lane,
        lanes: config.lanes,
        generation: config.generation,
        connection_attempt: config.connection_attempt,
        // An XX link keeps the prelude an older daemon reads byte for byte.
        pattern: (pattern == Pattern::Ik).then_some(Pattern::Ik),
    };
    validate_lanes(prelude.lane, &prelude.lanes)?;
    let prelude_bytes = serde_json::to_vec(&prelude).map_err(CryptoError::Json)?;

    // A live daemon answers the prelude and Noise exchange immediately; only
    // the welcome below may legitimately wait on a human (invitation
    // approval). Deadline the machine-speed phase so an endpoint that accepts
    // the transport and then never speaks fails instead of pinning the
    // connection until the caller's much larger startup budget expires.
    let handshake_phase = async {
        send_bytes(&*link, Bytes::copy_from_slice(&prelude_bytes)).await?;

        let params: NoiseParams = pattern.noise_name().parse().map_err(CryptoError::Noise)?;
        let mut builder = snow::Builder::new(params)
            .prologue(&prelude_bytes)
            .map_err(CryptoError::Noise)?
            .local_private_key(config.identity.private_key())
            .map_err(CryptoError::Noise)?;
        if let Some(psk) = psk {
            builder = builder.psk(3, psk).map_err(CryptoError::Noise)?;
        }
        let hello = serde_json::to_vec(&ClientHello {
            device_name: config.device_name,
            resume: config.resume,
            grant,
            early,
        })
        .map_err(CryptoError::Json)?;
        // IK is chosen only with a pinned key.
        if let Some(expected) = config.expected_daemon.filter(|_| pattern == Pattern::Ik) {
            // `-> e es s ss` with the hello, `<- e ee se`: the daemon's key is the pinned one
            // by construction, and its proof (msg2 decrypting) arrives with the welcome.
            builder = builder.remote_public_key(&expected).map_err(CryptoError::Noise)?;
            let mut handshake = builder.build_initiator().map_err(CryptoError::Noise)?;
            write_handshake(&*link, &mut handshake, &hello).await?;
            read_first_handshake(&*link, &mut handshake).await?;
            let transport =
                handshake.into_stateless_transport_mode().map_err(CryptoError::Noise)?;
            return Ok((transport, expected));
        }
        let mut handshake = builder.build_initiator().map_err(CryptoError::Noise)?;
        write_handshake(&*link, &mut handshake, &[]).await?;
        read_first_handshake(&*link, &mut handshake).await?;

        let remote_static = handshake_remote_static(&handshake)?;
        if config.expected_daemon.is_some_and(|expected| expected != remote_static) {
            return Err(CryptoError::DaemonKeyMismatch {
                expected: config.expected_daemon.map(|key| public_key_fingerprint(&key)).unwrap(),
                actual: public_key_fingerprint(&remote_static),
            });
        }

        write_handshake(&*link, &mut handshake, &hello).await?;
        let transport = handshake.into_stateless_transport_mode().map_err(CryptoError::Noise)?;
        Ok((transport, remote_static))
    };
    let (transport, remote_static) =
        match tokio::time::timeout(config.handshake_timeout, handshake_phase).await {
            Ok(Ok(completed)) => completed,
            Ok(Err(error)) => {
                if matches!(error, CryptoError::DaemonKeyMismatch { .. }) {
                    let _ = link.close().await;
                }
                return Err(error);
            }
            Err(_) => {
                // Tear the transport down before reporting, bounding a close
                // that itself needs the dead peer to answer.
                let _ = tokio::time::timeout(HANDSHAKE_TEARDOWN_TIMEOUT, link.close()).await;
                return Err(CryptoError::HandshakeTimeout { timeout: config.handshake_timeout });
            }
        };
    secure_link(link, transport, remote_static, pattern)
}

pub async fn accept_secure_link(
    link: Box<dyn FrameLink>,
    identity: &StaticIdentity,
    authenticator: &dyn ServerAuthenticator,
    inbound: InboundAuthEvidence,
) -> Result<AcceptedSecureLink, CryptoError> {
    let verified = verify_secure_link(link, identity, authenticator, inbound).await?;
    authorize_secure_link(verified, authenticator).await
}

pub(crate) async fn verify_secure_link(
    link: Box<dyn FrameLink>,
    identity: &StaticIdentity,
    authenticator: &dyn ServerAuthenticator,
    inbound: InboundAuthEvidence,
) -> Result<VerifiedSecureLink, CryptoError> {
    // Every failure before this side's first Noise write is answered with a refusal frame naming
    // it (crypto_refusal.rs), so the client fails with the reason, not a bare closed link.
    let Opened { prelude, pattern, frame_version, mut handshake, first_payload } =
        match open_responder(&*link, identity, authenticator).await {
            Ok(opened) => opened,
            Err(PreNoiseFailure { error, refusal }) => {
                if let Some(refusal) = refusal.or_else(|| refusal::refusal_for(&error)) {
                    refusal::refuse_handshake(link, &refusal, &error.to_string(), true).await;
                }
                return Err(error);
            }
        };
    write_handshake(&*link, &mut handshake, &[]).await?;
    // IK's `-> e es s ss` carried the hello and `<- e ee se` finished it; XX's hello is message 3.
    let hello_payload = if pattern == Pattern::Ik {
        first_payload
    } else {
        read_handshake(&*link, &mut handshake).await?
    };
    let remote_static = handshake_remote_static(&handshake)?;
    let hello: ClientHello = serde_json::from_slice(&hello_payload).map_err(CryptoError::Json)?;
    if pattern == Pattern::Ik && hello.grant.is_some() {
        // IK's first message is not forward secret; a grant never rides it.
        return Err(CryptoError::BadPrelude("a carrier grant needs an XX link".into()));
    }
    let early = hello_early(&hello, pattern, prelude.auth, prelude.generation)?;
    let transport = handshake.into_stateless_transport_mode().map_err(CryptoError::Noise)?;
    let secure = secure_link(link, transport, remote_static, pattern)?;
    secure.set_frame_version(frame_version);
    let named_protocol = prelude.protocol;

    Ok(VerifiedSecureLink {
        link: secure,
        named_protocol,
        request: AuthRequest {
            mode: prelude.auth,
            invitation_id: prelude.invitation_id,
            // A grant counts only under the grant mode; any other mode drops it.
            grant: hello.grant.filter(|_| prelude.auth == AuthKind::Grant).map(GrantToken::new),
            connection_attempt: prelude.connection_attempt,
            device_public_key: remote_static,
            device_name: hello.device_name,
            session: prelude.session,
            lane: prelude.lane,
            lanes: prelude.lanes,
            generation: prelude.generation,
            inbound,
        },
        connection_attempt: prelude.connection_attempt,
        resume: hello.resume,
        early,
    })
}

pub(crate) async fn authorize_secure_link(
    verified: VerifiedSecureLink,
    authenticator: &dyn ServerAuthenticator,
) -> Result<AcceptedSecureLink, CryptoError> {
    let authorization = authenticator.authorize(verified.request.clone()).await;
    let grant = match authorization {
        Ok(grant) => {
            send_secure_json(
                &verified.link,
                &ServerWelcome {
                    accepted: true,
                    error: None,
                    daemon_name: Some(grant.daemon_name.clone()),
                    device_id: Some(grant.device_id.clone()),
                    revocation_generation: Some(grant.revocation_generation),
                    capabilities: Some(Capabilities {
                        ik: true,
                        early_data: true,
                        ..Capabilities::default()
                    }),
                    protocol: verified.chosen_protocol(),
                },
            )
            .await?;
            grant
        }
        Err(message) => {
            let _ = send_secure_json(
                &verified.link,
                &ServerWelcome {
                    accepted: false,
                    error: Some(message.clone()),
                    daemon_name: None,
                    device_id: None,
                    revocation_generation: None,
                    capabilities: None,
                    protocol: None,
                },
            )
            .await;
            let _ = verified.link.close().await;
            return Err(CryptoError::Unauthorized(message));
        }
    };
    Ok(AcceptedSecureLink {
        link: verified.link,
        grant,
        resume: verified.resume,
        early: verified.early,
        session: verified.request.session,
        lane: verified.request.lane,
        lanes: verified.request.lanes,
        generation: verified.request.generation,
        connection_attempt: verified.connection_attempt,
    })
}

/// A hello's early data, decoded: only on an IK link of a reconnect with no bearer secret
/// (`cmux_braid_session::may_send_early`), at most `EARLY_DATA_MAX_BYTES`. Anything else is
/// refused rather than dropped: a client that sends it is not one this build wrote.
fn hello_early(
    hello: &ClientHello,
    pattern: Pattern,
    auth: AuthKind,
    generation: u64,
) -> Result<Vec<Bytes>, CryptoError> {
    if hello.early.is_empty() {
        return Ok(Vec::new());
    }
    let facts = LinkFacts {
        invitation: auth == AuthKind::Invitation,
        pinned_peer: pattern == Pattern::Ik,
        peer_takes_ik: pattern == Pattern::Ik,
        carries_bearer_secret: hello.grant.is_some(),
    };
    if !cmux_braid_session::may_send_early(facts, generation, true) {
        return Err(CryptoError::BadPrelude(
            "early data rides only an IK resume with no grant or invitation".into(),
        ));
    }
    let mut total = 0_usize;
    let mut early = Vec::with_capacity(hello.early.len());
    for frame in &hello.early {
        let frame = base64::engine::general_purpose::STANDARD
            .decode(frame)
            .map_err(|_| CryptoError::BadPrelude("early data is not base64".into()))?;
        total = total.saturating_add(frame.len());
        if total > EARLY_DATA_MAX_BYTES {
            return Err(CryptoError::BadPrelude("early data is over its cap".into()));
        }
        early.push(Bytes::from(frame));
    }
    Ok(early)
}

fn validate_lanes(primary: Lane, lanes: &[Lane]) -> Result<(), CryptoError> {
    if lanes.is_empty() || !lanes.contains(&primary) {
        return Err(CryptoError::BadPrelude(
            "physical link lanes must include the primary lane".into(),
        ));
    }
    let unique = lanes.iter().copied().collect::<BTreeSet<_>>();
    if unique.len() != lanes.len() {
        return Err(CryptoError::BadPrelude("physical link lanes contain duplicates".into()));
    }
    Ok(())
}

async fn write_handshake(
    link: &dyn FrameLink,
    handshake: &mut snow::HandshakeState,
    payload: &[u8],
) -> Result<(), CryptoError> {
    if payload.len() > HANDSHAKE_PAYLOAD_MAX {
        return Err(CryptoError::PayloadTooLarge(payload.len()));
    }
    let mut output = vec![0_u8; NOISE_MAX_MESSAGE];
    let size = handshake.write_message(payload, &mut output).map_err(CryptoError::Noise)?;
    output.truncate(size);
    link.send(Bytes::from(output)).await.map_err(CryptoError::LinkError)
}

async fn read_handshake(
    link: &dyn FrameLink,
    handshake: &mut snow::HandshakeState,
) -> Result<Vec<u8>, CryptoError> {
    let message =
        link.receive().await.map_err(CryptoError::LinkError)?.ok_or_else(|| handshake_eof(link))?;
    read_handshake_message(handshake, &message)
}

fn handshake_remote_static(handshake: &snow::HandshakeState) -> Result<[u8; 32], CryptoError> {
    handshake
        .get_remote_static()
        .and_then(|key| key.try_into().ok())
        .ok_or(CryptoError::MissingRemoteStatic)
}

/// The link ended mid-handshake: [`CryptoError::UnexpectedEof`], naming who ended it when the
/// transport says ([`FrameLink::closed_by`]: a relay's close code and reason).
fn handshake_eof<L: FrameLink + ?Sized>(link: &L) -> CryptoError {
    CryptoError::UnexpectedEof { closed_by: link.closed_by() }
}

async fn send_bytes(link: &dyn FrameLink, encoded: Bytes) -> Result<(), CryptoError> {
    if encoded.len() > HANDSHAKE_PAYLOAD_MAX {
        return Err(CryptoError::PayloadTooLarge(encoded.len()));
    }
    link.send(encoded).await.map_err(CryptoError::LinkError)
}

async fn receive_bytes(link: &dyn FrameLink) -> Result<Bytes, CryptoError> {
    let encoded =
        link.receive().await.map_err(CryptoError::LinkError)?.ok_or_else(|| handshake_eof(link))?;
    if encoded.len() > HANDSHAKE_PAYLOAD_MAX {
        return Err(CryptoError::PayloadTooLarge(encoded.len()));
    }
    Ok(encoded)
}

async fn send_secure_json<T: Serialize>(link: &SecureLink, value: &T) -> Result<(), CryptoError> {
    let encoded = serde_json::to_vec(value).map_err(CryptoError::Json)?;
    link.send(Bytes::from(encoded)).await.map_err(CryptoError::LinkError)
}

async fn receive_secure_json<T: for<'de> Deserialize<'de>>(
    link: &SecureLink,
) -> Result<T, CryptoError> {
    let encoded =
        link.receive().await.map_err(CryptoError::LinkError)?.ok_or_else(|| handshake_eof(link))?;
    serde_json::from_slice(&encoded).map_err(CryptoError::Json)
}

#[derive(Debug)]
pub enum CryptoError {
    Random(String),
    Json(serde_json::Error),
    Noise(snow::Error),
    LinkError(LinkError),
    Link(String),
    BadPrelude(String),
    PayloadTooLarge(usize),
    MissingRemoteStatic,
    /// The link ended before the handshake did; `closed_by` names who ended it when the
    /// transport says (a relay circuit's close code and reason).
    UnexpectedEof {
        closed_by: Option<String>,
    },
    DaemonKeyMismatch {
        expected: String,
        actual: String,
    },
    Unauthorized(String),
    /// The peer accepted the transport but did not complete the prelude and
    /// Noise exchange within the handshake deadline. A retryable carrier
    /// failure, like any unavailable carrier: the link is torn down before
    /// this is reported, so nothing holds TCP between attempts, and the
    /// caller's ReconnectPolicy (attempt limits, backoff, startup budget)
    /// decides when to stop redialing and exit.
    HandshakeTimeout {
        timeout: Duration,
    },
    /// The client's remote protocol is outside this daemon's range (hq RFD 0224).
    VersionIncompatible(cmux_remote_protocol::VersionIncompatible),
    /// The target refused the handshake before Noise finished and said why
    /// (crypto_refusal.rs); retryable or not as it marked it.
    Refused(HandshakeRefusal),
}

impl fmt::Display for CryptoError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Random(message) => write!(formatter, "secure randomness failed: {message}"),
            Self::Json(error) => write!(formatter, "handshake JSON failed: {error}"),
            Self::Noise(error) => write!(formatter, "Noise handshake failed: {error}"),
            Self::LinkError(error) => write!(formatter, "{error}"),
            Self::Link(message) => write!(formatter, "secure link failed: {message}"),
            Self::BadPrelude(message) => write!(formatter, "invalid handshake prelude: {message}"),
            Self::PayloadTooLarge(size) => {
                write!(formatter, "handshake payload is too large: {size}")
            }
            Self::MissingRemoteStatic => {
                formatter.write_str("Noise handshake omitted remote static key")
            }
            Self::UnexpectedEof { closed_by: None } => {
                formatter.write_str("link closed during handshake")
            }
            Self::UnexpectedEof { closed_by: Some(who) } => {
                write!(formatter, "link closed during handshake: {who}")
            }
            Self::DaemonKeyMismatch { expected, actual } => {
                write!(formatter, "daemon key mismatch: expected {expected}, got {actual}")
            }
            Self::Unauthorized(message) => {
                write!(formatter, "authorization failed: {message}")?;
                match unauthorized_next_step(message) {
                    Some(step) => write!(formatter, "; {step}"),
                    None => Ok(()),
                }
            }
            Self::HandshakeTimeout { timeout } => write!(
                formatter,
                "secure link handshake timed out after {}ms: the endpoint accepted the \
                 connection but never completed the cmux remote handshake",
                timeout.as_millis()
            ),
            Self::VersionIncompatible(refusal) => write!(
                formatter,
                "{}: {}",
                refusal.code(),
                refusal.message("the client", "the daemon")
            ),
            Self::Refused(refusal) => {
                write!(formatter, "the target refused the handshake: {}", refusal.reason)
            }
        }
    }
}

impl std::error::Error for CryptoError {}

#[path = "crypto_open.rs"]
mod open;
use open::{Opened, PreNoiseFailure, open_responder, read_first_handshake, read_handshake_message};

#[path = "crypto_refusal.rs"]
pub(crate) mod refusal;
pub use refusal::HandshakeRefusal;

#[cfg(test)]
#[path = "crypto_refusal_tests.rs"]
mod refusal_tests;

#[path = "crypto_next_step.rs"]
mod next_step;
use next_step::unauthorized_next_step;

#[cfg(test)]
#[path = "crypto_next_step_tests.rs"]
mod next_step_tests;

/// Lockstep: the IK prelude field and welcome offer, read by builds on either side of them.
#[cfg(test)]
#[path = "crypto_lockstep_tests.rs"]
mod lockstep_tests;
