//! Part of `transfer_pull.rs`. A hub move carries the chat's folder as the ssh move does: a plain
//! folder's files (`session_move_files.rs`), a checkout with no `origin` as its git bundle
//! (`session_move.rs` `BUNDLE_SCRIPT`), and a checkout's uncommitted work as its carry
//! (`session_move_carry.rs`). Before, the hub made the folder only: an empty plain folder, a
//! clean worktree of the pushed branch, and a checkout with no origin was refused. Leo,
//! 2026-12-09, of moving a chat between his Macs: "do we want to eb able to do mac to mac
//! transfers? i kinda almost feel like we should."
//!
//! The payload goes the way a large manifest does ([`super::pull_manifest`]): the source's
//! client builds it (`session_move_hub_folder.rs`) and hands its file to the source daemon,
//! which keeps it in the move's directory ([`FOLDER_FILE`], [`adopt`]) and names it in the body
//! as `folderPull: {transferId, bytes, sha256, files?, bundle?: {commit}, carry?: {base}}`. The
//! target reads it over the move's circuit (method `folder`, [`page`]), checks its size and
//! hash ([`pull`]), and makes the folder from it ([`make`]) with the ssh move's own scripts, run
//! here. A body with `folderPull` is version [`FOLDER_PULL_WIRE_VERSION`]: a target too old to
//! make a folder from it refuses the move, which gives the chat back on the source, instead of
//! landing it in an empty folder.

use super::*;
use crate::cli::session_move_carry::Carry;
use crate::session_move_plan::Folder;

/// The control body version of a `move` whose folder contents the target pulls.
pub const FOLDER_PULL_WIRE_VERSION: u64 = 3;
/// The file in a move's directory holding the folder payload a target pulls.
pub(super) const FOLDER_FILE: &str = "hub-folder.tar";
/// The most bytes a folder payload may hold, on either side: a plain folder's pack stays under
/// its own bound (`session_move_files.rs` `MAX_BYTES`); a repository's bundle may be larger.
pub const MAX_FOLDER_PULL: u64 = 1 << 30;
/// The prefix of the file a client hands to its daemon (`session_move_hub_folder.rs`): the
/// daemon takes no other path.
pub const PAYLOAD_PREFIX: &str = "acpmux-hub-folder-";
/// One `folder` page: its base64 fits a circuit frame ([`MAX_FRAME`]) with room.
const FOLDER_PAGE: u64 = 1 << 20;

/// The payload's members, by name, as [`pull`] reads them.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Payload {
    /// A plain folder's pack (`files::pack_folder`).
    pub files: Option<Vec<u8>>,
    /// A checkout with no origin: its HEAD commit and bundle.
    pub bundle: Option<(String, Vec<u8>)>,
    /// The checkout's uncommitted work, read against its HEAD.
    pub carry: Option<Carry>,
}

/// The carry's parts as payload members, in [`Carry`]'s order.
pub(crate) const CARRY_MEMBERS: [&str; 6] = [
    "carry/staged",
    "carry/patch",
    "carry/intent",
    "carry/intent-placeholders",
    "carry/paths",
    "carry/recovery-paths",
];

/// `carry`'s byte fields, in [`CARRY_MEMBERS`]'s order.
pub(crate) fn carry_parts(carry: &Carry) -> [&[u8]; 6] {
    [
        &carry.staged_patch,
        &carry.patch,
        &carry.intent_to_add,
        &carry.intent_placeholders,
        &carry.affected_paths,
        &carry.recovery_paths,
    ]
}

/// The payload file of `members`: a tar of each, by name.
pub(crate) fn archive(members: &[(&str, &[u8])]) -> std::io::Result<Vec<u8>> {
    let mut out = Vec::new();
    {
        let mut tar = tar::Builder::new(&mut out);
        for (name, bytes) in members {
            let mut header = tar::Header::new_ustar();
            header.set_size(bytes.len() as u64);
            header.set_mode(0o600);
            header.set_cksum();
            tar.append_data(&mut header, name, *bytes)?;
        }
        tar.finish()?;
    }
    Ok(out)
}

/// The source daemon takes the client's payload file `path` into the move's directory `dir` and
/// answers the body's `folderPull`: `meta` (what the payload holds) with its size and hash.
pub(super) fn adopt(
    dir: &Path,
    transfer_id: &str,
    path: &Path,
    meta: Option<&Value>,
) -> Result<Value, RpcError> {
    let named = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
    if !path.is_absolute() || !named.starts_with(PAYLOAD_PREFIX) {
        return Err(RpcError::invalid_params("transfer_hub: `folderPayload` names no payload"));
    }
    let kept = dir.join(FOLDER_FILE);
    if std::fs::rename(path, &kept).is_err() {
        std::fs::copy(path, &kept)
            .map_err(|e| RpcError::internal(format!("transfer: folder payload: {e}")))?;
        let _ = std::fs::remove_file(path);
    }
    let bytes = std::fs::read(&kept)
        .map_err(|e| RpcError::internal(format!("transfer: folder payload: {e}")))?;
    if bytes.is_empty() || bytes.len() as u64 > MAX_FOLDER_PULL {
        let _ = std::fs::remove_file(&kept);
        return Err(pull_error(
            "size",
            format!(
                "the folder's contents are {} MiB, over the {} MiB a move over the hub carries",
                bytes.len() >> 20,
                MAX_FOLDER_PULL >> 20
            ),
        )
        .with_data(json!({"refused": true, "reason": "transfer.size"})));
    }
    let mut reference = meta.filter(|m| m.is_object()).cloned().unwrap_or_else(|| json!({}));
    reference.set("transferId", json!(transfer_id));
    reference.set("bytes", json!(bytes.len()));
    reference.set("sha256", json!(crate::sha256::sha256_hex(&bytes)));
    Ok(reference)
}

/// One `folder` page of the move directory `dir` (method `folder` of the circuit).
pub(super) fn page(dir: &Path, params: &Value) -> Result<Value, RpcError> {
    use base64::Engine as _;
    use std::io::{Read as _, Seek as _};
    let mut file = std::fs::File::open(dir.join(FOLDER_FILE))
        .map_err(|_| pull_error("unknown", "this move carries no folder contents"))?;
    let len = file.metadata().map(|m| m.len()).unwrap_or(0);
    let offset = field(params, "offset").as_u64().unwrap_or(0).min(len);
    let limit = field(params, "limit").as_u64().unwrap_or(FOLDER_PAGE).clamp(1, FOLDER_PAGE);
    let end = offset.saturating_add(limit).min(len);
    let mut data = vec![0u8; (end - offset) as usize];
    file.seek(std::io::SeekFrom::Start(offset))
        .and_then(|_| file.read_exact(&mut data))
        .map_err(|e| RpcError::internal(format!("transfer: folder page: {e}")))?;
    Ok(json!({"data": base64::engine::general_purpose::STANDARD.encode(&data),
              "next": end, "eof": end == len, "bytes": len}))
}

/// The payload `pull` names, read page by page from the source, checked against its size and
/// hash, and split into its members.
pub(super) async fn pull(pages: &mut dyn PageSource, pull: &Value) -> Result<Payload, RpcError> {
    use base64::Engine as _;
    let transfer_id = field(pull, "transferId").as_str().unwrap_or("");
    let bytes = field(pull, "bytes").as_u64().unwrap_or(0);
    let sha = field(pull, "sha256").as_str().unwrap_or("");
    if !super::super::transfer::is_plain_id(transfer_id) || bytes == 0 || sha.len() != 64 {
        return Err(RpcError::invalid_params("move: `folderPull` names no folder contents"));
    }
    if bytes > MAX_FOLDER_PULL {
        return Err(pull_error(
            "size",
            format!("folder contents of {bytes} bytes are over their bound"),
        ));
    }
    let mut data = Vec::with_capacity(bytes as usize);
    while (data.len() as u64) < bytes {
        let offset = data.len() as u64;
        let page = pages
            .call(
                "folder",
                json!({"transferId": transfer_id, "offset": offset, "limit": FOLDER_PAGE}),
            )
            .await?;
        let chunk = base64::engine::general_purpose::STANDARD
            .decode(field(&page, "data").as_str().unwrap_or(""))
            .map_err(|e| pull_error("folder", format!("a page is not base64: {e}")))?;
        if chunk.is_empty() || offset + chunk.len() as u64 > bytes {
            return Err(pull_error(
                "folder",
                "the source's folder contents are not the size it named",
            ));
        }
        data.extend_from_slice(&chunk);
    }
    if crate::sha256::sha256_hex(&data) != sha {
        return Err(pull_error("folder", "the pulled folder contents do not match their sha256"));
    }
    members(&data, pull)
}

/// [`pull`]'s payload `data` read into its members, as `meta` (its `folderPull`) names them.
pub(crate) fn members(data: &[u8], meta: &Value) -> Result<Payload, RpcError> {
    use std::io::Read as _;
    let bad = |m: String| pull_error("folder", m);
    let mut found = std::collections::HashMap::new();
    let mut tar = tar::Archive::new(data);
    for entry in tar.entries().map_err(|e| bad(format!("the folder contents are no tar: {e}")))? {
        let mut entry = entry.map_err(|e| bad(format!("the folder contents are no tar: {e}")))?;
        let name = entry.path().map_err(|e| bad(e.to_string()))?.to_string_lossy().into_owned();
        let mut bytes = Vec::new();
        entry.read_to_end(&mut bytes).map_err(|e| bad(e.to_string()))?;
        found.insert(name, bytes);
    }
    let mut take = |name: &str| found.remove(name);
    let mut payload = Payload::default();
    if meta.get("files") == Some(&Value::Bool(true)) {
        payload.files = Some(take("files").ok_or_else(|| bad("its files are missing".into()))?);
    }
    if let Some(commit) = meta.get("bundle").and_then(|b| b.get("commit")).and_then(Value::as_str) {
        if commit.len() < 40 || !commit.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(bad("its bundle names no commit".into()));
        }
        let bytes = take("bundle").ok_or_else(|| bad("its bundle is missing".into()))?;
        payload.bundle = Some((commit.to_owned(), bytes));
    }
    if let Some(base) = meta.get("carry").and_then(|c| c.get("base")).and_then(Value::as_str) {
        let mut parts = CARRY_MEMBERS.map(|name| take(name).unwrap_or_default());
        let mut part = |i: usize| std::mem::take(&mut parts[i]);
        payload.carry = Some(Carry {
            base: base.to_owned(),
            staged_patch: part(0),
            patch: part(1),
            intent_to_add: part(2),
            intent_placeholders: part(3),
            affected_paths: part(4),
            recovery_paths: part(5),
            files: 0,
            left_out: Vec::new(),
        });
    }
    Ok(payload)
}

/// Makes the moved chat's folder here from `folder` (the body's) and `payload`, as the ssh move
/// makes it on its target; answers the chat's folder. Blocking: git and tar run.
pub(super) fn make(
    folder: &serde_json::Map<String, Value>,
    payload: Payload,
) -> Result<String, RpcError> {
    use crate::cli::run::session_move as moving;
    let failed = |e: anyhow::Error| pull_error("folder", format!("{e:#}"));
    let there = if let Some((commit, bytes)) = &payload.bundle {
        let (top, branch, subdir) = bundle_folder(folder)?;
        moving::unbundle_here(&top, &branch, &subdir, commit, bytes).map_err(failed)?
    } else if let Some(cwd) = folder.get("cwd").and_then(Value::as_str) {
        match &payload.files {
            Some(pack) => moving::unpack_here(cwd, pack, true).map_err(failed)?,
            None => cwd.to_owned(),
        }
    } else {
        let made = named_folder(folder)?;
        match (&made, &payload.files) {
            (Folder::Plain { cwd }, Some(pack)) => {
                moving::unpack_here(cwd, pack, false).map_err(failed)?
            }
            _ => crate::cli::run::session_move::prepare_folder_here(&made).map_err(failed)?,
        }
    };
    if let Some(carry) = payload.carry.as_ref().filter(|c| {
        !c.patch.is_empty() || !c.staged_patch.is_empty() || !c.intent_to_add.is_empty()
    }) {
        moving::apply_carry_here(&there, carry).map_err(failed)?;
    }
    Ok(there)
}

/// The repository a bundled `folder` names: `{home, bundle: true, branch, subdir}`, its top the
/// same path under this machine's home.
fn bundle_folder(
    folder: &serde_json::Map<String, Value>,
) -> Result<(String, String, String), RpcError> {
    let text = |k: &str| folder.get(k).and_then(Value::as_str).unwrap_or("");
    let bad = |m: &str| RpcError::invalid_params(format!("move: folder {m}"));
    if folder.get("bundle") != Some(&Value::Bool(true)) {
        return Err(bad("carries a bundle but names no bundled repository"));
    }
    let (rel, branch, subdir) = (text("home"), text("branch"), text("subdir"));
    if !plain_relative(rel) {
        return Err(bad("`home` must be a plain path under the home folder"));
    }
    if branch.is_empty()
        || branch.starts_with('-')
        || !crate::cli::hosts::plain_path(&format!("/{branch}"))
    {
        return Err(bad("`branch` is not a plain branch name"));
    }
    if !subdir.is_empty() && !plain_relative(subdir) {
        return Err(bad("`subdir` must be a plain path in the checkout"));
    }
    let home = dirs::home_dir().ok_or_else(|| bad("needs a home folder here"))?;
    Ok((home.join(rel).to_string_lossy().into_owned(), branch.to_owned(), subdir.to_owned()))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_folder_pull_tests.rs"]
mod tests;
