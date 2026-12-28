//! `cmux-relay-snapshot-v1`: the sealed source-of-truth snapshot a relay stores so a viewer that opens
//! cold (a phone on LTE) gets first content from the relay edge while its live link is still dialing
//! (RFD 0142 R2; RFD 0163 pick 5). The relay holds ciphertext only: it holds no key that opens or forges one.
//!
//! The seal is PROTOCOL.md's ECIES, as `cmux-mobile-host`'s `seal.rs` and CryptoKit do it, with a new
//! context and a signature over the whole envelope:
//!
//! - an ephemeral key `E`; `z = ECDH(E, R)` (x coordinate) for the viewer's key `R`;
//! - `k = HKDF-SHA256(ikm: z, salt: E_pub || R_pub, info: context, 32 bytes)`;
//! - AES-256-GCM, a random 12-byte nonce, associated data `header || context`;
//! - an ECDSA P-256 / SHA-256 signature (fixed 64 bytes, as the Secure Enclave and `ring` give it) by the
//!   source's identity key over [`SIGNATURE_DOMAIN`], the context and every envelope byte before it.
//!
//! The context is `cmux-relay-snapshot-v1 \0 source key id \0 viewer key id \0 stream`, so a snapshot
//! opens only for the viewer, from the source and for the stream it was made for (a relay that swaps one
//! stream's blob for another's, or serves one viewer's to another, is refused).
//!
//! Wire (big endian), version 1:
//!
//! ```text
//! 0      version (1)
//! 1..9   epoch u64          the source's boot or lease generation
//! 9..17  seq u64            counts up within an epoch
//! 17..49 source key id      SHA-256 of the source identity key's X9.63 point
//! 49..114 E_pub             X9.63 uncompressed
//! 114..126 nonce
//! 126..130 ciphertext length u32 (with the 16-byte tag)
//! 130..    ciphertext || tag
//! then   signature (64)
//! ```
//!
//! `(epoch, seq)` is ordered by [`Position`]. The relay's Durable Object keeps only the newest envelope
//! per stream and viewer ([`peek`] reads the position without any key); the viewer keeps the highest
//! position it accepted ([`Floor`]) and refuses anything older, so a stale replay never replaces newer
//! state. The header is in the associated data and the signature, so the relay cannot relabel a position.

use aes_gcm::aead::AeadInPlace;
use aes_gcm::{Aes256Gcm, KeyInit, Nonce, Tag};
use hkdf::Hkdf;
use p256::ecdsa::signature::{DigestSigner, DigestVerifier};
use p256::ecdsa::{Signature, SigningKey, VerifyingKey};
use p256::elliptic_curve::sec1::ToEncodedPoint;
use p256::{PublicKey, SecretKey};
use sha2::{Digest, Sha256};

pub mod delta;

/// The HKDF info prefix (the seal's context string).
pub const CONTEXT_DOMAIN: &str = "cmux-relay-snapshot-v1";
/// The signature's domain, so the signature means nothing in any other message.
pub const SIGNATURE_DOMAIN: &str = "cmux-relay-snapshot-sig-v1";
/// The envelope's version byte.
pub const VERSION: u8 = 1;

const POINT_LEN: usize = 65;
const NONCE_LEN: usize = 12;
const TAG_LEN: usize = 16;
const KEY_ID_LEN: usize = 32;
const SIGNATURE_LEN: usize = 64;
const LENGTH_START: usize = 1 + 8 + 8 + KEY_ID_LEN + POINT_LEN + NONCE_LEN;
const CIPHERTEXT_START: usize = LENGTH_START + 4;
/// Bytes before the ciphertext length: the associated data of the AEAD.
const HEADER_LEN: usize = LENGTH_START;
const FIXED_LEN: usize = CIPHERTEXT_START + TAG_LEN + SIGNATURE_LEN;
const HEX_DIGITS: &[u8; 16] = b"0123456789abcdef";

/// The most plaintext one snapshot holds (one sealed snapshot per pair: the DO's value size is far above this).
pub const MAX_PLAINTEXT: usize = 256 * 1024;

/// Where a snapshot sits in its source's history: the epoch, then the sequence within it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Position {
    pub epoch: u64,
    pub seq: u64,
}

/// Why a snapshot was not made or did not open.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    /// Not a version-1 envelope (short, wrong version, a bad length or point).
    Malformed,
    /// The envelope names another source key than the one the viewer pinned.
    WrongSource,
    /// The source's signature does not verify.
    BadSignature,
    /// Older than the newest position the viewer accepted.
    Stale { have: Position, got: Position },
    /// Not sealed to this viewer key, stream or source (or altered).
    Unopened,
    /// A context part with a NUL byte, or a plaintext over [`MAX_PLAINTEXT`].
    BadInput,
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Malformed => f.write_str("not a relay snapshot"),
            Self::WrongSource => f.write_str("the snapshot is from another source key"),
            Self::BadSignature => f.write_str("the snapshot's signature does not verify"),
            Self::Stale { have, got } => write!(
                f,
                "stale snapshot ({}, {}) is older than ({}, {})",
                got.epoch, got.seq, have.epoch, have.seq
            ),
            Self::Unopened => {
                f.write_str("the snapshot does not open with this key, source and stream")
            }
            Self::BadInput => f.write_str("bad snapshot input"),
        }
    }
}

impl std::error::Error for Error {}

/// What a relay reads of an envelope without any key.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Header {
    pub position: Position,
    /// SHA-256 of the source identity key's X9.63 point.
    pub source_key_id: [u8; KEY_ID_LEN],
}

/// A snapshot that opened.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Opened {
    pub position: Position,
    pub plaintext: Vec<u8>,
}

/// Stack-backed byte buffer for small variable-length context/AAD slices
/// (avoids heap allocations for typical stream names).
pub(crate) struct SmallBuf<const N: usize> {
    stack: [u8; N],
    len: usize,
    heap: Vec<u8>,
}

impl<const N: usize> SmallBuf<N> {
    #[inline]
    fn new() -> Self {
        Self { stack: [0u8; N], len: 0, heap: Vec::new() }
    }

    #[inline]
    fn as_slice(&self) -> &[u8] {
        if self.heap.is_empty() {
            self.stack.get(..self.len).unwrap_or(&[])
        } else {
            self.heap.as_slice()
        }
    }

    #[inline]
    fn extend_from_slice(&mut self, data: &[u8]) {
        if self.heap.is_empty() {
            if let Some(end) = self.len.checked_add(data.len())
                && let Some(dst) = self.stack.get_mut(self.len..end)
            {
                dst.copy_from_slice(data);
                self.len = end;
                return;
            }
            self.heap.reserve(self.len.saturating_add(data.len()));
            self.heap.extend_from_slice(self.stack.get(..self.len).unwrap_or(&[]));
        }
        self.heap.extend_from_slice(data);
    }

    #[inline]
    fn push(&mut self, byte: u8) {
        self.extend_from_slice(&[byte]);
    }
}

/// A key's id: SHA-256 of its X9.63 uncompressed point.
pub fn key_id(key: &PublicKey) -> [u8; KEY_ID_LEN] {
    key_id_from_point(&point(key))
}

#[inline]
fn key_id_from_point(point: &[u8; POINT_LEN]) -> [u8; KEY_ID_LEN] {
    Sha256::digest(point).into()
}

fn point(key: &PublicKey) -> [u8; POINT_LEN] {
    let mut out = [0u8; POINT_LEN];
    out.copy_from_slice(key.to_encoded_point(false).as_bytes());
    out
}

fn hex_key_id(id: &[u8; KEY_ID_LEN]) -> [u8; 64] {
    let mut out = [0u8; 64];
    for (idx, &byte) in id.iter().enumerate() {
        let pos = idx.saturating_mul(2);
        if let Some(slot) = out.get_mut(pos) {
            *slot = HEX_DIGITS.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
        }
        if let Some(slot) = out.get_mut(pos.saturating_add(1)) {
            *slot = HEX_DIGITS.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0');
        }
    }
    out
}

fn build_context_buf(
    source_id: &[u8; KEY_ID_LEN],
    viewer_id: &[u8; KEY_ID_LEN],
    stream: &str,
) -> Result<SmallBuf<256>, Error> {
    if stream.as_bytes().contains(&0) {
        return Err(Error::BadInput);
    }
    let mut out = SmallBuf::<256>::new();
    out.extend_from_slice(CONTEXT_DOMAIN.as_bytes());
    out.push(0);
    out.extend_from_slice(&hex_key_id(source_id));
    out.push(0);
    out.extend_from_slice(&hex_key_id(viewer_id));
    out.push(0);
    out.extend_from_slice(stream.as_bytes());
    Ok(out)
}

/// The HKDF info and associated data: binds source, viewer and stream.
pub fn context(source: &PublicKey, viewer: &PublicKey, stream: &str) -> Result<Vec<u8>, Error> {
    if stream.as_bytes().contains(&0) {
        return Err(Error::BadInput);
    }
    let source_hex = hex_key_id(&key_id(source));
    let viewer_hex = hex_key_id(&key_id(viewer));
    let total = CONTEXT_DOMAIN
        .len()
        .saturating_add(3)
        .saturating_add(source_hex.len())
        .saturating_add(viewer_hex.len())
        .saturating_add(stream.len());
    let mut out = Vec::with_capacity(total);
    out.extend_from_slice(CONTEXT_DOMAIN.as_bytes());
    out.push(0);
    out.extend_from_slice(&source_hex);
    out.push(0);
    out.extend_from_slice(&viewer_hex);
    out.push(0);
    out.extend_from_slice(stream.as_bytes());
    Ok(out)
}

fn signature_digest(context: &[u8], body: &[u8]) -> Sha256 {
    let mut hasher = Sha256::new();
    hasher.update(SIGNATURE_DOMAIN.as_bytes());
    hasher.update([0]);
    hasher.update(context);
    hasher.update([0]);
    hasher.update(body);
    hasher
}

fn build_aad(header: &[u8], context: &[u8]) -> SmallBuf<512> {
    let mut aad = SmallBuf::<512>::new();
    aad.extend_from_slice(header);
    aad.extend_from_slice(context);
    aad
}

/// Seals `plaintext` for `viewer` as the source's snapshot of `stream` at `position`, with a fresh
/// ephemeral key and nonce.
pub fn seal(
    source: &SigningKey,
    viewer: &PublicKey,
    stream: &str,
    position: Position,
    plaintext: &[u8],
) -> Result<Vec<u8>, Error> {
    let ephemeral = SecretKey::random(&mut rand_core::OsRng);
    let mut nonce = [0u8; NONCE_LEN];
    rand_core::RngCore::try_fill_bytes(&mut rand_core::OsRng, &mut nonce)
        .map_err(|_| Error::BadInput)?;
    seal_with(source, viewer, stream, position, plaintext, &ephemeral, &nonce)
}

/// [`seal`] with a given ephemeral key and nonce (test vectors). Never reuse a nonce with one ephemeral key.
pub fn seal_with(
    source: &SigningKey,
    viewer: &PublicKey,
    stream: &str,
    position: Position,
    plaintext: &[u8],
    ephemeral: &SecretKey,
    nonce: &[u8; NONCE_LEN],
) -> Result<Vec<u8>, Error> {
    if plaintext.len() > MAX_PLAINTEXT {
        return Err(Error::BadInput);
    }
    let source_public = PublicKey::from(source.verifying_key());
    let source_id = key_id(&source_public);
    let viewer_point = point(viewer);
    let viewer_id = key_id_from_point(&viewer_point);
    let context = build_context_buf(&source_id, &viewer_id, stream)?;
    let ephemeral_point = point(&ephemeral.public_key());
    let ciphertext_len =
        u32::try_from(plaintext.len().saturating_add(TAG_LEN)).map_err(|_| Error::BadInput)?;

    let mut out = Vec::with_capacity(FIXED_LEN.saturating_add(plaintext.len()));
    out.push(VERSION);
    out.extend_from_slice(&position.epoch.to_be_bytes());
    out.extend_from_slice(&position.seq.to_be_bytes());
    out.extend_from_slice(&source_id);
    out.extend_from_slice(&ephemeral_point);
    out.extend_from_slice(nonce);

    let shared = ephemeral.agree(viewer)?;
    let key = derive(&shared, &ephemeral_point, &viewer_point, context.as_slice())?;
    let aad = build_aad(&out, context.as_slice());

    out.extend_from_slice(&ciphertext_len.to_be_bytes());
    let pt_start = out.len();
    out.extend_from_slice(plaintext);
    let tag = {
        let Some(pt_mut) = out.get_mut(pt_start..) else {
            return Err(Error::BadInput);
        };
        Aes256Gcm::new(&key.into())
            .encrypt_in_place_detached(&Nonce::from(*nonce), aad.as_slice(), pt_mut)
            .map_err(|_| Error::BadInput)?
    };
    out.extend_from_slice(&tag);
    let signature: Signature = source.sign_digest(signature_digest(context.as_slice(), &out));
    out.extend_from_slice(&signature.to_bytes());
    Ok(out)
}

/// Reads the position and source key id of an envelope, checking only its shape: what the relay's Durable
/// Object uses to keep the newest. It proves nothing about the sender; the viewer's [`open`] does.
#[inline]
pub fn peek(envelope: &[u8]) -> Result<Header, Error> {
    let (prefix, rest) = envelope.split_at_checked(CIPHERTEXT_START).ok_or(Error::Malformed)?;
    let (&version, after_ver) = prefix.split_first().ok_or(Error::Malformed)?;
    if version != VERSION {
        return Err(Error::Malformed);
    }
    let (epoch_b, after_epoch) = after_ver.split_at_checked(8).ok_or(Error::Malformed)?;
    let (seq_b, after_seq) = after_epoch.split_at_checked(8).ok_or(Error::Malformed)?;
    let (source_b, after_src) = after_seq.split_at_checked(KEY_ID_LEN).ok_or(Error::Malformed)?;
    if after_src.first() != Some(&4) {
        return Err(Error::Malformed);
    }
    let (_, len_b) = after_src.split_at_checked(POINT_LEN + NONCE_LEN).ok_or(Error::Malformed)?;
    let length =
        usize::try_from(u32::from_be_bytes(len_b.try_into().map_err(|_| Error::Malformed)?))
            .map_err(|_| Error::Malformed)?;
    if length < TAG_LEN
        || rest.len() != length.checked_add(SIGNATURE_LEN).ok_or(Error::Malformed)?
    {
        return Err(Error::Malformed);
    }
    let epoch = u64::from_be_bytes(epoch_b.try_into().map_err(|_| Error::Malformed)?);
    let seq = u64::from_be_bytes(seq_b.try_into().map_err(|_| Error::Malformed)?);
    let source_key_id: [u8; KEY_ID_LEN] = source_b.try_into().map_err(|_| Error::Malformed)?;
    Ok(Header { position: Position { epoch, seq }, source_key_id })
}

pub(crate) struct Parts<'a> {
    pub(crate) header: Header,
    header_bytes: &'a [u8],
    ephemeral_point: &'a [u8],
    nonce: [u8; NONCE_LEN],
    ciphertext_body: &'a [u8],
    tag: [u8; TAG_LEN],
    /// The bytes before the signature.
    body: &'a [u8],
    signature: &'a [u8],
}

pub(crate) fn split(bytes: &[u8]) -> Result<Parts<'_>, Error> {
    if bytes.len() < FIXED_LEN {
        return Err(Error::Malformed);
    }
    let (header_bytes, after_header) =
        bytes.split_at_checked(HEADER_LEN).ok_or(Error::Malformed)?;
    let (&version, after_ver) = header_bytes.split_first().ok_or(Error::Malformed)?;
    if version != VERSION {
        return Err(Error::Malformed);
    }
    let (epoch_b, after_epoch) = after_ver.split_at_checked(8).ok_or(Error::Malformed)?;
    let (seq_b, after_seq) = after_epoch.split_at_checked(8).ok_or(Error::Malformed)?;
    let (source_b, after_src) = after_seq.split_at_checked(KEY_ID_LEN).ok_or(Error::Malformed)?;
    let (ephemeral_point, nonce_b) =
        after_src.split_at_checked(POINT_LEN).ok_or(Error::Malformed)?;
    if ephemeral_point.first() != Some(&4) {
        return Err(Error::Malformed);
    }
    let (len_b, rest) = after_header.split_at_checked(4).ok_or(Error::Malformed)?;
    let length =
        usize::try_from(u32::from_be_bytes(len_b.try_into().map_err(|_| Error::Malformed)?))
            .map_err(|_| Error::Malformed)?;
    let ct_only_len = length.checked_sub(TAG_LEN).ok_or(Error::Malformed)?;
    let body_end = CIPHERTEXT_START.checked_add(length).ok_or(Error::Malformed)?;
    if rest.len() != length.checked_add(SIGNATURE_LEN).ok_or(Error::Malformed)? {
        return Err(Error::Malformed);
    }
    let (body, signature) = bytes.split_at_checked(body_end).ok_or(Error::Malformed)?;
    let (ct_with_tag, _) = rest.split_at_checked(length).ok_or(Error::Malformed)?;
    let (ciphertext_body, tag_b) =
        ct_with_tag.split_at_checked(ct_only_len).ok_or(Error::Malformed)?;
    Ok(Parts {
        header: Header {
            position: Position {
                epoch: u64::from_be_bytes(epoch_b.try_into().map_err(|_| Error::Malformed)?),
                seq: u64::from_be_bytes(seq_b.try_into().map_err(|_| Error::Malformed)?),
            },
            source_key_id: source_b.try_into().map_err(|_| Error::Malformed)?,
        },
        header_bytes,
        ephemeral_point,
        nonce: nonce_b.try_into().map_err(|_| Error::Malformed)?,
        ciphertext_body,
        tag: tag_b.try_into().map_err(|_| Error::Malformed)?,
        body,
        signature,
    })
}

/// Precomputed source/viewer/context state reused across multi-delta catch-up
/// batches in [`delta::apply`] (avoids repeating `viewer.public_key()`,
/// `VerifyingKey::from`, key-id hashing, and context construction per delta).
pub(crate) struct PreparedOpen {
    source_key_id: [u8; KEY_ID_LEN],
    verifying_key: VerifyingKey,
    viewer_point: [u8; POINT_LEN],
    context: Result<SmallBuf<256>, Error>,
}

impl PreparedOpen {
    pub(crate) fn new<V: Viewer + ?Sized>(viewer: &V, source: &PublicKey, stream: &str) -> Self {
        let source_key_id = key_id(source);
        let verifying_key = VerifyingKey::from(source);
        let viewer_public = viewer.public_key();
        let viewer_point = point(&viewer_public);
        let viewer_id = key_id_from_point(&viewer_point);
        let context = build_context_buf(&source_key_id, &viewer_id, stream);
        Self { source_key_id, verifying_key, viewer_point, context }
    }

    pub(crate) fn open_parts<V: Viewer + ?Sized>(
        &self,
        viewer: &V,
        floor: Option<Position>,
        parts: &Parts<'_>,
    ) -> Result<Opened, Error> {
        if parts.header.source_key_id != self.source_key_id {
            return Err(Error::WrongSource);
        }
        let context = match &self.context {
            Ok(buf) => buf.as_slice(),
            Err(err) => return Err(*err),
        };
        let signature = Signature::from_slice(parts.signature).map_err(|_| Error::BadSignature)?;
        self.verifying_key
            .verify_digest(signature_digest(context, parts.body), &signature)
            .map_err(|_| Error::BadSignature)?;
        if let Some(have) = floor
            && parts.header.position < have
        {
            return Err(Error::Stale { have, got: parts.header.position });
        }
        let ephemeral =
            PublicKey::from_sec1_bytes(parts.ephemeral_point).map_err(|_| Error::Malformed)?;
        let shared = viewer.agree(&ephemeral)?;
        let key = derive(&shared, parts.ephemeral_point, &self.viewer_point, context)?;
        let aad = build_aad(parts.header_bytes, context);
        let mut plaintext = Vec::with_capacity(parts.ciphertext_body.len());
        plaintext.extend_from_slice(parts.ciphertext_body);
        Aes256Gcm::new(&key.into())
            .decrypt_in_place_detached(
                &Nonce::from(parts.nonce),
                aad.as_slice(),
                &mut plaintext,
                &Tag::from(parts.tag),
            )
            .map_err(|_| Error::Unopened)?;
        Ok(Opened { position: parts.header.position, plaintext })
    }
}

/// Opens an envelope sealed to `viewer` by `source` for `stream`. Order of refusals: shape, source key id,
/// signature, then `floor` (a position older than it is [`Error::Stale`]; equal is accepted, a replay of
/// what the viewer already shows), then decryption.
pub fn open<V: Viewer + ?Sized>(
    viewer: &V,
    source: &PublicKey,
    stream: &str,
    floor: Option<Position>,
    envelope: &[u8],
) -> Result<Opened, Error> {
    let parts = split(envelope)?;
    let source_key_id = key_id(source);
    if parts.header.source_key_id != source_key_id {
        return Err(Error::WrongSource);
    }
    let viewer_public = viewer.public_key();
    let viewer_point = point(&viewer_public);
    let viewer_id = key_id_from_point(&viewer_point);
    let context = build_context_buf(&source_key_id, &viewer_id, stream)?;
    let signature = Signature::from_slice(parts.signature).map_err(|_| Error::BadSignature)?;
    VerifyingKey::from(source)
        .verify_digest(signature_digest(context.as_slice(), parts.body), &signature)
        .map_err(|_| Error::BadSignature)?;
    if let Some(have) = floor
        && parts.header.position < have
    {
        return Err(Error::Stale { have, got: parts.header.position });
    }
    let ephemeral =
        PublicKey::from_sec1_bytes(parts.ephemeral_point).map_err(|_| Error::Malformed)?;
    let shared = viewer.agree(&ephemeral)?;
    let key = derive(&shared, parts.ephemeral_point, &viewer_point, context.as_slice())?;
    let aad = build_aad(parts.header_bytes, context.as_slice());
    let mut plaintext = Vec::with_capacity(parts.ciphertext_body.len());
    plaintext.extend_from_slice(parts.ciphertext_body);
    Aes256Gcm::new(&key.into())
        .decrypt_in_place_detached(
            &Nonce::from(parts.nonce),
            aad.as_slice(),
            &mut plaintext,
            &Tag::from(parts.tag),
        )
        .map_err(|_| Error::Unopened)?;
    Ok(Opened { position: parts.header.position, plaintext })
}

/// The viewer's key agreement: a [`SecretKey`] in memory, or a key that never leaves its
/// hardware (the phone's Secure Enclave push key, through the app's FFI), which only agrees.
pub trait Viewer {
    fn public_key(&self) -> PublicKey;
    /// The ECDH shared secret's x coordinate with `peer`.
    fn agree(&self, peer: &PublicKey) -> Result<[u8; 32], Error>;
}

impl Viewer for SecretKey {
    fn public_key(&self) -> PublicKey {
        SecretKey::public_key(self)
    }

    fn agree(&self, peer: &PublicKey) -> Result<[u8; 32], Error> {
        let shared = p256::ecdh::diffie_hellman(self.to_nonzero_scalar(), peer.as_affine());
        Ok((*shared.raw_secret_bytes()).into())
    }
}

/// The newest position a viewer accepted for one stream and source: the rollback guard to persist.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Floor(Option<Position>);

impl Floor {
    /// A floor restored from storage.
    pub fn at(position: Position) -> Self {
        Self(Some(position))
    }

    pub fn position(&self) -> Option<Position> {
        self.0
    }

    /// [`open`] under this floor; on success the floor rises to the snapshot's position.
    pub fn open<V: Viewer + ?Sized>(
        &mut self,
        viewer: &V,
        source: &PublicKey,
        stream: &str,
        envelope: &[u8],
    ) -> Result<Opened, Error> {
        let opened = open(viewer, source, stream, self.0, envelope)?;
        self.advance(opened.position);
        Ok(opened)
    }

    #[inline]
    pub(crate) fn advance(&mut self, position: Position) {
        self.0 = Some(self.0.map_or(position, |have| have.max(position)));
    }
}

/// The AES key: HKDF over the ECDH x coordinate, salted with both points.
fn derive(
    shared: &[u8; 32],
    ephemeral_point: &[u8],
    viewer_point: &[u8; POINT_LEN],
    context: &[u8],
) -> Result<[u8; 32], Error> {
    let mut salt = [0u8; 2 * POINT_LEN];
    let (lo, hi) = salt.split_at_mut(POINT_LEN);
    if ephemeral_point.len() != POINT_LEN {
        return Err(Error::Malformed);
    }
    lo.copy_from_slice(ephemeral_point);
    hi.copy_from_slice(viewer_point);
    let mut key = [0u8; 32];
    Hkdf::<Sha256>::new(Some(&salt), shared)
        .expand(context, &mut key)
        .map_err(|_| Error::BadInput)?;
    Ok(key)
}

#[cfg(test)]
mod tests;
