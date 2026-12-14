//! Why a chat may not move to this machine (RFD 0292): one enum, fixed copy, checked on the
//! target in `receive_admission` (`transfer_in.rs`), so a dry run, the preflight a real move
//! asks before it freezes anything, and the receive itself all give the same answer, and the
//! chat stays where it was.
//!
//! Leo, 2026-12-13: "the session/process should be able to run anywhere, but the view of it
//! should be able to still stay on one mac". The process runs under the target's own login:
//!
//! - [`MoveRefusal::SignInFirst`]: the harness the chat lands on has no login of this machine's
//!   own. A Mac-to-Mac move never brings one (a copied Claude or Codex refresh token is revoked
//!   as reuse and reads as account sharing), so the person signs in here first.
//! - [`MoveRefusal::LoginNotCarried`]: a finish that carries a login (`agent_credentials`) is
//!   taken only by the owner's own Cloud VM (`cmux_vm`); every other machine uses its own.
//! - [`MoveRefusal::NoAgentSessions`]: config.json `agentSessions: false` (a server that runs
//!   CI, never agent sessions; leo-workspace `tools/agent_hosts.py` is the fleet's list).

use std::collections::HashMap;
use std::path::Path;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use serde_json::json;

use super::Hub;
use crate::harness_health::Auth;
use crate::rpc::RpcError;

/// Every reason a move into this machine is refused before anything is frozen.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MoveRefusal {
    /// The chat's harness has no login here.
    SignInFirst { harness: String, host: String },
    /// A login came with the move to a machine that is not the owner's Cloud VM.
    LoginNotCarried,
    /// This machine takes no agent sessions (`agentSessions: false`).
    NoAgentSessions { host: String },
}

impl MoveRefusal {
    /// `error.data.reason`, and the `transfer.KIND` prefix of the message.
    pub fn code(&self) -> &'static str {
        match self {
            MoveRefusal::SignInFirst { .. } => "transfer.sign_in_first",
            MoveRefusal::LoginNotCarried => "transfer.login_not_carried",
            MoveRefusal::NoAgentSessions { .. } => "transfer.no_agent_sessions",
        }
    }

    /// What the person reads. Fixed text: no value, token or path.
    pub fn message(&self) -> String {
        match self {
            MoveRefusal::SignInFirst { harness, host } => {
                format!("Sign in to {} on {host} first", harness_title(harness))
            }
            MoveRefusal::LoginNotCarried => {
                "a login never moves with a chat to this machine: it uses its own".to_owned()
            }
            MoveRefusal::NoAgentSessions { host } => {
                format!("{host} takes no agent sessions")
            }
        }
    }

    pub fn rpc(&self) -> RpcError {
        let code = self.code();
        let kind = code.strip_prefix("transfer.").unwrap_or(code);
        RpcError::new(-32000, format!("transfer.{kind}: {}", self.message()))
            .with_data(json!({"reason": code}))
    }
}

/// The name a person knows a harness by.
fn harness_title(harness: &str) -> String {
    match crate::agent_login::Agent::parse(harness) {
        Some(crate::agent_login::Agent::Claude) => "Claude".to_owned(),
        Some(crate::agent_login::Agent::Codex) => "Codex".to_owned(),
        Some(crate::agent_login::Agent::Gemini) => "Gemini".to_owned(),
        Some(crate::agent_login::Agent::Antigravity) => "Antigravity".to_owned(),
        _ => harness.to_owned(),
    }
}

/// How long a harness found signed in here is taken as signed in, so the preflight and the
/// receive of one move ask once.
const SIGNED_IN_FOR: Duration = Duration::from_secs(60);

static SIGNED_IN: Mutex<Option<HashMap<String, Instant>>> = Mutex::new(None);

fn recently_signed_in(harness: &str) -> bool {
    let book = SIGNED_IN.lock().unwrap_or_else(|e| e.into_inner());
    book.as_ref().and_then(|b| b.get(harness)).is_some_and(|at| at.elapsed() < SIGNED_IN_FOR)
}

fn note_signed_in(harness: &str) {
    let mut book = SIGNED_IN.lock().unwrap_or_else(|e| e.into_inner());
    book.get_or_insert_with(HashMap::new).insert(harness.to_owned(), Instant::now());
}

/// The refusal for a sign-in answer: only a definite signed-out or expired one refuses; a check
/// that cannot tell (keychain, custom provider) lets the move go, as a start here would.
pub(crate) fn sign_in_verdict(
    auth: Option<Auth>,
    harness: &str,
    host: &str,
) -> Result<(), MoveRefusal> {
    match auth {
        Some(Auth::SignedOut | Auth::Expired) => {
            Err(MoveRefusal::SignInFirst { harness: harness.to_owned(), host: host.to_owned() })
        }
        _ => Ok(()),
    }
}

impl Hub {
    /// `agentSessions: false` in config.json refuses every chat moved in.
    pub(super) async fn takes_moved_chats(&self) -> Result<(), RpcError> {
        if self.config.read().await.agent_sessions == Some(false) {
            let host = crate::host_label::host_label().to_owned();
            return Err(MoveRefusal::NoAgentSessions { host }.rpc());
        }
        Ok(())
    }

    /// A finish that carries a login lands only on the owner's own Cloud VM.
    pub(super) fn login_may_land(&self, carries_login: bool) -> Result<(), RpcError> {
        if carries_login && !self.cmux_vm() {
            return Err(MoveRefusal::LoginNotCarried.rpc());
        }
        Ok(())
    }

    /// The chat's harness `harness` has a login of this machine's own (module docs), asked as
    /// `_acpmux/session/auth` asks a target: the profile over its family's `defaults` env (which
    /// may pin an account home), in the chat's folder `cwd`, so a project config that picks a
    /// provider (a custom Codex provider) is read. A folder that is not here yet answers
    /// nothing (Unknown): the move goes on and its start says so. The owner's Cloud VM is asked
    /// nothing: its login comes with the finish (`moves::login`).
    pub(super) async fn signed_in_for_move(
        &self,
        harness: &str,
        cwd: Option<&Path>,
    ) -> Result<(), RpcError> {
        let Some(cwd) = cwd.filter(|c| c.is_absolute() && c.is_dir()) else { return Ok(()) };
        let key = format!("{harness}\0{}", cwd.display());
        if self.cmux_vm() || recently_signed_in(&key) {
            return Ok(());
        }
        let (profile, notes) = {
            let cfg = self.config.read().await;
            let Ok(mut profile) = super::resolve::session_profile(&cfg, harness, cwd, false) else {
                return Ok(());
            };
            for (k, v) in cfg.defaults_for(harness).env {
                profile.env.entry(k).or_insert(v);
            }
            (profile, cfg.profile_meta.get(harness).and_then(|m| m.auth.clone()))
        };
        let (id, dir) = (harness.to_owned(), cwd.to_path_buf());
        let auth = tokio::task::spawn_blocking(move || {
            crate::harness_health::fresh_auth_in(&id, &profile, notes.as_ref(), Some(&dir))
        })
        .await
        .ok()
        .and_then(Result::ok)
        .map(|(auth, _)| auth);
        if auth == Some(Auth::SignedIn) {
            note_signed_in(&key);
        }
        sign_in_verdict(auth, harness, crate::host_label::host_label()).map_err(|r| r.rpc())
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "move_refusal_tests.rs"]
mod tests;
