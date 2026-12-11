//! Owner-only acpmux state: directories and files opened under `$ACPMUX_HOME` refuse links,
//! another user's ownership, group or world access and (macOS) extended ACLs. Re-exported by
//! `config.rs`, so callers keep `crate::config::private_state_*`.

#[cfg(all(unix, test))]
use super::startup_seams;
#[cfg(unix)]
use super::{refuse_lost_home, state_ancestor};
#[cfg(unix)]
use anyhow::Context;
use anyhow::Result;
use std::path::Path;

/// Make one acpmux state directory owner-only, including an existing directory
/// created by an older build under a permissive umask. Refuse links and a
/// directory owned by another user before changing its permissions.
#[cfg(unix)]
pub(crate) fn private_state_dir(dir: &Path) -> Result<()> {
    use std::os::unix::fs::MetadataExt;

    refuse_lost_home(dir)?;
    validate_private_state_ancestors(dir)?;
    // Made and opened through the folder this daemon holds (`home_fs`): a home replaced after
    // the check never gets the folder.
    crate::home_fs::create_dir_all(dir, 0o700)?;
    validate_private_state_ancestors(dir)?;
    let opened = crate::home_fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(dir)
        .with_context(|| format!("open private state directory {}", dir.display()))?;
    validate_private_state_dir(&opened, dir)?;
    let metadata = opened.metadata()?;
    let reopened = crate::home_fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(dir)
        .with_context(|| format!("reopen private state directory {}", dir.display()))?;
    let again = reopened.metadata()?;
    anyhow::ensure!(
        metadata.dev() == again.dev() && metadata.ino() == again.ino(),
        "{} changed while its private permissions were checked",
        dir.display()
    );
    Ok(())
}

/// Checks the open folder itself, so a held parent can validate a child without walking
/// the parent's ancestors again.
#[cfg(unix)]
pub(crate) fn validate_private_state_dir(opened: &std::fs::File, dir: &Path) -> Result<()> {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

    let metadata = opened.metadata()?;
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    anyhow::ensure!(
        metadata.is_dir() && metadata.uid() == uid,
        "{} is not a state directory owned by this user",
        dir.display()
    );
    anyhow::ensure!(
        metadata.mode() & 0o022 == 0,
        "{}",
        writable_refusal(dir, metadata.mode(), "700")
    );
    refuse_extended_acl(opened, dir)?;
    if metadata.mode() & 0o077 != 0 {
        opened
            .set_permissions(std::fs::Permissions::from_mode(0o700))
            .with_context(|| format!("make {} owner-only", dir.display()))?;
    }
    Ok(())
}

/// Why a state path another account may write is refused, and the exact
/// `chmod` (to `owner_only`, 700 or 600) that fixes it. Such a path is never
/// narrowed here: another account may have changed what is in it, and it came
/// from elsewhere (a `mkdir` or a shell redirect under umask 002), since acpmux
/// makes its own state owner-only whatever the umask.
#[cfg(unix)]
fn writable_refusal(path: &Path, mode: u32, owner_only: &str) -> String {
    let text = path.display().to_string();
    let plain = !text.is_empty()
        && text.bytes().all(|b| b.is_ascii_alphanumeric() || b"/._-+,:@%".contains(&b));
    let word = if plain { text } else { format!("'{}'", text.replace('\'', r"'\''")) };
    format!(
        "{} is writable by another user (mode {:o}): check that nothing in it was changed, then make it owner-only with `chmod {owner_only} {word}`",
        path.display(),
        mode & 0o777
    )
}

/// Every namespace owner above an acpmux state directory must be this user or root
/// ([`state_ancestor`]), and no other account may replace a child. A root/current-user
/// sticky temporary directory is safe: another account cannot rename this user's entry.
#[cfg(unix)]
pub(crate) fn validate_private_state_ancestors(dir: &Path) -> Result<()> {
    use std::os::unix::fs::MetadataExt;

    #[cfg(test)]
    startup_seams::ancestor_check(dir);
    let uid = unsafe { libc::getuid() };
    let check = |path: &Path, metadata: &std::fs::Metadata| -> Result<()> {
        anyhow::ensure!(
            state_ancestor::owner_trusted(uid, metadata.uid(), metadata.mode()),
            "{} is a state path ancestor owned by another user",
            path.display()
        );
        if metadata.file_type().is_dir() && metadata.mode() & 0o022 != 0 {
            anyhow::ensure!(
                metadata.mode() & 0o1000 != 0,
                "{} is a non-sticky writable ancestor of the state directory",
                path.display()
            );
        }
        if metadata.file_type().is_dir() {
            use std::os::unix::fs::OpenOptionsExt;
            let opened = std::fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
                .open(path)?;
            refuse_writable_extended_acl(&opened, path)?;
        }
        Ok(())
    };

    let mut existing = dir.parent().unwrap_or_else(|| Path::new("/"));
    while std::fs::symlink_metadata(existing).is_err() {
        let Some(parent) = existing.parent() else { break };
        existing = parent;
    }
    for path in existing.ancestors() {
        check(path, &std::fs::symlink_metadata(path)?)?;
    }
    let canonical = std::fs::canonicalize(existing)
        .with_context(|| format!("resolve state path ancestor {}", existing.display()))?;
    for path in canonical.ancestors() {
        check(path, &std::fs::symlink_metadata(path)?)?;
    }
    Ok(())
}

/// Open an existing state file without following a final symlink, verify its
/// owner and type, and narrow an older file to mode 0600 before reading it.
#[cfg(unix)]
pub(crate) fn private_state_file(path: &Path) -> Result<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt;

    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("open private state file {}", path.display()))?;
    validate_private_state_file(&file, path)?;
    Ok(file)
}

#[cfg(unix)]
pub(crate) fn validate_private_state_file(file: &std::fs::File, path: &Path) -> Result<()> {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

    let metadata = file.metadata()?;
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    anyhow::ensure!(
        metadata.is_file() && metadata.uid() == uid,
        "{} is not a state file owned by this user",
        path.display()
    );
    anyhow::ensure!(
        metadata.mode() & 0o022 == 0,
        "{}",
        writable_refusal(path, metadata.mode(), "600")
    );
    if !acl_checked(&metadata) {
        refuse_extended_acl(file, path)?;
        if metadata.mode() & 0o077 == 0 {
            remember_acl_checked(&metadata);
        }
    }
    if metadata.mode() & 0o077 != 0 {
        file.set_permissions(std::fs::Permissions::from_mode(0o600))
            .with_context(|| format!("make {} owner-only", path.display()))?;
    }
    Ok(())
}

/// The files whose extended ACL was checked, by file and change time: a state file read again
/// (each page of a chat's log opens its segments) is checked once, not on each open. Any change
/// to a file's ACL, mode or owner moves its change time (`ctime`), so a file changed since is
/// checked again. The owner and mode checks above still run on every open: they read the
/// `fstat` the open already needs. Leo's daemon, 2026-11-18: an attach spent a tenth of its
/// reads in `acl_get_fd_np` (`store/segment_starts.rs`).
#[cfg(unix)]
type AclKey = (u64, u64);

#[cfg(unix)]
static ACL_CHECKED: std::sync::Mutex<Option<std::collections::HashMap<AclKey, (i64, i64)>>> =
    std::sync::Mutex::new(None);

/// The most files remembered; past it the memo starts over.
#[cfg(unix)]
const ACL_CHECKED_MAX: usize = 65_536;

#[cfg(unix)]
fn acl_checked(metadata: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    let memo = ACL_CHECKED.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    memo.as_ref()
        .and_then(|memo| memo.get(&(metadata.dev(), metadata.ino())))
        .is_some_and(|&changed| changed == (metadata.ctime(), metadata.ctime_nsec()))
}

#[cfg(unix)]
fn remember_acl_checked(metadata: &std::fs::Metadata) {
    use std::os::unix::fs::MetadataExt;
    let mut memo = ACL_CHECKED.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let memo = memo.get_or_insert_with(Default::default);
    if memo.len() >= ACL_CHECKED_MAX {
        memo.clear();
    }
    memo.insert((metadata.dev(), metadata.ino()), (metadata.ctime(), metadata.ctime_nsec()));
}

/// Open or create an owner-only regular state file for read/write without
/// following a pre-positioned final symlink (daemon.lock).
#[cfg(unix)]
pub(crate) fn private_state_rw(path: &Path) -> Result<std::fs::File> {
    refuse_lost_home(path)?;

    let file = crate::home_fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("open private state file {}", path.display()))?;
    validate_private_state_file(&file, path)?;
    Ok(file)
}

/// Create an owner-only state file without following a pre-positioned final
/// symlink. Callers can distinguish an existing incident archive through the
/// `AlreadyExists` error, so this deliberately does not open existing files.
#[cfg(unix)]
pub(crate) fn private_state_create_new(path: &Path) -> Result<std::fs::File> {
    refuse_lost_home(path)?;

    let file = crate::home_fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("create private state file {}", path.display()))?;
    validate_private_state_file(&file, path)?;
    Ok(file)
}

/// Open or create an owner-only regular state file for append without
/// following a pre-positioned final symlink (daemon.log).
#[cfg(unix)]
pub(crate) fn private_state_append(path: &Path) -> Result<std::fs::File> {
    refuse_lost_home(path)?;

    let file = crate::home_fs::OpenOptions::new()
        .append(true)
        .create(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("open private state file {}", path.display()))?;
    validate_private_state_file(&file, path)?;
    Ok(file)
}

/// macOS numeric chmod leaves extended ACL entries intact. Refuse them before
/// trusting old state; accepting and merely deleting one would authenticate
/// bytes another account may already have changed.
#[cfg(target_os = "macos")]
fn refuse_extended_acl(file: &std::fs::File, path: &Path) -> Result<()> {
    use std::os::fd::AsRawFd;

    type Acl = *mut core::ffi::c_void;
    const ACL_TYPE_EXTENDED: libc::c_int = 0x0000_0100;
    unsafe extern "C" {
        fn acl_get_fd_np(fd: libc::c_int, acl_type: libc::c_int) -> Acl;
        fn acl_free(object: *mut core::ffi::c_void) -> libc::c_int;
    }

    // SAFETY: the descriptor is live; the returned ACL is released below.
    let acl = unsafe { acl_get_fd_np(file.as_raw_fd(), ACL_TYPE_EXTENDED) };
    if acl.is_null() {
        let error = std::io::Error::last_os_error();
        // macOS reports ENOENT when the object has no extended ACL.
        return if error.raw_os_error() == Some(libc::ENOENT) { Ok(()) } else { Err(error.into()) };
    }
    // SAFETY: `acl` came from acl_get_fd_np and is released exactly once.
    unsafe { acl_free(acl) };
    anyhow::bail!("{} has an extended ACL", path.display())
}

#[cfg(target_os = "macos")]
fn refuse_writable_extended_acl(file: &std::fs::File, path: &Path) -> Result<()> {
    use std::ffi::CStr;
    use std::os::fd::AsRawFd;

    type Acl = *mut core::ffi::c_void;
    const ACL_TYPE_EXTENDED: libc::c_int = 0x0000_0100;
    unsafe extern "C" {
        fn acl_get_fd_np(fd: libc::c_int, acl_type: libc::c_int) -> Acl;
        fn acl_to_text(acl: Acl, len: *mut libc::ssize_t) -> *mut libc::c_char;
        fn acl_free(object: *mut core::ffi::c_void) -> libc::c_int;
    }

    let acl = unsafe { acl_get_fd_np(file.as_raw_fd(), ACL_TYPE_EXTENDED) };
    if acl.is_null() {
        let error = std::io::Error::last_os_error();
        return if error.raw_os_error() == Some(libc::ENOENT) { Ok(()) } else { Err(error.into()) };
    }
    let mut len = 0;
    let text = unsafe { acl_to_text(acl, &mut len) };
    if text.is_null() {
        unsafe { acl_free(acl) };
        return Err(std::io::Error::last_os_error().into());
    }
    let rendered = unsafe { CStr::from_ptr(text) }.to_string_lossy().to_ascii_lowercase();
    unsafe {
        acl_free(text.cast());
        acl_free(acl);
    }
    let token = |line: &str, wanted: &str| {
        line.split(|c: char| c == ':' || c == ',' || c.is_ascii_whitespace())
            .any(|part| part == wanted)
    };
    let change = [
        "write",
        "append",
        "add_file",
        "add_subdirectory",
        "delete",
        "delete_child",
        "writeattr",
        "writeextattr",
        "writesecurity",
        "chown",
    ];
    let writable = rendered
        .lines()
        .any(|line| token(line, "allow") && change.iter().any(|right| token(line, right)));
    anyhow::ensure!(!writable, "{} has a writable extended ACL", path.display());
    Ok(())
}

#[cfg(all(unix, not(target_os = "macos")))]
fn refuse_writable_extended_acl(_file: &std::fs::File, _path: &Path) -> Result<()> {
    Ok(())
}

#[cfg(all(unix, not(target_os = "macos")))]
fn refuse_extended_acl(_file: &std::fs::File, _path: &Path) -> Result<()> {
    Ok(())
}

/// Windows: owner-only DACL on the directory and children, including a
/// directory an older build made with inherited wider permissions.
#[cfg(windows)]
pub(crate) fn private_state_dir(dir: &Path) -> Result<()> {
    crate::owner_only::private_dir(dir)?;
    Ok(())
}

#[cfg(windows)]
pub(crate) fn private_state_file(path: &Path) -> Result<std::fs::File> {
    Ok(crate::owner_only::open_read(path)?)
}

#[cfg(windows)]
pub(crate) fn private_state_rw(path: &Path) -> Result<std::fs::File> {
    Ok(crate::owner_only::open_rw(path)?)
}

#[cfg(windows)]
pub(crate) fn private_state_create_new(path: &Path) -> Result<std::fs::File> {
    Ok(crate::owner_only::create_new(path)?)
}

#[cfg(windows)]
pub(crate) fn private_state_append(path: &Path) -> Result<std::fs::File> {
    Ok(crate::owner_only::open_append(path)?)
}
