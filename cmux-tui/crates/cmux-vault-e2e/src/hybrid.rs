//! MLKEM1024-P384, the hybrid post-quantum KEM of draft-ietf-hpke-pq (HPKE KEM id 0x0051), as an [`hpke::Kem`].
//!
//! The construction is the draft's, the same as Go's `crypto/hpke` (`pq.go`):
//!
//! - private key: a 32-byte seed. SHAKE256(seed) gives the ML-KEM-1024 seed `d || z` (64 bytes), then 48-byte
//!   P-384 scalar candidates until one is in `[1, n-1]`.
//! - public key: the ML-KEM-1024 encapsulation key (1568 bytes), then the P-384 point, uncompressed (97 bytes).
//! - encap: one ML-KEM-1024 encapsulation and one ephemeral P-384 ECDH. `enc` is the ML-KEM ciphertext (1568) and
//!   the ephemeral point (97); the shared secret is SHA3-256(ssPQ || ssT || ctT || ekT || "MLKEM1024-P384").
//!
//! The shared secret stays secret while either ML-KEM-1024 (FIPS 203) or P-384 ECDH holds, so a recording made today
//! does not open once a quantum computer breaks elliptic curves. ML-KEM is libcrux-ml-kem (formally verified), P-384
//! is RustCrypto `p384`, SHA-3 and SHAKE are RustCrypto `sha3`: this file only composes them, and `hybrid_tests.rs`
//! checks it against the draft's published test vector (`hybrid_kem_matches_the_draft_test_vector`).
//!
//! Secrets are wiped on a best-effort basis: the buffers this file owns are `Zeroizing`, but copies made by value
//! (moves, the libcrux key's own type, the hash states) can stay in memory until it is reused.

use hpke::generic_array::typenum::{Sum, U32, U641, U1024};
use hpke::kem::SharedSecret;
use hpke::rand_core::{CryptoRng, RngCore};
use hpke::{Deserializable, HpkeError, Kem, Serializable};
use libcrux_ml_kem::mlkem1024;
use p384::elliptic_curve::sec1::ToEncodedPoint as _;
use sha3::digest::{ExtendableOutput as _, Update as _, XofReader as _};
use sha3::{Digest as _, Sha3_256, Shake256};
use zeroize::Zeroizing;

/// HPKE KEM id of MLKEM1024-P384.
pub const KEM_ID: u16 = 0x0051;
const LABEL: &[u8] = b"MLKEM1024-P384";
const PQ_PUBLIC: usize = 1568;
const PQ_PRIVATE: usize = 3168;
const PQ_CIPHERTEXT: usize = 1568;
const T_POINT: usize = 97;
const T_SCALAR: usize = 48;
/// The public key's size: 1568 + 97.
pub const PUBLIC_SIZE: usize = PQ_PUBLIC + T_POINT;
/// `enc`'s size: 1568 + 97.
pub const ENC_SIZE: usize = PQ_CIPHERTEXT + T_POINT;
/// The private key's (seed's) size.
pub const SEED_SIZE: usize = 32;
/// Ephemeral scalar draws in one encap before it gives up (each draw fails with a chance of about 2^-190).
const ENCAP_DRAWS: usize = 4;
/// The most random bytes one encap reads: the scalar draws and the ML-KEM randomness.
pub const ENCAP_RANDOM_MAX: usize = ENCAP_DRAWS * T_SCALAR + 32;

type U1665 = Sum<U1024, U641>;

/// The KEM, for `hpke`'s generic functions.
pub struct MlKem1024P384;

/// A key pair from its 32-byte seed. The seed is what is stored; the expanded keys are made from it.
#[derive(Clone)]
pub struct PrivateKey {
    seed: Zeroizing<[u8; SEED_SIZE]>,
    pq: Box<mlkem1024::MlKem1024PrivateKey>,
    t: p384::SecretKey,
    public: PublicKey,
}

impl Drop for PrivateKey {
    fn drop(&mut self) {
        // libcrux's key gives no mutable access: move its bytes out (leaving zeros) into a buffer that wipes itself.
        // `seed` and `t` wipe themselves.
        let _wiped = Zeroizing::new(<[u8; PQ_PRIVATE]>::from(std::mem::take(&mut *self.pq)));
    }
}

impl PartialEq for PrivateKey {
    fn eq(&self, other: &Self) -> bool {
        // Equal seeds are equal keys; compared in constant time.
        self.seed.iter().zip(other.seed.iter()).fold(0_u8, |acc, (a, b)| acc | (a ^ b)) == 0
    }
}

impl Eq for PrivateKey {}

/// The ML-KEM encapsulation key and the P-384 point, both checked when read.
#[derive(Clone, PartialEq, Eq)]
pub struct PublicKey {
    pq: Box<[u8; PQ_PUBLIC]>,
    t: [u8; T_POINT],
}

impl std::fmt::Debug for PublicKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("MlKem1024P384PublicKey(..)")
    }
}

/// `enc`: the ML-KEM ciphertext and the ephemeral P-384 point.
#[derive(Clone)]
pub struct EncappedKey {
    pq: Box<[u8; PQ_CIPHERTEXT]>,
    t: [u8; T_POINT],
}

/// The scalar of a 48-byte candidate when it is in `[1, n-1]` (the values Go's `ecdh.P384().NewPrivateKey` takes).
fn p384_scalar(candidate: &[u8; T_SCALAR]) -> Option<p384::SecretKey> {
    p384::SecretKey::from_bytes(p384::FieldBytes::from_slice(candidate)).ok()
}

/// An uncompressed P-384 point on the curve.
fn p384_point(bytes: &[u8; T_POINT]) -> Result<p384::PublicKey, HpkeError> {
    if bytes.first() != Some(&0x04) {
        return Err(HpkeError::ValidationError);
    }
    p384::PublicKey::from_sec1_bytes(bytes).map_err(|_| HpkeError::ValidationError)
}

/// `0x04 || x || y`. A point is always that size; all zeros (refused by [`p384_point`]) otherwise.
fn uncompressed(public: &p384::PublicKey) -> [u8; T_POINT] {
    <[u8; T_POINT]>::try_from(public.to_encoded_point(false).as_bytes()).unwrap_or([0; T_POINT])
}

fn ecdh(private: &p384::SecretKey, public: &p384::PublicKey) -> Zeroizing<[u8; T_SCALAR]> {
    let shared = p384::ecdh::diffie_hellman(private.to_nonzero_scalar(), public.as_affine());
    let mut out = Zeroizing::new([0_u8; T_SCALAR]);
    out.copy_from_slice(shared.raw_secret_bytes());
    out
}

fn shared_secret(
    ss_pq: &[u8],
    ss_t: &[u8],
    ct_t: &[u8; T_POINT],
    ek_t: &[u8; T_POINT],
) -> SharedSecret<MlKem1024P384> {
    let mut hash = Sha3_256::new();
    for part in [ss_pq, ss_t, ct_t.as_slice(), ek_t.as_slice(), LABEL] {
        sha3::Digest::update(&mut hash, part);
    }
    let mut out = SharedSecret::<MlKem1024P384>::default();
    out.0.copy_from_slice(&hash.finalize());
    out
}

impl PrivateKey {
    /// Expands a 32-byte seed (the draft's `DeriveKeyPair` output, or 32 random bytes).
    pub fn from_seed(seed: &[u8; SEED_SIZE]) -> Self {
        let mut shake = Shake256::default();
        shake.update(seed);
        let mut reader = shake.finalize_xof();
        let mut pq_seed = Zeroizing::new([0_u8; 64]);
        reader.read(pq_seed.as_mut_slice());
        let (pq_private, pq_public) = mlkem1024::generate_key_pair(*pq_seed).into_parts();
        // The SHAKE stream does not end, so this finds a scalar (a second read has a chance of about 2^-190).
        let t = loop {
            let mut candidate = Zeroizing::new([0_u8; T_SCALAR]);
            reader.read(candidate.as_mut_slice());
            if let Some(t) = p384_scalar(&candidate) {
                break t;
            }
        };
        let public =
            PublicKey { pq: Box::new(*pq_public.as_slice()), t: uncompressed(&t.public_key()) };
        Self { seed: Zeroizing::new(*seed), pq: Box::new(pq_private), t, public }
    }

    pub fn seed(&self) -> &[u8; SEED_SIZE] {
        &self.seed
    }

    pub fn public(&self) -> &PublicKey {
        &self.public
    }
}

impl Serializable for PrivateKey {
    type OutputSize = U32;

    fn write_exact(&self, buf: &mut [u8]) {
        buf.copy_from_slice(self.seed.as_slice());
    }
}

impl Deserializable for PrivateKey {
    fn from_bytes(encoded: &[u8]) -> Result<Self, HpkeError> {
        let seed = Zeroizing::new(
            <[u8; SEED_SIZE]>::try_from(encoded)
                .map_err(|_| HpkeError::IncorrectInputLength(SEED_SIZE, encoded.len()))?,
        );
        Ok(Self::from_seed(&seed))
    }
}

/// Writes two parts into `buf`, whose length `hpke` makes their sum.
fn write_two(buf: &mut [u8], first: &[u8], second: &[u8]) {
    if let Some((a, b)) = buf.split_at_mut_checked(first.len()) {
        a.copy_from_slice(first);
        b.copy_from_slice(second);
    }
}

/// Reads exactly `N` bytes, then `T_POINT` bytes.
fn read_two<const N: usize>(encoded: &[u8]) -> Result<(Box<[u8; N]>, [u8; T_POINT]), HpkeError> {
    let wrong = || HpkeError::IncorrectInputLength(N.saturating_add(T_POINT), encoded.len());
    let (first, rest) = encoded.split_first_chunk::<N>().ok_or_else(wrong)?;
    let second = <[u8; T_POINT]>::try_from(rest).map_err(|_| wrong())?;
    Ok((Box::new(*first), second))
}

impl Serializable for PublicKey {
    type OutputSize = U1665;

    fn write_exact(&self, buf: &mut [u8]) {
        write_two(buf, self.pq.as_slice(), &self.t);
    }
}

impl Deserializable for PublicKey {
    fn from_bytes(encoded: &[u8]) -> Result<Self, HpkeError> {
        let (pq, t) = read_two::<PQ_PUBLIC>(encoded)?;
        // FIPS 203's encapsulation key check (each coefficient below q), and the point on the curve.
        if !mlkem1024::validate_public_key(&mlkem1024::MlKem1024PublicKey::from(&*pq)) {
            return Err(HpkeError::ValidationError);
        }
        p384_point(&t)?;
        Ok(Self { pq, t })
    }
}

impl Serializable for EncappedKey {
    type OutputSize = U1665;

    fn write_exact(&self, buf: &mut [u8]) {
        write_two(buf, self.pq.as_slice(), &self.t);
    }
}

impl Deserializable for EncappedKey {
    fn from_bytes(encoded: &[u8]) -> Result<Self, HpkeError> {
        let (pq, t) = read_two::<PQ_CIPHERTEXT>(encoded)?;
        Ok(Self { pq, t })
    }
}

impl Kem for MlKem1024P384 {
    type PublicKey = PublicKey;
    type PrivateKey = PrivateKey;
    type EncappedKey = EncappedKey;
    type NSecret = U32;
    const KEM_ID: u16 = KEM_ID;

    fn sk_to_pk(sk: &PrivateKey) -> PublicKey {
        sk.public.clone()
    }

    /// The draft's `DeriveKeyPair`: seed = SHAKE256 LabeledDerive(ikm, "DeriveKeyPair", "", 32) under the suite id
    /// "KEM" || 0x0051, then [`PrivateKey::from_seed`].
    fn derive_keypair(ikm: &[u8]) -> (PrivateKey, PublicKey) {
        let mut shake = Shake256::default();
        for part in [ikm, b"HPKE-v1", b"KEM", &KEM_ID.to_be_bytes()] {
            shake.update(part);
        }
        // I2OSP(len("DeriveKeyPair"), 2) || "DeriveKeyPair" || I2OSP(32, 2) || "" (no context).
        shake.update(&[0, 13]);
        shake.update(b"DeriveKeyPair");
        shake.update(&[0, 32]);
        let mut seed = Zeroizing::new([0_u8; SEED_SIZE]);
        shake.finalize_xof().read(seed.as_mut_slice());
        let private = PrivateKey::from_seed(&seed);
        let public = private.public.clone();
        (private, public)
    }

    fn decap(
        sk_recip: &PrivateKey,
        pk_sender_id: Option<&PublicKey>,
        encapped_key: &EncappedKey,
    ) -> Result<SharedSecret<Self>, HpkeError> {
        // Base mode only: the hybrid has no authenticated mode.
        if pk_sender_id.is_some() {
            return Err(HpkeError::DecapError);
        }
        let ciphertext = mlkem1024::MlKem1024Ciphertext::from(&*encapped_key.pq);
        let ss_pq = Zeroizing::new(mlkem1024::decapsulate(&sk_recip.pq, &ciphertext));
        let ephemeral = p384_point(&encapped_key.t).map_err(|_| HpkeError::DecapError)?;
        let ss_t = ecdh(&sk_recip.t, &ephemeral);
        Ok(shared_secret(ss_pq.as_slice(), ss_t.as_slice(), &encapped_key.t, &sk_recip.public.t))
    }

    fn encap<R: CryptoRng + RngCore>(
        pk_recip: &PublicKey,
        sender_id_keypair: Option<(&PrivateKey, &PublicKey)>,
        csprng: &mut R,
    ) -> Result<(SharedSecret<Self>, EncappedKey), HpkeError> {
        if sender_id_keypair.is_some() {
            return Err(HpkeError::EncapError);
        }
        let recipient_t = p384_point(&pk_recip.t).map_err(|_| HpkeError::EncapError)?;
        // The draft's derandomized order (Go's test hooks): the 32 bytes of ML-KEM randomness, then the scalar
        // candidates; the draft's vector checks it byte for byte.
        let mut randomness = Zeroizing::new([0_u8; 32]);
        csprng.fill_bytes(randomness.as_mut_slice());
        let mut ephemeral = None;
        for _ in 0..ENCAP_DRAWS {
            let mut candidate = Zeroizing::new([0_u8; T_SCALAR]);
            csprng.fill_bytes(candidate.as_mut_slice());
            ephemeral = p384_scalar(&candidate);
            if ephemeral.is_some() {
                break;
            }
        }
        let ephemeral = ephemeral.ok_or(HpkeError::EncapError)?;
        let ss_t = ecdh(&ephemeral, &recipient_t);
        let ct_t = uncompressed(&ephemeral.public_key());
        let recipient_pq = mlkem1024::MlKem1024PublicKey::from(&*pk_recip.pq);
        let (ct_pq, ss_pq) = mlkem1024::encapsulate(&recipient_pq, *randomness);
        let ss_pq = Zeroizing::new(ss_pq);
        let shared = shared_secret(ss_pq.as_slice(), ss_t.as_slice(), &ct_t, &pk_recip.t);
        Ok((shared, EncappedKey { pq: Box::new(*ct_pq.as_slice()), t: ct_t }))
    }
}
