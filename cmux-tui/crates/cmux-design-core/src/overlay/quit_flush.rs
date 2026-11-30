//! What one quit save reports (CmuxNextDesign/Quit/QuitFlushOutcome.swift) and why a save failed
//! (QuitUnsavedParticipant.swift `QuitFlushError`), as the quit dialog words them.
//!
//! Stays in Swift: the participant protocol itself, the saves and `String(localized:)` (these are
//! the English defaults).

use serde::{Deserialize, Serialize};

/// `QuitUnsavedParticipant.quitFlushDeadline`'s default, in seconds
/// (QuitUnsavedParticipant.swift:27).
pub const DEFAULT_PARTICIPANT_DEADLINE: f64 = 3.0;

/// `QuitFlushStrings.timedOut`.
pub const TIMED_OUT: &str = "Saving did not finish in time";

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
