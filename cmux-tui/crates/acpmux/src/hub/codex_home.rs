//! Part of `Hub`; see `hub/mod.rs`. Where a Codex start takes its token from the person's home
//! machine (`crate::codex_home`, which says why and what never leaves that machine):
//!
//! - [`Hub::codex_home_before_start`]: a start whose held ChatGPT token is close to its expiry
//!   asks for the next one first. A token that has expired and cannot be replaced is dropped, so
//!   the start goes on to what a start with nothing carried does (the device step).
//! - [`Hub::codex_home_take`]: a start with nothing carried and no sign-in here takes one, so no
//!   device step is shown on a second machine while the home machine can serve it.
//! - [`Hub::codex_home_before_turn`]: a live agent whose token is close to its expiry restarts
//!   on the next one before the turn that would have met a 401.
//!
//! A token a connected Mac carries is never replaced early: the Mac refreshes ten minutes before
//! the expiry, and these ask only inside the last five.

use super::*;

use crate::codex_home::{ASK_MARGIN_SECS, Issued, held_left, now_secs};

impl Hub {
    /// Hold `issued` as `session`'s launch credential (in memory, as a carried one is), keeping
    /// the connection the chat is bound to. False when it is not a token a launch can run on.
    fn codex_home_hold(&self, session: &Session, issued: &Issued) -> bool {
        let Some(mut credential) = issued.credential() else { return false };
        credential
            .keep_connection(session.read_meta(|m| m.credential_connection.clone()).as_deref());
        *session.credential.lock().unwrap_or_else(|e| e.into_inner()) = Some(credential);
        session.credential_set.notify_waiters();
        self.keep_held_credential(session);
        self.codex_home.took(&session.id);
        true
    }

    /// Before a start of `session`'s agent: a held ChatGPT token with under [`ASK_MARGIN_SECS`]
    /// left is replaced by the home machine's current one. When no home machine answers, a token
    /// that still has life is kept and an expired one is dropped.
    pub(super) async fn codex_home_before_start(&self, session: &Session) {
        let held = session.credential.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let Some(left) = held.as_ref().and_then(|c| held_left(c, now_secs())) else { return };
        if left >= ASK_MARGIN_SECS
            || session.read_meta(|m| m.credential_withdrawn)
            || (left > 0 && self.codex_home.just_taken(&session.id))
        {
            return;
        }
        match self.codex_home_token().await {
            Ok(issued) if self.codex_home_hold(session, &issued) => {
                tracing::info!(session = %session.id, left, code = "codex_home.renewed", "codex starts on a new token from the person's home machine");
            }
            Ok(_) => {}
            Err(reason) if left <= 0 => {
                // Nothing can start on it: the start names this machine's own sign-in instead.
                let mut held = session.credential.lock().unwrap_or_else(|e| e.into_inner());
                if held.as_ref().and_then(|c| held_left(c, now_secs())).is_some_and(|l| l <= 0) {
                    held.take();
                    drop(held);
                    crate::kept_credential::forget(&session.id);
                    tracing::warn!(session = %session.id, reason, code = "codex_home.expired", "the held codex token expired and no home machine gave another");
                }
            }
            Err(reason) => {
                tracing::info!(session = %session.id, left, reason, "no home machine gave a new codex token; the held one still has life");
            }
        }
    }

    /// For a start with nothing carried and no Codex sign-in on this machine: take a token from
    /// the home machine. True when the chat now holds one and the start can go on.
    pub(super) async fn codex_home_take(&self, session: &Session) -> bool {
        if session.read_meta(|m| m.credential_withdrawn)
            || session.credential.lock().unwrap_or_else(|e| e.into_inner()).is_some()
        {
            return false;
        }
        match self.codex_home_token().await {
            Ok(issued) if self.codex_home_hold(session, &issued) => {
                tracing::info!(session = %session.id, code = "codex_home.taken", "no credential carried and no codex sign-in here: codex starts on a token from the person's home machine");
                true
            }
            Ok(_) => false,
            Err(reason) => {
                tracing::info!(session = %session.id, reason, code = "codex_home.none", "no home machine gave a codex token: the start names this machine's own sign-in");
                false
            }
        }
    }

    /// At a turn's claim, while a live agent still runs on a ChatGPT token with under
    /// [`ASK_MARGIN_SECS`] left (Codex reads its token once per process, and answers 401 once it
    /// expires): take the home machine's next token and mark the restart the prompt waits for
    /// (`turns.rs` `respawn_required`), so this turn runs on it. No agent: the start asks.
    pub(super) async fn codex_home_before_turn(self: &Arc<Self>, session: &Arc<Session>) {
        let held = session.credential.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let Some(left) = held.as_ref().and_then(|c| held_left(c, now_secs())) else { return };
        if left >= ASK_MARGIN_SECS
            || session.read_meta(|m| m.credential_withdrawn)
            || (left > 0 && self.codex_home.just_taken(&session.id))
            || session.child.lock().await.is_none()
        {
            return;
        }
        match self.codex_home_token().await {
            Ok(issued) if self.codex_home_hold(session, &issued) => {
                self.respawn_when_quiet_required(session);
                tracing::info!(session = %session.id, left, code = "codex_home.renewed_live", "a live codex agent restarts on a new token from the person's home machine before this turn");
            }
            Ok(_) => {}
            Err(reason) => {
                tracing::info!(session = %session.id, left, reason, "no home machine gave a new codex token before this turn");
            }
        }
    }
}

/// Whether a start's refusal names the device code sign-in (`codex_device_sign_in.rs`): the one
/// refusal a home machine's token answers.
pub(super) fn names_device_sign_in(error: &RpcError) -> bool {
    error.data.as_ref().is_some_and(|data| {
        data.pointer("/signIn/kind").and_then(Value::as_str)
            == Some(crate::codex_device_sign_in::DEVICE_CODE)
            && data.pointer("/signIn/agent").and_then(Value::as_str) == Some("codex")
    })
}

#[cfg(all(test, acpmux_tests_hub, unix))]
#[path = "codex_home_tests.rs"]
mod tests;
