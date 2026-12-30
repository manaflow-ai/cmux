//! What a chat's Full access answers without the person, and what no policy may answer for them.

use super::*;

/// The Full access mode chat `m` runs in now: its current mode, when the shared rule
/// (`spec/full-access-modes.json`, `start_mode::is_full_access`) names it full access and cmux set
/// it itself (`SessionMeta::mode_set_by_cmux`: the person's pick or start mode, never a mode the
/// harness reported on its own, `trust_wait.rs` `full_access_by_cmux`).
pub(super) fn full_access_mode(m: &SessionMeta) -> Option<String> {
    let mode = crate::web_modes::mode_of(m)?;
    (m.mode_set_by_cmux.as_deref() == Some(mode.as_str())
        && crate::hub::start_mode::is_full_access(&mode))
    .then_some(mode)
}

/// Whether the agent's own reviewer left `request` to the person (Ollama's Auto,
/// `ollama/agent.rs`): no policy answers it. Any agent may say so, as it only asks more.
pub(super) fn asks_person(request: &Value) -> bool {
    request.pointer("/toolCall/_meta/cmux/asksPerson").and_then(Value::as_bool) == Some(true)
}

/// The Full access mode and the one-time allow with which a chat in Full access answers `request`
/// unasked (Leo, 2026-10-25, on what Claude Code still asks in bypassPermissions, such as
/// "Dangerous rm operation on statically-unresolvable target": "i think it should... idk like if
/// it is on bypass permissions, that's not auto"): bypass means no prompts, for the harness's own
/// guards and plain tool approvals alike. Only a plain tool ask (`plain_tool_ask`: never a
/// question, a plan approval or a folder-trust card, which stay the person's), only while the
/// current mode is Full access (a chat switched out of it asks again from its next request), and
/// only with a one-time allow: never an "always" option, which writes a rule. The caller keeps
/// deny-all, rules and Web turns ahead of it. `start`: the full-access mode new chats of its
/// profile start in now, when the chat ran it as the ask began (`Hub::plain_session_is`), which
/// counts as cmux's own while the chat still runs it and no narrower mode cmux set stands.
/// `standin`: full access's stand-in the chat ran as the ask began (`Hub::is_start_standin`), on a
/// harness with no full-access mode; it counts while the chat still runs it.
pub(super) fn full_access_allow(
    session: &Session,
    request: &Value,
    start: Option<&str>,
) -> Option<(String, String)> {
    if !crate::hub::permission_groups::plain_tool_ask(request) {
        return None;
    }
    let meta = session.meta();
    let mode = full_access_mode(&meta).or_else(|| {
        // Only with no mark at all: a narrower mode cmux set (the person's pick) still holds.
        meta.mode_set_by_cmux
            .is_none()
            .then(|| crate::web_modes::mode_of(&meta))
            .flatten()
            .filter(|now| start == Some(now.as_str()))
    })?;
    Some((mode, crate::hub::permission_groups::option(request, "allow_once")?))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "unasked_tests.rs"]
mod tests;
