//! Codex on a machine that has no sign-in and nothing carried: the refusal names a device code
//! sign-in the chat's sign-in card can start, instead of a bare "needs the Mac" or "Not logged in".
//!
//! Leo, 2026-12-01: "for the latter two, how do we avoid needing to log in every time in a non-sus
//! way?" The carry stays the default: the owner's Mac sends a short-lived access token per launch
//! (`agent_credentials.rs`, `codex_auth_file.rs`) and no login is written to the machine. Only when
//! nothing is carried (the Mac is asleep, offline or cmux is closed) and Codex has no sign-in of
//! its own here does a launch answer [`needed`]: `errorKind` `auth.signed_out`, `reason`
//! `agent.sign_in_required` (the two the chat's sign-in card already reads) and `signIn`
//! ([`action`]), the `_acpmux/agent_login/start` call that runs `codex login --device-auth` on the
//! machine and answers its page and one-time code (`agent_login.rs`).
//!
//! Only the machine's own unmodified `codex` talks to the provider and keeps what it signs in
//! with; acpmux reads whether a sign-in is there (`agent_login::signed_in_at`), never its values,
//! and copies nothing. Once the machine is signed in, a later launch with nothing carried runs on
//! that sign-in: one device step per machine, not one per launch. A launch that arrives while the
//! device step is pending waits for it ([`WAIT`]) and goes on when it is approved, so the person
//! sends nothing twice and no second code is asked for.
//!
//! A team machine (every member is the same Unix user) is never offered it
//! (`agent_login::Machine::shared`), and `_acpmux/agent_login/*` answers only this machine, its app
//! and its owner's own machine (`server/agent_login.rs` `allowed`).

use std::time::Duration;

use serde_json::{Value, json};

use crate::rpc::RpcError;

/// `signIn.kind`: the machine's own Codex sign-in. The wire name stays `device_code` (no reader
/// branches on it); the start it names now runs Sign in with ChatGPT in the browser
/// (`chatgpt::codex_login`, its automatic page returning to this machine's listener) unless
/// `CMUX_CODEX_DEVICE_AUTH=1` brings back `codex login --device-auth` (TODO(cmux): the device
/// code login is off for now).
pub(crate) const DEVICE_CODE: &str = "device_code";

/// The longest a launch waits on a device step already pending on this machine. Stop ends the
/// wait at once; past it the launch answers [`needed`] and the pending step goes on.
// timeout: a person reading a code and approving it on the provider's page; the code itself lapses after `agent_login::EXPIRY`.
#[cfg(not(test))]
pub(crate) const WAIT: Duration = Duration::from_secs(5 * 60);
#[cfg(test)]
pub(crate) const WAIT: Duration = Duration::from_secs(20);

/// How often a waiting launch reads the pending step.
pub(crate) const POLL: Duration = Duration::from_millis(250);

/// The call that starts Codex's device code sign-in on this machine, for `session` when it names
/// one. Its answer carries the page (`url`) and the one-time code (`userCode`).
pub(crate) fn action(session: Option<&str>) -> Value {
    let mut params = json!({"agent": "codex"});
    if let (Some(id), Some(map)) = (session, params.as_object_mut()) {
        map.insert("sessionId".into(), json!(id));
    }
    json!({
        "agent": "codex",
        "kind": DEVICE_CODE,
        "method": crate::rpc::method::MUX_AGENT_LOGIN_START,
        "params": params,
    })
}

/// The typed facts every such refusal carries: the kind and reason the sign-in card reads, the
/// harness, and the device code sign-in to start.
pub(crate) fn data(harness: &str, session: Option<&str>, recovery: &str) -> Value {
    json!({
        "reason": crate::recovery::SIGN_IN_REQUIRED,
        "errorKind": crate::recovery::kind::AUTH_SIGNED_OUT,
        "recovery": recovery,
        "details": {"harness": harness},
        "signIn": action(session),
    })
}

/// The refusal of a start with nothing carried and no sign-in on the machine (module docs).
pub(crate) fn needed(host: &str, harness: &str, session: &str) -> RpcError {
    RpcError::new(
        -32001,
        format!(
            "{} ({host}): your Mac is not connected to send its Codex sign-in, and this machine \
             has none of its own. Sign in to Codex on this machine once with a device code.",
            crate::codex_cloud_auth::NOT_SIGNED_IN
        ),
    )
    .with_data(data(
        harness,
        Some(session),
        "Sign in to Codex on this machine with the code its sign-in shows: the machine keeps \
         that sign-in, so the chat continues when it is approved and the next start needs no \
         code. Or open cmux on your Mac: it sends its sign-in again when it reconnects.",
    ))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "codex_device_sign_in_tests.rs"]
mod tests;
