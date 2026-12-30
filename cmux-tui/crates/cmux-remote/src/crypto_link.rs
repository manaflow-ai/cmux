use std::fmt;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, Ordering};

use async_trait::async_trait;
use bytes::{Bytes, BytesMut};
use cmux_braid_session::Pattern;
use cmux_remote_protocol::{ProtocolRange, REMOTE_PROTOCOL_MIN};

use super::{
    CryptoError, NOISE_MAX_MESSAGE, NOISE_NONCE_BYTES, NOISE_TAG_BYTES,
    SECURE_FRAME_OVERHEAD_BYTES, ServerWelcome, public_key_fingerprint,
};
use crate::link::{FrameLink, LinkError};

/// `receive_nonce` once the link has failed; no record can carry it.
const RECEIVE_FAILED: u64 = u64::MAX;
const SEND_SLAB_MAX_RECORD: usize = 8 * 1024;
const SEND_SLAB_RESERVE: usize = 16 * 1024;

pub struct SecureLink {
    description: String,
    inner: Box<dyn FrameLink>,
    transport: snow::StatelessTransportState,
    maximum_plaintext: usize,
    remote_static: [u8; 32],
    /// Held from taking a nonce until the record is handed to the inner link, so records go
    /// out in nonce order even when two tasks send at once. Holds a small reusable slab for
    /// steady-state records so small frames avoid per-frame ciphertext heap allocations.
    send_order: tokio::sync::Mutex<BytesMut>,
    send_nonce: AtomicU64,
    /// The CMXR version this link's frames use ([`FrameLink::frame_version`]).
    frame_version: AtomicU8,
    /// The nonce the next record must carry. The transport is stateless, so this is the only
    /// replay guard: a record whose nonce is not exactly this one (a duplicate, a reorder or a
    /// skip, as a relay in the middle could make) fails the link for good.
    receive_nonce: AtomicU64,
    /// The daemon's welcome is still unread ([`super::initiate_secure_link_pipelined`]): the first
    /// receive reads and checks it before handing back any record.
    pub(super) welcome_pending: AtomicBool,
    /// The pattern this link's handshake ran.
    pattern: Pattern,
    /// The daemon's welcome said it takes IK (set once the welcome is read).
    peer_takes_ik: AtomicBool,
    /// The daemon's welcome said it takes early data (set once the welcome is read).
    peer_takes_early_data: AtomicBool,
}

impl fmt::Debug for SecureLink {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("SecureLink")
            .field("description", &self.description)
            .field("maximum_plaintext", &self.maximum_plaintext)
            .field("remote_fingerprint", &public_key_fingerprint(&self.remote_static))
            .finish_non_exhaustive()
    }
}

impl SecureLink {
    pub fn remote_static(&self) -> [u8; 32] {
        self.remote_static
    }

    /// The Noise pattern this link's handshake ran.
    pub fn pattern(&self) -> Pattern {
        self.pattern
    }

    /// Whether the daemon's welcome said it takes IK, so the next link may run it. False until
    /// the welcome is read (a pipelined link reads it with its first receive).
    pub fn peer_takes_ik(&self) -> bool {
        self.peer_takes_ik.load(Ordering::Acquire)
    }

    /// Whether the daemon's welcome said it takes early data in an IK link's first message.
    pub fn peer_takes_early_data(&self) -> bool {
        self.peer_takes_early_data.load(Ordering::Acquire)
    }

    pub(super) fn set_welcome_pending(&self) {
        self.welcome_pending.store(true, Ordering::Release);
    }

    pub(super) fn set_frame_version(&self, version: u8) {
        self.frame_version.store(version, Ordering::Release);
    }

    /// Fails the link on the first bad record: no later record is accepted and the inner link
    /// is closed.
    pub(super) fn note_welcome(&self, welcome: &ServerWelcome) {
        let capabilities = welcome.capabilities.unwrap_or_default();
        self.peer_takes_ik.store(capabilities.ik, Ordering::Release);
        self.peer_takes_early_data.store(capabilities.early_data, Ordering::Release);
        if let Some(version) =
            welcome.protocol.filter(|version| ProtocolRange::ours().contains(*version))
        {
            self.frame_version.store(version, Ordering::Release);
        }
    }

    async fn fail_receive(&self, reason: String) -> LinkError {
        self.receive_nonce.store(RECEIVE_FAILED, Ordering::Release);
        let _ = self.inner.close().await;
        LinkError::Protocol(reason)
    }

    async fn receive_record(&self) -> Result<Option<Bytes>, LinkError> {
        let Some(ciphertext) = self.inner.receive().await? else { return Ok(None) };
        if ciphertext.len() > NOISE_MAX_MESSAGE {
            return Err(LinkError::FrameTooLarge {
                actual: ciphertext.len(),
                maximum: NOISE_MAX_MESSAGE,
            });
        }
        if ciphertext.len() < NOISE_NONCE_BYTES + NOISE_TAG_BYTES {
            return Err(LinkError::Protocol("Noise record is truncated".into()));
        }
        let Some((nonce_bytes, body)) = ciphertext.split_first_chunk::<NOISE_NONCE_BYTES>() else {
            return Err(LinkError::Protocol("Noise record is truncated".into()));
        };
        let nonce = u64::from_be_bytes(*nonce_bytes);
        let expected = self.receive_nonce.load(Ordering::Acquire);
        if expected == RECEIVE_FAILED || nonce != expected {
            return Err(self
                .fail_receive(format!(
                    "Noise record out of order: nonce {nonce}, expected {expected}"
                ))
                .await);
        }
        let mut plaintext = vec![0_u8; body.len()];
        let size = match self.transport.read_message(nonce, body, &mut plaintext) {
            Ok(size) => size,
            Err(error) => {
                return Err(self.fail_receive(format!("Noise decrypt failed: {error}")).await);
            }
        };
        // Only an authentic record moves the window, and only from the nonce it was checked at.
        let Some(next) = expected.checked_add(1) else {
            return Err(self.fail_receive("Noise receive nonce exhausted".into()).await);
        };
        if self
            .receive_nonce
            .compare_exchange(expected, next, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            return Err(self.fail_receive("Noise records received concurrently".into()).await);
        }
        plaintext.truncate(size);
        Ok(Some(Bytes::from(plaintext)))
    }
}

#[async_trait]
impl FrameLink for SecureLink {
    fn description(&self) -> &str {
        &self.description
    }

    fn maximum_frame_bytes(&self) -> usize {
        self.maximum_plaintext
    }

    fn terminal_control_drain_active(&self) -> bool {
        self.inner.terminal_control_drain_active()
    }

    fn frame_version(&self) -> u8 {
        self.frame_version.load(Ordering::Acquire)
    }

    async fn send(&self, frame: Bytes) -> Result<(), LinkError> {
        if frame.len() > self.maximum_plaintext {
            return Err(LinkError::FrameTooLarge {
                actual: frame.len(),
                maximum: self.maximum_plaintext,
            });
        }
        let mut scratch = self.send_order.lock().await;
        let nonce = self
            .send_nonce
            .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |nonce| nonce.checked_add(1))
            .map_err(|_| LinkError::Protocol("Noise send nonce exhausted".into()))?;
        let total = NOISE_NONCE_BYTES.saturating_add(frame.len()).saturating_add(NOISE_TAG_BYTES);
        let seal = |dst: &mut [u8]| -> Result<usize, LinkError> {
            let Some((nonce_dst, body_dst)) = dst.split_at_mut_checked(NOISE_NONCE_BYTES) else {
                return Err(LinkError::Protocol("Noise encrypt buffer too short".into()));
            };
            nonce_dst.copy_from_slice(&nonce.to_be_bytes());
            let size = self
                .transport
                .write_message(nonce, &frame, body_dst)
                .map_err(|error| LinkError::Protocol(format!("Noise encrypt failed: {error}")))?;
            Ok(NOISE_NONCE_BYTES.saturating_add(size))
        };
        let ciphertext = if total <= SEND_SLAB_MAX_RECORD {
            scratch.clear();
            if scratch.capacity() < total {
                scratch.reserve(SEND_SLAB_RESERVE);
            }
            scratch.resize(total, 0);
            let written = seal(&mut scratch)?;
            scratch.truncate(written);
            scratch.split().freeze()
        } else {
            let mut ciphertext = vec![0_u8; total];
            let written = seal(&mut ciphertext)?;
            ciphertext.truncate(written);
            Bytes::from(ciphertext)
        };
        self.inner.send(ciphertext).await
    }

    async fn receive(&self) -> Result<Option<Bytes>, LinkError> {
        if self.welcome_pending.swap(false, Ordering::AcqRel) {
            // The daemon ends a link it will not serve (a stale generation,
            // a grant no longer current, a full pending table) without a
            // word: say which step it ended in, so a resume names it
            // (`no_welcome`) instead of the plain `link_closed`.
            let Some(encoded) = self.receive_record().await? else {
                return Err(LinkError::Transport(
                    "the daemon closed the link before its welcome".into(),
                ));
            };
            let welcome: ServerWelcome = serde_json::from_slice(&encoded)
                .map_err(|error| LinkError::Protocol(format!("handshake JSON failed: {error}")))?;
            self.note_welcome(&welcome);
            if !welcome.accepted {
                let _ = self.inner.close().await;
                return Err(LinkError::Protocol(format!(
                    "daemon rejected device: {}",
                    welcome.error.unwrap_or_else(|| "no reason given".into())
                )));
            }
        }
        self.receive_record().await
    }

    async fn close(&self) -> Result<(), LinkError> {
        self.inner.close().await
    }

    fn closed_by(&self) -> Option<String> {
        self.inner.closed_by()
    }
}

pub(super) fn secure_link(
    inner: Box<dyn FrameLink>,
    transport: snow::StatelessTransportState,
    remote_static: [u8; 32],
    pattern: Pattern,
) -> Result<SecureLink, CryptoError> {
    let link_maximum = inner.maximum_frame_bytes();
    let maximum_plaintext = link_maximum
        .min(NOISE_MAX_MESSAGE)
        .checked_sub(SECURE_FRAME_OVERHEAD_BYTES)
        .ok_or_else(|| CryptoError::Link("link frame limit is too small for Noise".into()))?;
    let description = format!("noise+{}", inner.description());
    Ok(SecureLink {
        description,
        inner,
        transport,
        maximum_plaintext,
        remote_static,
        send_order: tokio::sync::Mutex::new(BytesMut::new()),
        send_nonce: AtomicU64::new(0),
        // The prelude's `protocol`: the version a client frames at before the welcome.
        frame_version: AtomicU8::new(REMOTE_PROTOCOL_MIN),
        receive_nonce: AtomicU64::new(0),
        welcome_pending: AtomicBool::new(false),
        pattern,
        peer_takes_ik: AtomicBool::new(false),
        peer_takes_early_data: AtomicBool::new(false),
    })
}
