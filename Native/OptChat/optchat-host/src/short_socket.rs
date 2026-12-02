//! Unix socket paths that always fit `sockaddr_un.sun_path`.
//!
//! A socket path must fit `sun_path` with its trailing NUL: 104 bytes on
//! macOS, 108 on Linux. A Chief home under a long user name, build tag or
//! bundle id (a capture lease home is about 99 bytes) puts its sockets past
//! that, and `bind` fails with "path must be shorter than SUN_LEN". Such a
//! socket binds at a short alias instead:
//!
//! ```text
//! /tmp/optchat-<uid>/<fnv1a64 of the full path, 16 hex>.sock
//! ```
//!
//! The alias is a pure function of the full path and the uid, so every
//! process that names the same socket reaches the same alias. Its directory
//! is this user's alone: created with mode 0700, and refused when it is a
//! symlink, another user's, or open to group or others (another user could
//! otherwise pre-create it and receive or squat on the socket). `/tmp`, not
//! `$TMPDIR`: the host runs with a cleared environment, and every process
//! must compute the same alias. A path that fits keeps its own name.

use std::ffi::OsStr;
use std::fs;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt};
use std::path::{Path, PathBuf};

/// The longest socket path every platform binds, without the trailing NUL
/// (macOS's 104-byte `sun_path` less its NUL; Linux allows 107). Checked on
/// every platform alike, so a Linux host and a Mac pick the same path.
pub const MAX_PATH_BYTES: usize = 103;

/// The root of the aliases.
const ALIAS_ROOT: &str = "/tmp";

/// Where a socket named `path` binds and is reached: `path` when it fits,
/// else its alias under `/tmp/optchat-<uid>/`.
pub fn path(path: &Path) -> PathBuf {
    if fits(path) {
        return path.to_owned();
    }
    alias_dir().join(format!("{:016x}.sock", fnv1a64(path.as_os_str())))
}

/// Whether `path` fits the portable socket path limit.
pub fn fits(path: &Path) -> bool {
    path.as_os_str().as_bytes().len() <= MAX_PATH_BYTES
}

/// Whether `socket` (a [`path`] answer) is an alias.
pub fn is_alias(socket: &Path) -> bool {
    socket.parent() == Some(alias_dir().as_path())
}

/// Makes `socket`'s alias directory ready before a bind: nothing for a
/// socket that is not an alias; else the directory exists, is a directory
/// (not a symlink), belongs to this user and is closed to everyone else.
pub fn prepare(socket: &Path) -> io::Result<()> {
    if !is_alias(socket) {
        return Ok(());
    }
    let dir = alias_dir();
    match fs::DirBuilder::new().mode(0o700).create(&dir) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
        Err(e) => {
            return Err(io::Error::new(
                e.kind(),
                format!("creating {}: {e}", dir.display()),
            ))
        }
    }
    // lstat: a symlink planted at the name is refused, never followed.
    let meta = fs::symlink_metadata(&dir)?;
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    let why = if !meta.file_type().is_dir() {
        Some("is not a directory")
    } else if meta.uid() != uid {
        Some("belongs to another user")
    } else if meta.mode() & 0o077 != 0 {
        Some("is open to other users (mode is not 0700)")
    } else {
        None
    };
    match why {
        Some(why) => Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!("the socket alias directory {} {why}", dir.display()),
        )),
        None => Ok(()),
    }
}

fn alias_dir() -> PathBuf {
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    Path::new(ALIAS_ROOT).join(format!("optchat-{uid}"))
}

/// FNV-1a, 64 bits: stable across builds and Rust versions (std's hasher is
/// not), so two builds of the host and its clients agree on an alias.
fn fnv1a64(text: &OsStr) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in text.as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    hash
}
