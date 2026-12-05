//! The post-quantum half of the signed envelope: an ML-DSA-87 (FIPS 204) signature beside the
//! ed25519 one, both over the same exact payload bytes, and the rules that make it count.
//!
//! An envelope signed by both keys carries two entries in `signatures`:
//!
//! ```json
//! {"key_id": "<ed25519 id>", "sig": "<base64 ed25519>"},
//! {"key_id": "<ml-dsa id>", "alg": "ml-dsa-87", "sig": "<base64 ML-DSA-87, empty context>"}
//! ```
//!
//! A reader built before this file knows no ML-DSA key id, skips the second entry and opens the
//! file with the ed25519 one, so old apps and hosts keep updating. A reader built with this file
//! pairs each trusted ed25519 key with its ML-DSA-87 partner ([`Partner`], [`PARTNERS`]):
//!
//! - A partner's signature that is present must check. A bad one refuses the file even when the
//!   ed25519 signature is good: a file is never opened on its classical half while its
//!   post-quantum half fails.
//! - A partner marked `required` (CI signs every file of that key with both) refuses a file that
//!   carries no ML-DSA-87 signature: stripping the post-quantum half is a downgrade.
//! - Otherwise the first file that carries a good partner signature arms a one-way ratchet for
//!   that ed25519 key ([`Ratchet`]): from then on the reader refuses that key's files without the
//!   partner signature, as a browser that has seen a hybrid-signed seed distrusts the old key.
//!   The ratchet never disarms; [`persist_ratchet_at`] keeps it across restarts.
//!
//! Verification is AWS-LC's (aws-lc-rs, FIPS 140-3 validated), pure ML-DSA with an empty context,
//! which is what OpenSSL 3.5+ `pkeyutl -sign -rawin` writes (scripts/cmux-next/web-ota-pointer.py).
//! The NIST ACVP vectors in tests/fixtures hold the verifier to FIPS 204.

use std::collections::BTreeSet;
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};

use aws_lc_rs::signature::{ML_DSA_87, UnparsedPublicKey};
use base64::Engine as _;
use sha2::{Digest as _, Sha256};

/// The `alg` of an ML-DSA-87 entry in an envelope's `signatures`.
pub const ALG: &str = "ml-dsa-87";
/// An ML-DSA-87 public key is 2592 bytes (FIPS 204 table 2).
pub const PUBLIC_KEY_LEN: usize = 2592;
/// An ML-DSA-87 signature is 4627 bytes (FIPS 204 table 2).
pub const SIGNATURE_LEN: usize = 4627;

/// The ML-DSA-87 partner of one trusted ed25519 key.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Partner {
    /// The id of the ed25519 key this key signs beside ([`crate::key_id`]).
    pub classical_id: String,
    /// This key's id: the first 16 hex digits of the SHA-256 of the raw key ([`key_id`]).
    pub id: String,
    /// The raw 2592-byte ML-DSA-87 public key.
    pub key: Vec<u8>,
    /// Whether every file of the ed25519 key must carry this key's signature. Set once CI signs
    /// with both; until then the ratchet arms on the first hybrid file.
    pub required: bool,
}

/// The shipped partners: `(ed25519 id, ML-DSA-87 id, base64 raw ML-DSA-87 key, required)`.
///
/// Empty until the ML-DSA-87 signing keys exist (cmuxterm-hq plans/cmux-next/crypto-inventory.md,
/// "Keys"). To add one: put its private key in the signing secret beside the ed25519 one so CI
/// signs with both, then add the row here with `required: true`; a release that ships before CI
/// signs with it uses `false` and relies on the ratchet.
pub const PARTNERS: &[(&str, &str, &str, bool)] = &[];

/// The id of a raw ML-DSA-87 public key: the first 16 hex digits of its SHA-256, as for ed25519.
pub fn key_id(raw: &[u8]) -> String {
    Sha256::digest(raw).iter().take(8).map(|b| format!("{b:02x}")).collect()
}

/// Whether `signature` is a valid ML-DSA-87 signature by the raw public key `key` over `message`
/// (pure ML-DSA, empty context).
pub fn verify(key: &[u8], message: &[u8], signature: &[u8]) -> bool {
    key.len() == PUBLIC_KEY_LEN
        && signature.len() == SIGNATURE_LEN
        && UnparsedPublicKey::new(&ML_DSA_87, key).verify(message, signature).is_ok()
}

/// [`PARTNERS`] and any [`register`]ed partners, decoded. A row whose key is not 2592 bytes or
/// whose id is not its [`key_id`] is left out, so no key is trusted under another key's id.
pub fn partners() -> Vec<Partner> {
    let b64 = base64::engine::general_purpose::STANDARD;
    let mut out: Vec<Partner> = PARTNERS
        .iter()
        .filter_map(|(classical_id, id, key, required)| {
            let key = b64.decode(key).ok()?;
            (key.len() == PUBLIC_KEY_LEN && key_id(&key) == *id).then(|| Partner {
                classical_id: (*classical_id).to_owned(),
                id: (*id).to_owned(),
                key,
                required: *required,
            })
        })
        .collect();
    out.extend(registered().lock().map(|list| list.clone()).unwrap_or_default());
    out
}

/// Adds partners at run time: a keys file's `ml_dsa_87` entries ([`partners_from_json`]) and tests.
/// A partner whose key or id does not check is dropped.
pub fn register(partners: impl IntoIterator<Item = Partner>) {
    let Ok(mut list) = registered().lock() else { return };
    for partner in partners {
        let valid = partner.key.len() == PUBLIC_KEY_LEN && key_id(&partner.key) == partner.id;
        if valid && !list.contains(&partner) {
            list.push(partner);
        }
    }
}

fn registered() -> &'static Mutex<Vec<Partner>> {
    static LIST: OnceLock<Mutex<Vec<Partner>>> = OnceLock::new();
    LIST.get_or_init(|| Mutex::new(Vec::new()))
}

/// The partners a keys file names: `{"keys": [{"id": "…", "ed25519": "…", "ml_dsa_87": {"id":
/// "…", "key": "<base64 raw>", "required": true}}]}`.
pub fn partners_from_json(json: &str) -> Vec<Partner> {
    let Ok(value) = serde_json::from_str::<serde_json::Value>(json) else { return Vec::new() };
    let b64 = base64::engine::general_purpose::STANDARD;
    value["keys"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|entry| {
            let classical_id = entry["id"].as_str()?;
            let pq = &entry["ml_dsa_87"];
            let key = b64.decode(pq["key"].as_str()?).ok()?;
            let id = pq["id"].as_str()?;
            (key.len() == PUBLIC_KEY_LEN && key_id(&key) == id).then(|| Partner {
                classical_id: classical_id.to_owned(),
                id: id.to_owned(),
                key,
                required: pq["required"].as_bool().unwrap_or(false),
            })
        })
        .collect()
}

/// The one-way record of ed25519 keys whose files have carried a good partner signature.
#[derive(Default)]
pub struct Ratchet {
    armed: BTreeSet<String>,
    file: Option<PathBuf>,
}

impl Ratchet {
    /// Whether files of the ed25519 key `classical_id` must carry its partner's signature.
    pub fn armed(&self, classical_id: &str) -> bool {
        self.armed.contains(classical_id)
    }

    fn arm(&mut self, classical_id: &str) {
        if self.armed.insert(classical_id.to_owned()) {
            self.save();
        }
    }

    fn save(&self) {
        let Some(path) = &self.file else { return };
        let body = serde_json::json!({"schema": 1, "armed": self.armed}).to_string();
        let tmp = path.with_extension("tmp");
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        if std::fs::write(&tmp, body).is_ok() {
            let _ = std::fs::rename(&tmp, path);
        }
    }
}

fn ratchet() -> &'static Mutex<Ratchet> {
    static RATCHET: OnceLock<Mutex<Ratchet>> = OnceLock::new();
    RATCHET.get_or_init(|| Mutex::new(Ratchet::default()))
}

/// Keeps the ratchet in `path` (a small JSON file): loads what an earlier run armed, and writes
/// each new arming. Keys only ever join; a file that does not parse arms nothing and is kept.
pub fn persist_ratchet_at(path: PathBuf) {
    let Ok(mut ratchet) = ratchet().lock() else { return };
    if let Ok(text) = std::fs::read_to_string(&path)
        && let Ok(value) = serde_json::from_str::<serde_json::Value>(&text)
    {
        for id in value["armed"].as_array().into_iter().flatten().filter_map(|v| v.as_str()) {
            ratchet.armed.insert(id.to_owned());
        }
    }
    ratchet.file = Some(path);
    ratchet.save();
}

/// Whether the ratchet is armed for the ed25519 key `classical_id`.
pub fn ratchet_armed(classical_id: &str) -> bool {
    ratchet().lock().map(|r| r.armed(classical_id)).unwrap_or(true)
}

/// One `signatures` entry, as [`check`] reads it.
pub(crate) struct Entry<'a> {
    pub key_id: &'a str,
    pub alg: Option<&'a str>,
    pub sig: &'a [u8],
}

/// The post-quantum rule for a payload whose ed25519 signature by `classical_id` checked: Ok when
/// the file may open, else why not. Arms the ratchet on a good partner signature.
pub(crate) fn check(
    classical_id: &str,
    payload: &[u8],
    entries: &[Entry<'_>],
) -> Result<(), String> {
    let partners: Vec<Partner> =
        partners().into_iter().filter(|p| p.classical_id == classical_id).collect();
    if partners.is_empty() {
        return Ok(());
    }
    let mut good = false;
    for entry in entries {
        let Some(partner) = partners.iter().find(|p| p.id == entry.key_id) else { continue };
        if entry.alg.is_some_and(|alg| alg != ALG) || !verify(&partner.key, payload, entry.sig) {
            return Err(format!("the ML-DSA-87 signature by {} does not check", partner.id));
        }
        good = true;
    }
    if good {
        if let Ok(mut ratchet) = ratchet().lock() {
            ratchet.arm(classical_id);
        }
        return Ok(());
    }
    if partners.iter().any(|p| p.required) {
        return Err(format!(
            "key {classical_id} needs its ML-DSA-87 signature too, and the file has none"
        ));
    }
    if ratchet_armed(classical_id) {
        return Err(format!(
            "key {classical_id} has signed with ML-DSA-87 before; a file without it is refused"
        ));
    }
    Ok(())
}

#[cfg(test)]
#[path = "hybrid_tests.rs"]
mod tests;
