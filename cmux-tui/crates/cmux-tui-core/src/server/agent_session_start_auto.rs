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
/// person picked none. None: under a full-access start level the chat stays at the machine's
/// full-access level (Bypass permissions for Claude), with no move down to Claude Code's Auto,
/// which asks or refuses on its own (2026-12-02: "for the cloud chats, give all
/// permissions please"). A person who wants Auto picks it; that pick starts the chat in it.
pub(super) fn cloud_default_mode(
    _picked: Option<&str>,
    _permission_mode: Option<&str>,
    _family: &str,
) -> Option<&'static str> {
    None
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

/// Whether an SSH peer has both the keyed proof and the app's explicit local Full access grant.
pub(super) fn remote_full_access_grant(
    owner_cloud: bool,
    phone: bool,
    require_person_key: bool,
    permission_mode: Option<&str>,
) -> bool {
    !owner_cloud
        && !phone
        && require_person_key
        && matches!(permission_mode, Some("fullAccess" | "standard"))
}
