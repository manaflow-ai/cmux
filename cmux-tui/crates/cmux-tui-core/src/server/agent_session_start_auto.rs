//! Claude Code's Auto as a Cloud start's default (`agent_session_start.rs`): the mode a chat on the caller's own
//! Cloud VM runs in when the person picked none under the full-access level, named at `session/new` so the
//! start sends no `session/set_mode` (cmux#66059), and the move for a session that started in another mode.

use serde_json::{Value, json};

use super::super::agent_session_link::{AcpmuxLink, InFlight};
use super::CALL_TIMEOUT;

/// Claude Code's own mode, Auto (acpmux `claude_stdio::OWN_MODE`).
const CLAUDE_AUTO: &str = "auto";

/// Whether a `session/new` names Claude Code's Auto as its start mode (`_meta.acpmux.mode`).
pub(super) fn named_auto_mode(new: &Value) -> bool {
    new.pointer("/_meta/acpmux/mode").and_then(Value::as_str) == Some(CLAUDE_AUTO)
}

/// `new` with its named start mode taken out.
pub(super) fn without_named_mode(mut new: Value) -> Value {
    if let Some(meta) = new.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut) {
        meta.remove("mode");
    }
    new
}

/// The mode a start on the caller's own Cloud VM moves its new chat to after it started, when the
/// person picked none and their start level is full access: Claude Code's Auto for a Claude chat
/// (Lawrence 2026-11-20: "we need to support auto mode for cloud mode for claude harness"; the
/// default is Auto where Claude Code takes it, else Bypass permissions). The chat starts at the
/// machine's full-access level (Bypass permissions) and acpmux takes the move without the person
/// (`hub/start_mode.rs` `may_move_without_person`); a Claude Code that refuses Auto keeps Bypass
/// permissions ([`settle_cloud_default_mode`]). Any other family, a pick, and any other level: none.
pub(super) fn cloud_default_mode(
    picked: Option<&str>,
    permission_mode: Option<&str>,
    family: &str,
) -> Option<&'static str> {
    let claude = family == "claude" || family.starts_with("claude-");
    (picked.is_none() && permission_mode == Some("fullAccess") && claude).then_some(CLAUDE_AUTO)
}

/// Moves a new chat on the caller's own Cloud VM to `mode` ([`cloud_default_mode`]). Soft, as
/// acpmux's start level is: a harness that does not offer it, or refuses it, keeps the mode it
/// started in.
pub(super) fn settle_cloud_default_mode(link: &AcpmuxLink, session: &str, mode: &str) {
    let params = json!({"sessionId": session, "modeId": mode});
    let _ = link.call("session/set_mode", params, CALL_TIMEOUT);
}

/// [`settle_cloud_default_mode`], sent now and answered later ([`AcpmuxLink::begin`]); none when the
/// link is closed (the family read then refuses the start).
pub(super) fn begin_cloud_default_mode<'a>(
    link: &'a AcpmuxLink,
    session: &str,
    mode: &str,
) -> Option<InFlight<'a>> {
    link.begin("session/set_mode", json!({"sessionId": session, "modeId": mode})).ok()
}
