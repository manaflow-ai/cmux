//! Why a desktop could not do what it was asked.

#[derive(Clone, Debug, PartialEq)]
pub enum DesktopError {
    /// The OS grant is missing (`accessibility`, `screen_capture`, `input`).
    PermissionMissing(String),
    TargetNotFound(String),
    StaleElement(String),
    /// The platform cannot do this safely here (for example a raw key to a
    /// multi-window app in the background). Says what would work instead.
    Unsupported(String),
    Failed(String),
    /// The screen is locked, so the call did nothing ([`crate::locked`]).
    Locked(String),
    /// The person stopped the call between two of its events ([`crate::stop::checkpoint`]).
    /// `acted`: some events went out before that. Nothing is held down.
    Stopped {
        end: crate::stop::End,
        acted: bool,
    },
}

impl std::fmt::Display for DesktopError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            DesktopError::PermissionMissing(p) => write!(
                f,
                "the {p} permission is not granted; on a Mac open Computer Use setup for the person \
                 with `cmux action run palette.computerUse.setup` (elsewhere call \
                 request_permission; for a call that named another `machine`, setup is on that \
                 machine), tell them, and try again once they finish"
            ),
            DesktopError::TargetNotFound(t) => write!(f, "not found: {t}"),
            DesktopError::StaleElement(e) => {
                write!(f, "element {e} is stale; call get_ui_tree again")
            }
            DesktopError::Unsupported(m) => write!(f, "unsupported: {m}"),
            DesktopError::Failed(m) | DesktopError::Locked(m) => write!(f, "{m}"),
            DesktopError::Stopped { end, .. } => f.write_str(end.message()),
        }
    }
}

impl std::error::Error for DesktopError {}

impl DesktopError {
    pub fn code(&self) -> &'static str {
        match self {
            DesktopError::PermissionMissing(_) => "permission_missing",
            DesktopError::TargetNotFound(_) => "target_not_found",
            DesktopError::StaleElement(_) => "stale_element",
            DesktopError::Unsupported(_) => "unsupported",
            DesktopError::Failed(_) => "failed",
            DesktopError::Locked(_) => crate::locked::CODE,
            DesktopError::Stopped { .. } => crate::stop::STOPPED_CODE,
        }
    }
}

pub type DResult<T> = Result<T, DesktopError>;
