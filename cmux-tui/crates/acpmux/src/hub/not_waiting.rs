//! [`NotWaiting`]: the statuses [`super::Hub::set_status`] writes (all but Waiting).

use crate::store::SessionStatus;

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
