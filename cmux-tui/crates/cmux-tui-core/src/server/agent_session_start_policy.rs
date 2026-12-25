//! The permission policy an `agent-session-start` gives its new session (agent_session_start.rs).

/// The values `permission_mode` takes (acpmux `start_mode.rs` `DefaultMode`).
pub(super) const PERMISSION_MODES: [&str; 3] = ["fullAccess", "standard", "ask"];

/// The policy a start gives its new session. For the person's phone (pairing is its only gate) and
/// a keyed start under full access ([`keyed_full_access`]), none: acpmux's start level there.
/// Anywhere else but the caller's own Cloud VM, `ask`, whatever the caller says: the session then
/// runs in a mode that asks. On the caller's
/// own Cloud VM (a disposable machine the person owns, where they can already run any command in a
/// terminal) the chat starts as a new chat on the caller's app starts, from the person's
/// `agents.defaultPermissionMode` (`permission_mode`): `ask` keeps policy `ask`; `fullAccess` and
/// `standard` give no policy, so acpmux's start level there applies (`hub/start_mode.rs`), and a mode
/// the person picks later is not held to an asking one (`hub/policy_mode.rs`). An app that sends no
/// `permission_mode` (before the param) keeps `ask`.
pub(super) fn start_policy(
    owner_cloud: bool,
    phone: bool,
    permission_mode: Option<&str>,
    keyed_full_access: bool,
) -> Option<&'static str> {
    match (owner_cloud, phone, permission_mode) {
        (true, _, Some("fullAccess" | "standard")) => None,
        (false, true, _) => None,
        (false, false, _) if keyed_full_access => None,
        _ => Some("ask"),
    }
}

/// A start on an SSH host whose acpmux holds the caller's app's person key (`keyed_gate` refused
/// the start otherwise), by a person whose new chats start in full access. The app put that key
/// there over its own ssh, so the person can already run any command on the machine. Never a Cloud
/// VM (the caller passes `keyed` false there): a team VM keeps asking. The machine's
/// own settings still decide: acpmux's start level there applies (`hub/start_mode.rs`).
pub(super) fn keyed_full_access(keyed: bool, permission_mode: Option<&str>) -> bool {
    keyed && permission_mode == Some("fullAccess")
}
