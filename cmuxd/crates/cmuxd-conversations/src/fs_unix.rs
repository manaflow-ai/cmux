#![cfg(unix)]

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

/// Restrict a freshly written snapshot file to owner-only permissions (`0600`).
pub(crate) fn chmod_owner_only(path: &Path) {
    let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
}
