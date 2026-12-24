//! The lifecycle of each sign-in account (`_acpmux/accounts/state`, `server/methods/accounts_state.rs`):
//! one state per account, the same on every surface that shows it (Leo, 2026-12-10: "people
//! being able to sing in and out of whatever respetive accounts on the new tab page/wherever the
//! composer may be and not just the settings").
//!
//! An account's files say only whether it is signed in (`_acpmux/accounts` `signedIn`). What
//! happens to it here says the rest, and this module keeps it: a sign-in started and not ended
//! (`signingIn`, with its link and code so a second surface can show the same card), a sign-in
//! that failed (`error`, with its reason), a switch under way (`switching`), and a credential a
//! provider refused in a turn (`expired`). [`next`] is the transition table; [`Registry`] keeps
//! the newest mark of each account and [`effective`] lays it over what the files say, so a mark
//! never outlives what it says: a sign-in past its expiry, a switch or an error past its time, a
//! refusal older than the credential file (the person signed in again in a terminal) all fall
//! back to the files.
//!
//! Every recorded change bumps [`Registry::revision`]; the server sends it to watching
//! connections as `_acpmux/accounts_changed`. Nothing here holds a code beyond the `userCode` a
//! start already answers, or any token.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

use serde::Serialize;

/// The key of an account change in the harness feed (`Hub::send_accounts_note`).
pub const NOTE: &str = "_acpmux_accounts";
/// The listed id of the Claude Code CLI's own login (`server/accounts.rs`).
pub const CLAUDE_LOGIN_ID: &str = "claude-login";
/// The listed id of the Antigravity CLI's own login (`server/accounts.rs`).
pub const ANTIGRAVITY_LOGIN_ID: &str = "antigravity-login";

// The transition table and the shown state are pure (`acpmux-flows`), so each flow's contract test
// runs them in milliseconds; this module keeps the registry, the clock and the change notes.
pub use acpmux_flows::account::{
    ERROR_MS, Event, Mark, Problem, Refused, SWITCH_MS, SignIn, State, View, effective, next,
};

/// A change [`Registry::record`] made: what `_acpmux/accounts_changed` says.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Change {
    pub revision: u64,
    pub account: String,
    pub family: String,
    pub state: State,
    pub event: &'static str,
}

/// The newest mark of each account, and the revision every change bumps.
#[derive(Default)]
pub struct Registry {
    marks: Mutex<HashMap<String, Mark>>,
    /// What each account's files said at its last recorded change (signed in or not): a file
    /// watch that sees the same is seeing this daemon's own change (`server/account_sign_in/watch.rs`).
    files: Mutex<HashMap<String, bool>>,
    revision: AtomicU64,
}

impl Registry {
    /// This daemon's registry.
    pub fn global() -> &'static Registry {
        static R: OnceLock<Registry> = OnceLock::new();
        R.get_or_init(Registry::default)
    }

    /// The revision of the newest change (0: none since start).
    pub fn revision(&self) -> u64 {
        self.revision.load(Ordering::SeqCst)
    }

    /// Records `event` for `account` of `family`, whose files say `files`, at `now_ms`: the state
    /// it moves to, or the table's refusal (nothing recorded). A mark that ends in what the files
    /// say is dropped.
    pub fn record(
        &self,
        account: &str,
        family: &str,
        event: Event,
        files: bool,
        now_ms: u64,
    ) -> Result<Change, Refused> {
        let mut marks = self.marks.lock().unwrap_or_else(|e| e.into_inner());
        let from = effective(files, marks.get(account), now_ms, None).state;
        let to = next(from, &event, files)?;
        let name = event.as_str();
        let (sign_in, problem) = match event {
            Event::SignInStarted(s) => (Some(s), None),
            Event::SignInFailed { reason, message }
            | Event::SignOutFailed { reason, message }
            | Event::SwitchFailed { reason, message }
            | Event::AuthRejected { reason, message } => {
                (None, Some(Problem { reason, message, at_ms: now_ms }))
            }
            _ => (None, None),
        };
        let files_now = match to {
            State::SignedIn | State::Expired => Some(true),
            State::SignedOut => Some(false),
            _ => None,
        };
        if let Some(signed_in) = files_now {
            self.files
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(account.to_owned(), signed_in);
        }
        if matches!(to, State::SigningIn | State::Switching | State::Error | State::Expired) {
            marks.insert(
                account.to_owned(),
                Mark { state: to, family: family.to_owned(), at_ms: now_ms, sign_in, problem },
            );
        } else {
            marks.remove(account);
        }
        let revision = self.revision.fetch_add(1, Ordering::SeqCst) + 1;
        Ok(Change {
            revision,
            account: account.to_owned(),
            family: family.to_owned(),
            state: to,
            event: name,
        })
    }

    /// What `account`'s files said at its last recorded change, if one was recorded.
    pub fn files(&self, account: &str) -> Option<bool> {
        self.files.lock().unwrap_or_else(|e| e.into_inner()).get(account).copied()
    }

    /// `account`'s mark, if any.
    pub fn mark(&self, account: &str) -> Option<Mark> {
        self.marks.lock().unwrap_or_else(|e| e.into_inner()).get(account).cloned()
    }

    /// Every mark, by account.
    pub fn marks(&self) -> HashMap<String, Mark> {
        self.marks.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// The account a running sign-in `login_id` is for.
    pub fn account_of_login(&self, login_id: &str) -> Option<(String, String)> {
        self.marks
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .find(|(_, m)| m.sign_in.as_ref().is_some_and(|s| s.login_id == login_id))
            .map(|(id, m)| (id.clone(), m.family.clone()))
    }

    /// Whether any account is marked expired (a completed turn only then looks up its account).
    pub fn any_expired(&self) -> bool {
        self.marks
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .any(|m| m.state == State::Expired)
    }
}

/// Milliseconds since the epoch.
pub fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(0)
}

/// When a sign-in store's credential last changed: the newer of Claude's `.credentials.json` and
/// Codex's `auth.json` in it (never `.claude.json`, which Claude Code rewrites all the time). None
/// when neither is there (a macOS Claude login lives in the keychain: its refusal then lasts until
/// a sign-in here or a turn that works).
pub fn credential_ms(store: &std::path::Path) -> Option<u64> {
    [
        store.join(".credentials.json"),
        store.join("auth.json"),
        store.join("antigravity-cli/antigravity-oauth-token"),
        store.join("antigravity-acp/acp_token.json"),
    ]
    .iter()
    .filter_map(|p| std::fs::metadata(p).ok()?.modified().ok())
    .filter_map(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
    .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
    .max()
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "account_lifecycle_tests.rs"]
mod tests;
