//! The handshake up to the responder's first Noise write, where a failure is answered with a
//! refusal (crypto_refusal.rs) rather than a dropped link: the responder's side (the prelude
//! checked, Noise message 1 read) and the initiator's read of what comes back.

use super::*;

/// A responder's handshake up to its first Noise write: the prelude checked and Noise message 1
/// read.
pub(super) struct Opened {
    pub(super) prelude: ClientPrelude,
    pub(super) pattern: Pattern,
    /// The CMXR version negotiated from the prelude's range (hq RFD 0224): the link's frames
    /// are encoded at it once Noise finishes.
    pub(super) frame_version: u8,
    pub(super) handshake: snow::HandshakeState,
    pub(super) first_payload: Vec<u8>,
}

/// A failure before the responder's first Noise write, with the refusal to send when it is not
/// the one [`refusal::refusal_for`] derives from the error.
pub(super) struct PreNoiseFailure {
    pub(super) error: CryptoError,
    pub(super) refusal: Option<HandshakeRefusal>,
}

impl From<CryptoError> for PreNoiseFailure {
    fn from(error: CryptoError) -> Self {
        Self { error, refusal: None }
    }
}

pub(super) async fn open_responder(
    link: &dyn FrameLink,
    identity: &StaticIdentity,
    authenticator: &dyn ServerAuthenticator,
) -> Result<Opened, PreNoiseFailure> {
    let prelude_bytes = receive_bytes(link).await?;
    let prelude: ClientPrelude =
        serde_json::from_slice(&prelude_bytes).map_err(CryptoError::Json)?;
    if prelude.name != HANDSHAKE_NAME {
        return Err(CryptoError::BadPrelude("unexpected handshake name".into()).into());
    }
    // hq RFD 0224: a client inside this build's range is served; one outside it gets the typed
    // `version.incompatible`, naming the side to update, never a bare "bad prelude".
    let frame_version = ProtocolRange::ours()
        .negotiate(client_range(&prelude))
        .map_err(CryptoError::VersionIncompatible)?;
    validate_lanes(prelude.lane, &prelude.lanes)?;

    let invitation_secret =
        match prelude.auth {
            AuthKind::Invitation => {
                let id = prelude
                    .invitation_id
                    .as_deref()
                    .ok_or_else(|| CryptoError::BadPrelude("invitation id is required".into()))?;
                // A failed lookup is the daemon's store, not the client: a redial may get through.
                let secret =
                    authenticator.invitation_secret(id).await.map_err(|error| PreNoiseFailure {
                        refusal: Some(HandshakeRefusal::retryable(format!(
                            "the daemon could not look up the invitation: {error}"
                        ))),
                        error,
                    })?;
                Some(secret.ok_or_else(|| {
                    CryptoError::Unauthorized("unknown or expired invitation".into())
                })?)
            }
            AuthKind::Enrolled | AuthKind::Carrier | AuthKind::Grant => None,
        };

    let pattern = match (prelude.pattern, invitation_secret.is_some()) {
        (None, true) => Pattern::XxPsk3,
        (None, false) => Pattern::Xx,
        (Some(Pattern::Ik), false) => Pattern::Ik,
        (Some(other), _) => {
            return Err(CryptoError::BadPrelude(format!(
                "pattern {other:?} is not offered for {:?}",
                prelude.auth
            ))
            .into());
        }
    };
    let params: NoiseParams = pattern.noise_name().parse().map_err(CryptoError::Noise)?;
    let mut builder = snow::Builder::new(params)
        .prologue(&prelude_bytes)
        .map_err(CryptoError::Noise)?
        .local_private_key(identity.private_key())
        .map_err(CryptoError::Noise)?;
    if let Some(secret) = &invitation_secret {
        builder = builder.psk(3, secret).map_err(CryptoError::Noise)?;
    }
    let mut handshake = builder.build_responder().map_err(CryptoError::Noise)?;
    // On IK, message 1 is encrypted to the key the client pinned: one that does not decrypt means
    // that pin is stale, which the client can only learn from this refusal.
    let first_payload =
        read_handshake(link, &mut handshake).await.map_err(|error| match error {
            CryptoError::Noise(_) => PreNoiseFailure {
                refusal: Some(refusal::stale_pin_refusal(pattern, &identity.public_key())),
                error,
            },
            error => error.into(),
        })?;
    Ok(Opened { prelude, pattern, frame_version, handshake, first_payload })
}

/// The initiator's first handshake read: a refusal frame in place of Noise message 2 fails with
/// its reason ([`CryptoError::Refused`]); anything else is message 2. See crypto_refusal.rs for
/// why the two cannot be confused.
pub(super) async fn read_first_handshake(
    link: &dyn FrameLink,
    handshake: &mut snow::HandshakeState,
) -> Result<Vec<u8>, CryptoError> {
    let message =
        link.receive().await.map_err(CryptoError::LinkError)?.ok_or_else(|| handshake_eof(link))?;
    if let Some(refusal) = HandshakeRefusal::decode(&message) {
        return Err(CryptoError::Refused(refusal));
    }
    read_handshake_message(handshake, &message)
}

/// Reads one Noise handshake message already off the link.
pub(super) fn read_handshake_message(
    handshake: &mut snow::HandshakeState,
    message: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    if message.len() > NOISE_MAX_MESSAGE {
        return Err(CryptoError::PayloadTooLarge(message.len()));
    }
    let mut payload = vec![0_u8; NOISE_MAX_MESSAGE];
    let size = handshake.read_message(message, &mut payload).map_err(CryptoError::Noise)?;
    if size > HANDSHAKE_PAYLOAD_MAX {
        return Err(CryptoError::PayloadTooLarge(size));
    }
    payload.truncate(size);
    Ok(payload)
}
