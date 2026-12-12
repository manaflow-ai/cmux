//! What one quit save reports (CmuxNextDesign/Quit/QuitFlushOutcome.swift) and why a save failed
//! (QuitUnsavedParticipant.swift `QuitFlushError`), as the quit dialog words them.
//!
//! Stays in Swift: the participant protocol itself, the saves and `String(localized:)` (these are
//! the English defaults). [`ReasonKind`] names which localized string (`quitFlush.KIND`, see
//! QuitFlushOutcome.swift:31-35) a reason uses, so Swift can word it in the user's language.

use serde::{Deserialize, Serialize};

/// `QuitUnsavedParticipant.quitFlushDeadline`'s default, in seconds
/// (QuitUnsavedParticipant.swift:27).
pub const DEFAULT_PARTICIPANT_DEADLINE: f64 = 3.0;

/// `QuitFlushStrings.timedOut`.
pub const TIMED_OUT: &str = "Saving did not finish in time";

/// Which `QuitFlushStrings` line a reason is (QuitFlushOutcome.swift:31-35). Swift maps it to
/// `quitFlush.conflict`, `quitFlush.readOnly` or `quitFlush.timedOut`; a reason with no kind is
/// shown as given (or there is none).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ReasonKind {
    Conflict,
    ReadOnly,
    TimedOut,
}

/// `QuitFlushOutcome.Result`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum FlushResult {
    Saved,
    Failed { reason: String },
    TimedOut,
}

/// `QuitFlushOutcome.reason`: none for a save that worked.
pub fn outcome_reason(result: &FlushResult) -> Option<String> {
    match result {
        FlushResult::Saved => None,
        FlushResult::Failed { reason } => Some(reason.clone()),
        FlushResult::TimedOut => Some(TIMED_OUT.to_owned()),
    }
}

/// The kind of `QuitFlushOutcome.reason` (QuitFlushOutcome.swift:22-28): only a timed-out save
/// uses a localized line; a saved one has no reason and a failed one shows its own words.
pub fn outcome_reason_kind(result: &FlushResult) -> Option<ReasonKind> {
    match result {
        FlushResult::Saved | FlushResult::Failed { .. } => None,
        FlushResult::TimedOut => Some(ReasonKind::TimedOut),
    }
}

/// `QuitFlushError`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum FlushError {
    /// The file changed on disk; `name` names it.
    Conflict {
        name: String,
    },
    ReadOnly {
        name: String,
    },
    Failed {
        message: String,
    },
}

/// `QuitFlushError.reason`.
pub fn error_reason(error: &FlushError) -> String {
    match error {
        FlushError::Conflict { name } => format!("{name} changed on disk"),
        FlushError::ReadOnly { name } => format!("{name} is read-only"),
        FlushError::Failed { message } => message.clone(),
    }
}

/// The kind of `QuitFlushError.reason` (QuitUnsavedParticipant.swift:42-48): a conflict or a
/// read-only file uses a localized line around its name; a failure shows its message as given.
pub fn error_reason_kind(error: &FlushError) -> Option<ReasonKind> {
    match error {
        FlushError::Conflict { .. } => Some(ReasonKind::Conflict),
        FlushError::ReadOnly { .. } => Some(ReasonKind::ReadOnly),
        FlushError::Failed { .. } => None,
    }
}
