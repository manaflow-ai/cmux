#![cfg(unix)]

use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::FromRawFd;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

/// Write one ready JSON line to an inherited `--ready-fd` descriptor and close it.
pub(crate) fn write_ready_fd(fd: i32, line: &str) -> std::io::Result<()> {
    let mut file = unsafe { File::from_raw_fd(fd) };
    file.write_all(line.as_bytes())?;
    file.write_all(b"\n")?;
    file.flush()
}

/// Drain and close an inherited `--person-key-fd` pipe descriptor cleanly.
pub(crate) fn drain_fd(fd: i32) -> String {
    let mut file = unsafe { File::from_raw_fd(fd) };
    let mut buf = String::new();
    let _ = file.read_to_string(&mut buf);
    buf.trim().to_string()
}

/// Apply `0600` owner-only permissions to a token or credential file.
pub(crate) fn chmod_0600(path: &Path) {
    let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
}
