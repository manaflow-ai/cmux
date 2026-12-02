//! Owner-only state files: never through a symlink, refused when another account owns them or
//! may write them (the parts of acpmux's `config` state-file rules the share host uses).

use anyhow::{Context as _, Result};
use std::path::Path;

/// Milliseconds since the epoch.
pub(crate) fn now_ms() -> u64 {
    cmux_hub_host::hub::now_ms()
}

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

#[cfg(unix)]
fn open_state(path: &Path, options: &mut std::fs::OpenOptions) -> Result<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt as _;
    let file = options
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("open private state file {}", path.display()))?;
    validate_file(&file, path)?;
    Ok(file)
}

#[cfg(not(unix))]
fn open_state(path: &Path, options: &mut std::fs::OpenOptions) -> Result<std::fs::File> {
    options.open(path).with_context(|| format!("open private state file {}", path.display()))
}

/// An existing owner-only state file, for reading.
pub(crate) fn private_state_file(path: &Path) -> Result<std::fs::File> {
    open_state(path, std::fs::OpenOptions::new().read(true))
}

/// A state file (made owner-only) for reading and writing.
pub(crate) fn private_state_rw(path: &Path) -> Result<std::fs::File> {
    open_state(
        path,
        std::fs::OpenOptions::new().read(true).write(true).create(true).truncate(false),
    )
}

/// A state file (made owner-only) to append to.
pub(crate) fn private_state_append(path: &Path) -> Result<std::fs::File> {
    open_state(path, std::fs::OpenOptions::new().append(true).create(true))
}

/// `bytes` at `path`, owner-only: a synced temporary file renamed into place.
pub(crate) fn write_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    use std::io::Write as _;
    let dir = path.parent().unwrap_or_else(|| Path::new("."));
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let tmp = dir.join(format!(".{name}.tmp-{}-{}", std::process::id(), now_ms()));
    let written: Result<()> = (|| {
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt as _;
            options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
        }
        let mut file = options.open(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        std::fs::rename(&tmp, path)?;
        Ok(())
    })();
    if written.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    written.with_context(|| format!("write {}", path.display()))
}
