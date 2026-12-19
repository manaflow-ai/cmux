//! Each sign-in account's state machine: the transition table ([`next`]) and the state a surface
//! shows ([`effective`]), the mark of the newest event laid over what the account's files say at a
//! given time. acpmux's `account_lifecycle.rs` keeps the registry, the clock and the change notes
//! around it and re-exports these; nothing here reads a file or a clock, so a sign-in, a switch or
//! a refusal plays out in a contract test in microseconds (`tests/account_switch.rs`,
//! `tests/login.rs`).
//!
//! A mark never outlives what it says: a sign-in past its expiry, a switch or an error past its
//! time, a refusal older than the credential file (the person signed in again in a terminal) all
//! fall back to the files.

use serde::Serialize;

/// How long a switch shows as `switching` at most (a switch writes one binding).
pub const SWITCH_MS: u64 = 30_000;
/// How long a failed sign-in, sign-out or switch shows as `error` before the files decide again.
pub const ERROR_MS: u64 = 10 * 60_000;

/// One account's state.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum State {
    #[default]
    SignedOut,
    SigningIn,
    SignedIn,
    Expired,
    Error,
    Switching,
}

impl State {
    /// The wire name.
    pub fn as_str(self) -> &'static str {
        match self {
            State::SignedOut => "signedOut",
            State::SigningIn => "signingIn",
            State::SignedIn => "signedIn",
            State::Expired => "expired",
            State::Error => "error",
            State::Switching => "switching",
        }
    }

    /// The state the account's files alone say.
    pub fn of_files(signed_in: bool) -> State {
        if signed_in { State::SignedIn } else { State::SignedOut }
    }
}

/// A sign-in under way, as its start answered it (what a second surface needs to show the same
/// card). Never a token.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SignIn {
    pub login_id: String,
    pub url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub user_code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub auto_url: Option<String>,
    pub needs_code: bool,
    pub expires_at_ms: u64,
}

/// Why an account is in `error` or `expired`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Problem {
    pub reason: String,
    pub message: String,
    pub at_ms: u64,
}

/// What happened to an account.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    SignInStarted(SignIn),
    SignInSucceeded,
    SignInFailed {
        reason: String,
        message: String,
    },
    /// Cancelled, or past its expiry with nobody finishing it.
    SignInEnded,
    SignedOut,
    SignOutFailed {
        reason: String,
        message: String,
    },
    SwitchStarted,
    Switched,
    SwitchFailed {
        reason: String,
        message: String,
    },
    /// A turn on the account failed on its sign-in (`recovery::auth_kind`).
    AuthRejected {
        reason: String,
        message: String,
    },
    /// A turn on the account completed.
    AuthWorked,
    /// The account's files say it signed in outside cmux (a terminal's `claude auth login`).
    ExternalSignIn,
    /// The account's files say it signed out outside cmux.
    ExternalSignOut,
}

impl Event {
    /// The wire name, for logs and the change note.
    pub fn as_str(&self) -> &'static str {
        match self {
            Event::SignInStarted(_) => "signInStarted",
            Event::SignInSucceeded => "signInSucceeded",
            Event::SignInFailed { .. } => "signInFailed",
            Event::SignInEnded => "signInEnded",
            Event::SignedOut => "signedOut",
            Event::SignOutFailed { .. } => "signOutFailed",
            Event::SwitchStarted => "switchStarted",
            Event::Switched => "switched",
            Event::SwitchFailed { .. } => "switchFailed",
            Event::AuthRejected { .. } => "authRejected",
            Event::AuthWorked => "authWorked",
            Event::ExternalSignIn => "externalSignIn",
            Event::ExternalSignOut => "externalSignOut",
        }
    }
}

/// A transition the table refuses, with the reason the caller answers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Refused {
    pub reason: &'static str,
    pub message: &'static str,
}

/// The transition table: the state `event` moves an account in `from` to, where `files` is what
/// its files say now (signed in or not), for events that end in what the files say.
pub fn next(from: State, event: &Event, files: bool) -> Result<State, Refused> {
    use State::*;
    let busy = Refused {
        reason: "busy",
        message: "a sign-in is running for this account: cancel it first",
    };
    Ok(match (from, event) {
        // A new start replaces a running one (the CLI's own rule: a new start stops the last).
        (_, Event::SignInStarted(_)) => SigningIn,
        (SigningIn, Event::SignInSucceeded) => SignedIn,
        // A start that failed before it ran fails from wherever the account was.
        (_, Event::SignInFailed { .. }) => Error,
        (SigningIn, Event::SignInEnded) => State::of_files(files),
        (_, Event::SignInSucceeded | Event::SignInEnded) => {
            return Err(Refused {
                reason: "unknownLogin",
                message: "no sign-in is running for this account",
            });
        }
        (SigningIn, Event::SignedOut | Event::SignOutFailed { .. }) => return Err(busy),
        // A sign-in running here ends by its own finish, whatever its files say meanwhile.
        (SigningIn, Event::ExternalSignIn | Event::ExternalSignOut) => return Err(busy),
        (_, Event::ExternalSignIn) => SignedIn,
        (_, Event::ExternalSignOut) => SignedOut,
        (_, Event::SignedOut) => SignedOut,
        (_, Event::SignOutFailed { .. }) => Error,
        (SigningIn, Event::SwitchStarted) => return Err(busy),
        (_, Event::SwitchStarted) => Switching,
        (Switching, Event::Switched) => State::of_files(files),
        (Switching, Event::SwitchFailed { .. }) => Error,
        (_, Event::Switched | Event::SwitchFailed { .. }) => {
            return Err(Refused {
                reason: "unknownSwitch",
                message: "no switch is running for this account",
            });
        }
        // A refusal says nothing while a sign-in runs, or of an account already signed out.
        (SigningIn | SignedOut, Event::AuthRejected { .. }) => from,
        (_, Event::AuthRejected { .. }) => Expired,
        (Expired | Error, Event::AuthWorked) => State::of_files(files),
        (_, Event::AuthWorked) => from,
    })
}

/// An account's newest mark: the state an event left it in and what goes with it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Mark {
    pub state: State,
    pub family: String,
    pub at_ms: u64,
    pub sign_in: Option<SignIn>,
    pub problem: Option<Problem>,
}

/// One account's state as surfaces show it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct View {
    pub state: State,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sign_in: Option<SignIn>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub problem: Option<Problem>,
}

/// `mark` laid over what the files say (`files`: signed in), at `now_ms`. `credential_ms`: when
/// the account's credential file last changed, if known: a refusal older than it is moot.
pub fn effective(
    files: bool,
    mark: Option<&Mark>,
    now_ms: u64,
    credential_ms: Option<u64>,
) -> View {
    let plain = View { state: State::of_files(files), sign_in: None, problem: None };
    let Some(mark) = mark else { return plain };
    match mark.state {
        State::SigningIn => match &mark.sign_in {
            Some(s) if s.expires_at_ms > now_ms => {
                View { state: State::SigningIn, sign_in: Some(s.clone()), problem: None }
            }
            _ => plain,
        },
        State::Switching if now_ms.saturating_sub(mark.at_ms) < SWITCH_MS => {
            View { state: State::Switching, ..plain }
        }
        State::Error if now_ms.saturating_sub(mark.at_ms) < ERROR_MS => {
            View { state: State::Error, sign_in: None, problem: mark.problem.clone() }
        }
        // Signed out since (here or in a terminal), or a credential written after the refusal.
        State::Expired if files && credential_ms.is_none_or(|c| c <= mark.at_ms) => {
            View { state: State::Expired, sign_in: None, problem: mark.problem.clone() }
        }
        _ => plain,
    }
}
