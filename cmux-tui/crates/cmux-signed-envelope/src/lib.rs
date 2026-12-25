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

use std::collections::BTreeSet;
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
struct Envelope {
    schema: u64,
    payload: String,
    signatures: Vec<Signature>,
}

#[derive(Deserialize)]
struct Signature {
    key_id: String,
    /// `ml-dsa-87` on a post-quantum entry ([`hybrid::ALG`]); absent on an ed25519 one.
    #[serde(default)]
    alg: Option<String>,
    sig: String,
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
    let envelope: Envelope =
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
    let payload = b64.decode(&envelope.payload).map_err(|_| "the payload is not base64")?;
    let mut seen_ids = BTreeSet::new();
    let mut decoded: Vec<(&Signature, Vec<u8>)> = Vec::with_capacity(envelope.signatures.len());
    for signature in &envelope.signatures {
        if !seen_ids.insert(signature.key_id.as_str()) {
            return Err(format!("duplicate signature entry for key {}", signature.key_id));
        }
        if signature.sig.len() > MAX_SIG_B64_LEN {
            return Err(format!("signature entry for key {} is oversized", signature.key_id));
        }
        // An entry whose signature is not canonical base64 keeps empty bytes: it never verifies
        // classically, and a matching post-quantum partner entry refuses the file immediately.
        decoded.push((signature, b64.decode(&signature.sig).unwrap_or_default()));
    }
    let entries: Vec<hybrid::Entry<'_>> = decoded
        .iter()
        .map(|(signature, sig)| hybrid::Entry {
            key_id: &signature.key_id,
            alg: signature.alg.as_deref(),
            sig,
        })
        .collect();
    let trusted_ids: Vec<&str> = keys.iter().map(|(id, _)| id.as_str()).collect();
    // Validate partner definitions and every present ML-DSA-87 signature for this keyring upfront:
    // a malformed partner or tampered ML-DSA-87 signature fails closed and never falls through to
    // another key.
    let domain = hybrid::prepare(&trusted_ids, &payload, &entries, partners)?;

    let mut verified_classical: Vec<&str> = Vec::new();
    for (signature, sig) in &decoded {
        if signature.alg.is_some() || sig.len() != ED25519_SIG_LEN {
            continue;
        }
        let Some((id, key)) = keys.iter().find(|(id, _)| ct_eq(id, &signature.key_id)) else {
            continue;
        };
        if UnparsedPublicKey::new(&ED25519, key).verify(&payload, sig).is_ok() {
            verified_classical.push(id.as_str());
        }
    }
    if verified_classical.is_empty() {
        return Err("no valid signature by a trusted key".to_owned());
    }
    hybrid::enforce(&trusted_ids, &verified_classical, &domain, ratchet_path)?;
    Ok(payload)
}

/// The id of the raw ed25519 public key `raw`: the first 16 hex digits of its SHA-256, as
/// web-ota-pointer.py names keys.
pub fn key_id(raw: &[u8; 32]) -> String {
    Sha256::digest(raw).iter().take(8).map(|b| format!("{b:02x}")).collect()
}

/// Strictly parses the trusted ed25519 keys of a keys file (`{"keys": [{"id": "…", "ed25519": "<base64 raw key>"}]}`).
/// Fails closed on malformed JSON, missing `keys` array, non-canonical base64, wrong key length,
/// or digest-mismatched key ids.
pub fn parse_keys_json(json: &str) -> Result<Vec<Key>, String> {
    #[derive(Deserialize)]
    struct File {
        keys: Vec<Entry>,
    }
    #[derive(Deserialize)]
    struct Entry {
        id: String,
        ed25519: String,
    }
    let file: File =
        serde_json::from_str(json).map_err(|_| "keys file is not valid JSON".to_owned())?;
    let mut out = Vec::with_capacity(file.keys.len());
    for entry in file.keys {
        let raw = base64::engine::general_purpose::STANDARD
            .decode(&entry.ed25519)
            .map_err(|_| format!("ed25519 key {} is not canonical base64", entry.id))?;
        let raw: [u8; 32] =
            raw.try_into().map_err(|_| format!("ed25519 key {} is not 32 bytes", entry.id))?;
        if !ct_eq(&key_id(&raw), &entry.id) {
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
    struct File {
        #[serde(default)]
        keys: Vec<Entry>,
    }
    #[derive(Deserialize)]
    struct Entry {
        id: String,
        ed25519: String,
    }
    let Ok(file) = serde_json::from_str::<File>(json) else { return Vec::new() };
    file.keys
        .into_iter()
        .filter_map(|entry| {
            let raw = base64::engine::general_purpose::STANDARD.decode(&entry.ed25519).ok()?;
            let raw: [u8; 32] = raw.try_into().ok()?;
            ct_eq(&key_id(&raw), &entry.id).then_some((entry.id, raw))
        })
        .collect()
}
