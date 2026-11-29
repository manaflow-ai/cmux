//! The owner's agent login a move to their own Cloud machine carries (`link agent move
//! --login-stdin`): the app reads it from this Mac's keychain, as a plain Cloud start does, and
//! hands it on stdin as `{"env":{"NAME":"VALUE"}}`. The target daemon checks it is the owner's
//! own machine (`agent-transfer-credentials-v1`) and its acpmux starts the moved chat's agent
//! with it before the agent resumes or the continuation turn runs. Without it a chat moved to a
//! new machine answered "Claude is not signed in here".
//!
//! The value never reaches argv, a log, an error text or the move's record: [`Login`]'s `Debug`
//! names the variables only, and every refusal here is fixed text.

use std::collections::BTreeMap;

use serde::Deserialize;
use serde_json::{Value, json};

/// The `link agent move` flag: the login is on stdin.
pub const FLAG: &str = "--login-stdin";

/// The target daemon's capability for a finish that carries a login.
pub const CAPABILITY: &str = "agent-transfer-credentials-v1";
/// The target can persist a login binding and withdraw credentials by that binding.
pub const WITHDRAWAL_CAPABILITY: &str = "agent-session-credential-withdrawal-v1";

/// Most bytes read from stdin: one token is far below it.
pub const MAX_STDIN_BYTES: usize = 64 * 1024;

/// A login read from stdin with its optional saved connection binding.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct Login {
    env: BTreeMap<String, String>,
    connection: Option<String>,
}

impl std::fmt::Debug for Login {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Login").field("env", &self.env.keys().collect::<Vec<_>>()).finish()
    }
}

impl Login {
    /// The finish's `credentials` param.
    pub fn wire(&self) -> Value {
        let mut wire = json!({"env": self.env});
        if let Some(connection) = &self.connection {
            wire["connection"] = json!(connection);
        }
        wire
    }

    /// A bound login needs the target to persist the binding before resuming the chat.
    pub fn is_bound(&self) -> bool {
        self.connection.is_some()
    }
}

/// Why a move with a login stops before the chat freezes. Its texts never hold the value.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
    /// Stdin was not `{"env":{...}}` with one or more variables.
    Unreadable,
    /// No `--vm-kind owner`: only the owner's own machine gets their login.
    NotOwner,
    /// The target's cmux-tui is too old to take a login with the move.
    Outdated,
    /// A subscription login (a Claude setup token, a ChatGPT or other plan token) under
    /// [`crate::sign_in_on_vm::ENV`]: it signs in on the machine, never through this Mac.
    SignInOnMachine,
}

impl Refusal {
    pub fn code(self) -> &'static str {
        match self {
            Self::Unreadable => "agent_session.login_unreadable",
            Self::NotOwner => "agent_session.owner_only",
            Self::Outdated => "machine_outdated",
            Self::SignInOnMachine => "agent_session.sign_in_on_machine",
        }
    }

    pub fn message(self) -> &'static str {
        match self {
            Self::Unreadable => {
                "reading the agent login for the move: stdin was not {\"env\":{...}} with a variable"
            }
            Self::NotOwner => {
                "sending the agent login with the move: the Cloud API did not say this machine is yours"
            }
            Self::Outdated => {
                "sending the agent login with the move: the target daemon runs an older cmux-tui"
            }
            Self::SignInOnMachine => {
                "sending the agent login with the move: a subscription signs in on the machine itself, never through this Mac"
            }
        }
    }

    /// The daemon a `machine_outdated` is about.
    pub fn side(self) -> Option<&'static str> {
        matches!(self, Self::Outdated).then_some("target")
    }
}

/// The login on stdin, bounded by [`MAX_STDIN_BYTES`]; a subscription login is refused under
/// [`crate::sign_in_on_vm::ENV`], or with AutoCloud on (`auto_cloud`) unless that env says off
/// ([`crate::sign_in_on_vm::decide`], [`read_with`]).
pub fn read(stdin: &[u8], auto_cloud: bool) -> Result<Login, Refusal> {
    read_with(stdin, crate::sign_in_on_vm::enabled_with_auto_cloud(auto_cloud))
}

/// [`read`] with the sign-in-on-machine rule given: `on_machine` refuses any variable that
/// carries a subscription login ([`crate::sign_in_on_vm::is_subscription_env`]).
pub fn read_with(stdin: &[u8], on_machine: bool) -> Result<Login, Refusal> {
    if stdin.len() > MAX_STDIN_BYTES {
        return Err(Refusal::Unreadable);
    }
    let login: Login = serde_json::from_slice(stdin).map_err(|_| Refusal::Unreadable)?;
    if login.env.is_empty()
        || login.env.iter().any(|(name, value)| name.is_empty() || value.is_empty())
    {
        return Err(Refusal::Unreadable);
    }
    if on_machine
        && login
            .env
            .iter()
            .any(|(name, value)| crate::sign_in_on_vm::is_subscription_env(name, value))
    {
        return Err(Refusal::SignInOnMachine);
    }
    Ok(login)
}

/// Whether the finish may carry the login: the Cloud API said `owner`, and the target serves
/// [`CAPABILITY`] (`served`, none when it did not answer `identify`).
pub fn gate(vm_kind: Option<&str>, served: Option<&[&str]>) -> Result<(), Refusal> {
    if vm_kind != Some("owner") {
        return Err(Refusal::NotOwner);
    }
    if !served.is_some_and(|served| served.contains(&CAPABILITY)) {
        return Err(Refusal::Outdated);
    }
    Ok(())
}

#[cfg(test)]
#[path = "login_tests.rs"]
mod tests;
