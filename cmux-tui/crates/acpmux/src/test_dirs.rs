//! Temporary folders for tests that hold state the daemon checks (`config::validate_private_state_ancestors`).
//!
//! `tempfile::tempdir()` makes its folder with the process umask. On a lane VM that is 002, so the
//! folder is group-writable and not sticky, and a store or state folder inside it is refused as
//! "a non-sticky writable ancestor of the state directory". The same tests pass under umask 022,
//! so they fail on one kind of host only. A test that puts state under a temporary folder takes
//! one from here, owner-only (0700) whatever the umask.

use std::path::Path;

/// A temporary folder that is 0700 whatever the umask.
pub(crate) fn private_tempdir() -> tempfile::TempDir {
    let temporary = tempfile::tempdir().unwrap();
    private_dir(temporary.path());
    temporary
}

/// Creates `path` (and its parents) and makes it 0700.
pub(crate) fn private_dir(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::create_dir_all(path).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}
