//! cmux's signed envelope, around exact payload bytes so nothing is canonicalized twice:
//!
//! ```json
//! {"schema": 1, "payload": "<base64 payload JSON>", "signatures": [{"key_id": "…", "sig": "<base64>"}]}
//! ```
//!
//! `scripts/cmux-next/web-ota-pointer.py sign` writes it; [`open`] checks an ed25519 signature
//! by one of the caller's trusted keys over the payload bytes before any payload field is
//! read, and the ML-DSA-87 signature of that key's post-quantum partner when [`hybrid`] says the
//! file needs one (a partner marked required, or any key in the keyring whose files have carried
//! one before). Every kind of signed file (the web update pointer, the Cloud machine channel, the
//! Mac live update file, a store package's `STORE.sig`) opens here and then checks its own
//! payload `purpose`; each kind passes only its own keys, so a file signed with one kind's
//! key never opens as another kind.

pub mod config_ring;
pub mod hybrid;
pub mod linux_release;
#[cfg(feature = "patch-bundle")]
pub mod patch_bundle;
pub mod upgrade_ratchet;

use std::borrow::Cow;
use std::path::Path;

use aws_lc_rs::constant_time::verify_slices_are_equal;
use base64::Engine as _;
use ring::signature::{ED25519, UnparsedPublicKey};
use serde::Deserialize;
use sha2::{Digest as _, Sha256};

/// The envelope schema [`open`] reads.
pub const SCHEMA: u64 = 1;
/// The most signature entries an envelope may carry (bounds verification work).
pub const MAX_SIGNATURES: usize = 32;
/// The longest base64 signature string accepted (4627 bytes base64 is 6172 chars).
pub const MAX_SIG_B64_LEN: usize = 8192;
/// An ed25519 signature is 64 bytes.
pub const ED25519_SIG_LEN: usize = 64;

/// A trusted key: its id (the first 16 hex digits of the SHA-256 of the raw key) and the raw
/// 32-byte ed25519 public key.
pub type Key = (String, [u8; 32]);

#[derive(Deserialize)]
struct Envelope<'a> {
    schema: u64,
    #[serde(borrow)]
    payload: Cow<'a, str>,
    #[serde(borrow)]
    signatures: Vec<Signature<'a>>,
}

#[derive(Deserialize)]
struct Signature<'a> {
    #[serde(borrow)]
    key_id: Cow<'a, str>,
    /// `ml-dsa-87` on a post-quantum entry ([`hybrid::ALG`]); absent on an ed25519 one.
    #[serde(default, borrow)]
    alg: Option<Cow<'a, str>>,
    #[serde(borrow)]
    sig: Cow<'a, str>,
}

enum DecodedSig {
    Inline { buf: [u8; 72], len: u8 },
    Heap(Vec<u8>),
}

impl DecodedSig {
    fn decode(b64: &base64::engine::GeneralPurpose, text: &str) -> Self {
        if text.len() <= 88 {
            let mut buf = [0u8; 72];
            match b64.decode_slice(text, &mut buf) {
                Ok(n) if n <= buf.len() => {
                    return Self::Inline { buf, len: u8::try_from(n).unwrap_or(0) };
                }
                Err(base64::DecodeSliceError::DecodeError(_)) => {
                    return Self::Inline { buf: [0u8; 72], len: 0 };
                }
                Ok(_) | Err(base64::DecodeSliceError::OutputSliceTooSmall) => {}
            }
        }
        match b64.decode(text) {
            Ok(bytes) => Self::Heap(bytes),
            Err(_) => Self::Inline { buf: [0u8; 72], len: 0 },
        }
    }

    fn as_slice(&self) -> &[u8] {
        match self {
            Self::Inline { buf, len } => buf.get(..usize::from(*len)).unwrap_or(&[]),
            Self::Heap(bytes) => bytes,
        }
    }
}

#[inline]
const fn hex_nibble(n: u8) -> u8 {
    if n < 10 { b'0' + n } else { b'a' + (n - 10) }
}

/// Writes lowercase hex for `bytes` into `out` (which must have length `>= bytes.len() * 2`).
pub(crate) fn write_hex(bytes: &[u8], out: &mut [u8]) {
    for (&b, pair) in bytes.iter().zip(out.chunks_exact_mut(2)) {
        if let [hi, lo] = pair {
            *hi = hex_nibble(b >> 4);
            *lo = hex_nibble(b & 0x0f);
        }
    }
}

/// First 16 lowercase hex digits of SHA-256(`raw`) on the stack.
pub(crate) fn key_id_hex(raw: &[u8]) -> [u8; 16] {
    let digest = Sha256::digest(raw);
    let mut out = [0u8; 16];
    write_hex(digest.get(..8).unwrap_or(&[]), &mut out);
    out
}

pub(crate) enum DecodeKeyErr {
    BadBase64,
    WrongLen,
}

/// Decodes a canonical base64 32-byte ed25519 public key into a stack array without heap allocs.
pub(crate) fn decode_ed25519_key(b64_str: &str) -> Result<[u8; 32], DecodeKeyErr> {
    let b64 = base64::engine::general_purpose::STANDARD;
    if b64_str.len() <= 44 {
        let mut buf = [0u8; 36];
        match b64.decode_slice(b64_str, &mut buf) {
            Ok(32) => {
                let mut out = [0u8; 32];
                if let Some(src) = buf.get(..32) {
                    out.copy_from_slice(src);
                }
                return Ok(out);
            }
            Ok(_) => return Err(DecodeKeyErr::WrongLen),
            Err(base64::DecodeSliceError::DecodeError(_)) => return Err(DecodeKeyErr::BadBase64),
            Err(base64::DecodeSliceError::OutputSliceTooSmall) => {}
        }
    }
    let raw = b64.decode(b64_str).map_err(|_| DecodeKeyErr::BadBase64)?;
    raw.try_into().map_err(|_| DecodeKeyErr::WrongLen)
}

/// Constant-time equality over byte strings (key ids and digests).
pub fn ct_eq(left: &str, right: &str) -> bool {
    verify_slices_are_equal(left.as_bytes(), right.as_bytes()).is_ok()
}

/// Constant-time equality over raw byte slices (e.g. 32-byte digests).
pub fn ct_eq_bytes(left: &[u8], right: &[u8]) -> bool {
    verify_slices_are_equal(left, right).is_ok()
}

/// The exact payload bytes of the envelope `body` when a `keys` signature covers them; else
/// why not.
pub fn open(body: &[u8], keys: &[Key]) -> Result<Vec<u8>, String> {
    open_with_partners_and_ratchet(body, keys, &[], None)
}

/// [`open`], with the ML-DSA-87 partners of this call's keys file (`hybrid::parse_partners_json`)
/// beside the compiled [`hybrid::PARTNERS`]; they hold for this call only.
pub fn open_with_partners(
    body: &[u8],
    keys: &[Key],
    partners: &[hybrid::Partner],
) -> Result<Vec<u8>, String> {
    open_with_partners_and_ratchet(body, keys, partners, None)
}

/// [`open_with_partners`], using an isolated persistent ratchet file at `ratchet_path` when given
/// (else the process-wide ratchet configured via [`hybrid::persist_ratchet_at`]).
pub fn open_with_partners_and_ratchet(
    body: &[u8],
    keys: &[Key],
    partners: &[hybrid::Partner],
    ratchet_path: Option<&Path>,
) -> Result<Vec<u8>, String> {
    let envelope: Envelope<'_> =
        serde_json::from_slice(body).map_err(|_| "the channel file is not an envelope")?;
    if envelope.schema != SCHEMA {
        return Err(format!("unknown envelope schema {}", envelope.schema));
    }
    if envelope.signatures.len() > MAX_SIGNATURES {
        return Err(format!(
            "the envelope carries {} signatures, over {MAX_SIGNATURES}",
            envelope.signatures.len()
        ));
    }
    let b64 = base64::engine::general_purpose::STANDARD;
    let payload =
        b64.decode(envelope.payload.as_bytes()).map_err(|_| "the payload is not base64")?;
    let mut decoded: Vec<(&Signature<'_>, DecodedSig)> =
        Vec::with_capacity(envelope.signatures.len());
    for signature in &envelope.signatures {
        // MAX_SIGNATURES is 32, so scanning prior decoded entries avoids allocating a BTreeSet.
        if decoded.iter().any(|(prev, _)| prev.key_id.as_ref() == signature.key_id.as_ref()) {
            return Err(format!("duplicate signature entry for key {}", signature.key_id));
        }
        if signature.sig.len() > MAX_SIG_B64_LEN {
            return Err(format!("signature entry for key {} is oversized", signature.key_id));
        }
        // An entry whose signature is not canonical base64 keeps empty bytes: it never verifies
        // classically, and a matching post-quantum partner entry refuses the file immediately.
        decoded.push((signature, DecodedSig::decode(&b64, &signature.sig)));
    }
    let mut entries_buf = [hybrid::Entry { key_id: "", alg: None, sig: &[] }; MAX_SIGNATURES];
    let mut entries_len = 0usize;
    for (signature, sig) in &decoded {
        if let Some(slot) = entries_buf.get_mut(entries_len) {
            *slot = hybrid::Entry {
                key_id: &signature.key_id,
                alg: signature.alg.as_deref(),
                sig: sig.as_slice(),
            };
            entries_len += 1;
        }
    }
    let entries = entries_buf.get(..entries_len).unwrap_or(&[]);
    // Validate partner definitions and every present ML-DSA-87 signature for this keyring upfront:
    // a malformed partner or tampered ML-DSA-87 signature fails closed and never falls through to
    // another key.
    let domain = hybrid::prepare(keys, &payload, entries, partners)?;

    let mut verified_buf = [""; MAX_SIGNATURES];
    let mut verified_len = 0usize;
    for (signature, sig) in &decoded {
        let sig_bytes = sig.as_slice();
        if signature.alg.is_some() || sig_bytes.len() != ED25519_SIG_LEN {
            continue;
        }
        let Some((id, key)) = keys.iter().find(|(id, _)| ct_eq(id, &signature.key_id)) else {
            continue;
        };
        if UnparsedPublicKey::new(&ED25519, key).verify(&payload, sig_bytes).is_ok()
            && let Some(slot) = verified_buf.get_mut(verified_len)
        {
            *slot = id.as_str();
            verified_len += 1;
        }
    }
    if verified_len == 0 {
        return Err("no valid signature by a trusted key".to_owned());
    }
    let verified_classical = verified_buf.get(..verified_len).unwrap_or(&[]);
    hybrid::enforce(keys, verified_classical, &domain, ratchet_path)?;
    Ok(payload)
}

/// The id of the raw ed25519 public key `raw`: the first 16 hex digits of its SHA-256, as
/// web-ota-pointer.py names keys.
pub fn key_id(raw: &[u8; 32]) -> String {
    String::from_utf8(key_id_hex(raw).to_vec()).unwrap_or_default()
}

/// Strictly parses the trusted ed25519 keys of a keys file (`{"keys": [{"id": "…", "ed25519": "<base64 raw key>"}]}`).
/// Fails closed on malformed JSON, missing `keys` array, non-canonical base64, wrong key length,
/// or digest-mismatched key ids.
pub fn parse_keys_json(json: &str) -> Result<Vec<Key>, String> {
    #[derive(Deserialize)]
    struct File<'a> {
        #[serde(borrow)]
        keys: Vec<Entry<'a>>,
    }
    #[derive(Deserialize)]
    struct Entry<'a> {
        id: String,
        #[serde(borrow)]
        ed25519: Cow<'a, str>,
    }
    let file: File<'_> =
        serde_json::from_str(json).map_err(|_| "keys file is not valid JSON".to_owned())?;
    let mut out = Vec::with_capacity(file.keys.len());
    for entry in file.keys {
        let raw = decode_ed25519_key(&entry.ed25519).map_err(|err| match err {
            DecodeKeyErr::BadBase64 => {
                format!("ed25519 key {} is not canonical base64", entry.id)
            }
            DecodeKeyErr::WrongLen => format!("ed25519 key {} is not 32 bytes", entry.id),
        })?;
        if !ct_eq_bytes(&key_id_hex(&raw), entry.id.as_bytes()) {
            return Err(format!("ed25519 key {} does not match its public key digest", entry.id));
        }
        out.push((entry.id, raw));
    }
    Ok(out)
}

/// The keys of a keys file (`{"keys": [{"id": "…", "ed25519": "<base64 raw key>"}]}`, the
/// format web-ota-pointer.py `--keys` reads). An entry that is not a 32-byte key or whose id
/// is not its [`key_id`] is left out, so no key is trusted under another key's id.
pub fn keys_from_json(json: &str) -> Vec<Key> {
    #[derive(Deserialize)]
    struct File<'a> {
        #[serde(default, borrow)]
        keys: Vec<Entry<'a>>,
    }
    #[derive(Deserialize)]
    struct Entry<'a> {
        id: String,
        #[serde(borrow)]
        ed25519: Cow<'a, str>,
    }
    let Ok(file) = serde_json::from_str::<File<'_>>(json) else { return Vec::new() };
    file.keys
        .into_iter()
        .filter_map(|entry| {
            let raw = decode_ed25519_key(&entry.ed25519).ok()?;
            ct_eq_bytes(&key_id_hex(&raw), entry.id.as_bytes()).then_some((entry.id, raw))
        })
        .collect()
}
