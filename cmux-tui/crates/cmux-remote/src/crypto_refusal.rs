//! A handshake refusal: why a responder turned a link away before Noise finished, sent to the
//! initiator in place of Noise message 2 so a dial fails with a reason instead of
//! "link closed during handshake".
//!
//! Compatibility, both ways:
//! - An initiator from before this frame reads it as Noise message 2 and fails with a Noise
//!   error (or, if the close wins, end of stream), as it would without the frame.
//! - This initiator, facing a responder from before this frame, never sees the header and runs
//!   the handshake as before.

use super::*;

/// The first 32 bytes of a refusal frame.
///
/// Why it cannot be mistaken for Noise message 2: every pattern this crate runs (XX, XXpsk3,
/// IK) opens message 2 with the responder's ephemeral X25519 public key in the clear. An X25519
/// public key is a canonical field element below 2^255 - 19, encoded little endian, so its byte
/// 31 always has the top bit clear. This header's byte 31 is `0xff`, so no message 2 a
/// conforming responder writes begins with it, whatever its length or payload. The readable
/// prefix is for people reading a capture.
pub(crate) const REFUSAL_HEADER: [u8; 32] = *b"cmux-remote-handshake-refused\0\0\xff";
/// Flag bit: the refusal is transient (the responder was busy, a lookup failed) and a redial may
/// succeed. Unknown bits are ignored, so a later build can add flags.
const REFUSAL_RETRYABLE: u8 = 0b0000_0001;
/// The reason is for a person; it is cut (at a character boundary) to stay one small frame.
const REFUSAL_REASON_MAX_BYTES: usize = 1024;

/// Why the target refused the handshake, and whether a redial may get past it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HandshakeRefusal {
    pub reason: String,
    pub retryable: bool,
}

impl HandshakeRefusal {
    pub fn retryable(reason: impl Into<String>) -> Self {
        Self { reason: reason.into(), retryable: true }
    }

    pub fn terminal(reason: impl Into<String>) -> Self {
        Self { reason: reason.into(), retryable: false }
    }

    pub(crate) fn encode(&self) -> Bytes {
        // The longest prefix of whole characters that fits the cap.
        let reason: String = self
            .reason
            .char_indices()
            .take_while(|(start, c)| {
                start.checked_add(c.len_utf8()).is_some_and(|end| end <= REFUSAL_REASON_MAX_BYTES)
            })
            .map(|(_, c)| c)
            .collect();
        let mut frame =
            Vec::with_capacity(REFUSAL_HEADER.len().saturating_add(1).saturating_add(reason.len()));
        frame.extend_from_slice(&REFUSAL_HEADER);
        frame.push(if self.retryable { REFUSAL_RETRYABLE } else { 0 });
        frame.extend_from_slice(reason.as_bytes());
        Bytes::from(frame)
    }

    /// The refusal a handshake frame carries, or `None` for anything else (a Noise message).
    pub(crate) fn decode(frame: &[u8]) -> Option<Self> {
        let rest = frame.strip_prefix(&REFUSAL_HEADER[..])?;
        let (&flags, reason) = rest.split_first()?;
        Some(Self {
            reason: String::from_utf8_lossy(reason).into_owned(),
            retryable: flags & REFUSAL_RETRYABLE != 0,
        })
    }
}

impl fmt::Display for HandshakeRefusal {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.reason)
    }
}

/// The refusal a responder sends for a failure before its first Noise write, or `None` when the
/// link itself failed (nothing would arrive).
pub(crate) fn refusal_for(error: &CryptoError) -> Option<HandshakeRefusal> {
    match error {
        CryptoError::LinkError(_) | CryptoError::UnexpectedEof { .. } => None,
        CryptoError::Refused(refusal) => Some(refusal.clone()),
        CryptoError::VersionIncompatible(refusal) => Some(HandshakeRefusal::terminal(format!(
            "{}: {}",
            refusal.code(),
            refusal.message("the client", "the daemon")
        ))),
        CryptoError::Json(error) => {
            Some(HandshakeRefusal::terminal(format!("the handshake prelude is not valid: {error}")))
        }
        CryptoError::BadPrelude(message) => {
            Some(HandshakeRefusal::terminal(format!("invalid handshake prelude: {message}")))
        }
        CryptoError::Unauthorized(message) => {
            Some(HandshakeRefusal::terminal(format!("authorization failed: {message}")))
        }
        CryptoError::PayloadTooLarge(size) => {
            Some(HandshakeRefusal::terminal(format!("handshake message is too large: {size}")))
        }
        // The daemon's own state failed (randomness, a store): another try may not.
        CryptoError::Random(_) | CryptoError::Link(_) => {
            Some(HandshakeRefusal::retryable(format!("the daemon could not answer: {error}")))
        }
        // Noise setup refused this prelude's parameters; the same dial fails the same way.
        CryptoError::Noise(_)
        | CryptoError::MissingRemoteStatic
        | CryptoError::DaemonKeyMismatch { .. }
        | CryptoError::HandshakeTimeout { .. } => {
            Some(HandshakeRefusal::terminal(error.to_string()))
        }
    }
}

/// The refusal for an initiator's first Noise message that does not decrypt. On IK that means
/// the client pinned another daemon key: this daemon's identity changed since it was pinned
/// (a rebuilt machine). Redialing with the same pin fails the same way, so it is terminal; the
/// fingerprint lets the client see which key it now faces.
pub(crate) fn stale_pin_refusal(pattern: Pattern, daemon: &[u8; 32]) -> HandshakeRefusal {
    if pattern == Pattern::Ik {
        HandshakeRefusal::terminal(format!(
            "the first handshake message is not for this daemon's key {}: the client pinned a \
             different daemon key (the daemon's identity changed); re-pair or refresh the pin",
            public_key_fingerprint(daemon)
        ))
    } else {
        HandshakeRefusal::terminal("the first handshake message is not a valid Noise message")
    }
}

/// Sends `refusal` in place of Noise message 2, logs it, and closes the link. With `drain`, it
/// first reads what the initiator already sent (bounded) so the close is not a reset that drops
/// the refusal before the initiator reads it.
pub(crate) async fn refuse_handshake(
    link: Box<dyn FrameLink>,
    refusal: &HandshakeRefusal,
    error: &str,
    drain: bool,
) {
    tracing::warn!(
        reason = %refusal.reason,
        retryable = refusal.retryable,
        error = %error,
        link = %link.description(),
        "refused a remote handshake"
    );
    let _ = tokio::time::timeout(HANDSHAKE_TEARDOWN_TIMEOUT, async {
        if link.send(refusal.encode()).await.is_err() || !drain {
            return;
        }
        while let Ok(Some(_)) = link.receive().await {}
    })
    .await;
    let _ = tokio::time::timeout(HANDSHAKE_TEARDOWN_TIMEOUT, link.close()).await;
}
