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
//! pairs each trusted ed25519 key with its ML-DSA-87 partner(s) ([`Partner`], [`PARTNERS`]):
//!
//! - Partners are the compiled [`PARTNERS`] plus the ones the caller passes for this one file
//!   ([`crate::open_with_partners`], from its keys file); nothing a call passes outlives the call.
//!   A malformed partner definition fails closed rather than falling back to classical-only.
//! - Any signature matching a trusted partner in the caller's keyring must check (and say
//!   `"alg": "ml-dsa-87"`). A bad one refuses the file immediately and never falls through to
//!   another key: a file is never opened on its classical half while a trusted post-quantum
//!   signature fails.
//! - When any partner in the caller's keyring is marked `required`, or once any key in the
//!   keyring has armed the one-way ratchet ([`Ratchet`]), classical-only envelopes under ANY key
//!   in that keyring are refused: as a browser that has seen a hybrid-signed seed distrusts
//!   legacy classical-only keys.
//! - The ratchet never disarms; [`persist_ratchet_at`] (or per-call `ratchet_path`) keeps it
//!   across restarts. A corrupt or unreadable existing ratchet file fails closed and is never
//!   overwritten with an empty set.
//!
//! Verification is AWS-LC's (aws-lc-rs, FIPS 140-3 validated), pure ML-DSA with an empty context,
//! which is what OpenSSL 3.5+ `pkeyutl -sign -rawin` writes (scripts/cmux-next/web-ota-pointer.py).
//! The NIST ACVP vectors in tests/fixtures hold the verifier to FIPS 204.

use std::borrow::Cow;
use std::collections::BTreeSet;
use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock, PoisonError};

use aws_lc_rs::signature::{ML_DSA_87, UnparsedPublicKey};
use base64::Engine as _;
use serde::{Deserialize, Serialize};

use crate::{Key, ct_eq, ct_eq_bytes, key_id_hex};

const MAX_RATCHET_BYTES: u64 = 64 * 1024;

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

impl Partner {
    /// The partner `key` (raw ML-DSA-87) of the ed25519 key `classical_id`; its id is derived from the key.
    /// Callers build a partner through this, never a literal, so a field added later breaks no caller.
    pub fn new(classical_id: impl Into<String>, key: Vec<u8>, required: bool) -> Self {
        Self { classical_id: classical_id.into(), id: key_id(&key), key, required }
    }
}

/// The shipped partners: `(ed25519 id, ML-DSA-87 id, base64 raw ML-DSA-87 key, required)`.
///
/// Production key `e5d7bbcacc70703d` is paired with ML-DSA-87 partner `09a7c4b112228a78`
/// (`required: false` until every signer emits both signatures; the one-way ratchet locks in
/// ML-DSA-87 on the first hybrid envelope). To add another partner: put its private key in the
/// signing secret beside the ed25519 one so CI signs with both, then add the row here with
/// `required: true` (or `false` when shipping before CI signs with it).
pub const PARTNERS: &[(&str, &str, &str, bool)] = &[(
    "e5d7bbcacc70703d",
    "09a7c4b112228a78",
    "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",
    false,
)];

/// The id of a raw ML-DSA-87 public key: the first 16 hex digits of its SHA-256, as for ed25519.
pub fn key_id(raw: &[u8]) -> String {
    String::from_utf8(key_id_hex(raw).to_vec()).unwrap_or_default()
}

fn is_key_id(text: &str) -> bool {
    text.len() == 16 && text.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn validate_partner(partner: &Partner) -> Result<(), String> {
    if !is_key_id(&partner.classical_id) {
        return Err(format!("malformed ML-DSA-87 partner classical_id {:?}", partner.classical_id));
    }
    if partner.key.len() != PUBLIC_KEY_LEN {
        return Err(format!(
            "ML-DSA-87 partner {} key is {} bytes, not {PUBLIC_KEY_LEN}",
            partner.id,
            partner.key.len()
        ));
    }
    if !is_key_id(&partner.id) || !ct_eq_bytes(&key_id_hex(&partner.key), partner.id.as_bytes()) {
        return Err(format!(
            "ML-DSA-87 partner {} does not match its public key digest",
            partner.id
        ));
    }
    Ok(())
}

/// Whether `signature` is a valid ML-DSA-87 signature by the raw public key `key` over `message`
/// (pure ML-DSA, empty context).
pub fn verify(key: &[u8], message: &[u8], signature: &[u8]) -> bool {
    key.len() == PUBLIC_KEY_LEN
        && signature.len() == SIGNATURE_LEN
        && UnparsedPublicKey::new(&ML_DSA_87, key).verify(message, signature).is_ok()
}

/// [`PARTNERS`], decoded. A row whose key is not 2592 bytes or whose id is not its [`key_id`] is
/// rejected by [`shipped_partners`]; this returns the valid compiled entries.
pub fn partners() -> Vec<Partner> {
    shipped_partners().map(<[Partner]>::to_vec).unwrap_or_default()
}

fn shipped_partners() -> Result<&'static [Partner], String> {
    static SHIPPED: OnceLock<Result<Vec<Partner>, String>> = OnceLock::new();
    let cached = SHIPPED.get_or_init(|| {
        let b64 = base64::engine::general_purpose::STANDARD;
        let mut out = Vec::with_capacity(PARTNERS.len());
        for (classical_id, id, key_b64, required) in PARTNERS {
            let key = b64
                .decode(key_b64)
                .map_err(|_| format!("compiled ML-DSA-87 partner {id} is not valid base64"))?;
            let partner = Partner {
                classical_id: (*classical_id).to_owned(),
                id: (*id).to_owned(),
                key,
                required: *required,
            };
            validate_partner(&partner)?;
            out.push(partner);
        }
        Ok(out)
    });
    match cached {
        Ok(list) => Ok(list.as_slice()),
        Err(err) => Err(err.clone()),
    }
}

fn parse_one_partner(
    classical_id: &str,
    pq: &serde_json::Value,
    b64: &base64::engine::GeneralPurpose,
) -> Result<Partner, String> {
    let obj = pq.as_object().ok_or_else(|| {
        format!("malformed ml_dsa_87 entry for key {classical_id}: expected object")
    })?;
    let id = obj
        .get("id")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| format!("ml_dsa_87 entry for key {classical_id} has no string id"))?;
    let key_str = obj
        .get("key")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| format!("ml_dsa_87 entry {id} has no string key"))?;
    let key = b64
        .decode(key_str)
        .map_err(|_| format!("ml_dsa_87 entry {id} key is not canonical base64"))?;
    let required = match obj.get("required") {
        None => false,
        Some(v) => {
            v.as_bool().ok_or_else(|| format!("ml_dsa_87 entry {id} required is not a bool"))?
        }
    };
    let partner =
        Partner { classical_id: classical_id.to_owned(), id: id.to_owned(), key, required };
    validate_partner(&partner)?;
    Ok(partner)
}

/// Strictly parses the ML-DSA-87 partners named by a keys file:
/// `{"keys": [{"id": "…", "ed25519": "…", "ml_dsa_87": {"id": "…", "key": "<base64>", "required": true}}]}`
/// or an array of partner objects under `"ml_dsa_87"` (for zero-downtime PQ key rotation).
/// Fails closed on any malformed or digest-mismatched partner entry.
pub fn parse_partners_json(json: &str) -> Result<Vec<Partner>, String> {
    let value: serde_json::Value =
        serde_json::from_str(json).map_err(|_| "keys file is not valid JSON".to_owned())?;
    let entries = value
        .get("keys")
        .and_then(serde_json::Value::as_array)
        .ok_or_else(|| "keys file has no keys array".to_owned())?;
    let b64 = base64::engine::general_purpose::STANDARD;
    let mut out = Vec::new();
    for entry in entries {
        let Some(pq) = entry.get("ml_dsa_87") else { continue };
        if pq.is_null() {
            continue;
        }
        let classical_id = entry
            .get("id")
            .and_then(serde_json::Value::as_str)
            .ok_or_else(|| "keys entry with ml_dsa_87 has no string id".to_owned())?;
        if let Some(list) = pq.as_array() {
            if list.is_empty() {
                return Err(format!("ml_dsa_87 array for key {classical_id} must not be empty"));
            }
            for item in list {
                out.push(parse_one_partner(classical_id, item, &b64)?);
            }
        } else {
            out.push(parse_one_partner(classical_id, pq, &b64)?);
        }
    }
    Ok(out)
}

/// The partners a keys file names (single object or multi-slot array under `ml_dsa_87`).
/// Callers opening envelopes from untrusted or external keys files should prefer
/// [`parse_partners_json`] so malformed partner entries fail closed.
pub fn partners_from_json(json: &str) -> Vec<Partner> {
    parse_partners_json(json).unwrap_or_default()
}

/// Reads an existing ratchet file without following symlinks, enforcing [`MAX_RATCHET_BYTES`]
/// and strict typed JSON (rejecting duplicate keys).
/// Returns `Ok(None)` when the file does not exist, `Ok(Some(ids))` when valid, or `Err(())`
/// when the file exists but cannot be read or parsed (which puts the ratchet into fail-closed mode).
#[derive(Deserialize)]
struct RatchetFileRef<'a> {
    schema: u64,
    #[serde(borrow)]
    armed: Vec<Cow<'a, str>>,
}

#[derive(Serialize)]
struct RatchetWire<'a> {
    schema: u64,
    armed: &'a BTreeSet<String>,
}

fn read_ratchet_bytes(path: &Path) -> Result<Option<Vec<u8>>, ()> {
    for attempt in 0..3 {
        let sym_meta = match std::fs::symlink_metadata(path) {
            Ok(meta) if meta.file_type().is_file() => meta,
            Ok(_) => return Err(()),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(_) => return Err(()),
        };
        if sym_meta.len() > MAX_RATCHET_BYTES {
            return Err(());
        }
        let file = match std::fs::File::open(path) {
            Ok(file) => file,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(_) => return Err(()),
        };
        let fd_meta = file.metadata().map_err(|_| ())?;
        if !fd_meta.file_type().is_file() || fd_meta.len() > MAX_RATCHET_BYTES {
            return Err(());
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt as _;
            if fd_meta.dev() != sym_meta.dev() || fd_meta.ino() != sym_meta.ino() {
                if attempt < 2 {
                    continue;
                }
                return Err(());
            }
        }
        let _ = attempt;
        let cap = usize::try_from(fd_meta.len()).unwrap_or(0).saturating_add(1);
        let mut bytes = Vec::with_capacity(cap);
        file.take(MAX_RATCHET_BYTES + 1).read_to_end(&mut bytes).map_err(|_| ())?;
        if bytes.len() as u64 > MAX_RATCHET_BYTES {
            return Err(());
        }
        return Ok(Some(bytes));
    }
    Err(())
}

fn read_ratchet_file(path: &Path) -> Result<Option<BTreeSet<String>>, ()> {
    let Some(bytes) = read_ratchet_bytes(path)? else { return Ok(None) };
    let parsed: RatchetFileRef<'_> = serde_json::from_slice(&bytes).map_err(|_| ())?;
    if parsed.schema != 1 {
        return Err(());
    }
    let mut ids = BTreeSet::new();
    for id in parsed.armed {
        if !is_key_id(&id) {
            return Err(());
        }
        ids.insert(id.into_owned());
    }
    Ok(Some(ids))
}

fn read_ratchet_first_armed<'a>(path: &Path, keys: &'a [Key]) -> Result<Option<&'a str>, ()> {
    let Some(bytes) = read_ratchet_bytes(path)? else { return Ok(None) };
    let parsed: RatchetFileRef<'_> = serde_json::from_slice(&bytes).map_err(|_| ())?;
    if parsed.schema != 1 {
        return Err(());
    }
    if !parsed.armed.iter().all(|id| is_key_id(id)) {
        return Err(());
    }
    Ok(keys
        .iter()
        .map(|(id, _)| id.as_str())
        .find(|id| parsed.armed.iter().any(|armed| armed.as_ref() == *id)))
}

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

fn ensure_parent_dir(path: &Path) -> Result<(), String> {
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        std::fs::create_dir_all(parent).map_err(|err| {
            format!("cannot create ratchet directory {}: {err}", parent.display())
        })?;
    }
    Ok(())
}

fn lock_ratchet(path: &Path) -> Result<std::fs::File, String> {
    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|n| !n.is_empty())
        .ok_or_else(|| format!("invalid ratchet path {}", path.display()))?;
    ensure_parent_dir(path)?;
    let lock_path = path.with_file_name(format!(".{name}.lock"));
    let pre_meta = match std::fs::symlink_metadata(&lock_path) {
        Ok(meta) if meta.file_type().is_file() => Some(meta),
        Ok(_) => {
            return Err(format!(
                "ratchet lock {} is a symlink or not a regular file",
                lock_path.display()
            ));
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => None,
        Err(err) => {
            return Err(format!("cannot stat ratchet lock {}: {err}", lock_path.display()));
        }
    };
    let mut options = std::fs::OpenOptions::new();
    options.read(true).write(true).create(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        options.mode(0o600);
    }
    let lock_file = options
        .open(&lock_path)
        .map_err(|err| format!("cannot open ratchet lock {}: {err}", lock_path.display()))?;
    let fd_meta = lock_file
        .metadata()
        .map_err(|err| format!("cannot stat ratchet lock {}: {err}", lock_path.display()))?;
    if !fd_meta.file_type().is_file() {
        return Err(format!("ratchet lock {} is not a regular file", lock_path.display()));
    }
    #[cfg(unix)]
    if let Some(pre) = pre_meta {
        use std::os::unix::fs::MetadataExt as _;
        if fd_meta.dev() != pre.dev() || fd_meta.ino() != pre.ino() {
            return Err(format!("ratchet lock {} changed during open", lock_path.display()));
        }
    }
    let _ = pre_meta;
    lock_file
        .lock()
        .map_err(|err| format!("cannot lock ratchet {}: {err}", lock_path.display()))?;
    Ok(lock_file)
}

#[cfg(unix)]
fn sync_parent_dir(path: &Path) {
    let dir = match path.parent() {
        Some(parent) if !parent.as_os_str().is_empty() => parent,
        _ => Path::new("."),
    };
    if let Ok(handle) = std::fs::File::open(dir) {
        let _ = handle.sync_all();
    }
}

#[cfg(not(unix))]
fn sync_parent_dir(_path: &Path) {}

fn persist_ratchet_set(path: &Path, ids: &mut BTreeSet<String>) -> Result<(), String> {
    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|n| !n.is_empty())
        .ok_or_else(|| format!("invalid ratchet path {}", path.display()))?;
    // Fast-path before taking a write lock: fail closed without creating lock files beside a
    // corrupt/symlinked/inaccessible ratchet, and avoid redundant lock+fsync when disk already
    // contains every id.
    match read_ratchet_file(path) {
        Ok(Some(on_disk)) => {
            if ids.is_subset(&on_disk) {
                *ids = on_disk;
                return Ok(());
            }
        }
        Ok(None) => {
            if ids.is_empty() {
                return Ok(());
            }
        }
        Err(()) => {
            return Err(format!(
                "the ML-DSA-87 ratchet {} is unreadable, corrupt, or not a regular file",
                path.display()
            ));
        }
    }
    let _lock = lock_ratchet(path)?;
    // Re-read under the lock (double-checked locking): merge concurrent armings and never
    // overwrite a file that became corrupt on disk.
    match read_ratchet_file(path) {
        Ok(Some(on_disk)) => {
            if ids.is_subset(&on_disk) {
                *ids = on_disk;
                return Ok(());
            }
            ids.extend(on_disk);
        }
        Ok(None) => {}
        Err(()) => {
            return Err(format!(
                "the ML-DSA-87 ratchet {} is unreadable, corrupt, or not a regular file",
                path.display()
            ));
        }
    }
    if ids.is_empty() {
        return Ok(());
    }
    let body = serde_json::to_string(&RatchetWire { schema: 1, armed: ids })
        .map_err(|err| format!("cannot serialize ML-DSA-87 ratchet {}: {err}", path.display()))?;
    if body.len() as u64 > MAX_RATCHET_BYTES {
        return Err(format!("ratchet {} exceeds {MAX_RATCHET_BYTES} bytes", path.display()));
    }
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = path.with_file_name(format!(".{name}.tmp.{}.{seq}", std::process::id()));
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        options.mode(0o600);
    }
    let written = (|| -> std::io::Result<()> {
        let mut file = options.open(&tmp)?;
        file.write_all(body.as_bytes())?;
        file.sync_all()?;
        drop(file);
        std::fs::rename(&tmp, path)
    })();
    if let Err(err) = written {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("cannot persist ML-DSA-87 ratchet {}: {err}", path.display()));
    }
    sync_parent_dir(path);
    Ok(())
}

/// The one-way record of ed25519 keys whose files have carried a good partner signature.
#[derive(Default)]
pub struct Ratchet {
    armed: BTreeSet<String>,
    file: Option<PathBuf>,
    /// True when an existing ratchet file could not be read or parsed: refuses classical-only
    /// files and never overwrites the file on disk.
    corrupt: bool,
}

impl Ratchet {
    /// Whether files of the ed25519 key `classical_id` must carry a partner signature.
    /// Fails closed when the ratchet file on disk was corrupt or unreadable.
    pub fn armed(&self, classical_id: &str) -> bool {
        self.corrupt || self.armed.contains(classical_id)
    }

    /// Whether the ratchet entered fail-closed mode due to a corrupt or unreadable file on disk.
    pub fn is_corrupt(&self) -> bool {
        self.corrupt
    }

    fn arm(&mut self, classical_id: &str) -> Result<(), String> {
        if let Some(path) = self.file.clone() {
            if self.corrupt {
                return Err(format!(
                    "the ML-DSA-87 ratchet {} is unreadable or corrupt; refusing to overwrite",
                    path.display()
                ));
            }
            if self.armed.contains(classical_id) {
                return Ok(());
            }
            let mut merged = self.armed.clone();
            merged.insert(classical_id.to_owned());
            persist_ratchet_set(&path, &mut merged)?;
            self.armed = merged;
            return Ok(());
        }
        self.armed.insert(classical_id.to_owned());
        Ok(())
    }

    fn sync_from_disk(&mut self) {
        let Some(path) = self.file.clone() else { return };
        match read_ratchet_file(&path) {
            Ok(Some(on_disk)) => self.armed.extend(on_disk),
            Ok(None) => {}
            Err(()) => self.corrupt = true,
        }
    }

    /// Adds the keys `path` holds and keeps the ratchet there from now on.
    /// An existing corrupt or unreadable file puts the ratchet into fail-closed mode and is kept
    /// untouched on disk.
    fn load(&mut self, path: PathBuf) {
        match read_ratchet_file(&path) {
            Ok(Some(ids)) => self.armed.extend(ids),
            Ok(None) => {}
            Err(()) => {
                self.corrupt = true;
                self.file = Some(path);
                return;
            }
        }
        self.file = Some(path.clone());
        if !self.armed.is_empty() {
            let mut merged = self.armed.clone();
            if persist_ratchet_set(&path, &mut merged).is_ok() {
                self.armed = merged;
            }
        }
    }
}

fn ratchet() -> &'static Mutex<Ratchet> {
    static RATCHET: OnceLock<Mutex<Ratchet>> = OnceLock::new();
    RATCHET.get_or_init(|| Mutex::new(Ratchet::default()))
}

/// Keeps the process-wide ratchet in `path` (a small JSON file): loads what an earlier run armed,
/// and writes each new arming. Keys only ever join; an existing file that does not parse fails
/// closed and is kept untouched on disk.
pub fn persist_ratchet_at(path: PathBuf) {
    let mut r = ratchet().lock().unwrap_or_else(PoisonError::into_inner);
    r.load(path);
}

/// Whether the process-wide ratchet is armed for the ed25519 key `classical_id`.
pub fn ratchet_armed(classical_id: &str) -> bool {
    let mut r = ratchet().lock().unwrap_or_else(PoisonError::into_inner);
    r.sync_from_disk();
    r.armed(classical_id)
}

/// One `signatures` entry, as [`prepare`] reads it.
#[derive(Clone, Copy)]
pub(crate) struct Entry<'a> {
    pub key_id: &'a str,
    pub alg: Option<&'a str>,
    pub sig: &'a [u8],
}

/// Pre-validated post-quantum state for one envelope open call against a caller's trusted keyring.
pub(crate) struct DomainCheck {
    /// Classical key ids in the keyring that carry a verified ML-DSA-87 partner signature in this
    /// envelope.
    pq_good_for: BTreeSet<String>,
    /// True when any partner paired with any key in the keyring is marked `required`.
    any_required: bool,
}

fn verify_domain_partners(
    domain_partners: &[&Partner],
    payload: &[u8],
    entries: &[Entry<'_>],
    any_required: bool,
) -> Result<DomainCheck, String> {
    let mut pq_good_for = BTreeSet::new();
    for entry in entries {
        for partner in domain_partners {
            if !ct_eq(&partner.id, entry.key_id) {
                continue;
            }
            if entry.alg != Some(ALG) || !verify(&partner.key, payload, entry.sig) {
                return Err(format!("the ML-DSA-87 signature by {} does not check", partner.id));
            }
            pq_good_for.insert(partner.classical_id.clone());
        }
    }
    Ok(DomainCheck { pq_good_for, any_required })
}

/// Validates partner definitions and checks every present ML-DSA-87 signature matching any partner
/// of any trusted key in `keys`. Fails closed immediately on any malformed partner or
/// invalid ML-DSA-87 signature (never falls through to another key).
pub(crate) fn prepare(
    keys: &[Key],
    payload: &[u8],
    entries: &[Entry<'_>],
    extra: &[Partner],
) -> Result<DomainCheck, String> {
    let shipped = shipped_partners()?;
    if extra.is_empty() {
        let mut any_required = false;
        let mut any_domain = false;
        for partner in shipped {
            if keys.iter().any(|(id, _)| ct_eq(id, &partner.classical_id)) {
                any_domain = true;
                any_required |= partner.required;
            }
        }
        let mut pq_good_for = BTreeSet::new();
        if any_domain {
            for entry in entries {
                for partner in shipped {
                    if !keys.iter().any(|(id, _)| ct_eq(id, &partner.classical_id))
                        || !ct_eq(&partner.id, entry.key_id)
                    {
                        continue;
                    }
                    if entry.alg != Some(ALG) || !verify(&partner.key, payload, entry.sig) {
                        return Err(format!(
                            "the ML-DSA-87 signature by {} does not check",
                            partner.id
                        ));
                    }
                    pq_good_for.insert(partner.classical_id.clone());
                }
            }
        }
        return Ok(DomainCheck { pq_good_for, any_required });
    }

    for partner in extra {
        validate_partner(partner)?;
    }
    let mut domain_partners: Vec<&Partner> = Vec::with_capacity(shipped.len() + extra.len());
    let mut any_required = false;
    for partner in shipped {
        if keys.iter().any(|(id, _)| ct_eq(id, &partner.classical_id)) {
            any_required |= partner.required;
            domain_partners.push(partner);
        }
    }
    for partner in extra {
        if !keys.iter().any(|(id, _)| ct_eq(id, &partner.classical_id)) {
            continue;
        }
        any_required |= partner.required;
        let duplicate = domain_partners.iter().any(|existing| {
            ct_eq(&existing.classical_id, &partner.classical_id)
                && ct_eq(&existing.id, &partner.id)
                && existing.key == partner.key
        });
        if !duplicate {
            domain_partners.push(partner);
        }
    }
    verify_domain_partners(&domain_partners, payload, entries, any_required)
}

fn enforce_with(
    ratchet: &mut Ratchet,
    keys: &[Key],
    verified_classical: &[&str],
    domain: &DomainCheck,
) -> Result<(), String> {
    ratchet.sync_from_disk();
    if !domain.pq_good_for.is_empty() {
        let mut any_hybrid = false;
        for &id in verified_classical {
            if domain.pq_good_for.contains(id) {
                any_hybrid = true;
                ratchet.arm(id)?;
            }
        }
        if any_hybrid {
            return Ok(());
        }
    }
    if domain.any_required {
        let first = verified_classical.first().copied().unwrap_or("");
        return Err(format!(
            "key {first} needs an ML-DSA-87 partner signature too, and the file has none"
        ));
    }
    if ratchet.is_corrupt() {
        return Err("the ML-DSA-87 ratchet state is unreadable; a classical-only file is refused"
            .to_owned());
    }
    if let Some((armed_id, _)) = keys.iter().find(|(id, _)| ratchet.armed(id)) {
        return Err(format!(
            "key {armed_id} in this keyring has signed with ML-DSA-87 before; a file without ML-DSA-87 is refused"
        ));
    }
    Ok(())
}

/// Applies the hybrid requirement and one-way ratchet across the caller's trusted keyring:
/// once any key in `keys` is required to use ML-DSA-87 or has armed the ratchet, no
/// classical-only signature by any key in `keys` may open an envelope.
pub(crate) fn enforce(
    keys: &[Key],
    verified_classical: &[&str],
    domain: &DomainCheck,
    ratchet_path: Option<&Path>,
) -> Result<(), String> {
    match ratchet_path {
        Some(path) => {
            if !domain.pq_good_for.is_empty() {
                let mut ids = BTreeSet::new();
                for &id in verified_classical {
                    if domain.pq_good_for.contains(id) {
                        ids.insert(id.to_owned());
                    }
                }
                if !ids.is_empty() {
                    persist_ratchet_set(path, &mut ids)?;
                    return Ok(());
                }
            }
            if domain.any_required {
                let first = verified_classical.first().copied().unwrap_or("");
                return Err(format!(
                    "key {first} needs an ML-DSA-87 partner signature too, and the file has none"
                ));
            }
            match read_ratchet_first_armed(path, keys) {
                Ok(Some(armed_id)) => Err(format!(
                    "key {armed_id} in this keyring has signed with ML-DSA-87 before; a file without ML-DSA-87 is refused"
                )),
                Ok(None) => Ok(()),
                Err(()) => Err(
                    "the ML-DSA-87 ratchet state is unreadable; a classical-only file is refused"
                        .to_owned(),
                ),
            }
        }
        None => {
            let mut r = ratchet().lock().unwrap_or_else(PoisonError::into_inner);
            enforce_with(&mut r, keys, verified_classical, domain)
        }
    }
}

#[cfg(test)]
#[path = "hybrid_tests.rs"]
mod tests;
