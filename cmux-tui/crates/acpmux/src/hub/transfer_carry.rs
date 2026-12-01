//! Part of `hub/transfer_pull.rs`: `acpmux session move --carry-changes` to a machine only the
//! team hub reaches. Leo, on draining lane VMs to owned machines: "so we can move
//! things around. so that just works".
//!
//! 1. The CLI reads the frozen checkout's uncommitted changes (`cli/session_move_carry.rs`
//!    `snapshot`, checked against the pushed commit) and hands its daemon the archive
//!    `APPLY_SCRIPT` takes, `carry: {base, data, bytes, sha256}` in `_acpmux/transfer_hub`
//!    ([`write`]), only after that daemon lists `transfer-hub-carry-v1`.
//! 2. The source writes it into the move's folder ([`CARRY_FILE`]) and names it in op `move` as
//!    `carryPull: {transferId, bytes, sha256, base}`, body version [`CARRY_WIRE_VERSION`]. Such a
//!    move never goes over a parked circuit, whose target reads no version.
//! 3. The target, once it made the folder and opened the circuit, pages the archive (method
//!    `carry`, [`page`]), checks its size and hash ([`pull`]) and applies it in the folder with
//!    the same script and base check a move over ssh uses
//!    (`cli/run/session_move.rs` `apply_carry_here`). A failure refuses the move: the source
//!    gives the chat back with its folder as it was.
//!
//! An older target refuses version 3 with `OLD_VERSION_REFUSAL`; the source names the changes in
//! its `transfer.target_too_old` refusal ([`too_old`]). Nothing is dropped silently.

use super::{OLD_VERSION_REFUSAL, PageSource, field, pull_error};
use crate::rpc::RpcError;
use serde_json::{Value, json};
use std::path::Path;

/// The control body version of a `move` that carries uncommitted changes (`carryPull`). A target
/// that takes it takes version 2's `manifestPull` too.
pub const CARRY_WIRE_VERSION: u64 = 3;
/// The file in a move's directory holding the changes the target pulls.
pub(super) const CARRY_FILE: &str = "hub-carry.tar";
/// One `carry` page: its base64 fits a circuit frame (`MAX_FRAME`) with room.
const CARRY_PAGE: u64 = 1 << 20;
/// The most archive bytes either side takes (`session_move_carry::HUB_MAX`).
const MAX_CARRY: u64 = crate::cli::session_move_carry::HUB_MAX as u64;

fn is_commit(base: &str) -> bool {
    (40..=64).contains(&base.len()) && base.bytes().all(|b| b.is_ascii_hexdigit())
}

fn refusal(message: impl std::fmt::Display) -> RpcError {
    pull_error("carry", message).with_data(json!({"refused": true, "reason": "transfer.carry"}))
}

/// The CLI's `carry` checked and written to the move's folder `dir`: the `carryPull` reference op
/// `move` names. Its base must be the commit the move pushed (`commit`).
pub(super) fn write(
    dir: &Path,
    transfer_id: &str,
    carry: &Value,
    commit: &str,
) -> Result<Value, RpcError> {
    use base64::Engine as _;
    let base = field(carry, "base").as_str().unwrap_or("");
    let sha = field(carry, "sha256").as_str().unwrap_or("");
    if !is_commit(base) || sha.len() != 64 {
        return Err(RpcError::invalid_params("transfer_hub: `carry` names no base and sha256"));
    }
    if base != commit {
        return Err(refusal(format!(
            "the changes were read against {base}, not the pushed commit {commit}: move it again"
        )));
    }
    let data = base64::engine::general_purpose::STANDARD
        .decode(field(carry, "data").as_str().unwrap_or(""))
        .map_err(|e| {
            RpcError::invalid_params(format!("transfer_hub: `carry` is not base64: {e}"))
        })?;
    if data.is_empty() || data.len() as u64 > MAX_CARRY {
        return Err(refusal(format!(
            "the changes are {} bytes, past the {} MiB a move through the team hub carries",
            data.len(),
            MAX_CARRY >> 20
        )));
    }
    if field(carry, "bytes").as_u64() != Some(data.len() as u64)
        || crate::sha256::sha256_hex(&data) != sha
    {
        return Err(refusal("the changes do not match their size and sha256"));
    }
    crate::home_fs::write(dir.join(CARRY_FILE), &data)
        .map_err(|e| RpcError::internal(format!("transfer: carry: {e}")))?;
    Ok(json!({"transferId": transfer_id, "bytes": data.len(), "sha256": sha, "base": base}))
}

/// One `carry` page of the move folder `dir` (method `carry` of the circuit).
pub(super) fn page(dir: &Path, params: &Value) -> Result<Value, RpcError> {
    use base64::Engine as _;
    let data = std::fs::read(dir.join(CARRY_FILE))
        .map_err(|_| pull_error("unknown", "this move carries no uncommitted changes"))?;
    let offset = field(params, "offset").as_u64().unwrap_or(0);
    let limit = field(params, "limit").as_u64().unwrap_or(CARRY_PAGE).clamp(1, CARRY_PAGE);
    let start = (offset.min(data.len() as u64)) as usize;
    let end = (offset.saturating_add(limit).min(data.len() as u64)) as usize;
    Ok(json!({"data": base64::engine::general_purpose::STANDARD.encode(&data[start..end]),
              "next": end, "eof": end == data.len(), "bytes": data.len()}))
}

/// The changes `pull` (`{transferId, bytes, sha256, base}`) names, read page by page from the
/// source and checked against their size and hash: `(base, archive)`. `commit` is the commit the
/// body names, which the base must be.
pub(super) async fn pull(
    pages: &mut dyn PageSource,
    pull: &Value,
    transfer_id: &str,
    commit: &str,
) -> Result<(String, Vec<u8>), RpcError> {
    use base64::Engine as _;
    let bytes = field(pull, "bytes").as_u64().unwrap_or(0);
    let sha = field(pull, "sha256").as_str().unwrap_or("");
    let base = field(pull, "base").as_str().unwrap_or("");
    if field(pull, "transferId") != transfer_id || bytes == 0 || sha.len() != 64 {
        return Err(RpcError::invalid_params("move: `carryPull` names no changes"));
    }
    if !is_commit(base) || base != commit {
        return Err(RpcError::invalid_params("move: `carryPull` is not read against `commit`"));
    }
    if bytes > MAX_CARRY {
        return Err(pull_error("size", format!("changes of {bytes} bytes are over their bound")));
    }
    let mut data = Vec::with_capacity(bytes as usize);
    while (data.len() as u64) < bytes {
        let offset = data.len() as u64;
        let ask = json!({"transferId": transfer_id, "offset": offset, "limit": CARRY_PAGE});
        let page = pages.call("carry", ask).await?;
        let chunk = base64::engine::general_purpose::STANDARD
            .decode(field(&page, "data").as_str().unwrap_or(""))
            .map_err(|e| pull_error("carry", format!("a page is not base64: {e}")))?;
        if chunk.is_empty() || offset + chunk.len() as u64 > bytes {
            return Err(pull_error("carry", "the source's changes are not the size it named"));
        }
        data.extend_from_slice(&chunk);
    }
    if crate::sha256::sha256_hex(&data) != sha {
        return Err(pull_error("carry", "the pulled changes do not match their sha256"));
    }
    Ok((base.to_owned(), data))
}

/// The source's error for a target that refused a version-3 body (`why`, its refusal): `Some`
/// when the target's acpmux is too old to take uncommitted changes.
pub(super) fn too_old(why: &str, host: &str) -> Option<RpcError> {
    (why.trim() == OLD_VERSION_REFUSAL).then(|| {
        pull_error(
            "target_too_old",
            format!(
                "the target's acpmux is too old to take uncommitted changes over the team hub; \
                 update it (`acpmux machine update {host}`), commit them, or move with --leave-dirty"
            ),
        )
        .with_data(json!({"refused": true, "reason": "transfer.target_too_old", "detail": why}))
    })
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_carry_tests.rs"]
mod tests;
