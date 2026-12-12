//! `upload`: a file from the phone, streamed to a new file on this Mac.
//!
//! A phone's upload goes to any folder of this Mac it names (T45, Aziz, 2026-12-06: "remove every
//! single thing that blocks the phone from doing something on the mac"), except one macOS guards
//! while the app has no Full Disk Access (no privacy prompt from a phone). A machine peer keeps
//! the rule a phone had before T45: a folder of one of the Mac's tabs, or inside a shared root.
//!
//! `upload-resume` is the same upload that goes on after a link drop (PROTOCOL.md `upload-resume`):
//! the phone names it (`id`) and says its bytes' SHA-256; the Mac keeps what arrived under that
//! name, says how much it holds before the phone sends anything, and saves the file only when
//! the whole of it hashes to what the phone said.

use std::path::{Path, PathBuf};

use bytes::Bytes;
use cmux_mobile_link::ChannelEvent;
use cmux_mobile_link::link::{ChannelReceiver, ChannelSender};
use serde_json::Value;
use tokio::io::AsyncWriteExt;

use crate::config::ServiceConfig;
use crate::services::{Peer, Refusal, confine, safe_file_name};

/// The folder an `upload` writes to. With `cwd`: `<cwd>/.cmux/attachments/phone-<session>`,
/// next to acpmux's own attachments, so the agent of that workspace reads it without leaving
/// its folder. Without: `<uploads>/<session>`. A phone's `cwd` is any folder of this Mac (T45),
/// except one macOS guards while the app has no Full Disk Access and no tab of the Mac is in it
/// (no privacy prompt from a phone); a `machine` peer's is a folder of one of the Mac's tabs, or
/// inside a shared root.
pub(crate) async fn upload_folder(
    config: &ServiceConfig,
    peer: &Peer,
    cwd: Option<&str>,
    machine: bool,
) -> Result<PathBuf, Refusal> {
    let session: String =
        peer.session_id.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').take(36).collect();
    if session.is_empty() {
        return Err(Refusal::new("bad_request", "no link session"));
    }
    let Some(cwd) = cwd else {
        let folder = config.uploads_dir.join(&session);
        create_private_dir(&config.uploads_dir)?;
        create_private_dir(&folder)?;
        return Ok(folder);
    };
    if !cwd.starts_with('/') || cwd.chars().any(char::is_control) {
        return Err(Refusal::new("bad_request", "cwd must be an absolute folder"));
    }
    let canonical = if machine {
        let canonical =
            std::fs::canonicalize(cwd).map_err(|_| Refusal::new("not_found", "no such folder"))?;
        let in_roots = confine(&config.file_roots, &canonical).is_ok();
        if !in_roots && !crate::services::daemon_folders(config).await?.contains(&canonical) {
            return Err(Refusal::new("forbidden", "cwd is not the folder of a tab on this Mac"));
        }
        canonical
    } else {
        phone_upload_folder(config, cwd).await?
    };
    if !canonical.is_dir() {
        return Err(Refusal::new("bad_request", "cwd is not a folder"));
    }
    let folder = canonical.join(".cmux").join("attachments").join(format!("phone-{session}"));
    std::fs::create_dir_all(&folder)
        .map_err(|e| Refusal::new("io", format!("cannot create the upload folder: {e}")))?;
    // `.cmux` or `attachments` may be a symlink out of the workspace.
    let resolved =
        std::fs::canonicalize(&folder).map_err(|_| Refusal::new("io", "upload folder vanished"))?;
    if !resolved.starts_with(&canonical) {
        return Err(Refusal::new("forbidden", "the upload folder leaves the workspace"));
    }
    Ok(resolved)
}

/// A phone's upload `cwd`, resolved. A folder of one of the Mac's tabs, or inside a shared root,
/// resolves as it always did; any other folder resolves one component at a time through
/// `folders::Scope`, which refuses a folder macOS guards before hostd looks inside it.
async fn phone_upload_folder(config: &ServiceConfig, cwd: &str) -> Result<PathBuf, Refusal> {
    let scope = crate::folders::Scope::current()?;
    let lexical = scope.requested(cwd)?;
    let tabs = crate::services::daemon_folders(config).await.unwrap_or_default();
    let shared = tabs.contains(&lexical) || config.file_roots.iter().any(|root| lexical.starts_with(root));
    if shared {
        std::fs::canonicalize(&lexical).map_err(|_| Refusal::new("not_found", "no such folder"))
    } else {
        scope.resolve(&lexical)
    }
}

pub(crate) fn create_private_dir(path: &Path) -> Result<(), Refusal> {
    use std::os::unix::fs::DirBuilderExt;
    match std::fs::DirBuilder::new().recursive(true).mode(0o700).create(path) {
        Ok(()) => Ok(()),
        Err(e) => Err(Refusal::new("io", format!("cannot create {}: {e}", path.display()))),
    }
}

/// `<folder>/<name>`, or `<stem> 2.<ext>`, ... when that name is taken:
/// links `part` there without replacing anything.
pub(crate) fn publish_upload(folder: &Path, name: &str, part: &Path) -> Result<PathBuf, Refusal> {
    let (stem, extension) = match name.rfind('.') {
        Some(dot) if dot > 0 => (&name[..dot], &name[dot..]),
        _ => (name, ""),
    };
    for attempt in 1..=999 {
        let candidate = if attempt == 1 {
            folder.join(name)
        } else {
            folder.join(format!("{stem} {attempt}{extension}"))
        };
        match std::fs::hard_link(part, &candidate) {
            Ok(()) => {
                let _ = std::fs::remove_file(part);
                return Ok(candidate);
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(Refusal::new("io", format!("cannot save the upload: {e}"))),
        }
    }
    Err(Refusal::new("io", "too many files with that name"))
}

/// `upload` `{name, size, cwd?}`: the phone sends exactly `size` bytes as
/// data frames; hostd writes them to a new file of the upload folder
/// ([`upload_folder`]) and answers one data frame `{"path","size"}`, then
/// closes with `eof`. A refusal is answered `{"error","message"}` before the
/// channel closes with that code. Nothing is overwritten, nothing is
/// executed, and a short or long upload leaves no file. Any `size` is
/// accepted: the bytes stream to disk as they arrive (attachments have no
/// size cap). `size` may be a JSON number or a decimal string (the app's
/// channel arguments are strings).
pub(crate) async fn serve(
    config: &ServiceConfig,
    peer: &Peer,
    machine: bool,
    resumable: bool,
    args: &Value,
    sender: &ChannelSender,
    receiver: ChannelReceiver,
) -> Result<(), Refusal> {
    let received = if resumable {
        crate::upload_resume::receive(config, peer, machine, args, sender, receiver).await
    } else {
        receive_upload(config, peer, machine, args, receiver).await
    };
    match received {
        Ok((path, size)) => {
            tracing::info!(size, phone = peer.device_id, "upload saved");
            let reply = serde_json::json!({"path": path.to_string_lossy(), "size": size}).to_string();
            let _ = sender.send(Bytes::from(reply)).await;
            Ok(())
        }
        Err(refusal) => {
            let reply = serde_json::json!({"error": refusal.code, "message": refusal.reason}).to_string();
            let _ = sender.send(Bytes::from(reply)).await;
            Err(refusal)
        }
    }
}

/// An upload's `name` (made safe), `size` and `cwd` from its channel args.
pub(crate) fn named(args: &Value) -> Result<(String, u64, Option<&str>), Refusal> {
    let name = args
        .get("name")
        .and_then(Value::as_str)
        .ok_or_else(|| Refusal::new("bad_request", "missing name"))?;
    let size = match args.get("size") {
        Some(Value::Number(number)) => number.as_u64(),
        Some(Value::String(text)) => text.parse().ok(),
        _ => None,
    }
    .ok_or_else(|| Refusal::new("bad_request", "missing size"))?;
    let cwd = args.get("cwd").and_then(Value::as_str).filter(|cwd| !cwd.is_empty());
    Ok((safe_file_name(name), size, cwd))
}

async fn receive_upload(
    config: &ServiceConfig,
    peer: &Peer,
    machine: bool,
    args: &Value,
    mut receiver: ChannelReceiver,
) -> Result<(PathBuf, u64), Refusal> {
    let (name, size, cwd) = named(args)?;
    let folder = upload_folder(config, peer, cwd, machine).await?;
    let part = folder.join(format!(".{}.part", uuid::Uuid::new_v4()));
    let mut file = tokio::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&part)
        .await
        .map_err(|e| Refusal::new("io", format!("cannot create the upload: {e}")))?;
    let received = async {
        let mut received: u64 = 0;
        while received < size {
            match receiver.recv().await {
                Some(ChannelEvent::Data(bytes)) => {
                    received += bytes.len() as u64;
                    if received > size {
                        return Err(Refusal::new("bad_request", "more bytes than the declared size"));
                    }
                    file.write_all(&bytes).await.map_err(|e| Refusal::new("io", e.to_string()))?;
                }
                _ => return Err(Refusal::new("bad_request", "the upload ended early")),
            }
        }
        file.flush().await.map_err(|e| Refusal::new("io", e.to_string()))?;
        file.sync_all().await.map_err(|e| Refusal::new("io", e.to_string()))?;
        Ok(())
    }
    .await;
    drop(file);
    if let Err(refusal) = received {
        let _ = std::fs::remove_file(&part);
        return Err(refusal);
    }
    let path = publish_upload(&folder, &name, &part).inspect_err(|_| {
        let _ = std::fs::remove_file(&part);
    })?;
    Ok((path, size))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn publish_never_replaces() {
        let folder = tempfile::tempdir().unwrap();
        std::fs::write(folder.path().join("a.txt"), "old").unwrap();
        let part = folder.path().join(".x.part");
        std::fs::write(&part, "new").unwrap();
        let path = publish_upload(folder.path(), "a.txt", &part).unwrap();
        assert_eq!(path, folder.path().join("a 2.txt"));
        assert_eq!(std::fs::read_to_string(folder.path().join("a.txt")).unwrap(), "old");
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "new");
        assert!(!part.exists());
    }
}
