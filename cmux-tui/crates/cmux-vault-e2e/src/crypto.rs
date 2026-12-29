//! vault-v1's crypto (cmuxterm-hq docs/design/e2e-vault.md, "Wire").
//!
//! - An item is XChaCha20-Poly1305 under the vault key, its AAD naming the vault, item id, name, scope, revision
//!   and epoch, so a ciphertext the server moves anywhere else does not open.
//! - A wrap is the vault key HPKE-sealed to one device's X25519 key; a delivery is one value HPKE-sealed to a
//!   machine daemon's Noise static key. HPKE is RFC 9180 base mode, DHKEM(X25519, HKDF-SHA256), HKDF-SHA256,
//!   ChaCha20Poly1305: the `secrets-v1` suite (cmux-remote `secrets/seal.rs`), with its own `info` labels.
//!
//! No error here carries a value or key byte.

use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use hpke::aead::ChaCha20Poly1305;
use hpke::kdf::HkdfSha256;
use hpke::kem::X25519HkdfSha256;
use hpke::{Deserializable, Kem as _, OpModeR, OpModeS, Serializable};
use sha2::{Digest as _, Sha256};
use zeroize::Zeroizing;

type Kem = X25519HkdfSha256;

const ITEM_LABEL: &[u8] = b"cmux vault-v1 item";
const WRAP_LABEL: &[u8] = b"cmux vault-v1 wrap";
const DELIVER_LABEL: &[u8] = b"cmux vault-v1 deliver";
const CODE_LABEL: &[u8] = b"cmux vault-v1 code";
const ID_LABEL: &[u8] = b"cmux vault-v1 id";

/// Why a seal or open failed. Never a value.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CryptoError {
    /// The system random source failed.
    Random,
    /// A key is not 32 bytes, or not a usable X25519 key.
    BadKey,
    /// A wrong key, a moved ciphertext or a changed byte.
    OpenFailed,
    /// The AEAD refused to seal.
    SealFailed,
}

impl CryptoError {
    pub fn code(self) -> &'static str {
        match self {
            Self::Random => "vault.random",
            Self::BadKey => "vault.bad_key",
            Self::OpenFailed => "vault.open_failed",
            Self::SealFailed => "vault.seal_failed",
        }
    }
}

impl std::fmt::Display for CryptoError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.code())
    }
}

impl std::error::Error for CryptoError {}

/// Stack-backed byte buffer for AAD and HPKE info (spills to heap only if > 256 bytes).
#[allow(clippy::large_enum_variant, reason = "short-lived stack-backed AAD/info buffer")]
enum SmallBuf {
    Stack { buf: [u8; 256], len: usize },
    Heap(Vec<u8>),
}

impl SmallBuf {
    fn with_capacity(total_len: usize) -> Self {
        if total_len <= 256 {
            Self::Stack { buf: [0_u8; 256], len: 0 }
        } else {
            Self::Heap(Vec::with_capacity(total_len))
        }
    }

    #[inline]
    fn extend_from_slice(&mut self, slice: &[u8]) {
        match self {
            Self::Stack { buf, len } => {
                let next_len = len.saturating_add(slice.len());
                if let Some(dst) = buf.get_mut(*len..next_len) {
                    dst.copy_from_slice(slice);
                    *len = next_len;
                } else {
                    let mut heap = Vec::with_capacity(next_len);
                    heap.extend_from_slice(buf.get(..*len).unwrap_or_default());
                    heap.extend_from_slice(slice);
                    *self = Self::Heap(heap);
                }
            }
            Self::Heap(v) => v.extend_from_slice(slice),
        }
    }

    #[inline]
    fn push_lp(&mut self, field: &[u8]) {
        let length = u16::try_from(field.len()).unwrap_or(u16::MAX);
        self.extend_from_slice(&length.to_be_bytes());
        self.extend_from_slice(field.get(..usize::from(length)).unwrap_or_default());
    }

    #[inline]
    fn as_slice(&self) -> &[u8] {
        match self {
            Self::Stack { buf, len } => buf.get(..*len).unwrap_or_default(),
            Self::Heap(v) => v.as_slice(),
        }
    }
}

#[inline]
fn lp_wire_len(field: &[u8]) -> usize {
    let clamped = usize::from(u16::try_from(field.len()).unwrap_or(u16::MAX));
    clamped.saturating_add(2)
}

fn random<const N: usize>() -> Result<Zeroizing<[u8; N]>, CryptoError> {
    let mut bytes = Zeroizing::new([0_u8; N]);
    getrandom::fill(bytes.as_mut_slice()).map_err(|_| CryptoError::Random)?;
    Ok(bytes)
}

/// A vault key: 32 random bytes, wiped when dropped. No `Debug` of its bytes.
#[derive(Clone)]
pub struct VaultKey(Zeroizing<[u8; 32]>);

impl std::fmt::Debug for VaultKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("VaultKey(..)")
    }
}

impl VaultKey {
    pub fn generate() -> Result<Self, CryptoError> {
        random::<32>().map(Self)
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self, CryptoError> {
        let array: [u8; 32] = bytes.try_into().map_err(|_| CryptoError::BadKey)?;
        Ok(Self(Zeroizing::new(array)))
    }

    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }
}

/// A device's X25519 key pair; the private half is wiped when dropped.
pub struct DeviceKey {
    private: Zeroizing<[u8; 32]>,
    public: [u8; 32],
}

impl std::fmt::Debug for DeviceKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "DeviceKey(code {})", safety_code(&self.public))
    }
}

impl DeviceKey {
    pub fn generate() -> Result<Self, CryptoError> {
        let seed = random::<32>()?;
        let (private, public) = Kem::derive_keypair(seed.as_slice());
        Self::from_parts(&private.to_bytes(), &public.to_bytes())
    }

    /// From a stored private key.
    pub fn from_private(private: &[u8]) -> Result<Self, CryptoError> {
        let key =
            <Kem as hpke::Kem>::PrivateKey::from_bytes(private).map_err(|_| CryptoError::BadKey)?;
        let public = Kem::sk_to_pk(&key).to_bytes();
        Self::from_parts(private, &public)
    }

    fn from_parts(private: &[u8], public: &[u8]) -> Result<Self, CryptoError> {
        let private: [u8; 32] = private.try_into().map_err(|_| CryptoError::BadKey)?;
        let public: [u8; 32] = public.try_into().map_err(|_| CryptoError::BadKey)?;
        Ok(Self { private: Zeroizing::new(private), public })
    }

    pub fn private_bytes(&self) -> &[u8; 32] {
        &self.private
    }

    pub fn public_bytes(&self) -> &[u8; 32] {
        &self.public
    }
}

/// An HPKE-sealed message: the encapsulated key and the ciphertext.
#[derive(Clone, PartialEq, Eq)]
pub struct Sealed {
    pub enc: Vec<u8>,
    pub ct: Vec<u8>,
}

impl std::fmt::Debug for Sealed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Sealed({} bytes)", self.ct.len())
    }
}

/// System random bytes read up front for one HPKE seal (`hpke` takes a `rand_core` RNG, which cannot fail).
struct Prefilled {
    bytes: Zeroizing<[u8; 64]>,
    used: usize,
    short: bool,
}

impl rand_core::RngCore for Prefilled {
    fn next_u32(&mut self) -> u32 {
        let mut bytes = [0_u8; 4];
        self.fill_bytes(&mut bytes);
        u32::from_le_bytes(bytes)
    }

    fn next_u64(&mut self) -> u64 {
        let mut bytes = [0_u8; 8];
        self.fill_bytes(&mut bytes);
        u64::from_le_bytes(bytes)
    }

    fn fill_bytes(&mut self, destination: &mut [u8]) {
        let end = self.used.saturating_add(destination.len());
        match self.bytes.get(self.used..end) {
            Some(source) => {
                destination.copy_from_slice(source);
                self.used = end;
            }
            None => {
                destination.fill(0);
                self.short = true;
            }
        }
    }
}

impl rand_core::CryptoRng for Prefilled {}

fn hpke_seal(recipient: &[u8], info: &[u8], plaintext: &[u8]) -> Result<Sealed, CryptoError> {
    let recipient =
        <Kem as hpke::Kem>::PublicKey::from_bytes(recipient).map_err(|_| CryptoError::BadKey)?;
    let mut rng = Prefilled { bytes: random::<64>()?, used: 0, short: false };
    let (enc, ct) = hpke::single_shot_seal::<ChaCha20Poly1305, HkdfSha256, Kem, _>(
        &OpModeS::Base,
        &recipient,
        info,
        plaintext,
        &[],
        &mut rng,
    )
    .map_err(|_| CryptoError::SealFailed)?;
    if rng.short {
        return Err(CryptoError::Random);
    }
    Ok(Sealed { enc: enc.to_bytes().to_vec(), ct })
}

fn hpke_open(
    private: &[u8; 32],
    info: &[u8],
    sealed: &Sealed,
) -> Result<Zeroizing<Vec<u8>>, CryptoError> {
    let enc = <Kem as hpke::Kem>::EncappedKey::from_bytes(&sealed.enc)
        .map_err(|_| CryptoError::OpenFailed)?;
    let private =
        <Kem as hpke::Kem>::PrivateKey::from_bytes(private).map_err(|_| CryptoError::BadKey)?;
    hpke::single_shot_open::<ChaCha20Poly1305, HkdfSha256, Kem>(
        &OpModeR::Base,
        &private,
        &enc,
        info,
        &sealed.ct,
        &[],
    )
    .map(Zeroizing::new)
    .map_err(|_| CryptoError::OpenFailed)
}

/// Where an item belongs: what its AAD binds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ItemPlace<'a> {
    pub vault: &'a str,
    pub item_id: &'a str,
    pub name: &'a str,
    pub scope: &'a str,
    pub revision: u64,
    pub epoch: u64,
}

impl ItemPlace<'_> {
    fn aad(&self) -> SmallBuf {
        let total = ITEM_LABEL
            .len()
            .saturating_add(lp_wire_len(self.vault.as_bytes()))
            .saturating_add(lp_wire_len(self.item_id.as_bytes()))
            .saturating_add(lp_wire_len(self.name.as_bytes()))
            .saturating_add(lp_wire_len(self.scope.as_bytes()))
            .saturating_add(16);
        let mut out = SmallBuf::with_capacity(total);
        out.extend_from_slice(ITEM_LABEL);
        for field in [self.vault, self.item_id, self.name, self.scope] {
            out.push_lp(field.as_bytes());
        }
        out.extend_from_slice(&self.revision.to_be_bytes());
        out.extend_from_slice(&self.epoch.to_be_bytes());
        out
    }
}

/// A sealed item: its 24-byte nonce and ciphertext.
#[derive(Clone, PartialEq, Eq)]
pub struct SealedItem {
    pub nonce: [u8; 24],
    pub ciphertext: Vec<u8>,
}

impl std::fmt::Debug for SealedItem {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "SealedItem({} bytes)", self.ciphertext.len())
    }
}

pub fn seal_item(
    key: &VaultKey,
    place: &ItemPlace<'_>,
    value: &[u8],
) -> Result<SealedItem, CryptoError> {
    let nonce = random::<24>()?;
    let cipher =
        XChaCha20Poly1305::new_from_slice(key.as_bytes()).map_err(|_| CryptoError::BadKey)?;
    let aad = place.aad();
    let ciphertext = cipher
        .encrypt(XNonce::from_slice(nonce.as_slice()), Payload { msg: value, aad: aad.as_slice() })
        .map_err(|_| CryptoError::SealFailed)?;
    Ok(SealedItem { nonce: *nonce, ciphertext })
}

pub fn open_item(
    key: &VaultKey,
    place: &ItemPlace<'_>,
    item: &SealedItem,
) -> Result<Zeroizing<Vec<u8>>, CryptoError> {
    let cipher =
        XChaCha20Poly1305::new_from_slice(key.as_bytes()).map_err(|_| CryptoError::BadKey)?;
    let aad = place.aad();
    cipher
        .decrypt(
            XNonce::from_slice(&item.nonce),
            Payload { msg: &item.ciphertext, aad: aad.as_slice() },
        )
        .map(Zeroizing::new)
        .map_err(|_| CryptoError::OpenFailed)
}

fn wrap_info(vault: &str, device_id: &str, epoch: u64) -> SmallBuf {
    let total = WRAP_LABEL
        .len()
        .saturating_add(lp_wire_len(vault.as_bytes()))
        .saturating_add(lp_wire_len(device_id.as_bytes()))
        .saturating_add(8);
    let mut out = SmallBuf::with_capacity(total);
    out.extend_from_slice(WRAP_LABEL);
    out.push_lp(vault.as_bytes());
    out.push_lp(device_id.as_bytes());
    out.extend_from_slice(&epoch.to_be_bytes());
    out
}

/// The vault key sealed to `device_public` for `device_id` at `epoch`.
pub fn wrap_key(
    key: &VaultKey,
    vault: &str,
    device_id: &str,
    device_public: &[u8],
    epoch: u64,
) -> Result<Sealed, CryptoError> {
    let info = wrap_info(vault, device_id, epoch);
    hpke_seal(device_public, info.as_slice(), key.as_bytes())
}

pub fn unwrap_key(
    device: &DeviceKey,
    vault: &str,
    device_id: &str,
    epoch: u64,
    wrap: &Sealed,
) -> Result<VaultKey, CryptoError> {
    let info = wrap_info(vault, device_id, epoch);
    let bytes = hpke_open(device.private_bytes(), info.as_slice(), wrap)?;
    VaultKey::from_bytes(&bytes)
}

fn deliver_info(machine_id: &str, name: &str, revision: u64) -> SmallBuf {
    let total = DELIVER_LABEL
        .len()
        .saturating_add(lp_wire_len(machine_id.as_bytes()))
        .saturating_add(lp_wire_len(name.as_bytes()))
        .saturating_add(8);
    let mut out = SmallBuf::with_capacity(total);
    out.extend_from_slice(DELIVER_LABEL);
    out.push_lp(machine_id.as_bytes());
    out.push_lp(name.as_bytes());
    out.extend_from_slice(&revision.to_be_bytes());
    out
}

/// One value sealed to a machine's daemon key, for that machine, name and revision.
pub fn seal_delivery(
    machine_key: &[u8],
    machine_id: &str,
    name: &str,
    revision: u64,
    value: &[u8],
) -> Result<Sealed, CryptoError> {
    let info = deliver_info(machine_id, name, revision);
    hpke_seal(machine_key, info.as_slice(), value)
}

/// The machine's side: open one delivered value with the daemon's private key.
pub fn open_delivery(
    daemon_private: &[u8; 32],
    machine_id: &str,
    name: &str,
    revision: u64,
    sealed: &Sealed,
) -> Result<Zeroizing<Vec<u8>>, CryptoError> {
    let info = deliver_info(machine_id, name, revision);
    hpke_open(daemon_private, info.as_slice(), sealed)
}

/// The 8 digits both devices show before an approve: the first 40 bits of SHA-256 over the label and the new
/// device's public key, as `1234 5678`.
const DEC_PAIRS: &str = "00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899";

#[inline]
fn push_two_digits(out: &mut String, pair: usize) {
    let start = pair.saturating_mul(2);
    out.push_str(DEC_PAIRS.get(start..start.saturating_add(2)).unwrap_or("00"));
}

pub fn safety_code(public_key: &[u8]) -> String {
    let mut hash = Sha256::new();
    hash.update(CODE_LABEL);
    hash.update(public_key);
    let digest = hash.finalize();
    let mut n: u64 = 0;
    for byte in digest.iter().take(5) {
        n = (n << 8) | u64::from(*byte);
    }
    let digits = usize::try_from(n % 100_000_000).unwrap_or(0);
    let hi = digits.checked_div(10_000).unwrap_or(0);
    let lo = digits.checked_rem(10_000).unwrap_or(0);
    let mut out = String::with_capacity(9);
    push_two_digits(&mut out, hi.checked_div(100).unwrap_or(0));
    push_two_digits(&mut out, hi.checked_rem(100).unwrap_or(0));
    out.push(' ');
    push_two_digits(&mut out, lo.checked_div(100).unwrap_or(0));
    push_two_digits(&mut out, lo.checked_rem(100).unwrap_or(0));
    out
}

/// Whether `typed` is `code` with its spaces and dashes left out or in.
pub fn same_code(code: &str, typed: &str) -> bool {
    let mut code_digits = code.bytes().filter(u8::is_ascii_digit);
    let mut typed_digits = typed.bytes().filter(u8::is_ascii_digit);
    for _ in 0..8 {
        match (code_digits.next(), typed_digits.next()) {
            (Some(a), Some(b)) if a == b => {}
            _ => return false,
        }
    }
    code_digits.next().is_none() && typed_digits.next().is_none()
}

/// The item id of a name in a scope: the same on every device, so two devices that keep one name never make two
/// items. 22 base64url characters (128 bits of SHA-256).
pub fn item_id(vault: &str, name: &str, scope: &str) -> String {
    let mut hash = Sha256::new();
    hash.update(ID_LABEL);
    for field in [vault, name, scope] {
        let bytes = field.as_bytes();
        let length = u16::try_from(bytes.len()).unwrap_or(u16::MAX);
        hash.update(length.to_be_bytes());
        hash.update(bytes.get(..usize::from(length)).unwrap_or_default());
    }
    let digest = hash.finalize();
    let mut encoded = [0_u8; 22];
    let n = URL_SAFE_NO_PAD
        .encode_slice(digest.get(..16).unwrap_or_default(), &mut encoded)
        .unwrap_or(0);
    std::str::from_utf8(encoded.get(..n).unwrap_or_default()).unwrap_or_default().to_owned()
}
