//! Why a call to the store failed.

use std::fmt;

use crate::wire::{ErrorCode, ErrorEnvelope, MoveRefusal, SessionView};

/// A failed call. It keeps the `auto.*` code, tells an answer from no answer, and says whether
/// the same call can be sent again.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AutoCloudError {
    /// The store answered with an error.
    Http {
        status: u16,
        /// The `auto.*` code, when the error is one.
        code: Option<ErrorCode>,
        /// The code as the store wrote it (`validation.invalid`, `not_found`); empty when the
        /// body was no error envelope.
        raw_code: String,
        message: String,
        /// The chat as it is now, on a refusal about a chat the caller may see.
        session: Option<Box<SessionView>>,
        /// `auto.seq_gap`: the last seq the store has.
        last_seq: Option<u64>,
        /// `auto.snapshot_incomplete`: the chunks the store does not have.
        missing: Vec<String>,
    },
    /// No answer arrived: no network, a timeout, a dropped connection.
    Transport { message: String },
    /// An answer arrived that this build cannot read.
    Decoding { message: String },
    /// The call was never sent: this machine had no sign-in for the store, or no plan or
    /// backend to send it to. `message` is the refusal's reason, for the person.
    NotSent { why: NotSent, message: String },
}

/// Why a call to the store was never sent. Each is a refusal of its own, not "the Cloud did
/// not answer".
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum NotSent {
    /// cmux is not signed in, or the app gave no usable token.
    SignedOut,
    /// The sign-in is for a cmux Cloud that has no Auto mode.
    NoAutoMode,
    /// The cmux app did not answer the sign-in request (it may be starting or quitting).
    AppUnreachable,
    /// The account's plan does not include this.
    PlanRequired,
    /// The local Cloud backend is not running.
    NoBackend,
}

impl NotSent {
    /// The reason code a request's error carries (`data.reason`).
    pub fn as_str(self) -> &'static str {
        match self {
            // The store's reason for it since #69204; `auth.signed_out` is an agent's own
            // sign-in (its Sign in card), not cmux's.
            NotSent::SignedOut => "auto.signed_out",
            NotSent::NoAutoMode => "auth.no_auto_mode",
            NotSent::AppUnreachable => "auth.app_unreachable",
            NotSent::PlanRequired => "plan.required",
            NotSent::NoBackend => "auto.no_backend",
        }
    }

    /// The same ask may be answered later: an app that did not answer, or one not signed in
    /// yet (right after it starts the app is often still trading its stored sign-in for a
    /// token; chat-move readback passes 4 and 5). A plan, a backend or a Cloud with no Auto
    /// mode stays as it is until the person acts.
    pub fn retryable(self) -> bool {
        matches!(self, NotSent::AppUnreachable | NotSent::SignedOut)
    }

    /// The call was not sent for want of a usable cmux sign-in on this computer.
    pub fn is_sign_in(self) -> bool {
        matches!(self, NotSent::SignedOut | NotSent::NoAutoMode | NotSent::AppUnreachable)
    }
}

impl AutoCloudError {
    /// A refusal with an `auto.*` code, at the status the store uses for it.
    pub fn refused(code: ErrorCode, message: impl Into<String>) -> AutoCloudError {
        AutoCloudError::Http {
            status: code.status(),
            code: Some(code),
            raw_code: code.as_str().to_owned(),
            message: message.into(),
            session: None,
            last_seq: None,
            missing: Vec::new(),
        }
    }

    /// The same error, carrying the chat as it is now.
    #[must_use]
    pub fn with_session(mut self, view: SessionView) -> AutoCloudError {
        if let AutoCloudError::Http { session, .. } = &mut self {
            *session = Some(Box::new(view));
        }
        self
    }

    /// An error answer with a code that is not `auto.*`.
    pub fn http(status: u16, code: &str, message: impl Into<String>) -> AutoCloudError {
        AutoCloudError::Http {
            status,
            code: ErrorCode::parse(code),
            raw_code: code.to_owned(),
            message: message.into(),
            session: None,
            last_seq: None,
            missing: Vec::new(),
        }
    }

    pub fn transport(message: impl Into<String>) -> AutoCloudError {
        AutoCloudError::Transport { message: message.into() }
    }

    /// The call was not sent: there was no sign-in to send it with, for the reason `message`
    /// (`cmux is not signed in`).
    pub fn signed_out(message: impl Into<String>) -> AutoCloudError {
        AutoCloudError::not_sent(NotSent::SignedOut, message)
    }

    /// Why there was no sign-in, when that is why the call was not sent.
    pub fn sign_in_problem(&self) -> Option<&str> {
        match self {
            AutoCloudError::NotSent { why, message } if why.is_sign_in() => Some(message),
            _ => None,
        }
    }

    pub fn decoding(message: impl Into<String>) -> AutoCloudError {
        AutoCloudError::Decoding { message: message.into() }
    }

    /// A call that was never sent, with the refusal's reason for the person.
    pub fn not_sent(why: NotSent, message: impl Into<String>) -> AutoCloudError {
        AutoCloudError::NotSent { why, message: message.into() }
    }

    /// Why the call was never sent, when it was not.
    pub fn not_sent_why(&self) -> Option<NotSent> {
        match self {
            AutoCloudError::NotSent { why, .. } => Some(*why),
            _ => None,
        }
    }

    /// Reads an error answer: its status and its body, an error envelope or not.
    pub fn from_response(status: u16, body: &[u8]) -> AutoCloudError {
        match serde_json::from_slice::<ErrorEnvelope>(body) {
            Ok(envelope) => AutoCloudError::Http {
                status,
                code: envelope.code(),
                raw_code: envelope.error.code,
                message: envelope.error.message,
                session: envelope.session.map(Box::new),
                last_seq: envelope.last_seq,
                missing: envelope.missing,
            },
            Err(_) => AutoCloudError::Http {
                status,
                code: None,
                raw_code: String::new(),
                message: format!("HTTP {status}"),
                session: None,
                last_seq: None,
                missing: Vec::new(),
            },
        }
    }

    /// The chat as the store has it now, when the refusal carried it.
    pub fn session(&self) -> Option<&SessionView> {
        match self {
            AutoCloudError::Http { session, .. } => session.as_deref(),
            AutoCloudError::Transport { .. }
            | AutoCloudError::Decoding { .. }
            | AutoCloudError::NotSent { .. } => None,
        }
    }

    /// The `auto.*` code of an error answer.
    pub fn code(&self) -> Option<ErrorCode> {
        match self {
            AutoCloudError::Http { code, .. } => *code,
            AutoCloudError::Transport { .. }
            | AutoCloudError::Decoding { .. }
            | AutoCloudError::NotSent { .. } => None,
        }
    }

    /// The code of a refusal only `move` and `give` answer (`auto.off`, `auto.no_laptop`,
    /// `auto.no_move`, `auto.not_copied`). [`code`](Self::code) is None for these; the two
    /// routes also refuse with its codes (`auto.no_machine`, `auto.stale_epoch`, ...).
    pub fn move_refusal(&self) -> Option<MoveRefusal> {
        match self {
            AutoCloudError::Http { raw_code, .. } => MoveRefusal::parse(raw_code),
            AutoCloudError::Transport { .. }
            | AutoCloudError::Decoding { .. }
            | AutoCloudError::NotSent { .. } => None,
        }
    }

    /// The store itself said it has no such chat for this caller (its `not_found` answer). A
    /// 404 from anything between this machine and the store has no such body.
    pub fn store_not_found(&self) -> bool {
        matches!(
            self,
            AutoCloudError::Http { status: 404, raw_code, .. } if raw_code == "not_found"
        )
    }

    /// The status of an error answer; None when no answer arrived or it could not be read.
    pub fn status(&self) -> Option<u16> {
        match self {
            AutoCloudError::Http { status, .. } => Some(*status),
            AutoCloudError::Transport { .. }
            | AutoCloudError::Decoding { .. }
            | AutoCloudError::NotSent { .. } => None,
        }
    }

    /// No answer arrived.
    pub fn is_transport(&self) -> bool {
        matches!(self, AutoCloudError::Transport { .. })
    }

    /// The same call may succeed later as it is: no answer arrived, or the store answered 408,
    /// 425, 429 or 5xx. An `auto.*` refusal is never retryable as it is.
    pub fn retryable(&self) -> bool {
        match self {
            AutoCloudError::Transport { .. } => true,
            AutoCloudError::Http { status, code, .. } => {
                code.is_none() && (matches!(status, 408 | 425 | 429) || *status >= 500)
            }
            AutoCloudError::Decoding { .. } => false,
            AutoCloudError::NotSent { why, .. } => why.retryable(),
        }
    }

    /// `auto.seq_gap`'s `lastSeq`.
    pub fn last_seq(&self) -> Option<u64> {
        match self {
            AutoCloudError::Http { last_seq, .. } => *last_seq,
            AutoCloudError::Transport { .. }
            | AutoCloudError::Decoding { .. }
            | AutoCloudError::NotSent { .. } => None,
        }
    }

    /// `auto.snapshot_incomplete`'s missing chunks.
    pub fn missing(&self) -> &[String] {
        match self {
            AutoCloudError::Http { missing, .. } => missing,
            AutoCloudError::Transport { .. }
            | AutoCloudError::Decoding { .. }
            | AutoCloudError::NotSent { .. } => &[],
        }
    }

    /// The error as the store would answer it: the status and the envelope. None when no answer
    /// arrived or it could not be read.
    pub fn envelope(&self) -> Option<(u16, ErrorEnvelope)> {
        match self {
            AutoCloudError::Http {
                status, raw_code, message, session, last_seq, missing, ..
            } => {
                let mut envelope = ErrorEnvelope::new(raw_code, message.clone());
                envelope.session = session.as_deref().cloned();
                envelope.last_seq = *last_seq;
                envelope.missing = missing.clone();
                Some((*status, envelope))
            }
            AutoCloudError::Transport { .. }
            | AutoCloudError::Decoding { .. }
            | AutoCloudError::NotSent { .. } => None,
        }
    }
}

impl fmt::Display for AutoCloudError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            AutoCloudError::Http { status, raw_code, message, .. } if raw_code.is_empty() => {
                write!(f, "the Cloud answered {status}: {message}")
            }
            AutoCloudError::Http { status, raw_code, message, .. } => {
                write!(f, "the Cloud answered {status} {raw_code}: {message}")
            }
            AutoCloudError::Transport { message } => {
                write!(f, "the Cloud did not answer: {message}")
            }
            AutoCloudError::Decoding { message } => {
                write!(f, "the Cloud's answer could not be read: {message}")
            }
            AutoCloudError::NotSent { message, .. } => f.write_str(message),
        }
    }
}

impl std::error::Error for AutoCloudError {}
