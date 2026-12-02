//! Owner-only state files and folders for the node key: never through a symlink, refused when
//! another account owns them or may write them.

use std::path::Path;

use anyhow::{Context as _, Result};

/// Make `dir` (and its parents) an owner-only folder of this user, or refuse it.
#[cfg(unix)]
pub(crate) fn private_state_dir(dir: &Path) -> Result<()> {
    use std::os::unix::fs::{
        DirBuilderExt as _, MetadataExt as _, OpenOptionsExt as _, PermissionsExt as _,
    };

    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)
        .with_context(|| format!("create private state directory {}", dir.display()))?;
    let opened = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(dir)
        .with_context(|| format!("open private state directory {}", dir.display()))?;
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
        "{} is writable by another user (mode {:o}): make it owner-only with `chmod 700`",
        dir.display(),
        metadata.mode() & 0o777
    );
    if metadata.mode() & 0o077 != 0 {
        opened
            .set_permissions(std::fs::Permissions::from_mode(0o700))
            .with_context(|| format!("make {} owner-only", dir.display()))?;
    }
    Ok(())
}

#[cfg(not(unix))]
pub(crate) fn private_state_dir(dir: &Path) -> Result<()> {
    std::fs::create_dir_all(dir)
        .with_context(|| format!("create private state directory {}", dir.display()))
}

#[cfg(unix)]
fn validate_file(file: &std::fs::File, path: &Path) -> Result<()> {
    use std::os::unix::fs::MetadataExt as _;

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
        "{} is writable by another user (mode {:o}): make it owner-only with `chmod 600`",
        path.display(),
        metadata.mode() & 0o777
    );
    Ok(())
}

/// Open an existing owner-only state file for reading.
#[cfg(unix)]
pub(crate) fn private_state_file(path: &Path) -> Result<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt as _;

    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("open private state file {}", path.display()))?;
    validate_file(&file, path)?;
    Ok(file)
}

#[cfg(not(unix))]
pub(crate) fn private_state_file(path: &Path) -> Result<std::fs::File> {
    std::fs::File::open(path).with_context(|| format!("open private state file {}", path.display()))
}

/// Open (creating it owner-only) a state file for reading and writing.
#[cfg(unix)]
pub(crate) fn private_state_rw(path: &Path) -> Result<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt as _;

    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("open private state file {}", path.display()))?;
    validate_file(&file, path)?;
    Ok(file)
}

#[cfg(not(unix))]
pub(crate) fn private_state_rw(path: &Path) -> Result<std::fs::File> {
    std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)
        .with_context(|| format!("open private state file {}", path.display()))
}
