//! `move(unit, dest)`: which path a move takes. Pure; the paths themselves live in their own modules.

use std::path::PathBuf;

/// What moves together: a session is its agent store, its checkout and the lane data volume the
/// checkout lives on. A field left `None` is not part of this move.
#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize)]
pub struct Unit {
    pub agent_store: Option<PathBuf>,
    pub checkout: Option<PathBuf>,
    pub lane_data: Option<PathBuf>,
}

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Dest {
    /// A directory or staged filesystem on this host.
    Disk(PathBuf),
    /// Another host, by name.
    Host(String),
}

/// The paths, fastest first.
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Path {
    /// Same filesystem: a reflink clone, no bytes copied.
    Reflink,
    /// Another filesystem on this host: pre-copy, then the live mount swap ([`crate::swap`]).
    LiveSwap,
    /// Another host: pause, ship a delta from the last restore point, resume. Not built yet.
    HostDelta,
}

/// What a route decision reads about the two ends.
#[derive(Clone, Copy, Debug, Default)]
pub struct Facts {
    /// Source and destination are on one filesystem (same `st_dev`).
    pub same_fs: bool,
    /// The destination filesystem supports reflinks (XFS reflink=1, btrfs).
    pub dest_reflink: bool,
}

pub fn route(_unit: &Unit, dest: &Dest, facts: Facts) -> Path {
    match dest {
        Dest::Host(_) => Path::HostDelta,
        Dest::Disk(_) if facts.same_fs && facts.dest_reflink => Path::Reflink,
        Dest::Disk(_) => Path::LiveSwap,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fastest_path_first() {
        let u = Unit::default();
        let disk = Dest::Disk("/cache/lane-data".into());
        assert_eq!(route(&u, &disk, Facts { same_fs: true, dest_reflink: true }), Path::Reflink);
        assert_eq!(route(&u, &disk, Facts { same_fs: true, dest_reflink: false }), Path::LiveSwap);
        assert_eq!(route(&u, &disk, Facts { same_fs: false, dest_reflink: true }), Path::LiveSwap);
        assert_eq!(route(&u, &Dest::Host("ovh-3".into()), Facts::default()), Path::HostDelta);
    }
}
