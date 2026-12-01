//! `cmux spill`'s Cloud place. Cloud machines are not part of this build, so a spill that names
//! the Cloud place (no ROUTE, `cloud` or `cloud:MACHINE`) runs here and says why.

/// Whether the connect words name the Cloud place: none at all, or ROUTE
/// `cloud` / `cloud:MACHINE`.
pub(super) fn is_cloud(connect: &[String], route: Option<&str>) -> bool {
    connect.is_empty() || route.is_some_and(|route| route == "cloud" || route.starts_with("cloud:"))
}

/// Why there is no Cloud machine to spill to.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Miss {
    /// This build has no Cloud machines.
    Unavailable,
}

impl Miss {
    /// The one step that would enable spilling.
    pub(super) fn step(&self) -> String {
        match self {
            Self::Unavailable => "name a remote route: Cloud machines are not available".into(),
        }
    }
}

/// The Cloud place: always [`Miss::Unavailable`].
pub(super) fn open() -> Miss {
    Miss::Unavailable
}
