//! `upload-resume`: an upload that goes on where it stopped (PROTOCOL.md `upload-resume`).
//!
//! `upload` writes to a part file and removes it when the channel ends early, so a link that
//! drops at 99 MB of 100 sends all 100 again. Here the phone names its upload (`id`) and says
//! what the bytes hash to (`sha256`); hostd keeps the part under that name and, on every open,
//! answers `{"offset": N}` first: the bytes it holds. The phone sends from N. When all are in,
//! hostd hashes the whole part and saves it (as `upload` does: a new file, nothing replaced)
//! only if it is what the phone said; any other bytes are dropped and the phone starts over.
//!
//! - **Kept where.** `<uploads>/.resume/<phone>/` (0700), `<phone>` a digest of the link's
//!   device id: one phone never continues another's upload. The folder the file is saved to is
//!   resolved on every open, as `upload` does, so a folder that went away refuses before bytes
//!   move.
//! - **Kept how long.** A part or a finished upload's note is forgotten 24 h after it was last
//!   written, and a phone keeps at most [`MAX_KEPT`] of them (the oldest go first).
//! - **Answered once.** A finished upload leaves a note of where it was saved. The phone that
//!   lost the link before it read the answer opens again and gets the same answer, not a
//!   second copy of the file.
//! - **One writer.** A second open of an upload that is still being written is `busy` (the
//!   first channel of a dropped link ends within its timeout); the phone opens again later.

use std::collections::HashSet;
use std::io::Read as _;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock, PoisonError};
use std::time::{Duration, SystemTime};

use bytes::Bytes;
use cmux_mobile_link::ChannelEvent;
use cmux_mobile_link::link::{ChannelReceiver, ChannelSender};
use serde_json::Value;
use sha2::{Digest, Sha256};
use tokio::io::{AsyncSeekExt, AsyncWriteExt};

use crate::config::ServiceConfig;
use crate::services::{Peer, Refusal};
use crate::upload::{create_private_dir, named, publish_upload, upload_folder};

/// How long a part (or a finished upload's note) is kept after its last write.
const KEEP: Duration = Duration::from_secs(24 * 60 * 60);
/// The most parts and notes one phone has kept at once.
const MAX_KEPT: usize = 64;

/// The uploads being written now (`<phone>/<id>`).
fn writing() -> &'static Mutex<HashSet<String>> {
    static WRITING: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
    WRITING.get_or_init(Mutex::default)
}

/// Holds an upload's name in [`writing`] until dropped.
struct Writer(String);

impl Writer {
    fn take(key: String) -> Option<Self> {
        // The value is made only for a name that was free: one made and dropped for a taken name
        // would free the holder's name (and wait on this lock for ever).
        let free = writing().lock().unwrap_or_else(PoisonError::into_inner).insert(key.clone());
        if free { Some(Self(key)) } else { None }
    }
}

impl Drop for Writer {
    fn drop(&mut self) {
        writing().lock().unwrap_or_else(PoisonError::into_inner).remove(&self.0);
    }
}

/// A phone's name for its upload: 8 to 64 ASCII letters, digits or `-` (a UUID).
fn upload_id(args: &Value) -> Result<&str, Refusal> {
    let id = args.get("id").and_then(Value::as_str).unwrap_or_default();
    if (8..=64).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
        Ok(id)
    } else {
        Err(Refusal::new("bad_request", "id must be 8 to 64 letters, digits or dashes"))
    }
}

/// The SHA-256 the phone says its bytes have: 64 hex digits, lowercased.
fn declared_hash(args: &Value) -> Result<String, Refusal> {
    let hash = args.get("sha256").and_then(Value::as_str).unwrap_or_default();
    if hash.len() == 64 && hash.bytes().all(|b| b.is_ascii_hexdigit()) {
        Ok(hash.to_ascii_lowercase())
    } else {
        Err(Refusal::new("bad_request", "sha256 must be 64 hex digits"))
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// `<uploads>/.resume/<phone>`, made private.
fn kept_folder(config: &ServiceConfig, device_id: &str) -> Result<PathBuf, Refusal> {
    let phone = hex(Sha256::digest(device_id.as_bytes()).get(..8).unwrap_or_default());
    let folder = config.uploads_dir.join(".resume").join(phone);
    create_private_dir(&folder)?;
    Ok(folder)
}

/// Forgets what is older than [`KEEP`] and, past [`MAX_KEPT`], the oldest; never `keep`.
fn sweep(folder: &Path, keep: &[&Path], now: SystemTime) {
    let Ok(entries) = std::fs::read_dir(folder) else { return };
    let mut kept: Vec<(SystemTime, PathBuf)> = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if keep.contains(&path.as_path()) {
            continue;
        }
        let modified = entry.metadata().and_then(|m| m.modified()).unwrap_or(SystemTime::UNIX_EPOCH);
        if now.duration_since(modified).is_ok_and(|age| age > KEEP) {
            let _ = std::fs::remove_file(&path);
        } else {
            kept.push((modified, path));
        }
    }
    kept.sort();
    let extra = kept.len().saturating_sub(MAX_KEPT.saturating_sub(keep.len()));
    for (_, path) in kept.iter().take(extra) {
        let _ = std::fs::remove_file(path);
    }
}

/// The SHA-256 of the file at `path`, read a buffer at a time.
fn file_hash(path: &Path) -> std::io::Result<String> {
    let mut file = std::fs::File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buffer = vec![0u8; 1 << 20];
    loop {
        let read = file.read(&mut buffer)?;
        let Some(chunk) = buffer.get(..read).filter(|chunk| !chunk.is_empty()) else { break };
        hasher.update(chunk);
    }
    Ok(hex(&hasher.finalize()))
}

/// Links (or, onto another volume, copies) the finished `part` into `folder` as `name`.
fn publish(folder: &Path, name: &str, part: &Path) -> Result<PathBuf, Refusal> {
    match publish_upload(folder, name, part) {
        Ok(path) => Ok(path),
        // The kept part is on the uploads volume; the folder may be on another one.
        Err(_) => {
            let local = folder.join(format!(".{}.part", uuid::Uuid::new_v4()));
            let copied = std::fs::copy(part, &local)
                .and_then(|_| std::fs::File::open(&local)?.sync_all())
                .map_err(|e| Refusal::new("io", format!("cannot save the upload: {e}")));
            let published = copied.and_then(|()| publish_upload(folder, name, &local));
            let _ = std::fs::remove_file(&local);
            if published.is_ok() {
                let _ = std::fs::remove_file(part);
            }
            published
        }
    }
}

/// `upload-resume` `{name, size, id, sha256, cwd?}`. First frame from hostd: `{"offset": N}`.
/// The phone then sends bytes `N..size`; the answer is `upload`'s (`{"path","size"}`).
pub(crate) async fn receive(
    config: &ServiceConfig,
    peer: &Peer,
    machine: bool,
    args: &Value,
    sender: &ChannelSender,
    mut receiver: ChannelReceiver,
) -> Result<(PathBuf, u64), Refusal> {
    let (name, size, cwd) = named(args)?;
    let id = upload_id(args)?;
    let hash = declared_hash(args)?;
    let folder = upload_folder(config, peer, cwd, machine).await?;
    let kept = kept_folder(config, &peer.device_id)?;
    let _writer = Writer::take(format!("{}/{id}", kept.display()))
        .ok_or_else(|| Refusal::new("busy", "this upload is still being written by an earlier link"))?;
    // The size and hash are part of the name: the same id with other bytes starts a new part.
    let stem = format!("{id}.{size}.{}", hash.get(..16).unwrap_or_default());
    let (part, done) = (kept.join(format!("{stem}.part")), kept.join(format!("{stem}.done")));
    sweep(&kept, &[&part, &done], SystemTime::now());

    // Saved already (the link dropped before the phone read the answer): the same answer.
    if let Ok(saved) = std::fs::read_to_string(&done) {
        let saved = PathBuf::from(saved);
        if std::fs::metadata(&saved).is_ok_and(|m| m.is_file() && m.len() == size) {
            let _ = sender.send(Bytes::from(serde_json::json!({"offset": size}).to_string())).await;
            return Ok((saved, size));
        }
        let _ = std::fs::remove_file(&done);
    }

    let mut file = tokio::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .custom_flags(libc::O_NOFOLLOW)
        .mode(0o600)
        .open(&part)
        .await
        .map_err(|e| Refusal::new("io", format!("cannot create the upload: {e}")))?;
    let mut have = file.metadata().await.map_err(|e| Refusal::new("io", e.to_string()))?.len();
    if have > size {
        file.set_len(0).await.map_err(|e| Refusal::new("io", e.to_string()))?;
        have = 0;
    }
    file.seek(std::io::SeekFrom::Start(have)).await.map_err(|e| Refusal::new("io", e.to_string()))?;
    if sender.send(Bytes::from(serde_json::json!({"offset": have}).to_string())).await.is_err() {
        return Err(Refusal::new("interrupted", "the upload stopped; it goes on from where it is"));
    }

    let received: Result<(), Refusal> = async {
        while have < size {
            match receiver.recv().await {
                Some(ChannelEvent::Data(bytes)) => {
                    if bytes.len() as u64 > size.saturating_sub(have) {
                        return Err(Refusal::new("bad_request", "more bytes than the declared size"));
                    }
                    file.write_all(&bytes).await.map_err(|e| Refusal::new("io", e.to_string()))?;
                    have += bytes.len() as u64;
                }
                // The link dropped or the phone stopped: what arrived is kept.
                _ => {
                    return Err(Refusal::new(
                        "interrupted",
                        "the upload stopped; it goes on from where it is",
                    ));
                }
            }
        }
        Ok(())
    }
    .await;
    let flushed = file.flush().await;
    if let Err(refusal) = received {
        if refusal.code != "interrupted" {
            let _ = std::fs::remove_file(&part);
        }
        return Err(refusal);
    }
    flushed.map_err(|e| Refusal::new("io", e.to_string()))?;
    file.sync_all().await.map_err(|e| Refusal::new("io", e.to_string()))?;
    drop(file);

    let hashed = {
        let part = part.clone();
        tokio::task::spawn_blocking(move || file_hash(&part)).await
    };
    match hashed {
        Ok(Ok(actual)) if actual == hash => {}
        Ok(Ok(_)) => {
            let _ = std::fs::remove_file(&part);
            return Err(Refusal::new(
                "hash_mismatch",
                "the upload's bytes are not the file's; send it again",
            ));
        }
        _ => return Err(Refusal::new("io", "cannot read the upload back")),
    }
    let path = publish(&folder, &name, &part)?;
    // Best effort: without the note a lost answer costs a second copy, never a wrong file.
    let _ = std::fs::write(&done, path.to_string_lossy().as_bytes());
    Ok((path, size))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ids_and_hashes_are_checked() {
        let ok = serde_json::json!({"id": "3f2c9a1e-aaaa-bbbb", "sha256": "AB".repeat(32)});
        assert_eq!(upload_id(&ok).unwrap(), "3f2c9a1e-aaaa-bbbb");
        assert_eq!(declared_hash(&ok).unwrap(), "ab".repeat(32));
        for id in ["short", "../../etc/passwd", "has space 1234", &"a".repeat(65)] {
            assert!(upload_id(&serde_json::json!({"id": id})).is_err(), "{id}");
        }
        for hash in ["", "zz", &"g".repeat(64), &"a".repeat(63)] {
            assert!(declared_hash(&serde_json::json!({"sha256": hash})).is_err(), "{hash}");
        }
    }

    #[test]
    fn a_sweep_forgets_the_old_and_the_many_but_never_the_open_one() {
        let folder = tempfile::tempdir().unwrap();
        let now = SystemTime::now();
        let old = folder.path().join("old.part");
        std::fs::write(&old, "x").unwrap();
        let open = folder.path().join("open.part");
        std::fs::write(&open, "x").unwrap();
        // Two days on, the old one is gone; the one being opened stays whatever its age.
        sweep(folder.path(), &[&open], now + Duration::from_secs(48 * 60 * 60));
        assert!(!old.exists() && open.exists());
        for index in 0..MAX_KEPT + 5 {
            std::fs::write(folder.path().join(format!("{index}.part")), "x").unwrap();
        }
        sweep(folder.path(), &[&open], now);
        assert!(open.exists());
        assert_eq!(std::fs::read_dir(folder.path()).unwrap().count(), MAX_KEPT);
    }

    #[test]
    fn a_file_hashes_as_its_bytes() {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("a");
        std::fs::write(&path, b"abc").unwrap();
        assert_eq!(
            file_hash(&path).unwrap(),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn one_writer_at_a_time() {
        let first = Writer::take("phone/upload-one".into());
        assert!(first.is_some());
        assert!(Writer::take("phone/upload-one".into()).is_none());
        drop(first);
        assert!(Writer::take("phone/upload-one".into()).is_some());
    }
}
