//! Writes a file and waits until the disk holds it.

use std::io::{self, Write as _};
use std::path::Path;

/// `std::fs::write(path, bytes)`, then synced: a copy written aside before a rename puts it in
/// place. Made 0600 (an existing file narrowed to the owner's bits) before any byte goes in
/// ([`super::open_private`]).
pub(crate) fn write_synced(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut file = super::open_private(path, true)?;
    file.write_all(bytes)?;
    #[cfg(test)]
    crate::config::startup_seams::sync(path);
    file.sync_all()
}
