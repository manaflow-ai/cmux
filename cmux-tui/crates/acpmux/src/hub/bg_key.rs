//! A background start's `idempotencyKey` and its bounded wait for the daemon's startup
//! (`bg_tasks.rs` `bg_start`): a caller whose call timed out retries with the same key and gets
//! the task its first call started, never a second one. The wait: an agent that outlived a
//! restart (an adopted host) started tasks before the daemon read the login environment, so
//! they got its bare PATH (systemd's, launchd's) and `cmux-ci`, `glaeda-gh` exited 127
//! (2026-11-11); a start now waits for it as a spawn does, under the caller's deadline.

use crate::bg_run;
use crate::rpc::RpcError;
use serde_json::Value;

/// How long a start waits for the daemon's startup (`Hub::bg_start`): with the runner's 10 s
/// answer and the env's build, under the shortest MCP tool timeout of the harnesses (Codex:
/// 60 s, `acpmux_mcp.rs`). A wait past the caller's deadline launched the task after the caller
/// had given up, and its retry launched it again; past this one the start answers a retryable
/// error and launches nothing.
// timeout: the caller's own deadline is shorter; it retries, with the same idempotencyKey
pub(crate) const BG_STARTUP_WAIT: std::time::Duration = std::time::Duration::from_secs(40);
/// What a start past [`BG_STARTUP_WAIT`] did not do.
pub(super) const UNDONE: &str =
    "the daemon is still starting and no task was started; retry with the same idempotencyKey";
/// The longest `idempotencyKey` a start takes.
const KEY_MAX: usize = 256;

/// Refuses a key that is empty or longer than [`KEY_MAX`].
pub(super) fn check(key: Option<&str>) -> Result<(), RpcError> {
    if key.is_some_and(|k| k.is_empty() || k.len() > KEY_MAX) {
        return Err(RpcError::invalid_params(format!(
            "idempotencyKey must be 1 to {KEY_MAX} bytes"
        )));
    }
    Ok(())
}

/// The task id an `idempotencyKey` names in its chat: the same key, the same id.
pub(super) fn keyed_id(key: &str) -> String {
    use sha2::{Digest, Sha256};
    let hex: String =
        Sha256::digest(key.as_bytes()).iter().take(8).map(|b| format!("{b:02x}")).collect();
    format!("bg-k{hex}")
}

/// A retry of a start that went through (its caller timed out first) is that task: its view,
/// or a refusal when the key started another command or folder. `None`: no key, or it started none.
/// Starts hold `bg_starts`, and a runner writes its record before it answers, so a key's first
/// start is recorded or never ran.
pub(super) fn retried(
    dir: &std::path::Path,
    id: Option<&str>,
    command: &str,
    cwd: &std::path::Path,
) -> Option<Result<Value, RpcError>> {
    let record = bg_run::read_record(dir, id?)?;
    if record.command != command || record.cwd != cwd.to_string_lossy() {
        return Some(Err(RpcError::invalid_params(
            "this idempotencyKey already started another command in this chat",
        )));
    }
    Some(Ok(super::bg_tasks::bg_view(dir, &record, super::bg_tasks::LIST_TAIL)))
}
