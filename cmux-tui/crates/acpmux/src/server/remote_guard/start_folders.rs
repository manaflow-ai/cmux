//! Part of `remote_guard.rs`: the folders a remote connection's chat may start in. The checks'
//! refusals, the roots a Web connection may work in (`web_roots`), and the folder a peer's chat
//! that names none gets (`peer_scratch`, `cloud_chat_folder_under`).

use super::agent_home_folder::mark_made_by_acpmux;
use super::chat_folder::{CHAT_FOLDER_REASON, ChatFolderFault, chat_folder_fault, repair_writable};
use super::folder_path::canonical_dir;
use super::hint::{CWD_MISSING, CWD_OUTSIDE_ROOTS};
use super::peer_folder::{PeerFolder, guarded_roots, peer_folder};
use crate::rpc::RpcError;
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

pub(super) fn check_peer_start_folders(params: &Value) -> Result<(), RpcError> {
    let absolute_path = |value: &Value| {
        value.as_str().is_some_and(|s| Path::new(s).is_absolute() && !s.contains('\0'))
    };
    if let Some(cwd) = params.get("cwd").filter(|v| !v.is_null())
        && !absolute_path(cwd)
    {
        return Err(folder_refused("cwd"));
    }
    if let Some(dirs) = params.get("additionalDirectories").filter(|v| !v.is_null())
        && !dirs.as_array().is_some_and(|dirs| dirs.iter().all(absolute_path))
    {
        return Err(folder_refused("additionalDirectories"));
    }
    Ok(())
}

pub(super) fn folder_refused(field: &str) -> RpcError {
    RpcError::invalid_params(format!(
        "{field} is refused: from a WebSocket connection it must be an absolute path to an existing directory"
    ))
    .with_data(serde_json::json!({"reason": CWD_MISSING, "field": field}))
}

/// The folder a proven peer's `session/new` with no `cwd` runs in (`peer_folder`). On a Cloud
/// machine it is a durable per-chat location, `~/chats/<id>`: the temporary folder does not
/// outlive a reboot, and a chat a device started there could not go on after one. Peers of other
/// machines retain the owner-only temporary scratch root.
pub(super) async fn peer_scratch(params: &Value, cloud_peer: bool) -> Result<String, RpcError> {
    let name = params
        .pointer("/_meta/acpmux/name")
        .or_else(|| params.get("name"))
        .and_then(Value::as_str)
        .map(scratch_name)
        .filter(|n| !n.is_empty())
        // No name: one only acpmux makes, so the trust gate takes the folder as acpmux's own
        // (`trust::get`). A name the caller gave still asks.
        .unwrap_or_else(crate::hub::worktree_care::scratch::session_chat_name);
    let (dir, temp) = match peer_folder(name, cloud_peer, crate::cloud_host::is_cloud_vm()) {
        PeerFolder::Chats(name) => (cloud_chat_folder(&name).await?, false),
        PeerFolder::Temp(name) => (peer_scratch_root()?.join(name), true),
    };
    let failed = |why: String| {
        RpcError::invalid_params(format!("the peer's scratch folder could not be made: {why}"))
    };
    // `cloud_chat_folder` creates the stable directory itself and retries
    // must reuse it. The legacy peer scratch path remains fresh per name.
    if temp {
        let dir = dir.clone();
        let made = tokio::task::spawn_blocking(move || {
            crate::home_fs::create_dir_all(&dir, 0o700)?;
            mark_made_by_acpmux(&dir)
        })
        .await;
        made.map_err(|e| failed(e.to_string()))?.map_err(|e| failed(e.to_string()))?;
    }
    crate::config::private_state_dir(&dir).map_err(|e| failed(e.to_string()))?;
    canonical_dir(&dir.to_string_lossy()).await.ok_or_else(|| folder_refused("cwd"))
}

async fn cloud_chat_folder(name: &str) -> Result<PathBuf, RpcError> {
    let home = dirs::home_dir()
        .ok_or_else(|| RpcError::invalid_params("the Cloud machine has no home folder"))?;
    let name = name.to_owned();
    tokio::task::spawn_blocking(move || cloud_chat_folder_under(&home, &name)).await.map_err(
        |error| {
            RpcError::invalid_params(format!("the Cloud chat folder could not be made: {error}"))
        },
    )?
}

pub(crate) fn cloud_chat_folder_under(
    home: &std::path::Path,
    name: &str,
) -> Result<PathBuf, RpcError> {
    let chats = home.join("chats");
    let dir = chats.join(name);
    // A host-side fault, named as such (`CHAT_FOLDER_REASON`), so the machine that placed the
    // start passes this host over for a while (`placement/reach.rs` `refused_start`).
    let failed = |why: String| {
        RpcError::invalid_params(format!("the Cloud chat folder could not be made: {why}"))
            .with_data(serde_json::json!({"reason": CHAT_FOLDER_REASON}))
    };
    let usable = |path: &PathBuf, metadata: &std::fs::Metadata| match chat_folder_fault(metadata) {
        None => Ok(()),
        Some(ChatFolderFault::Writable(_)) if repair_writable(path) => Ok(()),
        Some(fault) => Err(failed(fault.describe(path))),
    };
    for path in [&chats, &dir] {
        match std::fs::symlink_metadata(path) {
            Ok(metadata) => usable(path, &metadata)?,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                let mut builder = std::fs::DirBuilder::new();
                #[cfg(unix)]
                std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
                match builder.create(path) {
                    // Another first chat made it since the look above: it is held to the same rules.
                    Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                        let metadata = std::fs::symlink_metadata(path)
                            .map_err(|error| failed(error.to_string()))?;
                        usable(path, &metadata)?;
                    }
                    made => made.map_err(|error| failed(error.to_string()))?,
                }
            }
            Err(error) => return Err(failed(error.to_string())),
        }
    }
    // Marked as made by acpmux for this chat, so a remote Claude session may start in it
    // (`hub/remote_cwd.rs` `chat_folder`); a folder from before the marker gets it here too.
    mark_made_by_acpmux(&dir).map_err(|e| failed(e.to_string()))?;
    Ok(dir)
}

fn peer_scratch_root() -> Result<PathBuf, RpcError> {
    static ROOT: OnceLock<Result<PathBuf, String>> = OnceLock::new();
    ROOT.get_or_init(|| {
        // The trust rule reads the same path (`trust::Paths::peer_scratch`).
        let root = crate::trust::peer_scratch_root();
        let mut builder = std::fs::DirBuilder::new();
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        builder.create(&root).map_err(|e| format!("{}: {e}", root.display())).and_then(|_| {
            crate::config::private_state_dir(&root).map(|_| root).map_err(|e| e.to_string())
        })
    })
    .clone()
    .map_err(|e| {
        RpcError::invalid_params(format!("the peer's scratch root could not be made: {e}"))
    })
}

/// A session name as one folder name: letters, digits, `.`, `-` and `_`; anything
/// else is `-`, and no name of dots only.
fn scratch_name(name: &str) -> String {
    let n: String = name
        .chars()
        .take(80)
        .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') { c } else { '-' })
        .collect();
    if n.chars().all(|c| c == '.') { String::new() } else { n }
}

pub(super) fn outside_roots(field: &str) -> RpcError {
    RpcError::invalid_params(format!(
        "{field} is refused: a remote WebSocket connection may use only a known project or a configured webRoots folder"
    ))
    .with_data(serde_json::json!({"reason": CWD_OUTSIDE_ROOTS, "field": field}))
}

/// The folders a Web connection may work in: `webRoots` from config.json,
/// the known projects (every local session's cwd) and the workspace folders
/// the person's app set (`_acpmux/workspace_roots_set`), each in the
/// filesystem's own spelling. A root that is `/`, the home directory or any
/// ancestor of it is dropped: one session started in `~` must not open
/// `~/.ssh` or `~/Library` to the Web. Compared by path components.
pub(super) async fn web_roots(hub: &std::sync::Arc<crate::hub::Hub>) -> Vec<std::path::PathBuf> {
    let mut raw: Vec<String> = hub.config.read().await.web_roots.clone();
    raw.extend(
        hub.sessions()
            .iter()
            .map(|s| s.read_meta(|m| m.cwd.clone()).to_string_lossy().into_owned()),
    );
    // The folders of the workspaces the person's app lists now (its own
    // daemon's tabs, `_acpmux/workspace_roots_set`), under the same guards.
    raw.extend(hub.person.workspace_roots());
    raw.sort();
    raw.dedup();
    guarded_roots(raw).await
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "../remote_guard_cloud_chat_tests.rs"]
mod cloud_chat_tests;
