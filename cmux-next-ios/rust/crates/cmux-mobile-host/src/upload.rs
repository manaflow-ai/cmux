//! `upload`: a file from the phone, streamed to a new file on this Mac.
//!
//! A phone's upload goes to any folder of this Mac it names (T45, Aziz, 2026-12-06: "remove every
//! single thing that blocks the phone from doing something on the mac"). Never fewer rights than
//! the Mac app, never a prompt from a phone: a folder macOS guards that the app may not open
//! without asking (no Full Disk Access, no grant of its own: `folders::Scope::closed`) is never
//! touched, a tab's folder or a Chat Folder too; the upload completes in the phone's private
//! uploads folder instead, as one with no folder does. A machine peer keeps the rule a phone had
//! before T45: a folder of one of the Mac's tabs, or inside a shared root.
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
/// its folder. Without: `<uploads>/<session>`. A phone's `cwd` is any folder of this Mac (T45);
/// one inside a folder macOS guards that the app may not open without asking is never touched,
/// and the upload goes to `<uploads>/<session>` (no privacy prompt from a phone, so the upload
/// never waits for a click on the Mac). A `machine` peer's is a folder of one of the Mac's tabs,
/// or inside a shared root.
pub(crate) async fn upload_folder(
    config: &ServiceConfig,
    peer: &Peer,
    cwd: Option<&str>,
    machine: bool,
) -> Result<PathBuf, Refusal> {
    upload_folder_in(config, peer, cwd, machine, crate::folders::Scope::current_async()).await
}

/// [`upload_folder`] with the phone's folder scope from `scope` (this Mac's, or a test's),
/// awaited only for a phone's `cwd`.
pub(crate) async fn upload_folder_in(
    config: &ServiceConfig,
    peer: &Peer,
    cwd: Option<&str>,
    machine: bool,
    scope: impl std::future::Future<Output = Result<crate::folders::Scope, Refusal>>,
) -> Result<PathBuf, Refusal> {
    let session: String =
        peer.session_id.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').take(36).collect();
    if session.is_empty() {
        return Err(Refusal::new("bad_request", "no link session"));
    }
    if let Some(cwd) = cwd
        && (!cwd.starts_with('/') || cwd.chars().any(char::is_control))
    {
        return Err(Refusal::new("bad_request", "cwd must be an absolute folder"));
    }
    let private = || -> Result<PathBuf, Refusal> {
        let folder = config.uploads_dir.join(&session);
        create_private_dir(&config.uploads_dir)?;
        create_private_dir(&folder)?;
        Ok(folder)
    };
    let Some(cwd) = cwd else { return private() };
    let canonical = if machine {
        let canonical =
            std::fs::canonicalize(cwd).map_err(|_| Refusal::new("not_found", "no such folder"))?;
        let in_roots = confine(&config.file_roots, &canonical).is_ok();
        if !in_roots && !crate::services::daemon_folders(config).await?.contains(&canonical) {
            return Err(Refusal::new("forbidden", "cwd is not the folder of a tab on this Mac"));
        }
        canonical
    } else {
        let scope = scope.await?;
        // A phone's cwd inside a protected folder that does not open, or whose `.cmux` links into
        // one: the private folder instead, the cwd untouched.
        match phone_upload_folder(&scope, cwd)? {
            Some(canonical) if !links_into_closed(&scope, &canonical) => canonical,
            _ => return private(),
        }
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

/// A phone's upload `cwd`, resolved one component at a time through `folders::Scope`, a tab's
/// folder or a Chat Folder like any other: each prefix and link target is checked before hostd
/// looks at it. `None` when it is inside a protected folder that does not open without asking
/// (the upload goes to the private folder, untouched by macOS's prompt).
fn phone_upload_folder(scope: &crate::folders::Scope, cwd: &str) -> Result<Option<PathBuf>, Refusal> {
    let lexical = scope.requested(cwd)?;
    match scope.resolve(&lexical) {
        Ok(resolved) => Ok(Some(resolved)),
        Err(refusal) if refusal.code == "privacy" => {
            tracing::info!("a phone upload's folder is protected: saved to its private folder");
            Ok(None)
        }
        Err(refusal) => Err(refusal),
    }
}

/// Whether `<cwd>/.cmux/attachments` (as far as it exists) leads into a protected folder that
/// does not open: then hostd never creates or writes there.
fn links_into_closed(scope: &crate::folders::Scope, cwd: &Path) -> bool {
    [cwd.join(".cmux"), cwd.join(".cmux").join("attachments")]
        .iter()
        .any(|path| scope.resolve(path).is_err_and(|refusal| refusal.code == "privacy"))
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

    fn config(base: &Path, file_roots: Vec<PathBuf>) -> ServiceConfig {
        ServiceConfig {
            tui_socket_dir: base.to_path_buf(),
            default_session: "main".into(),
            default_socket: Some(base.join("gone.sock")),
            file_roots,
            acpmux: crate::config::AcpmuxTarget::Fixed { url: "ws://127.0.0.1:1".into(), token: None },
            pairing: None,
            agent_tab_host: None,
            uploads_dir: base.join("uploads"),
            chief_socket: None,
            browser: crate::browser::BrowserConfig::default(),
            surface: Default::default(),
        }
    }

    fn peer() -> Peer {
        Peer { device_id: "phone".into(), session_id: "s-1".into(), video: None, session_exposure: None }
    }

    /// A fake home with a project in Documents (a tab's folder, and a Chat Folder).
    fn home() -> (tempfile::TempDir, PathBuf, PathBuf) {
        let dir = tempfile::Builder::new().prefix("home-").tempdir().unwrap();
        let home = crate::services::stored_spelling(dir.path()).unwrap();
        let project = home.join("Documents/project");
        std::fs::create_dir_all(&project).unwrap();
        std::fs::create_dir_all(home.join("code")).unwrap();
        (dir, home, project)
    }

    fn scope(home: &Path, documents: bool) -> crate::folders::Scope {
        crate::folders::Scope::probe(home.to_path_buf(), false, move |service| {
            documents && service == "kTCCServiceSystemPolicyDocumentsFolder"
        })
    }

    /// A phone's upload to a tab folder in Documents, while the app has no Documents grant and no
    /// Full Disk Access, created `.cmux/attachments` there: macOS asked the person on the Mac and
    /// the upload waited for the click. It completes in the private uploads folder now, the tab
    /// folder untouched; with the grant it lands next to the tab's agent as before.
    #[tokio::test]
    async fn a_phone_upload_to_a_protected_tab_folder_never_waits_on_a_prompt() {
        let (dir, home, project) = home();
        // The tab folder is a Chat Folder too: still never touched.
        let config = config(dir.path(), vec![project.clone()]);
        let cwd = project.to_str().unwrap();
        let folder = upload_folder_in(&config, &peer(), Some(cwd), false, async { Ok(scope(&home, false)) })
            .await
            .unwrap();
        assert_eq!(folder, dir.path().join("uploads/s-1"));
        assert!(!project.join(".cmux").exists(), "the protected tab folder was touched");
        let granted = upload_folder_in(&config, &peer(), Some(cwd), false, async { Ok(scope(&home, true)) })
            .await
            .unwrap();
        assert_eq!(granted, project.join(".cmux/attachments/phone-s-1"));
        assert!(granted.is_dir());
    }

    /// A folder outside the protected ones whose `.cmux` links into one: the private folder too.
    #[tokio::test]
    async fn a_phone_upload_never_follows_cmux_into_a_protected_folder() {
        let (dir, home, project) = home();
        let config = config(dir.path(), Vec::new());
        std::os::unix::fs::symlink(&project, home.join("code/.cmux")).unwrap();
        let cwd = home.join("code");
        let folder =
            upload_folder_in(&config, &peer(), cwd.to_str(), false, async { Ok(scope(&home, false)) })
                .await
                .unwrap();
        assert_eq!(folder, dir.path().join("uploads/s-1"));
        assert!(!project.join("attachments").exists());
    }

    /// A machine peer keeps its rule: a Chat Folder in Documents is its upload folder.
    #[tokio::test]
    async fn a_machine_upload_keeps_its_rules() {
        let (dir, home, project) = home();
        let config = config(dir.path(), vec![project.clone()]);
        let folder =
            upload_folder_in(&config, &peer(), project.to_str(), true, async { Ok(scope(&home, false)) })
                .await
                .unwrap();
        assert_eq!(folder, project.join(".cmux/attachments/phone-s-1"));
    }
}
