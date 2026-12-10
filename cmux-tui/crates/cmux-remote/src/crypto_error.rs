//! The handshake's error (moved out of crypto.rs, behavior unchanged).

use std::fmt;
use std::time::Duration;

use super::HandshakeRefusal;
use super::next_step::unauthorized_next_step;
use crate::link::LinkError;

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
