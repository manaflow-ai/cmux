//! Part of `Hub`; see `hub/mod.rs`. A restricted chat: read-only work in a folder the person
//! chose not to trust.
//!
//! Leo: "even if you don't trust something, like you should still be able to use it". Don't
//! trust used to end the chat's work in that folder (`server/trust_gate.rs` refuses every
//! prompt with `trust.untrusted`); the pane's only way on was a chat with no folder. A restricted
//! chat is the other way on: the same folder, with what Don't trust is about kept off.
//!
//! `session/new` takes `_meta.acpmux.restricted: true` (`requested`). The chat then:
//! - runs Claude Code with `--setting-sources user` and `--strict-mcp-config` at every start, a
//!   resume or respawn too (`claude_args`): the folder's own `.claude/settings*.json` (its hooks,
//!   its permission rules, its env) and its `.mcp.json` servers never load, so nothing the
//!   folder ships runs as code;
//! - holds the `review` policy (`POLICY`): reads, searches and read-only shell commands run,
//!   every edit and every other command is denied by the PreToolUse gate (`policy_gate.rs`), in
//!   every mode;
//! - keeps that policy: `_acpmux/set_policy` refuses anything wider (`refuse_widening`).
//!
//! Only on acpmux's own Claude Code backend (`HarnessKind::ClaudeStdio`, `kept_by`): it is the
//! one whose project config acpmux can keep from loading. Codex reads its project config by its
//! own trust record, which acpmux's Don't trust does not change, so a restricted Codex chat
//! would not be what it says; its start is refused with `restricted.unsupported`, and the pane
//! offers the folder-free chat instead.
//!
//! The trust gate lets a restricted chat's `session/new` and `session/prompt` through a folder
//! answered Don't trust (`trust.untrusted`), from the app's pane only (a Web client's folder
//! still needs a person's Trust). A fork, a side session, a handoff, a mode, tool, folder or
//! MCP change start or widen an agent beyond this chat and stay refused there.

use super::*;
use crate::config::PermissionPolicy;

/// The `_meta.acpmux` field, and the session/new answer's `_meta.acpmux` flag that it was kept.
pub(crate) const FIELD: &str = "restricted";

/// The policy a restricted chat holds: the read-only preset.
pub(crate) const POLICY: PermissionPolicy = PermissionPolicy::Review;

/// Whether `meta` (the request's `_meta.acpmux`) asks for a restricted chat. Absent, null or
/// false: no; anything but a boolean is refused.
pub(crate) fn requested(meta: Option<&Value>) -> Result<bool, RpcError> {
    match meta.and_then(|m| m.get(FIELD)) {
        None | Some(Value::Null) => Ok(false),
        Some(Value::Bool(b)) => Ok(*b),
        Some(_) => Err(RpcError::invalid_params(format!("{FIELD}: must be true or false"))
            .with_data(json!({"reason": "restricted.invalid"}))),
    }
}

/// The policy a restricted start runs under: `POLICY`, or a narrower one it named (deny-all).
/// Any other policy it names is refused, so a caller cannot widen it at the start.
pub(crate) fn start_policy(
    asked: Option<PermissionPolicy>,
) -> Result<Option<PermissionPolicy>, RpcError> {
    match asked {
        None => Ok(Some(POLICY)),
        Some(p) if narrow(p) => Ok(Some(p)),
        Some(p) => Err(widening(p)),
    }
}

/// A policy at most as wide as `POLICY`.
fn narrow(policy: PermissionPolicy) -> bool {
    matches!(policy, PermissionPolicy::Review | PermissionPolicy::DenyAll)
}

fn widening(policy: PermissionPolicy) -> RpcError {
    RpcError::invalid_params(format!(
        "restricted.policy: a restricted chat keeps the {POLICY} policy, not {policy}; trust the \
         folder to work in it fully"
    ))
    .with_data(json!({"reason": "restricted.policy", "policy": policy.to_string()}))
}

/// `_acpmux/set_policy` on `meta`'s chat: a restricted chat refuses a policy wider than `POLICY`.
pub(crate) fn refuse_widening(
    meta: &crate::store::SessionMeta,
    policy: PermissionPolicy,
) -> Result<(), RpcError> {
    if meta.restricted && !narrow(policy) { Err(widening(policy)) } else { Ok(()) }
}

/// Whether a chat on harness `profile` can be restricted: acpmux's Claude Code backend only.
pub(crate) fn kept_by(profile: &HarnessProfile) -> bool {
    profile.kind == crate::config::HarnessKind::ClaudeStdio
}

/// The refusal for a restricted start on a harness that cannot keep it.
pub(crate) fn unsupported(harness: &str) -> RpcError {
    RpcError::invalid_params(format!(
        "restricted.unsupported: {harness} cannot run read-only in a folder you did not trust; \
         continue without the folder, or trust it"
    ))
    .with_data(json!({"reason": "restricted.unsupported", "harness": harness}))
}

/// The Claude Code args a restricted chat's every start gets, and any chat's in a folder answered
/// Don't trust (`untrusted`): Claude Code under `-p` asks nothing before it runs what a folder
/// ships, and the trust gate stops only the app's prompts. None for any other chat.
///
/// `--setting-sources user` alone keeps the folder's settings, hooks and `.mcp.json` servers off
/// and loads the person's settings, hooks and MCP servers (measured on Claude Code 2.1.358, with
/// a server and a hook of each kind). A server the person added for that one folder (local
/// scope) stays off: its source is also the folder's `.claude/settings.local.json`.
pub(crate) fn claude_args(meta: &crate::store::SessionMeta, untrusted: bool) -> Vec<String> {
    let args: &[&str] = match (meta.restricted, untrusted) {
        (true, _) => &["--setting-sources", "user", "--strict-mcp-config"],
        (false, true) => &["--setting-sources", "user"],
        (false, false) => &[],
    };
    args.iter().map(|&arg| arg.to_owned()).collect()
}

impl Hub {
    /// Whether acpmux's own record answers Don't trust for the folder of `meta`'s chat: the
    /// person's answer, or a move's for a folder that came from another machine
    /// (`cli/run/session_move_private.rs`).
    pub(super) async fn folder_untrusted(&self, meta: &crate::store::SessionMeta) -> bool {
        let Some(paths) = self.trust_gate() else { return false };
        let cwd = meta.cwd.to_string_lossy().into_owned();
        tokio::task::spawn_blocking(move || crate::trust::untrusted(&paths, &cwd))
            .await
            .unwrap_or(true)
    }

    /// The folder `cwd` was made here for a chat that came through the hub: it waits for the
    /// person's trust like one that came over ssh, unless an answer covers it. Not on a machine
    /// that is its own boundary (`vm_boundary.rs`): nobody is there to ask.
    pub(super) async fn hold_moved_folder(&self, cwd: &str) -> Result<(), RpcError> {
        let Some(paths) = self.trust_gate() else { return Ok(()) };
        if self.takes_vm_boundary().await {
            return Ok(());
        }
        let cwd = cwd.to_owned();
        tokio::task::spawn_blocking(move || crate::trust::hold_new(&paths, &cwd))
            .await
            .map_err(|e| RpcError::internal(format!("move: trust: {e}")))?
            .map_err(|e| match e {
                crate::trust::Failure::Invalid(why) | crate::trust::Failure::Record(why) => {
                    RpcError::internal(format!("move: trust: {why}"))
                }
            })
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "restricted_tests.rs"]
mod tests;
