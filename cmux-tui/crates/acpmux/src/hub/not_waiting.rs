//! [`NotWaiting`]: the statuses [`super::Hub::set_status`] writes (all but Waiting).

use super::is_question;
use crate::store::{SessionStatus, WaitReason};
use serde_json::Value;

/// A status [`super::Hub::set_status`] writes: every [`SessionStatus`] but Waiting, which only
/// [`super::Hub::set_waiting`] writes, with its [`crate::store::WaitReason`]. A type of its
/// own, so a Waiting with no reason does not compile (goal cloud-chat-waiting-always-explained).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NotWaiting {
    Idle,
    Ready,
    Running,
    Disconnected,
    Closed,
}

impl From<NotWaiting> for SessionStatus {
    fn from(s: NotWaiting) -> Self {
        match s {
            NotWaiting::Idle => Self::Idle,
            NotWaiting::Ready => Self::Ready,
            NotWaiting::Running => Self::Running,
            NotWaiting::Disconnected => Self::Disconnected,
            NotWaiting::Closed => Self::Closed,
        }
    }
}

impl NotWaiting {
    /// `status` as one [`super::Hub::set_status`] writes; None for Waiting.
    pub(crate) fn of(status: SessionStatus) -> Option<Self> {
        Some(match status {
            SessionStatus::Idle => Self::Idle,
            SessionStatus::Ready => Self::Ready,
            SessionStatus::Running => Self::Running,
            SessionStatus::Disconnected => Self::Disconnected,
            SessionStatus::Closed => Self::Closed,
            SessionStatus::Waiting => return None,
        })
    }
}

impl WaitReason {
    /// What a chat asked `request` (a permission request) waits for: a question when it carries
    /// one, else a permission.
    pub(crate) fn of_request(request: &Value) -> Self {
        if is_question(request) { Self::Question } else { Self::Permission }
    }
}
