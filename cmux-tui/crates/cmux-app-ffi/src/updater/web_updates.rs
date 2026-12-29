//! Web updates (plans/cmux-next/web-ota.md): the decisions the app's
//! `CmuxNextUpdater/WebUpdates` made in Swift. The app keeps the I/O it owns
//! (the download, `tar`, the moves), the signature check (CryptoKit over the
//! envelope: the trust root stays the OS's crypto) and the swap's safe point
//! (`WebSwapGate`, a few lines a page per look, cheaper than a call); the
//! pointer's, the tree's and the archive's checks are here.
//!
//! The ops (`call`, through `updater::call`):
//!
//! - `web_updates.read_pointer` `{payload, channel, host?}` → `{"pointer": {...}}` or
//!   `{"refusal": {kind, detail?}}`: a signed payload (UTF-8 JSON) read as a
//!   pointer of `channel`, checked field by field. `pointer` uses the payload's
//!   own keys (`committed_at`, `published_at`), with a malformed `cas` dropped.
//!   A pointer whose staged `rollout` (hq RFD 0224) does not cover this Mac yet
//!   is refused as `staged`: the app keeps the web it serves, as for one that is
//!   not newer. `host` stands in for this Mac's id (tests); the app sends none.
//! - `web_updates.open_envelope` `{envelope, keys, ratchet?}` → `{"ok": true, "payload": "..."}` or
//!   `{"refusal": {"kind": "unsigned" | "malformed", ...}}`: the signed pointer's ed25519 signature
//!   and its ML-DSA-87 partner's by cmux-signed-envelope's hybrid rule (the app's keys file text).
//! - `web_updates.tree_digest` `{root}` → `{"digest"}` or `{"refusal"}`:
//!   web-bundle-key.py's `--outputs` digest of an unpacked tree. Blocking.
//! - `web_updates.archive_digest` `{file}` → `{size, sha256}` or `{"refusal"}`:
//!   an archive's size and SHA-256, refused past [`MAXIMUM_SIZE`]. Blocking.

use super::{OpError, de};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::Read;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

/// The largest archive the app downloads.
pub const MAXIMUM_SIZE: i64 = 200 << 20;
/// A signed web update pointer envelope is a few kilobytes.
pub const MAX_ENVELOPE_BYTES: usize = 256 * 1024;

/// web-bundle-key.py OUTPUTS, in its order (the app's `WebUpdateTree.outputs`).
pub const OUTPUTS: [&str; 5] = [
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane",
    "Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages",
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity",
    "Resources/markdown-viewer/webviews-app",
    "Native/OptChat/optchat-chief/inspector/index.html",
];
const IGNORED_NAMES: [&str; 1] = [".DS_Store"];

/// Why a web update was not taken (the app's `WebUpdateRefusal`, the cases
/// decided here).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", content = "detail", rename_all = "camelCase")]
pub enum Refusal {
    Malformed(String),
    WrongChannel(String),
    Integrity(String),
    /// The pointer's staged rollout does not cover this Mac yet (why).
    Staged(String),
    /// No signature by a trusted key, or the post-quantum half of a hybrid signature is
    /// missing or bad (cmux-signed-envelope's hybrid rule; why).
    Unsigned(String),
}

/// `cas`: a manifest and a pack under `prefix` on the archive's host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Cas {
    pub prefix: String,
    pub manifest: String,
    pub pack: String,
}

impl Cas {
    /// Two 64-hex ids and a relative folder of lowercase words (no `..`, no host).
    pub fn is_valid(&self) -> bool {
        let Some(folder) = self.prefix.strip_suffix('/') else { return false };
        is_hex(&self.manifest, 64)
            && is_hex(&self.pack, 64)
            && folder.split('/').all(|part| {
                !part.is_empty()
                    && part
                        .bytes()
                        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
            })
    }
}

/// One channel's pointer, as the payload names it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Pointer {
    pub channel: String,
    pub key: String,
    pub archive: String,
    pub sha256: String,
    pub size: i64,
    pub outputs: String,
    pub abi: i64,
    pub commit: String,
    pub committed_at: i64,
    pub published_at: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cas: Option<Cas>,
    /// The share of Macs that take this pointer (hq RFD 0224's staged rollout,
    /// [`cmux_rollout::Rollout::takes`] by this Mac and `commit`: the one bucket
    /// every channel reader uses). Missing on older pointers: every Mac.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rollout: Option<cmux_rollout::Rollout>,
}

impl Pointer {
    fn validate(&self) -> Result<(), Refusal> {
        let bad = |what: &str| Err(Refusal::Malformed(what.to_owned()));
        if !is_hex(&self.key, 64) || !is_hex(&self.sha256, 64) || !is_hex(&self.outputs, 64) {
            return bad("bad digest");
        }
        if self.archive != format!("web-bundles-{}.tar.gz", self.sha256) {
            return bad("archive name");
        }
        if !(1..=MAXIMUM_SIZE).contains(&self.size) {
            return bad(&format!("size {}", self.size));
        }
        if !is_hex(&self.commit, 40)
            || self.abi <= 0
            || self.committed_at <= 0
            || self.published_at <= 0
        {
            return bad("commit or abi");
        }
        if let Some(rollout) = self.rollout {
            rollout.checked().map_err(Refusal::Malformed)?;
        }
        Ok(())
    }

    /// `Err(Staged)` while the pointer's rollout leaves out the Mac `host` (its
    /// id; `None`, a Mac that names none, waits for 100%).
    pub fn staged_for(&self, host: Option<&str>) -> Result<(), Refusal> {
        match self.rollout.unwrap_or_default().held_back(host, &self.commit) {
            Some(why) => Err(Refusal::Staged(why)),
            None => Ok(()),
        }
    }
}

/// This Mac's id for a staged rollout: its host UUID (`gethostuuid`, the
/// IOPlatformUUID every build and user on the Mac reads alike), as hex. It is
/// only hashed into the bucket here; it never leaves the app.
#[cfg(target_os = "macos")]
pub fn this_mac() -> Option<String> {
    let mut uuid = [0u8; 16];
    let timeout = libc::timespec { tv_sec: 5, tv_nsec: 0 };
    // SAFETY: gethostuuid writes exactly 16 bytes into `uuid`.
    let status = unsafe { libc::gethostuuid(uuid.as_mut_ptr(), &timeout) };
    (status == 0 && uuid.iter().any(|b| *b != 0)).then(|| hex(&uuid))
}

/// Off macOS (the crate's tests) there is no Mac: a staged pointer waits.
#[cfg(not(target_os = "macos"))]
pub fn this_mac() -> Option<String> {
    None
}

/// A signed payload read as `channel`'s pointer. The signature over `payload`
/// was checked by the caller.
pub fn read_pointer(payload: &str, channel: &str) -> Result<Pointer, Refusal> {
    let malformed = || Refusal::Malformed("not a pointer payload".to_owned());
    let mut body: serde_json::Map<String, Value> =
        serde_json::from_str(payload).map_err(|_| malformed())?;
    if body.get("schema").and_then(Value::as_i64) != Some(1) {
        return Err(malformed());
    }
    // Domain separation: web update pointers carry no `purpose` (other signed files like
    // cmux-linux-release, cmux-config-ring, cmux-cloud-machine-update carry one).
    if body.contains_key("purpose") {
        return Err(Refusal::Malformed("web pointer must not carry a purpose".to_owned()));
    }
    let expires_at = match body.remove("expires_at") {
        None | Some(Value::Null) => None,
        Some(v) => Some(v.as_i64().ok_or_else(malformed)?),
    };
    // A malformed `cas` never refuses the pointer: the archive is the floor.
    let cas = body
        .remove("cas")
        .and_then(|v| serde_json::from_value::<Cas>(v).ok())
        .filter(Cas::is_valid);
    let mut pointer: Pointer =
        serde_json::from_value(Value::Object(body)).map_err(|_| malformed())?;
    pointer.cas = cas;
    if pointer.channel != channel {
        return Err(Refusal::WrongChannel(pointer.channel));
    }
    pointer.validate()?;
    if let Some(expires_at) = expires_at {
        if expires_at <= 0 || expires_at < pointer.published_at {
            return Err(Refusal::Malformed("pointer expires before publication".to_owned()));
        }
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(|_| Refusal::Malformed("system clock before unix epoch".to_owned()))?
            .as_secs() as i64;
        if expires_at <= now {
            return Err(Refusal::Malformed(format!("pointer expired at {expires_at}")));
        }
    }
    Ok(pointer)
}

fn is_hex(text: &str, count: usize) -> bool {
    text.len() == count && text.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

const HEX_DIGITS: [u8; 16] = *b"0123456789abcdef";

fn hex_32(digest: &[u8; 32]) -> [u8; 64] {
    let mut out = [0u8; 64];
    for (&byte, pair) in digest.iter().zip(out.chunks_exact_mut(2)) {
        if let [hi, lo] = pair {
            *hi = HEX_DIGITS.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
            *lo = HEX_DIGITS.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0');
        }
    }
    out
}

fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    for &byte in bytes {
        out.push(char::from(HEX_DIGITS.get(usize::from(byte >> 4)).copied().unwrap_or(b'0')));
        out.push(char::from(HEX_DIGITS.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0')));
    }
    out
}

enum Kind {
    File,
    Directory,
    Missing,
}

fn kind(path: &Path) -> Result<Kind, Refusal> {
    let name = || path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let Ok(meta) = fs::symlink_metadata(path) else { return Ok(Kind::Missing) };
    let ty = meta.file_type();
    if ty.is_symlink() {
        return Err(Refusal::Integrity(format!("link {}", name())));
    }
    if ty.is_dir() {
        return Ok(Kind::Directory);
    }
    if ty.is_file() {
        return Ok(Kind::File);
    }
    Err(Refusal::Integrity(format!("special file {}", name())))
}

/// os.walk order: a folder's files by name (bytes), then each subfolder by name.
fn walk(directory: &Path, relative: &str, files: &mut Vec<String>) -> Result<(), Refusal> {
    let unreadable = || Refusal::Integrity(format!("unreadable {relative}"));
    let mut names: Vec<_> = fs::read_dir(directory)
        .map_err(|_| unreadable())?
        .filter_map(|e| e.ok().map(|e| e.file_name()))
        .collect();
    names.sort_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
    let mut directories = Vec::new();
    for name in names {
        let text = name.to_string_lossy().into_owned();
        match kind(&directory.join(&name))? {
            Kind::File if !IGNORED_NAMES.contains(&text.as_str()) => {
                files.push(format!("{relative}/{text}"))
            }
            Kind::Directory => directories.push(text),
            Kind::File | Kind::Missing => {}
        }
    }
    for name in directories {
        walk(&directory.join(&name), &format!("{relative}/{name}"), files)?;
    }
    Ok(())
}

/// The `--outputs` digest of the tree at `root`. Refuses a link or any other
/// non-regular file, which an archive never holds.
pub fn tree_digest(root: &Path) -> Result<String, Refusal> {
    let mut hash = Sha256::new();
    let mut path_buf = PathBuf::with_capacity(root.as_os_str().len().saturating_add(128));
    let mut data_buf = Vec::new();
    for top in OUTPUTS {
        path_buf.clear();
        path_buf.push(root);
        path_buf.push(top);
        let mut files = Vec::new();
        match kind(&path_buf)? {
            Kind::File => files.push(top.to_owned()),
            Kind::Directory => walk(&path_buf, top, &mut files)?,
            Kind::Missing => {
                hash.update(b"missing ");
                hash.update(top.as_bytes());
                hash.update(b"\n");
                continue;
            }
        }
        if files.is_empty() {
            hash.update(b"empty ");
            hash.update(top.as_bytes());
            hash.update(b"\n");
        }
        for rel in files {
            path_buf.clear();
            path_buf.push(root);
            path_buf.push(&rel);
            data_buf.clear();
            let mut file = fs::File::open(&path_buf)
                .map_err(|_| Refusal::Integrity(format!("unreadable {rel}")))?;
            file.read_to_end(&mut data_buf)
                .map_err(|_| Refusal::Integrity(format!("unreadable {rel}")))?;
            let digest: [u8; 32] = Sha256::digest(&data_buf).into();
            let hex_digest = hex_32(&digest);
            hash.update(rel.as_bytes());
            hash.update(b"\0");
            hash.update(hex_digest);
            hash.update(b"\n");
        }
    }
    Ok(hex(&hash.finalize()))
}

/// An archive's size and SHA-256, refused past [`MAXIMUM_SIZE`].
pub fn archive_digest(file: &Path) -> Result<(i64, String), Refusal> {
    let mut handle =
        fs::File::open(file).map_err(|_| Refusal::Integrity("unreadable archive".to_owned()))?;
    let mut hash = Sha256::new();
    let mut size: i64 = 0;
    let mut chunk = vec![0u8; 1 << 20];
    loop {
        let n = match handle.read(&mut chunk) {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        size = size.saturating_add(i64::try_from(n).unwrap_or(i64::MAX));
        if size > MAXIMUM_SIZE {
            return Err(Refusal::Integrity("archive too large".to_owned()));
        }
        if let Some(slice) = chunk.get(..n) {
            hash.update(slice);
        }
    }
    Ok((size, hex(&hash.finalize())))
}

/// Opens `envelope` (a signed web update pointer's bytes) against the keys file `keys` (the
/// app's web-update-keys.json, `ml_dsa_87` partners included): an ed25519 signature by a
/// trusted key and, by cmux-signed-envelope's hybrid rule, its ML-DSA-87 partner's. `ratchet`
/// is the file that keeps the one-way ratchet across launches (this app's own support folder).
/// Returns the verified UTF-8 payload so callers can enforce exact payload agreement.
pub fn open_envelope(
    envelope: &str,
    keys: &str,
    ratchet: Option<PathBuf>,
) -> Result<String, Refusal> {
    if envelope.len() > MAX_ENVELOPE_BYTES {
        return Err(Refusal::Malformed("pointer envelope too large".to_owned()));
    }
    if let Some(path) = ratchet.as_deref() {
        let bytes = path.as_os_str().as_encoded_bytes();
        let valid_name =
            matches!(path.components().next_back(), Some(std::path::Component::Normal(_)));
        if bytes.is_empty() || bytes.ends_with(b"/") || bytes.ends_with(b"\\") || !valid_name {
            return Err(Refusal::Malformed("invalid ratchet path".to_owned()));
        }
    }
    let partners =
        cmux_signed_envelope::hybrid::parse_partners_json(keys).map_err(Refusal::Unsigned)?;
    let trusted = cmux_signed_envelope::parse_keys_json(keys).map_err(Refusal::Unsigned)?;
    let bytes = cmux_signed_envelope::open_with_partners_and_ratchet(
        envelope.as_bytes(),
        &trusted,
        &partners,
        ratchet.as_deref(),
    )
    .map_err(Refusal::Unsigned)?;
    String::from_utf8(bytes).map_err(|_| Refusal::Malformed("not a pointer payload".to_owned()))
}

fn refusal(r: Refusal) -> Value {
    json!({ "refusal": r })
}

/// The web update ops.
pub fn call(op: &str, request: &Value) -> Result<Value, OpError> {
    #[derive(Deserialize)]
    struct ReadPointer {
        payload: String,
        channel: String,
        #[serde(default)]
        host: Option<String>,
    }
    #[derive(Deserialize)]
    struct OpenEnvelope {
        envelope: String,
        keys: String,
        #[serde(default)]
        ratchet: Option<PathBuf>,
    }
    #[derive(Deserialize)]
    struct Root {
        root: PathBuf,
    }
    #[derive(Deserialize)]
    struct Archive {
        file: PathBuf,
    }
    Ok(match op {
        "web_updates.read_pointer" => {
            let ReadPointer { payload, channel, host } = de(request)?;
            let read = read_pointer(&payload, &channel).and_then(|pointer| {
                pointer.staged_for(host.or_else(this_mac).as_deref())?;
                Ok(pointer)
            });
            match read {
                Ok(pointer) => json!({ "pointer": pointer }),
                Err(r) => refusal(r),
            }
        }
        "web_updates.open_envelope" => {
            let OpenEnvelope { envelope, keys, ratchet } = de(request)?;
            match open_envelope(&envelope, &keys, ratchet) {
                Ok(payload) => json!({ "ok": true, "payload": payload }),
                Err(r) => refusal(r),
            }
        }
        "web_updates.tree_digest" => {
            let Root { root } = de(request)?;
            match tree_digest(&root) {
                Ok(digest) => json!({ "digest": digest }),
                Err(r) => refusal(r),
            }
        }
        "web_updates.archive_digest" => {
            let Archive { file } = de(request)?;
            match archive_digest(&file) {
                Ok((size, sha256)) => json!({ "size": size, "sha256": sha256 }),
                Err(r) => refusal(r),
            }
        }
        _ => return Err(OpError::Unknown),
    })
}

#[cfg(test)]
#[path = "web_updates_tests.rs"]
mod tests;
