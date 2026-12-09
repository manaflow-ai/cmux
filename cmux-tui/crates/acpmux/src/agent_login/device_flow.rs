//! A device flow's own words (`codex login --device-auth`, `grok login --device-auth`) when it
//! stops: off for the account, declined, lapsed, as `_acpmux/agent_login/*` errors. Leo
//! 2026-12-01: "eg do we have this kidn of path for codex? i think we mostly kinda do. but what
//! about the device thing?"

use std::sync::Mutex as StdMutex;

use super::parse::strip_terminal;
use super::{Agent, LoginError, reason};

/// Why a device flow (`codex login --device-auth`, `grok login --device-auth`) stopped, read
/// from the CLI's own words, so the sign-in card names it instead of "did not show a sign-in link"
/// or "did not finish signing in". Matched on lowercase plain text; never answers the text itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum DeviceStop {
    /// The account or workspace does not allow device code sign-in (ChatGPT Settings > Security
    /// turns it on; a workspace owner may have to allow it first). Codex 0.171 prints "device
    /// code login is not enabled for this Codex server" when the code request is refused.
    Off,
    /// The code lapsed before anyone approved it ("device auth timed out after 15 minutes").
    Expired,
    /// The person or the workspace declined the request on the provider's page.
    Denied,
}

/// [`DeviceStop`] in `output`, for the device-flow agents only (Codex, Grok).
pub(super) fn device_stop(agent: Agent, output: &str) -> Option<DeviceStop> {
    if !matches!(agent, Agent::Codex | Agent::Grok) {
        return None;
    }
    let plain = strip_terminal(output).0.to_ascii_lowercase();
    let device = plain.contains("device code") || plain.contains("device auth");
    // Only Codex's words are known; another device flow's "off" stays a plain failure.
    let off = agent == Agent::Codex
        && ((device && (plain.contains("not enabled") || plain.contains("disabled")))
            || plain.contains("enable device code")
            || ["401", "403"].iter().any(|status| {
                plain.contains(&format!("device code request failed with status {status}"))
            }));
    if off {
        return Some(DeviceStop::Off);
    }
    if plain.contains("access_denied")
        || plain.contains("access denied")
        || plain.contains("was denied")
        || plain.contains("declined")
    {
        return Some(DeviceStop::Denied);
    }
    if (device && plain.contains("timed out")) || plain.contains("expired_token") {
        return Some(DeviceStop::Expired);
    }
    None
}

/// The error a device flow's own words name ([`DeviceStop`]).
pub(super) fn device_stop_error(agent: Agent, stop: DeviceStop) -> LoginError {
    match (stop, agent) {
        (DeviceStop::Off, Agent::Codex) => LoginError::new(
            reason::DEVICE_AUTH_OFF,
            "device code sign-in is off for this ChatGPT account: turn on device code \
             authorization in ChatGPT Settings > Security (a workspace owner may have to allow \
             it first), then start again",
        ),
        (DeviceStop::Off, agent) => LoginError::new(
            reason::DEVICE_AUTH_OFF,
            format!("{} device code sign-in is not allowed for this account", agent.name()),
        ),
        (DeviceStop::Expired, _) => {
            LoginError::new(reason::EXPIRED, "the sign-in expired: start again")
        }
        (DeviceStop::Denied, agent) => LoginError::new(
            reason::DENIED,
            format!("the {} sign-in was declined on its page: start again", agent.name()),
        ),
    }
}

pub(super) fn output_text(output: &StdMutex<Vec<u8>>) -> String {
    let bytes = output.lock().unwrap_or_else(|e| e.into_inner());
    String::from_utf8_lossy(&bytes).into_owned()
}

/// Whether a sign-in of `agent` into `store` is in progress here: started, and not yet finished,
/// cancelled or expired. A launch with no sign-in waits on it instead of asking for a second one
/// (`codex_device_sign_in.rs`).
pub(crate) fn pending(agent: Agent, store: &std::path::Path) -> bool {
    let table = super::lock_table();
    table
        .get(&(agent, store.to_path_buf()))
        .is_some_and(|e| tokio::time::Instant::now() < e.expires)
}

/// The agent sign-in `login_id` is for, while it is in the table. The phone's device step
/// (`server/agent_login.rs` `phone_device_step`) reads it so a phone waits on or stops only a
/// Codex sign-in, whatever id it names.
pub(crate) fn agent_of_login(login_id: &str) -> Option<Agent> {
    super::lock_table().values().find(|e| e.id == login_id).map(|e| e.agent)
}
